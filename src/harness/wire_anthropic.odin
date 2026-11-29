package harness

// Wire adapter: Anthropic Messages API (also OpenCode Zen's /anthropic route).
// The canonical history is already Anthropic-shaped, so conversion is mostly
// filtering: provider-opaque blocks from another model are dropped.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

ANTHROPIC_VERSION :: "2026-10-21"
FALLBACK_BETA     :: "server-side-fallback-2026-07-01"
INLINE_TOOLS_BETA :: "inline-tools-2026-09-15"

// Models that accept mid-conversation tool additions (tools[] stays frozen,
// so activating a tool does not invalidate the cached prefix).
supports_inline_tools :: proc(m: Model_Info) -> bool {
	if m.provider != "anthropic" do return false
	switch m.id {
	case "claude-opus-5", "claude-opus-5-5", "claude-opus-4-8", "claude-fable-5", "claude-fable-5-1", "claude-fable-5-2",
	     "claude-mythos-5", "claude-mythos-5-1", "claude-mythos-5-2", "claude-sonnet-5-5", "claude-haiku-5-5":
		return true
	}
	return false
}

cache_marker :: proc(ttl: string) -> json.Object {
	cc := make(json.Object)
	cc["type"] = json.String("ephemeral")
	if ttl == "1h" do cc["ttl"] = json.String("1h")
	return cc
}

@(private = "file")
anthropic_tool :: proc(t: json.Value) -> json.Object {
	tt := clone_obj_without_private(t.(json.Object))
	tt["eager_input_streaming"] = json.Boolean(true)
	return tt
}

supports_server_fallbacks :: proc(m: Model_Info) -> bool {
	if m.provider != "anthropic" do return false
	switch m.id {
	case "claude-opus-5-5", "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5", "claude-sonnet-5-5", "claude-mythos-5-2", "claude-mythos-5-1":
		return true
	}
	return false
}

anthropic_build :: proc(k: ^Kernel, m: Model_Info, cred: Credential, req: Llm_Request) -> Wire_Request {
	body := make(json.Object)
	body["model"] = json.String(m.id)
	body["max_tokens"] = json.Integer(request_max_tokens(k, m, req))
	body["stream"] = json.Boolean(true)

	caching := k.cfg.prompt_cache != "off"
	inline := supports_inline_tools(m)
	sys_block := make(json.Object)
	sys_block["type"] = json.String("text")
	sys_block["text"] = json.String(req.system)
	// Explicit breakpoint at the end of the static prefix (tools + system):
	// a guaranteed read point however the conversation tail changes.
	if caching do sys_block["cache_control"] = cache_marker(k.cfg.prompt_cache)
	sys_arr := make(json.Array)
	append(&sys_arr, sys_block)
	body["system"] = sys_arr
	body["messages"] = anthropic_messages(req.messages, m, req.tools, inline)

	if len(req.tools) > 0 {
		tools := make(json.Array)
		for t in req.tools {
			// activated tools arrive as tool_addition blocks instead
			if inline && obj_bool(t, "_deferred") do continue
			append(&tools, anthropic_tool(t))
		}
		body["tools"] = tools
	}
	if m.reasoning {
		thinking := make(json.Object)
		thinking["type"] = json.String("adaptive")
		thinking["display"] = json.String("summarized")
		body["thinking"] = thinking
		if effort := model_effort(m, k.cfg.effort); effort != "" {
			oc := make(json.Object)
			oc["effort"] = json.String(effort)
			body["output_config"] = oc
		}
	}
	// Automatic breakpoint for the growing conversation tail.
	if caching do body["cache_control"] = cache_marker(k.cfg.prompt_cache)
	betas := make([dynamic]string)
	if inline && has_tool_additions(body["messages"].(json.Array)) do append(&betas, INLINE_TOOLS_BETA)
	if supports_server_fallbacks(m) {
		body["fallbacks"] = json.String("default")
		append(&betas, FALLBACK_BETA)
	}

	w := Wire_Request{url = fmt.aprintf("%s/messages", m.base_url), body = to_json(body)}
	append(&w.headers, "content-type: application/json", "accept: text/event-stream", "anthropic-version: " + ANTHROPIC_VERSION)
	if cred.bearer {
		append(&w.headers, fmt.aprintf("authorization: Bearer %s", cred.value))
		if m.provider == "anthropic" do append(&betas, "oauth-2025-04-20")
	} else {
		append(&w.headers, fmt.aprintf("x-api-key: %s", cred.value))
	}
	if len(betas) > 0 {
		append(&w.headers, fmt.aprintf("anthropic-beta: %s", strings.join(betas[:], ",")))
	}
	return w
}

