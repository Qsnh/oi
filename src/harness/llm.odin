package harness

// LLM supervisor: provider-neutral request/response types, credential
// resolution, retry policy, and dispatch to the wire adapter of the
// resolved model (wire_*.odin). A scripted mock provider is used by tests.
// All allocations go to context.allocator; callers pass an arena.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

Llm_Purpose :: enum {
	Turn,
	Compaction,
}

// Canonical request. `messages` are Anthropic-shaped canonical messages
// (see build_messages); assistant messages carry "_src" provenance so each
// adapter can decide which opaque reasoning artifacts it may replay.
Llm_Request :: struct {
	purpose:    Llm_Purpose,
	system:     string,
	messages:   json.Array,
	tools:      json.Array, // {name, description, input_schema}
	max_tokens: int,
}

Llm_Callbacks :: struct {
	user:          rawptr,
	on_text:       proc(user: rawptr, s: string),
	on_thinking:   proc(user: rawptr, s: string),
	on_tool_start: proc(user: rawptr, id, name: string),
}

Llm_Result :: struct {
	content:        json.Array, // canonical blocks
	stop_reason:    string,     // canonical: end_turn | tool_use | max_tokens | refusal | pause_turn
	model:          string,
	id:             string,
	tokens_in:      i64, // input incl. cache reads + writes
	tokens_out:     i64,
	cache_read:     i64,
	cache_write:    i64,
	cost_usd:       f64,
	invalid_inputs: map[string]string, // tool_use id -> raw partial JSON that failed to parse
	err:            string,
	request_bytes:  int,
}

Credential :: struct {
	value:  string,
	bearer: bool,   // Authorization: Bearer (vs. the API's native key header)
	source: string, // for `oi doctor`: env var name, "keychain", ...
}

Wire_Request :: struct {
	url:     string,
	headers: [dynamic]string,
	body:    string,
}

// State shared by every adapter while one response streams in.
Wire_Call :: struct {
	k:             ^Kernel,
	model:         Model_Info,
	cb:            Llm_Callbacks,
	res:           ^Llm_Result,
	got_output:    bool,
	done:          bool,
	retryable_err: bool,
}

Wire_Adapter :: struct {
	build:     proc(k: ^Kernel, m: Model_Info, cred: Credential, req: Llm_Request) -> Wire_Request,
	new_state: proc(call: ^Wire_Call) -> rawptr,
	on_event:  Sse_Event_Proc,
	finish:    proc(state: rawptr),
}

wire_adapter :: proc(api: Wire_Api) -> (Wire_Adapter, bool) {
	switch api {
	case .Anthropic_Messages: return {anthropic_build, anthropic_new_state, anthropic_on_event, anthropic_finish}, true
	case .Openai_Responses:   return {responses_build, responses_new_state, responses_on_event, responses_finish}, true
	case .Openai_Completions: return {completions_build, completions_new_state, completions_on_event, completions_finish}, true
	case .Google_Generative:  return {gemini_build, gemini_new_state, gemini_on_event, gemini_finish}, true
	case .Unsupported:
	}
	return {}, false
}

Mock_Provider :: struct {
	lines:  [dynamic]string,
	next:   int,
	record: string, // optional file that receives every request body (JSONL)
	mu:     sync.Mutex,
}

// ---- credentials ---------------------------------------------------------------
// Order: provider `api_key` ref from config -> provider env vars (models.dev
// list, e.g. GEMINI_API_KEY) -> OS keychain item named after the provider.
// Keyless local servers (ollama, lmstudio, loopback URLs) need none.

credential_resolve :: proc(k: ^Kernel, m: Model_Info, allocator := context.allocator) -> (Credential, string) {
	context.allocator = allocator
	p := catalog_provider(&k.catalog, m.provider)
	c: Credential
	if p.api_key.env != "" {
		c.value = os.get_env(p.api_key.env, context.allocator)
		c.source = p.api_key.env
	} else if p.api_key.keychain != "" {
		c.value, _ = keychain_get(p.api_key.keychain)
		c.source = "keychain"
	}
	if c.value == "" && m.provider == "anthropic" {
		if v := os.get_env("ANTHROPIC_AUTH_TOKEN", context.allocator); v != "" && os.get_env("ANTHROPIC_API_KEY", context.temp_allocator) == "" {
			c = Credential{v, true, "ANTHROPIC_AUTH_TOKEN"}
		}
	}
	if c.value == "" {
		for e in p.env {
			if v := os.get_env(e, context.allocator); v != "" {
				c.value = v
				c.source = e
				break
			}
		}
	}
	if c.value == "" {
		if v, ok := keychain_get(m.provider); ok {
			c.value = v
			c.source = "keychain"
		}
	}
	if c.value == "" {
		// OpenCode Zen serves its free models without an account
		if m.provider == "opencode" && m.cost.input == 0 && m.cost.output == 0 {
			return Credential{value = "public", bearer = m.api != .Anthropic_Messages, source = "none (free tier)"}, ""
		}
		if m.provider != "opencode" && is_local_url(m.base_url) do return Credential{value = "local", bearer = true, source = "none (local)"}, ""
		envs := strings.join(p.env, " or ", context.temp_allocator)
		return c, fmt.aprintf("no credentials for %s: set %s, or run `oi secret set %s`", m.provider, envs != "" ? envs : "an API key", m.provider)
	}
	if m.api != .Anthropic_Messages && m.api != .Google_Generative do c.bearer = true
	secrets_add(&k.secrets, c.source != "keychain" ? c.source : strings.to_upper(m.provider, context.temp_allocator), c.value)
	return c, ""
}

