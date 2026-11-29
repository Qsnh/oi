package harness

// Wire adapter: OpenAI Responses API (api.openai.com, OpenCode Zen's
// /openai route for GPT models). Stateless: store=false, with encrypted
// reasoning items requested and replayed verbatim to the same model.
//
// Canonical mapping:
//   reasoning item  -> {type:"thinking", thinking:<summary>, _openai_item:<item>}
//   message item    -> {type:"text", text, _openai_id}
//   function_call   -> {type:"tool_use", id:<call_id>, name, input, _openai_id:<item id>}

import "core:encoding/json"
import "core:fmt"
import "core:strings"

responses_build :: proc(k: ^Kernel, m: Model_Info, cred: Credential, req: Llm_Request) -> Wire_Request {
	body := make(json.Object)
	body["model"] = json.String(m.id)
	body["stream"] = json.Boolean(true)
	body["store"] = json.Boolean(false)
	body["instructions"] = json.String(req.system)
	body["max_output_tokens"] = json.Integer(request_max_tokens(k, m, req))
	body["input"] = responses_input(req.messages, m)
	body["parallel_tool_calls"] = json.Boolean(true)
	if k.current_sid != "" {
		// routes requests of one session to the same cache shard
		body["prompt_cache_key"] = json.String(first_line(k.current_sid, 64))
	}
	if k.cfg.prompt_cache == "1h" && m.provider == "openai" {
		body["prompt_cache_retention"] = json.String("24h") // extended prompt caching
	}
	if len(req.tools) > 0 {
		tools := make(json.Array)
		for t in req.tools {
			tt := make(json.Object)
			tt["type"] = json.String("function")
			// (tools[] order is deterministic; activated tools are appended last)
			tt["name"] = json.String(obj_str(t, "name"))
			tt["description"] = json.String(obj_str(t, "description"))
			schema, _ := obj_get(t, "input_schema")
			tt["parameters"] = schema
			tt["strict"] = json.Boolean(false)
			append(&tools, tt)
		}
		body["tools"] = tools
		body["tool_choice"] = json.String("auto")
	}
	if m.reasoning {
		r := make(json.Object)
		if effort := model_effort(m, k.cfg.effort); effort != "" do r["effort"] = json.String(effort)
		r["summary"] = json.String("auto")
		body["reasoning"] = r
		inc := make(json.Array)
		append(&inc, json.String("reasoning.encrypted_content"))
		body["include"] = inc
	}
	w := Wire_Request{url = fmt.aprintf("%s/responses", m.base_url), body = to_json(body)}
	append(&w.headers, "content-type: application/json", "accept: text/event-stream", fmt.aprintf("authorization: Bearer %s", cred.value))
	return w
}

responses_input :: proc(msgs: json.Array, m: Model_Info) -> json.Array {
	out := make(json.Array)
	for msg in msgs {
		role := obj_str(msg, "role")
		if role == "system" do continue // tool additions: the full tool list is sent
		same := msg_from_model(msg, m)
		if role == "user" {
			parts := make(json.Array)
			for blk in obj_arr(msg, "content") {
				switch obj_str(blk, "type") {
				case "tool_result":
					o := make(json.Object)
					o["type"] = json.String("function_call_output")
					o["call_id"] = json.String(openai_tool_id(obj_str(blk, "tool_use_id"), 64))
					content := obj_str(blk, "content")
					if obj_bool(blk, "is_error") do content = fmt.aprintf("[tool error]\n%s", content)
					o["output"] = json.String(content)
					append(&out, o)
				case "text":
					p := make(json.Object)
					p["type"] = json.String("input_text")
					p["text"] = json.String(obj_str(blk, "text"))
					append(&parts, p)
				}
			}
			if len(parts) > 0 {
				o := make(json.Object)
				o["role"] = json.String("user")
				o["content"] = parts
				append(&out, o)
			}
			continue
		}
		for blk in obj_arr(msg, "content") {
			switch obj_str(blk, "type") {
			case "thinking":
				// encrypted reasoning only pairs with the model that wrote it
				if !same do continue
				if item, ok := obj_get(blk, "_openai_item"); ok do append(&out, item)
			case "text":
				text := obj_str(blk, "text")
				if text == "" do continue
				part := make(json.Object)
				part["type"] = json.String("output_text")
				part["text"] = json.String(text)
				parts := make(json.Array)
				append(&parts, part)
				o := make(json.Object)
				o["type"] = json.String("message")
				o["role"] = json.String("assistant")
				o["content"] = parts
				o["status"] = json.String("completed")
				if id := obj_str(blk, "_openai_id"); same && id != "" do o["id"] = json.String(id)
				append(&out, o)
			case "tool_use":
				input, _ := obj_get(blk, "input")
				o := make(json.Object)
				o["type"] = json.String("function_call")
				o["call_id"] = json.String(openai_tool_id(obj_str(blk, "id"), 64))
				o["name"] = json.String(obj_str(blk, "name"))
				o["arguments"] = json.String(to_json(input))
				if id := obj_str(blk, "_openai_id"); same && id != "" do o["id"] = json.String(id)
				append(&out, o)
			}
		}
	}
	return out
}

// ---- stream parsing -------------------------------------------------------------

@(private = "file")
Item_State :: struct {
	kind:    string, // reasoning | message | function_call
	id:      string,
	call_id: string,
	name:    string,
	text:    strings.Builder, // output text / reasoning summary
	args:    strings.Builder,
	block:   json.Object, // finished canonical block
}

@(private = "file")
Responses_State :: struct {
	call:    ^Wire_Call,
	items:   [dynamic]Item_State, // by output_index
	status:  string,
	reason:  string,
	refusal: bool,
}