// Canonical -> Anthropic messages. Thinking/redacted_thinking blocks (and
// the fallback marker) are only replayed to the model that produced them;
// tool_use ids are sanitised to Anthropic's ^[a-zA-Z0-9_-]{1,64}$.
anthropic_messages :: proc(msgs: json.Array, m: Model_Info, tools: json.Array = nil, inline := false) -> json.Array {
	out := make(json.Array)
	for msg in msgs {
		role := obj_str(msg, "role")
		if role == "system" {
			// tools activated by tool_search: added in place, tools[] untouched
			if !inline do continue
			blocks := make(json.Array)
			for n in obj_arr(msg, "_tool_additions") {
				name, _ := n.(json.String)
				for t in tools {
					if obj_str(t, "name") != name do continue
					def := make(json.Object)
					def["type"] = json.String("tool_definition")
					def["definition"] = anthropic_tool(t)
					add := make(json.Object)
					add["type"] = json.String("tool_addition")
					add["tool"] = def
					append(&blocks, add)
					break
				}
			}
			if len(blocks) == 0 do continue
			o := make(json.Object)
			o["role"] = json.String("system")
			o["content"] = blocks
			append(&out, o)
			continue
		}
		same := msg_from_model(msg, m)
		blocks := make(json.Array)
		for blk in obj_arr(msg, "content") {
			b := blk.(json.Object)
			t := obj_str(blk, "type")
			switch t {
			case "thinking":
				// only signed thinking from this very model can be replayed
				if !same || obj_str(blk, "signature") == "" do continue
			case "redacted_thinking", "fallback", "server_tool_use", "web_search_tool_result", "web_fetch_tool_result":
				if !same do continue
			case "tool_use":
				b = clone_obj_without_private(b)
				b["id"] = json.String(anthropic_tool_id(obj_str(blk, "id")))
			case "tool_result":
				b = clone_obj_without_private(b)
				b["tool_use_id"] = json.String(anthropic_tool_id(obj_str(blk, "tool_use_id")))
			case "text":
				if obj_str(blk, "text") == "" do continue
			}
			append(&blocks, strip_private(b))
		}
		if len(blocks) == 0 do continue
		o := make(json.Object)
		o["role"] = json.String(role)
		o["content"] = blocks
		append(&out, o)
	}
	return out
}

anthropic_tool_id :: proc(id: string) -> string {
	b := strings.builder_make()
	for c in transmute([]u8)id {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		strings.write_byte(&b, ok ? c : '_')
		if strings.builder_len(b) >= 64 do break
	}
	if strings.builder_len(b) == 0 do strings.write_string(&b, "toolu_empty")
	return strings.to_string(b)
}

// ---- stream parsing -------------------------------------------------------------

@(private = "file")
Block_State :: struct {
	obj:     json.Object,
	kind:    string,
	text:    strings.Builder,
	sig:     strings.Builder,
	partial: strings.Builder,
}

@(private = "file")
Anthropic_State :: struct {
	call:   ^Wire_Call,
	blocks: [dynamic]Block_State,
}

anthropic_new_state :: proc(call: ^Wire_Call) -> rawptr {
	st := new(Anthropic_State)
	st.call = call
	return st
}