is_local_url :: proc(url: string) -> bool {
	return strings.has_prefix(url, "http://127.0.0.1") || strings.has_prefix(url, "http://localhost") || strings.has_prefix(url, "http://[::1]")
}

// Respects the model's output limit and the configured max.
request_max_tokens :: proc(k: ^Kernel, m: Model_Info, req: Llm_Request) -> int {
	n := req.max_tokens if req.max_tokens > 0 else k.cfg.max_tokens
	if m.max_output > 0 do n = min(n, m.max_output)
	return n
}

// ---- dispatch -----------------------------------------------------------------

llm_complete :: proc(k: ^Kernel, req: Llm_Request, cb: Llm_Callbacks) -> Llm_Result {
	if k.replay != nil do return replay_complete(k, req)
	if k.mock != nil do return mock_complete(k, req, cb)

	m := k.model
	adapter, ok := wire_adapter(m.api)
	if !ok do return Llm_Result{err = fmt.aprintf("%s has no supported wire API", model_ref(m, context.temp_allocator))}
	if k.cred.value == "" || k.cred_for != model_ref(m, context.temp_allocator) {
		cred, err := credential_resolve(k, m, runtime.heap_allocator())
		if err != "" do return Llm_Result{err = err}
		k.cred = cred
		delete(k.cred_for, runtime.heap_allocator())
		k.cred_for = model_ref(m, runtime.heap_allocator())
	}
	wreq := adapter.build(k, m, k.cred, req)
	p := catalog_provider(&k.catalog, m.provider)
	for hk, hv in p.headers do append(&wreq.headers, fmt.aprintf("%s: %s", hk, hv))

	backoff := []time.Duration{0, 2 * time.Second, 6 * time.Second, 15 * time.Second}
	res: Llm_Result
	for wait, attempt in backoff {
		if wait > 0 {
			emit(k, Update{kind = .Notice, text = fmt.tprintf("retrying model request in %v (attempt %d)", wait, attempt + 1)})
			time.sleep(wait)
		}
		res = Llm_Result{}
		call := Wire_Call{k = k, model = m, cb = cb, res = &res}
		state := adapter.new_state(&call)
		s := http_stream_post(k, wreq.url, wreq.headers[:], wreq.body, adapter.on_event, state)
		res.request_bytes = len(wreq.body)
		retry := false
		switch {
		case s.cancelled:
			res.err = "cancelled"
		case s.net_err != "" || s.status < 200 || s.status >= 300:
			res.err = http_error_message(s)
			retry = http_retryable(s) && !call.got_output
		case res.err != "":
			retry = call.retryable_err && !call.got_output
		case !call.done:
			res.err = "stream ended before the response completed"
			retry = !call.got_output
		case:
			adapter.finish(state)
		}
		if !retry || sync.atomic_load(&k.cancel) do break
	}
	if res.err == "" && res.cost_usd == 0 {
		uncached := res.tokens_in - res.cache_read - res.cache_write
		res.cost_usd = model_cost_usd(m, max(uncached, 0), res.cache_read, res.cache_write, res.tokens_out)
		if res.model == "" do res.model = m.id
	}
	return res
}

// ---- helpers shared by adapters ---------------------------------------------------

wire_text :: proc(call: ^Wire_Call, s: string) {
	call.got_output = true
	if call.cb.on_text != nil && s != "" do call.cb.on_text(call.cb.user, s)
}

wire_thinking :: proc(call: ^Wire_Call, s: string) {
	call.got_output = true
	if call.cb.on_thinking != nil && s != "" do call.cb.on_thinking(call.cb.user, s)
}

wire_tool_start :: proc(call: ^Wire_Call, id, name: string) {
	call.got_output = true
	if call.cb.on_tool_start != nil do call.cb.on_tool_start(call.cb.user, id, name)
}

// Tool arguments arrive as streamed JSON text and are not validated by any
// server: an unparsable/truncated input becomes an INVALID_JSON tool error.
wire_parse_tool_input :: proc(call: ^Wire_Call, id, raw: string) -> json.Value {
	if strings.trim_space(raw) == "" do return make(json.Object)
	if v, ok := parse_json(raw); ok {
		if _, is_obj := v.(json.Object); is_obj do return v
	}
	call.res.invalid_inputs[strings.clone(id)] = strings.clone(raw)
	return make(json.Object)
}

text_block :: proc(s: string) -> json.Object {
	o := make(json.Object)
	o["type"] = json.String("text")
	o["text"] = json.String(s)
	return o
}

