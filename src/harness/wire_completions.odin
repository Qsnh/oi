package harness

// Wire adapter: OpenAI Chat Completions, the lingua franca of
// OpenAI-compatible servers (OpenRouter, Groq, xAI, DeepSeek, Mistral,
// Together, OpenCode Zen's /openai route for open models, Ollama, LM Studio,
// vLLM, ...). Hosts differ in small ways; `completions_compat` captures them.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

Completions_Compat :: struct {
	max_tokens_field: string, // "max_completion_tokens" | "max_tokens"
	developer_role:   bool,   // system prompt as role "developer" (OpenAI reasoning models)
	reasoning:        enum {None, Effort, Openrouter}, // reasoning_effort | reasoning:{effort}
	send_store:       bool,   // send store:false (OpenAI only)
	cache_key:        bool,   // prompt_cache_key (OpenAI)
	cache_markers:    bool,   // Anthropic-style cache_control on content parts (OpenRouter anthropic/*, Claude proxies)
	tool_id_max:      int,
}

completions_compat :: proc(m: Model_Info) -> Completions_Compat {
	c := Completions_Compat{max_tokens_field = "max_tokens", tool_id_max = 64}
	url := m.base_url
	switch {
	case strings.contains(url, "api.openai.com"):
		c.max_tokens_field = "max_completion_tokens"
		c.developer_role = m.reasoning
		c.send_store = true
		c.cache_key = true
		c.tool_id_max = 40
		c.reasoning = .Effort
	case strings.contains(url, "openrouter.ai"):
		c.reasoning = .Openrouter
		c.cache_markers = strings.has_prefix(m.id, "anthropic/")
	case strings.contains(url, "opencode.ai"), strings.contains(url, "groq.com"), strings.contains(url, "api.mistral.ai"), strings.contains(url, "cerebras.ai"):
		c.reasoning = .Effort
	case strings.contains(url, "x.ai"), strings.contains(url, "together"), strings.contains(url, "moonshot"), strings.contains(url, "z.ai"), strings.contains(url, "bigmodel"):
		c.reasoning = .None // reasoning is model-intrinsic or uses non-standard knobs
	case:
		c.reasoning = .Effort
	}
	if !m.reasoning do c.reasoning = .None
	return c
}

completions_build :: proc(k: ^Kernel, m: Model_Info, cred: Credential, req: Llm_Request) -> Wire_Request {
	c := completions_compat(m)
	if catalog_provider(&k.catalog, m.provider).cache_control do c.cache_markers = true
	if k.cfg.prompt_cache == "off" do c.cache_markers, c.cache_key = false, false
	body := make(json.Object)
	body["model"] = json.String(m.id)
	body["stream"] = json.Boolean(true)
	so := make(json.Object)
	so["include_usage"] = json.Boolean(true)
	body["stream_options"] = so
	body[c.max_tokens_field] = json.Integer(request_max_tokens(k, m, req))
	if c.send_store do body["store"] = json.Boolean(false)

	msgs := make(json.Array)
	sys := make(json.Object)
	sys["role"] = json.String(c.developer_role ? "developer" : "system")
	sys["content"] = json.String(req.system)
	append(&msgs, sys)
	completions_messages(&msgs, req.messages, m, c)
	if c.cache_markers do completions_cache_markers(&msgs, k.cfg.prompt_cache)
	body["messages"] = msgs
	if c.cache_key && k.current_sid != "" {
		body["prompt_cache_key"] = json.String(first_line(k.current_sid, 64))
		if k.cfg.prompt_cache == "1h" do body["prompt_cache_retention"] = json.String("24h")
	}

	if len(req.tools) > 0 {
		tools := make(json.Array)
		for t in req.tools {
			fn := make(json.Object)
			fn["name"] = json.String(obj_str(t, "name"))
			fn["description"] = json.String(obj_str(t, "description"))
			schema, _ := obj_get(t, "input_schema")
			fn["parameters"] = schema
			tt := make(json.Object)
			tt["type"] = json.String("function")
			tt["function"] = fn
			append(&tools, tt)
		}
		body["tools"] = tools
	}
	if effort := model_effort(m, k.cfg.effort); effort != "" {
		switch c.reasoning {
		case .Effort:
			body["reasoning_effort"] = json.String(effort)
		case .Openrouter:
			r := make(json.Object)
			r["effort"] = json.String(effort)
			body["reasoning"] = r
		case .None:
		}
	}
	w := Wire_Request{url = fmt.aprintf("%s/chat/completions", m.base_url), body = to_json(body)}
	append(&w.headers, "content-type: application/json", "accept: text/event-stream", fmt.aprintf("authorization: Bearer %s", cred.value))
	if k.current_sid != "" && strings.contains(m.base_url, "openrouter.ai") {
		append(&w.headers, fmt.aprintf("x-session-id: %s", k.current_sid))
	}
	return w
}