anthropic_on_event :: proc(user: rawptr, event: string, data: string) {
	st := (^Anthropic_State)(user)
	call := st.call
	res := call.res
	v, ok := parse_json(data)
	if !ok do return
	switch obj_str(v, "type") {
	case "message_start":
		msg, _ := obj_get(v, "message")
		res.id = strings.clone(obj_str(msg, "id"))
		res.model = strings.clone(obj_str(msg, "model"))
		if u, has := obj_get(msg, "usage"); has {
			res.cache_read = obj_int(u, "cache_read_input_tokens")
			res.cache_write = obj_int(u, "cache_creation_input_tokens")
			res.tokens_in = obj_int(u, "input_tokens") + res.cache_read + res.cache_write
			res.tokens_out = obj_int(u, "output_tokens")
		}
	case "content_block_start":
		idx := int(obj_int(v, "index"))
		cb, _ := obj_get(v, "content_block")
		obj, is_obj := cb.(json.Object)
		if !is_obj do return
		for len(st.blocks) <= idx do append(&st.blocks, Block_State{})
		b := &st.blocks[idx]
		b.obj = obj
		b.kind = obj_str(cb, "type")
		b.text = strings.builder_make()
		b.sig = strings.builder_make()
		b.partial = strings.builder_make()
		if b.kind == "text" do strings.write_string(&b.text, obj_str(cb, "text"))
		if b.kind == "tool_use" do wire_tool_start(call, obj_str(cb, "id"), obj_str(cb, "name"))
		call.got_output = true
	case "content_block_delta":
		idx := int(obj_int(v, "index"))
		if idx >= len(st.blocks) do return
		b := &st.blocks[idx]
		d, _ := obj_get(v, "delta")
		switch obj_str(d, "type") {
		case "text_delta":
			s := obj_str(d, "text")
			strings.write_string(&b.text, s)
			wire_text(call, s)
		case "thinking_delta":
			s := obj_str(d, "thinking")
			strings.write_string(&b.text, s)
			wire_thinking(call, s)
		case "signature_delta":
			strings.write_string(&b.sig, obj_str(d, "signature"))
		case "input_json_delta":
			strings.write_string(&b.partial, obj_str(d, "partial_json"))
		case "citations_delta":
			if cit, has := obj_get(d, "citation"); has {
				arr, _ := b.obj["citations"].(json.Array)
				append(&arr, cit)
				b.obj["citations"] = arr
			}
		}
	case "content_block_stop":
		idx := int(obj_int(v, "index"))
		if idx >= len(st.blocks) do return
		b := &st.blocks[idx]
		switch b.kind {
		case "text":
			b.obj["text"] = json.String(strings.clone(strings.to_string(b.text)))
		case "thinking":
			b.obj["thinking"] = json.String(strings.clone(strings.to_string(b.text)))
			if strings.builder_len(b.sig) > 0 {
				b.obj["signature"] = json.String(strings.clone(strings.to_string(b.sig)))
			}
		case "tool_use", "server_tool_use":
			b.obj["input"] = wire_parse_tool_input(call, obj_str(json.Value(b.obj), "id"), strings.to_string(b.partial))
		}
	case "message_delta":
		d, _ := obj_get(v, "delta")
		if sr := obj_str(d, "stop_reason"); sr != "" do res.stop_reason = strings.clone(sr)
		if u, has := obj_get(v, "usage"); has {
			if n := obj_int(u, "output_tokens"); n > 0 do res.tokens_out = n
			if n := obj_int(u, "input_tokens"); n > 0 {
				res.cache_read = obj_int(u, "cache_read_input_tokens", res.cache_read)
				res.cache_write = obj_int(u, "cache_creation_input_tokens", res.cache_write)
				res.tokens_in = n + res.cache_read + res.cache_write
			}
		}
	case "message_stop":
		call.done = true
	case "error":
		e, _ := obj_get(v, "error")
		res.err = fmt.aprintf("%s: %s", obj_str(e, "type"), obj_str(e, "message"))
		call.retryable_err = obj_str(e, "type") == "overloaded_error"
	}
}

anthropic_finish :: proc(user: rawptr) {
	st := (^Anthropic_State)(user)
	for b in st.blocks {
		if b.obj != nil do append(&st.call.res.content, b.obj)
	}
}

@(private = "file")
has_tool_additions :: proc(msgs: json.Array) -> bool {
	for msg in msgs do if obj_str(msg, "role") == "system" do return true
	return false
}