// Canonical assistant messages carry "_src": "<api>|<provider>/<model>".
msg_from_model :: proc(msg: json.Value, m: Model_Info) -> bool {
	src := obj_str(msg, "_src")
	return src == model_src(m, context.temp_allocator)
}

model_src :: proc(m: Model_Info, allocator := context.allocator) -> string {
	return fmt.aprintf("%s|%s/%s", WIRE_API_NAMES[m.api], m.provider, m.id, allocator = allocator)
}

// Keys starting with "_" are oi's own annotations (provenance, opaque
// reasoning payloads of other APIs); they are never sent on the wire.
strip_private :: proc(o: json.Object) -> json.Object {
	has := false
	for key in o do if strings.has_prefix(key, "_") do has = true
	if !has do return o
	return clone_obj_without_private(o)
}

clone_obj_without_private :: proc(o: json.Object) -> json.Object {
	out := make(json.Object)
	for key, v in o do if !strings.has_prefix(key, "_") do out[key] = v
	return out
}

// ---- mock provider ---------------------------------------------------------------
// OI_MOCK_SCRIPT is a JSONL file; each line is the next assistant turn:
//   {"text": "..."}                         plain answer (stop_reason end_turn)
//   {"tool": "bash", "input": {...}}        single tool call (stop_reason tool_use)
//   {"tools": [{"name":..,"input":..},..]}  parallel tool calls
//   {"content": [...], "stop_reason": ".."} verbatim content blocks
// OI_MOCK_RECORD, when set, receives every request body as one JSON line.

mock_load :: proc(path: string) -> (^Mock_Provider, string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, fmt.aprintf("cannot read mock script %s", path)
	m := new(Mock_Provider)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if l == "" || strings.has_prefix(l, "//") do continue
		append(&m.lines, l)
	}
	m.record = os.get_env("OI_MOCK_RECORD", context.allocator)
	return m, ""
}

mock_complete :: proc(k: ^Kernel, req: Llm_Request, cb: Llm_Callbacks) -> Llm_Result {
	m := k.mock
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	res: Llm_Result
	// recorded in Anthropic wire format so tests can assert on request shape
	body := anthropic_build(k, k.model, Credential{value = "mock"}, req).body
	res.request_bytes = len(body)
	if m.record != "" {
		f, err := os.open(m.record, {.Write, .Create, .Append})
		if err == nil {
			os.write_string(f, body)
			os.write_string(f, "\n")
			os.close(f)
		}
	}
	res.model = "mock"
	res.tokens_in = i64(approx_tokens(len(body)))
	if m.next >= len(m.lines) {
		res.err = "mock script exhausted"
		return res
	}
	line := m.lines[m.next]
	m.next += 1
	v, ok := parse_json(line)
	if !ok {
		res.err = fmt.aprintf("mock script line %d is not JSON", m.next)
		return res
	}
	res.id = fmt.aprintf("msg_mock_%d", m.next)
	mk_text :: proc(s: string) -> json.Object {
		o := make(json.Object)
		o["type"] = json.String("text")
		o["text"] = json.String(s)
		return o
	}
	mk_tool :: proc(n: int, i: int, name: string, input: json.Value) -> json.Object {
		o := make(json.Object)
		o["type"] = json.String("tool_use")
		o["id"] = json.String(fmt.aprintf("toolu_mock_%d_%d", n, i))
		o["name"] = json.String(name)
		o["input"] = input if input != nil else make(json.Object)
		return o
	}
	if t := obj_str(v, "text"); t != "" {
		append(&res.content, mk_text(t))
	}
	if name := obj_str(v, "tool"); name != "" {
		inp, _ := obj_get(v, "input")
		append(&res.content, mk_tool(m.next, 0, name, inp))
	}
	for t, i in obj_arr(v, "tools") {
		inp, _ := obj_get(t, "input")
		append(&res.content, mk_tool(m.next, i, obj_str(t, "name"), inp))
	}
	for blk in obj_arr(v, "content") {
		append(&res.content, blk)
	}
	res.stop_reason = obj_str(v, "stop_reason")
	if res.stop_reason == "" {
		res.stop_reason = "end_turn"
		for blk in res.content {
			if obj_str(blk, "type") == "tool_use" do res.stop_reason = "tool_use"
		}
	}
	if raw := obj_str(v, "invalid_input"); raw != "" {
		for blk in res.content {
			if obj_str(blk, "type") == "tool_use" do res.invalid_inputs[obj_str(blk, "id")] = raw
		}
	}
	// stream it like the real thing
	for blk in res.content {
		switch obj_str(blk, "type") {
		case "text":
			s := obj_str(blk, "text")
			for len(s) > 0 {
				n := min(len(s), 12)
				for n < len(s) && (s[n] & 0xC0) == 0x80 do n += 1
				if cb.on_text != nil do cb.on_text(cb.user, s[:n])
				s = s[n:]
			}
		case "tool_use":
			if cb.on_tool_start != nil do cb.on_tool_start(cb.user, obj_str(blk, "id"), obj_str(blk, "name"))
		}
	}
	res.tokens_out = i64(approx_tokens(len(line)))
	return res
}