// Canonical -> chat messages. Reasoning text is replayed only to the model
// that produced it, in the field it arrived in (DeepSeek requires this).
completions_messages :: proc(out: ^json.Array, msgs: json.Array, m: Model_Info, c: Completions_Compat) {
	for msg in msgs {
		role := obj_str(msg, "role")
		if role == "system" do continue // tool additions: the full tool list is sent
		same := msg_from_model(msg, m)
		if role == "user" {
			text := strings.builder_make()
			for blk in obj_arr(msg, "content") {
				switch obj_str(blk, "type") {
				case "tool_result":
					o := make(json.Object)
					o["role"] = json.String("tool")
					o["tool_call_id"] = json.String(openai_tool_id(obj_str(blk, "tool_use_id"), c.tool_id_max))
					content := obj_str(blk, "content")
					if obj_bool(blk, "is_error") do content = fmt.aprintf("[tool error]\n%s", content)
					o["content"] = json.String(content)
					append(out, o)
				case "text":
					if strings.builder_len(text) > 0 do strings.write_string(&text, "\n\n")
					strings.write_string(&text, obj_str(blk, "text"))
				}
			}
			if strings.builder_len(text) > 0 {
				o := make(json.Object)
				o["role"] = json.String("user")
				o["content"] = json.String(strings.to_string(text))
				append(out, o)
			}
			continue
		}
		// assistant
		o := make(json.Object)
		o["role"] = json.String("assistant")
		text := strings.builder_make()
		calls := make(json.Array)
		for blk in obj_arr(msg, "content") {
			switch obj_str(blk, "type") {
			case "text":
				strings.write_string(&text, obj_str(blk, "text"))
			case "thinking":
				if same {
					if field := obj_str(blk, "_reasoning_field"); field != "" {
						o[field] = json.String(obj_str(blk, "thinking"))
					}
				}
			case "tool_use":
				fn := make(json.Object)
				fn["name"] = json.String(obj_str(blk, "name"))
				input, _ := obj_get(blk, "input")
				fn["arguments"] = json.String(to_json(input))
				tc := make(json.Object)
				tc["id"] = json.String(openai_tool_id(obj_str(blk, "id"), c.tool_id_max))
				tc["type"] = json.String("function")
				tc["function"] = fn
				append(&calls, tc)
			}
		}
		o["content"] = strings.builder_len(text) > 0 ? json.Value(json.String(strings.to_string(text))) : json.Value(json.Null(nil))
		if len(calls) > 0 do o["tool_calls"] = calls
		if strings.builder_len(text) == 0 && len(calls) == 0 do continue
		append(out, o)
	}
}

// Tool-call ids must be stable between the assistant turn and its results;
// sanitising is deterministic, so both sides map to the same id.
openai_tool_id :: proc(id: string, max_len: int) -> string {
	b := strings.builder_make()
	for ch in transmute([]u8)id {
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-'
		strings.write_byte(&b, ok ? ch : '_')
	}
	s := strings.to_string(b)
	if len(s) > max_len {
		h: u32 = 2166136261
		for ch in transmute([]u8)s do h = (h ~ u32(ch)) * 16777619
		s = fmt.aprintf("%s_%08x", s[:max_len - 9], h)
	}
	if s == "" do s = "call_empty"
	return s
}

// ---- stream parsing -------------------------------------------------------------

@(private = "file")
Pending_Call :: struct {
	id, name: string,
	args:     strings.Builder,
}

@(private = "file")
Completions_State :: struct {
	call:      ^Wire_Call,
	text:      strings.Builder,
	reasoning: strings.Builder,
	rfield:    string,
	calls:     [dynamic]Pending_Call, // by delta index
	finish:    string,
}

completions_new_state :: proc(call: ^Wire_Call) -> rawptr {
	st := new(Completions_State)
	st.call = call
	st.text = strings.builder_make()
	st.reasoning = strings.builder_make()
	return st
}