responses_new_state :: proc(call: ^Wire_Call) -> rawptr {
	st := new(Responses_State)
	st.call = call
	return st
}

@(private = "file")
item_at :: proc(st: ^Responses_State, idx: int) -> ^Item_State {
	for len(st.items) <= idx do append(&st.items, Item_State{text = strings.builder_make(), args = strings.builder_make()})
	return &st.items[idx]
}

responses_on_event :: proc(user: rawptr, event: string, data: string) {
	st := (^Responses_State)(user)
	call := st.call
	res := call.res
	v, ok := parse_json(data)
	if !ok do return
	typ := obj_str(v, "type")
	if typ == "" do typ = event
	idx := int(obj_int(v, "output_index"))
	switch typ {
	case "response.created", "response.in_progress":
		r, _ := obj_get(v, "response")
		if id := obj_str(r, "id"); id != "" do res.id = strings.clone(id)
		if mdl := obj_str(r, "model"); mdl != "" do res.model = strings.clone(mdl)
	case "response.output_item.added":
		item, _ := obj_get(v, "item")
		it := item_at(st, idx)
		it.kind = strings.clone(obj_str(item, "type"))
		it.id = strings.clone(obj_str(item, "id"))
		it.call_id = strings.clone(obj_str(item, "call_id"))
		it.name = strings.clone(obj_str(item, "name"))
		if it.kind == "function_call" do wire_tool_start(call, it.call_id, it.name)
	case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
		s := obj_str(v, "delta")
		strings.write_string(&item_at(st, idx).text, s)
		wire_thinking(call, s)
	case "response.reasoning_summary_part.done":
		strings.write_string(&item_at(st, idx).text, "\n\n")
	case "response.output_text.delta":
		s := obj_str(v, "delta")
		strings.write_string(&item_at(st, idx).text, s)
		wire_text(call, s)
	case "response.refusal.delta":
		s := obj_str(v, "delta")
		strings.write_string(&item_at(st, idx).text, s)
		st.refusal = true
		wire_text(call, s)
	case "response.function_call_arguments.delta":
		strings.write_string(&item_at(st, idx).args, obj_str(v, "delta"))
	case "response.output_item.done":
		item, _ := obj_get(v, "item")
		it := item_at(st, idx)
		if it.kind == "" do it.kind = strings.clone(obj_str(item, "type"))
		b := make(json.Object)
		switch it.kind {
		case "reasoning":
			b["type"] = json.String("thinking")
			b["thinking"] = json.String(strings.clone(strings.trim_space(strings.to_string(it.text))))
			b["_openai_item"] = item // verbatim, incl. encrypted_content
		case "message":
			text := strings.to_string(it.text)
			if text == "" {
				// text only in the final item (no deltas seen)
				tb := strings.builder_make()
				for part in obj_arr(item, "content") {
					strings.write_string(&tb, obj_str(part, "text"))
					strings.write_string(&tb, obj_str(part, "refusal"))
				}
				text = strings.to_string(tb)
			}
			b["type"] = json.String("text")
			b["text"] = json.String(strings.clone(text))
			if id := obj_str(item, "id"); id != "" do b["_openai_id"] = json.String(strings.clone(id))
		case "function_call":
			args := obj_str(item, "arguments")
			if args == "" do args = strings.to_string(it.args)
			call_id := obj_str(item, "call_id")
			if call_id == "" do call_id = it.call_id
			b["type"] = json.String("tool_use")
			b["id"] = json.String(strings.clone(call_id))
			b["name"] = json.String(strings.clone(obj_str(item, "name", it.name)))
			b["input"] = wire_parse_tool_input(call, call_id, args)
			if id := obj_str(item, "id"); id != "" do b["_openai_id"] = json.String(strings.clone(id))
		case:
			return // web_search_call etc. are not used by oi
		}
		it.block = b
	case "response.completed", "response.incomplete", "response.done":
		r, _ := obj_get(v, "response")
		st.status = strings.clone(obj_str(r, "status"))
		if d, has := obj_get(r, "incomplete_details"); has && d != nil do st.reason = strings.clone(obj_str(d, "reason"))
		if u, has := obj_get(r, "usage"); has {
			res.tokens_in = obj_int(u, "input_tokens")
			res.tokens_out = obj_int(u, "output_tokens")
			if d, hd := obj_get(u, "input_tokens_details"); hd && d != nil do res.cache_read = obj_int(d, "cached_tokens")
		}
		call.done = true
	case "response.failed":
		r, _ := obj_get(v, "response")
		e, _ := obj_get(r, "error")
		res.err = fmt.aprintf("response failed: %s", obj_str(e, "message", "unknown error"))
		call.retryable_err = obj_str(e, "code") == "server_error"
	case "error":
		res.err = fmt.aprintf("%s: %s", obj_str(v, "code", "error"), obj_str(v, "message"))
	}
}

responses_finish :: proc(user: rawptr) {
	st := (^Responses_State)(user)
	res := st.call.res
	has_calls := false
	for it in st.items {
		if it.block == nil do continue
		append(&res.content, it.block)
		if it.kind == "function_call" do has_calls = true
	}
	switch {
	case st.refusal:                                    res.stop_reason = "refusal"
	case has_calls:                                     res.stop_reason = "tool_use"
	case st.status == "incomplete" && st.reason == "max_output_tokens": res.stop_reason = "max_tokens"
	case st.status == "incomplete" && st.reason == "content_filter":    res.stop_reason = "refusal"
	case:                                               res.stop_reason = "end_turn"
	}
}
