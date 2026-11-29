package harness

// Wire adapter: Google Gemini API, generateContent streamed as SSE
// (generativelanguage.googleapis.com and OpenCode Zen's /google route).
//
// Canonical mapping:
//   {thought:true, text, thoughtSignature} -> {type:"thinking", thinking, _gemini_sig}
//   {text, thoughtSignature?}              -> {type:"text", text, _gemini_sig?}
//   {functionCall:{name,args,id?}, sig?}   -> {type:"tool_use", id, name, input, _gemini_sig?, _gemini_id?}
// Signatures are replayed only to the model that produced them; function
// calls from other models carry Google's documented validator sentinel.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

GEMINI_SKIP_SIGNATURE :: "skip_thought_signature_validator"

gemini_build :: proc(k: ^Kernel, m: Model_Info, cred: Credential, req: Llm_Request) -> Wire_Request {
	body := make(json.Object)
	sys := make(json.Object)
	sys["parts"] = gemini_text_parts(req.system)
	body["systemInstruction"] = sys
	body["contents"] = gemini_contents(req.messages, m)

	if len(req.tools) > 0 {
		decls := make(json.Array)
		for t in req.tools {
			d := make(json.Object)
			d["name"] = json.String(obj_str(t, "name"))
			d["description"] = json.String(obj_str(t, "description"))
			schema, _ := obj_get(t, "input_schema")
			d["parametersJsonSchema"] = gemini_clean_schema(schema)
			append(&decls, d)
		}
		tool := make(json.Object)
		tool["functionDeclarations"] = decls
		tools := make(json.Array)
		append(&tools, tool)
		body["tools"] = tools
	}
	gen := make(json.Object)
	gen["maxOutputTokens"] = json.Integer(request_max_tokens(k, m, req))
	if m.reasoning {
		tc := make(json.Object)
		tc["includeThoughts"] = json.Boolean(true)
		if len(m.efforts) > 0 {
			// Gemini 3+: discrete levels (enum names)
			tc["thinkingLevel"] = json.String(strings.to_upper(model_effort(m, k.cfg.effort)))
		} else {
			tc["thinkingBudget"] = json.Integer(-1) // dynamic (2.5 family)
		}
		gen["thinkingConfig"] = tc
	}
	body["generationConfig"] = gen

	w := Wire_Request{url = fmt.aprintf("%s/models/%s:streamGenerateContent?alt=sse", m.base_url, m.id), body = to_json(body)}
	append(&w.headers, "content-type: application/json", "accept: text/event-stream")
	if cred.bearer {
		append(&w.headers, fmt.aprintf("authorization: Bearer %s", cred.value))
	} else {
		append(&w.headers, fmt.aprintf("x-goog-api-key: %s", cred.value))
	}
	return w
}

@(private = "file")
gemini_text_parts :: proc(s: string) -> json.Array {
	p := make(json.Object)
	p["text"] = json.String(s)
	arr := make(json.Array)
	append(&arr, p)
	return arr
}

gemini_contents :: proc(msgs: json.Array, m: Model_Info) -> json.Array {
	out := make(json.Array)
	names := make(map[string]string, context.temp_allocator) // tool_use id -> function name
	gem_ids := make(map[string]string, context.temp_allocator)
	for msg in msgs {
		role := obj_str(msg, "role")
		if role == "system" do continue // tool additions: the full tool list is sent
		same := msg_from_model(msg, m)
		parts := make(json.Array)
		for blk in obj_arr(msg, "content") {
			p := make(json.Object)
			switch obj_str(blk, "type") {
			case "thinking":
				sig := obj_str(blk, "_gemini_sig")
				if !same || sig == "" do continue
				p["thought"] = json.Boolean(true)
				p["text"] = json.String(obj_str(blk, "thinking"))
				p["thoughtSignature"] = json.String(sig)
			case "text":
				text := obj_str(blk, "text")
				if text == "" do continue
				p["text"] = json.String(text)
				if sig := obj_str(blk, "_gemini_sig"); same && sig != "" do p["thoughtSignature"] = json.String(sig)
			case "tool_use":
				id := obj_str(blk, "id")
				name := obj_str(blk, "name")
				names[id] = name
				fc := make(json.Object)
				fc["name"] = json.String(name)
				input, _ := obj_get(blk, "input")
				fc["args"] = input
				if gid := obj_str(blk, "_gemini_id"); same && gid != "" {
					fc["id"] = json.String(gid)
					gem_ids[id] = gid
				}
				p["functionCall"] = fc
				sig := obj_str(blk, "_gemini_sig")
				p["thoughtSignature"] = json.String(same && sig != "" ? sig : GEMINI_SKIP_SIGNATURE)
			case "tool_result":
				id := obj_str(blk, "tool_use_id")
				fr := make(json.Object)
				fr["name"] = json.String(names[id] if id in names else "tool")
				if gid, ok := gem_ids[id]; ok do fr["id"] = json.String(gid)
				resp := make(json.Object)
				resp[obj_bool(blk, "is_error") ? "error" : "output"] = json.String(obj_str(blk, "content"))
				fr["response"] = resp
				p["functionResponse"] = fr
			case:
				continue
			}
			append(&parts, p)
		}
		if len(parts) == 0 do continue
		c := make(json.Object)
		c["role"] = json.String(role == "assistant" ? "model" : "user")
		c["parts"] = parts
		append(&out, c)
	}
	return out
}