completions_on_event :: proc(user: rawptr, event: string, data: string) {
	st := (^Completions_State)(user)
	call := st.call
	res := call.res
	if strings.trim_space(data) == "[DONE]" {
		call.done = true
		return
	}
	v, ok := parse_json(data)
	if !ok do return
	if e, has := obj_get(v, "error"); has {
		res.err = fmt.aprintf("provider error: %s", obj_str(e, "message", to_json(e, context.temp_allocator)))
		return
	}
	if id := obj_str(v, "id"); id != "" && res.id == "" do res.id = strings.clone(id)
	if mdl := obj_str(v, "model"); mdl != "" && res.model == "" do res.model = strings.clone(mdl)
	if u, has := obj_get(v, "usage"); has && u != nil {
		completions_usage(res, u)
	}
	for ch in obj_arr(v, "choices") {
		if u, has := obj_get(ch, "usage"); has && u != nil do completions_usage(res, u) // Moonshot
		d, _ := obj_get(ch, "delta")
		for field in ([]string{"reasoning_content", "reasoning", "reasoning_text"}) {
			if s := obj_str(d, field); s != "" {
				strings.write_string(&st.reasoning, s)
				st.rfield = field
				wire_thinking(call, s)
				break
			}
		}
		if s := obj_str(d, "content"); s != "" {
			strings.write_string(&st.text, s)
			wire_text(call, s)
		}
		for tc in obj_arr(d, "tool_calls") {
			idx := int(obj_int(tc, "index", i64(len(st.calls))))
			for len(st.calls) <= idx do append(&st.calls, Pending_Call{args = strings.builder_make()})
			pc := &st.calls[idx]
			if id := obj_str(tc, "id"); id != "" && pc.id == "" do pc.id = strings.clone(id)
			fn, _ := obj_get(tc, "function")
			if n := obj_str(fn, "name"); n != "" && pc.name == "" {
				pc.name = strings.clone(n)
				wire_tool_start(call, pc.id, pc.name)
			}
			strings.write_string(&pc.args, obj_str(fn, "arguments"))
		}
		if fr := obj_str(ch, "finish_reason"); fr != "" do st.finish = strings.clone(fr)
	}
	if st.finish != "" && res.stop_reason == "" {
		// usage may still follow in a final chunk; [DONE] or EOF ends it
		call.done = true
	}
}

@(private = "file")
completions_usage :: proc(res: ^Llm_Result, u: json.Value) {
	prompt := obj_int(u, "prompt_tokens")
	if prompt == 0 && obj_int(u, "completion_tokens") == 0 do return
	cached: i64 = 0
	if d, ok := obj_get(u, "prompt_tokens_details"); ok && d != nil {
		cached = obj_int(d, "cached_tokens")
		res.cache_write = obj_int(d, "cache_write_tokens")
	}
	if cached == 0 do cached = obj_int(u, "prompt_cache_hit_tokens") // DeepSeek
	res.cache_read = cached
	res.tokens_in = prompt
	res.tokens_out = obj_int(u, "completion_tokens")
	// gateways (OpenRouter, OpenCode Zen, LiteLLM) report the billed cost
	if cv, ok := obj_get(u, "cost"); ok {
		#partial switch x in cv {
		case json.Float:   res.cost_usd = x
		case json.Integer: res.cost_usd = f64(x)
		}
	}
}

completions_finish :: proc(user: rawptr) {
	st := (^Completions_State)(user)
	call := st.call
	res := call.res
	if strings.builder_len(st.reasoning) > 0 {
		b := make(json.Object)
		b["type"] = json.String("thinking")
		b["thinking"] = json.String(strings.clone(strings.to_string(st.reasoning)))
		b["_reasoning_field"] = json.String(st.rfield)
		append(&res.content, b)
	}
	if strings.builder_len(st.text) > 0 {
		append(&res.content, text_block(strings.clone(strings.to_string(st.text))))
	}
	for pc, i in st.calls {
		if pc.name == "" do continue
		id := pc.id if pc.id != "" else fmt.aprintf("call_%d", i)
		b := make(json.Object)
		b["type"] = json.String("tool_use")
		b["id"] = json.String(id)
		b["name"] = json.String(pc.name)
		b["input"] = wire_parse_tool_input(call, id, strings.to_string(pc.args))
		append(&res.content, b)
	}
	switch st.finish {
	case "tool_calls", "function_call": res.stop_reason = "tool_use"
	case "length":                      res.stop_reason = "max_tokens"
	case "content_filter":              res.stop_reason = "refusal"
	case:                               res.stop_reason = "end_turn"
	}
	// some servers say "stop" even when they emitted tool calls
	if res.stop_reason == "end_turn" && len(st.calls) > 0 do res.stop_reason = "tool_use"
}

// Anthropic-style breakpoints for Claude behind an OpenAI-compatible API
// (OpenRouter passes them through): the system prompt, and the last user
// message. Content strings become a single text part carrying the marker.
completions_cache_markers :: proc(msgs: ^json.Array, ttl: string) {
	mark :: proc(m: ^json.Object, ttl: string) {
		text, is_s := m["content"].(json.String)
		if !is_s do return
		part := make(json.Object)
		part["type"] = json.String("text")
		part["text"] = text
		part["cache_control"] = cache_marker(ttl)
		parts := make(json.Array)
		append(&parts, part)
		m["content"] = parts
	}
	if len(msgs) == 0 do return
	first := msgs[0].(json.Object)
	mark(&first, ttl)
	msgs[0] = first
	for i := len(msgs) - 1; i > 0; i -= 1 {
		o := msgs[i].(json.Object)
		if obj_str(json.Value(o), "role") == "user" {
			mark(&o, ttl)
			msgs[i] = o
			break
		}
	}
}