// Gemini accepts most of JSON Schema via parametersJsonSchema, but rejects
// meta keywords and `required` entries that name undeclared properties.
gemini_clean_schema :: proc(v: json.Value) -> json.Value {
	#partial switch x in v {
	case json.Object:
		out := make(json.Object)
		for key, val in x {
			switch key {
			case "$schema", "$id", "$comment":
				continue
			}
			out[key] = gemini_clean_schema(val)
		}
		if req, ok := out["required"].(json.Array); ok {
			props, _ := out["properties"].(json.Object)
			kept := make(json.Array)
			for r in req {
				if s, is_s := r.(json.String); is_s && s in props do append(&kept, r)
			}
			if len(kept) > 0 {
				out["required"] = kept
			} else {
				delete_key(&out, "required")
			}
		}
		return out
	case json.Array:
		out := make(json.Array)
		for e in x do append(&out, gemini_clean_schema(e))
		return out
	}
	return v
}

// ---- stream parsing -------------------------------------------------------------

@(private = "file")
Gemini_State :: struct {
	call:    ^Wire_Call,
	blocks:  [dynamic]json.Object,
	cur:     strings.Builder, // text of the open text/thinking block
	cur_typ: string,
	cur_sig: string,
	n_calls: int,
	finish:  string,
	blocked: bool,
}

gemini_new_state :: proc(call: ^Wire_Call) -> rawptr {
	st := new(Gemini_State)
	st.call = call
	st.cur = strings.builder_make()
	return st
}

@(private = "file")
gemini_close_block :: proc(st: ^Gemini_State) {
	if st.cur_typ == "" do return
	b := make(json.Object)
	text := strings.clone(strings.to_string(st.cur))
	b["type"] = json.String(st.cur_typ)
	b[st.cur_typ == "thinking" ? "thinking" : "text"] = json.String(text)
	if st.cur_sig != "" do b["_gemini_sig"] = json.String(st.cur_sig)
	append(&st.blocks, b)
	strings.builder_reset(&st.cur)
	st.cur_typ = ""
	st.cur_sig = ""
}

gemini_on_event :: proc(user: rawptr, event: string, data: string) {
	st := (^Gemini_State)(user)
	call := st.call
	res := call.res
	v, ok := parse_json(data)
	if !ok do return
	if e, has := obj_get(v, "error"); has {
		res.err = fmt.aprintf("%s: %s", obj_str(e, "status", "error"), obj_str(e, "message"))
		return
	}
	if id := obj_str(v, "responseId"); id != "" && res.id == "" do res.id = strings.clone(id)
	if mv := obj_str(v, "modelVersion"); mv != "" && res.model == "" do res.model = strings.clone(mv)
	if pf, has := obj_get(v, "promptFeedback"); has && obj_str(pf, "blockReason") != "" {
		st.blocked = true
		call.done = true
	}
	if u, has := obj_get(v, "usageMetadata"); has {
		res.tokens_in = obj_int(u, "promptTokenCount")
		res.cache_read = obj_int(u, "cachedContentTokenCount")
		res.tokens_out = obj_int(u, "candidatesTokenCount") + obj_int(u, "thoughtsTokenCount")
	}
	for cand in obj_arr(v, "candidates") {
		content, _ := obj_get(cand, "content")
		for part in obj_arr(content, "parts") {
			sig := obj_str(part, "thoughtSignature")
			if fc, is_fc := obj_get(part, "functionCall"); is_fc {
				gemini_close_block(st)
				st.n_calls += 1
				gid := obj_str(fc, "id")
				id := gid != "" ? strings.clone(gid) : fmt.aprintf("call_%s_%d", obj_str(fc, "name"), st.n_calls)
				b := make(json.Object)
				b["type"] = json.String("tool_use")
				b["id"] = json.String(id)
				b["name"] = json.String(strings.clone(obj_str(fc, "name")))
				args, has_args := obj_get(fc, "args")
				if _, is_obj := args.(json.Object); !has_args || !is_obj do args = make(json.Object)
				b["input"] = args
				if gid != "" do b["_gemini_id"] = json.String(strings.clone(gid))
				if sig != "" do b["_gemini_sig"] = json.String(strings.clone(sig))
				append(&st.blocks, b)
				wire_tool_start(call, id, obj_str(fc, "name"))
				continue
			}
			text, has_text := obj_get(part, "text")
			s, _ := text.(json.String)
			typ := obj_bool(part, "thought") ? "thinking" : "text"
			if typ != st.cur_typ {
				gemini_close_block(st)
				st.cur_typ = typ
			}
			if has_text {
				strings.write_string(&st.cur, s)
				if typ == "thinking" {
					wire_thinking(call, s)
				} else {
					wire_text(call, s)
				}
			}
			// a signature may arrive on a later (even empty) part of the same block
			if sig != "" do st.cur_sig = strings.clone(sig)
		}
		if fr := obj_str(cand, "finishReason"); fr != "" {
			st.finish = strings.clone(fr)
			call.done = true
		}
	}
}

gemini_finish :: proc(user: rawptr) {
	st := (^Gemini_State)(user)
	gemini_close_block(st)
	res := st.call.res
	for b in st.blocks {
		if obj_str(json.Value(b), "type") != "tool_use" && obj_str(json.Value(b), "text") == "" && obj_str(json.Value(b), "thinking") == "" && obj_str(json.Value(b), "_gemini_sig") == "" do continue
		append(&res.content, b)
	}
	switch {
	case st.blocked:
		res.stop_reason = "refusal"
	case st.finish == "MAX_TOKENS":
		res.stop_reason = "max_tokens"
	case st.finish == "SAFETY", st.finish == "RECITATION", st.finish == "PROHIBITED_CONTENT", st.finish == "BLOCKLIST", st.finish == "SPII":
		res.stop_reason = "refusal"
	case st.finish == "MALFORMED_FUNCTION_CALL":
		res.err = "the model produced a malformed function call"
	case st.n_calls > 0:
		res.stop_reason = "tool_use"
	case:
		res.stop_reason = "end_turn"
	}
}
