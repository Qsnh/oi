package harness

// `oi rpc`: an Agent Client Protocol (ACP) agent over stdio, JSON-RPC 2.0
// with newline-delimited messages. A reader thread owns stdin so that
// `session/cancel` and permission replies are seen while a turn runs on
// the main thread; all writes to stdout are serialised.
//
// Methods: initialize, session/new, session/load, session/prompt,
// session/cancel (notification), plus oi/* extensions (oi/tree, oi/rewind,
// oi/checkpoint/export, oi/checkpoint/import, oi/sessions).
// Agent -> client: session/update notifications, session/request_permission.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

ACP_PROTOCOL_VERSION :: 1

@(private)
Rpc :: struct {
	k:         ^Kernel,
	out_mu:    sync.Mutex,
	in_mu:     sync.Mutex,
	in_cond:   sync.Cond,
	inbox:     [dynamic]string, // requests / notifications
	responses: [dynamic]string, // replies to our own requests
	eof:       bool,
	next_id:   int,
}

rpc_serve :: proc(k: ^Kernel) -> int {
	if e := plane_start(k); e != "" {
		fmt.eprintln("oi rpc:", e)
		return 1
	}
	heap := runtime.heap_allocator()
	r := new(Rpc, heap)
	r.k = k
	r.inbox = make([dynamic]string, heap)
	r.responses = make([dynamic]string, heap)
	kernel_subscribe(k, rpc_sink, r)
	k.asker = Asker{rpc_ask, r}

	reader := thread.create_and_start_with_poly_data(r, rpc_reader)
	_ = reader
	for {
		sync.mutex_lock(&r.in_mu)
		for len(r.inbox) == 0 && !r.eof {
			sync.cond_wait(&r.in_cond, &r.in_mu)
		}
		if len(r.inbox) == 0 && r.eof {
			sync.mutex_unlock(&r.in_mu)
			return 0
		}
		line := r.inbox[0]
		ordered_remove(&r.inbox, 0)
		sync.mutex_unlock(&r.in_mu)
		rpc_handle(r, line)
		delete(line, heap)
		free_all(context.temp_allocator)
	}
}

@(private)
rpc_reader :: proc(r: ^Rpc) {
	context = runtime.default_context()
	heap := runtime.heap_allocator()
	buf := make([dynamic]u8, heap)
	chunk: [8192]u8
	for {
		n, err := os.read(os.stdin, chunk[:])
		if n <= 0 || err != nil do break
		append(&buf, ..chunk[:n])
		for {
			i := -1
			for c, j in buf do if c == '\n' { i = j; break }
			if i < 0 do break
			line := strings.clone(strings.trim_space(string(buf[:i])), heap)
			remove_range(&buf, 0, i + 1)
			if line == "" do continue
			v, ok := parse_json(line, context.temp_allocator)
			method := obj_str(v, "method")
			_, has_id := obj_get(v, "id")
			sync.mutex_lock(&r.in_mu)
			switch {
			case !ok:
				append(&r.inbox, line) // answered with a parse error
			case method == "session/cancel":
				sync.atomic_store(&r.k.cancel, true)
			case method == "" && has_id:
				append(&r.responses, line)
			case:
				append(&r.inbox, line)
			}
			sync.mutex_unlock(&r.in_mu)
			sync.cond_broadcast(&r.in_cond)
			free_all(context.temp_allocator)
		}
	}
	sync.mutex_lock(&r.in_mu)
	r.eof = true
	sync.mutex_unlock(&r.in_mu)
	sync.cond_broadcast(&r.in_cond)
}

@(private)
rpc_write :: proc(r: ^Rpc, msg: string) {
	sync.mutex_lock(&r.out_mu)
	defer sync.mutex_unlock(&r.out_mu)
	os.write_string(os.stdout, msg)
	os.write_string(os.stdout, "\n")
}

@(private)
rpc_result :: proc(r: ^Rpc, id: json.Value, result: string) {
	rpc_write(r, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, to_json(id, context.temp_allocator), result))
}

@(private)
rpc_error :: proc(r: ^Rpc, id: json.Value, code: int, msg: string) {
	rpc_write(r, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":%s}}}}`, to_json(id, context.temp_allocator), code, json_quote(msg, context.temp_allocator)))
}

@(private)
rpc_notify :: proc(r: ^Rpc, method, params: string) {
	rpc_write(r, fmt.tprintf(`{{"jsonrpc":"2.0","method":%q,"params":%s}}`, method, params))
}

@(private)
rpc_handle :: proc(r: ^Rpc, line: string) {
	k := r.k
	v, ok := parse_json(line)
	if !ok {
		rpc_write(r, `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}`)
		return
	}
	id, has_id := obj_get(v, "id")
	method := obj_str(v, "method")
	params, _ := obj_get(v, "params")
	reply :: proc(r: ^Rpc, has_id: bool, id: json.Value, result: string) {
		if has_id do rpc_result(r, id, result)
	}
	fail :: proc(r: ^Rpc, has_id: bool, id: json.Value, code: int, msg: string) {
		if has_id do rpc_error(r, id, code, msg)
	}

	switch method {
	case "initialize":
		reply(r, has_id, id, fmt.tprintf(`{{"protocolVersion":%d,"agentCapabilities":{{"loadSession":true,"promptCapabilities":{{"image":false,"audio":false,"embeddedContext":true}},"mcpCapabilities":{{"http":false,"sse":false}}}},"authMethods":[],"agentInfo":{{"name":"oi","version":%q}}}}`, ACP_PROTOCOL_VERSION, VERSION))
	case "session/new":
		sid, err := session_create(&k.store, obj_str(params, "cwd", k.cfg.cwd))
		if err != "" {
			fail(r, has_id, id, -32603, err)
			return
		}
		reply(r, has_id, id, fmt.tprintf(`{{"sessionId":%s}}`, json_quote(sid, context.temp_allocator)))
	case "session/load":
		info, found := session_get(&k.store, obj_str(params, "sessionId"))
		if !found {
			fail(r, has_id, id, -32602, "unknown sessionId")
			return
		}
		rpc_replay_history(r, info)
		// a loaded session continues on its last model (session/set_model overrides)
		if m := session_last_model(k, info.id); m != "" && m != k.cfg.model do kernel_set_model(k, m)
		reply(r, has_id, id, "null")
	case "session/prompt":
		info, found := session_get(&k.store, obj_str(params, "sessionId"))
		if !found {
			fail(r, has_id, id, -32602, "unknown sessionId")
			return
		}
		text := strings.builder_make(context.temp_allocator)
		for blk in obj_arr(params, "prompt") {
			switch obj_str(blk, "type") {
			case "text":
				if strings.builder_len(text) > 0 do strings.write_string(&text, "\n\n")
				strings.write_string(&text, obj_str(blk, "text"))
			case "resource":
				res, _ := obj_get(blk, "resource")
				fmt.sbprintf(&text, "\n\n<resource uri=%q>\n%s\n</resource>", obj_str(res, "uri"), obj_str(res, "text"))
			case "resource_link":
				fmt.sbprintf(&text, "\n\n(see %s)", obj_str(blk, "uri"))
			}
		}
		res := kernel_prompt(k, info.id, strings.to_string(text))
		if res.err != "" && res.stop_reason == "error" {
			fail(r, has_id, id, -32603, res.err)
			return
		}
		reply(r, has_id, id, fmt.tprintf(`{{"stopReason":%q}}`, acp_stop_reason(res.stop_reason)))
	case "session/set_model", "oi/set_model":
		model := obj_str(params, "modelId")
		if model == "" do model = obj_str(params, "model")
		if e := kernel_set_model(k, model); e != "" {
			fail(r, has_id, id, -32602, e)
			return
		}
		reply(r, has_id, id, fmt.tprintf(`{{"modelId":%s}}`, json_quote(k.cfg.model, context.temp_allocator)))
	case "oi/models":
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"current":`)
		strings.write_string(&b, json_quote(k.cfg.model, context.temp_allocator))
		strings.write_string(&b, `,"models":[`)
		n := 0
		for pid, p in k.catalog.providers {
			for mid, m in p.models {
				if m.api == .Unsupported do continue
				if n > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, `{{"modelId":%s,"name":%s,"api":%q,"context":%d}}`, json_quote(fmt.tprintf("%s/%s", pid, mid), context.temp_allocator), json_quote(m.name, context.temp_allocator), WIRE_API_NAMES[m.api], m.context_window)
				n += 1
			}
		}
		strings.write_string(&b, "]}")
		reply(r, has_id, id, strings.to_string(b))
	case "oi/sessions":
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"sessions":[`)
		for s, i in session_list(&k.store, 50) {
			if i > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"sessionId":%s,"title":%s,"cwd":%s,"events":%d}}`, json_quote(s.id, context.temp_allocator), json_quote(s.title, context.temp_allocator), json_quote(s.cwd, context.temp_allocator), s.n_events)
		}
		strings.write_string(&b, "]}")
		reply(r, has_id, id, strings.to_string(b))
	case "oi/tree":
		b := strings.builder_make(context.temp_allocator)
		if e := render_tree(k, obj_str(params, "sessionId"), &b); e != "" {
			fail(r, has_id, id, -32602, e)
			return
		}
		reply(r, has_id, id, fmt.tprintf(`{{"tree":%s}}`, json_quote(strings.to_string(b), context.temp_allocator)))
	case "oi/rewind":
		ev, found := event_get(&k.store, obj_str(params, "eventId"))
		if !found {
			fail(r, has_id, id, -32602, "unknown eventId")
			return
		}
		session_set_head(&k.store, ev.session_id, ev.id)
		reply(r, has_id, id, fmt.tprintf(`{{"sessionId":%s,"head":%s}}`, json_quote(ev.session_id, context.temp_allocator), json_quote(ev.id, context.temp_allocator)))
	case "oi/checkpoint/export":
		data, err := checkpoint_export(k, obj_str(params, "sessionId"))
		if err != "" {
			fail(r, has_id, id, -32602, err)
			return
		}
		reply(r, has_id, id, strings.trim_space(data))
	case "oi/checkpoint/import":
		cp, _ := obj_get(params, "checkpoint")
		sid, err := checkpoint_import(k, to_json(cp, context.temp_allocator), obj_str(params, "cwd"))
		if err != "" {
			fail(r, has_id, id, -32602, err)
			return
		}
		reply(r, has_id, id, fmt.tprintf(`{{"sessionId":%s}}`, json_quote(sid, context.temp_allocator)))
	case:
		fail(r, has_id, id, -32601, fmt.tprintf("method not found: %s", method))
	}
}

acp_stop_reason :: proc(s: string) -> string {
	switch s {
	case "end_turn", "max_tokens", "refusal", "cancelled": return s
	case "max_steps": return "max_turn_requests"
	case "stop_sequence": return "end_turn"
	}
	return "end_turn"
}

acp_tool_kind :: proc(name: string) -> string {
	switch name {
	case "read":        return "read"
	case "write", "edit": return "edit"
	case "bash":        return "execute"
	case "tool_search": return "search"
	case "codemode":    return "execute"
	}
	return "other"
}

// Streams a session's current branch to the client as session/update
// notifications (ACP session/load semantics).
@(private)
rpc_replay_history :: proc(r: ^Rpc, info: Session_Info) {
	for ev in event_path(&r.k.store, info.head, context.temp_allocator) {
		v, _ := parse_json(ev.payload, context.temp_allocator)
		switch ev.kind {
		case "user":
			rpc_update(r, info.id, fmt.tprintf(`{{"sessionUpdate":"user_message_chunk","content":{{"type":"text","text":%s}}}}`, json_quote(obj_str(v, "text"), context.temp_allocator)))
		case "assistant":
			for blk in obj_arr(v, "content") {
				switch obj_str(blk, "type") {
				case "text":
					rpc_update(r, info.id, fmt.tprintf(`{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":%s}}}}`, json_quote(obj_str(blk, "text"), context.temp_allocator)))
				case "tool_use":
					inp, _ := obj_get(blk, "input")
					name := obj_str(blk, "name")
					rpc_update(r, info.id, fmt.tprintf(`{{"sessionUpdate":"tool_call","toolCallId":%s,"title":%s,"kind":%q,"status":"pending","rawInput":%s}}`,
						json_quote(obj_str(blk, "id"), context.temp_allocator), json_quote(fmt.tprintf("%s %s", name, tool_preview(name, inp)), context.temp_allocator), acp_tool_kind(name), to_json(inp, context.temp_allocator)))
				}
			}
		case "tool_result":
			rpc_update(r, info.id, fmt.tprintf(`{{"sessionUpdate":"tool_call_update","toolCallId":%s,"status":%q,"content":[{{"type":"content","content":{{"type":"text","text":%s}}}}]}}`,
				json_quote(obj_str(v, "tool_use_id"), context.temp_allocator), obj_bool(v, "is_error") ? "failed" : "completed", json_quote(obj_str(v, "content"), context.temp_allocator)))
		}
	}
}

@(private)
rpc_update :: proc(r: ^Rpc, sid, update: string) {
	rpc_notify(r, "session/update", fmt.tprintf(`{{"sessionId":%s,"update":%s}}`, json_quote(sid, context.temp_allocator), update))
}

@(private)
rpc_sink :: proc(user: rawptr, u: Update) {
	r := (^Rpc)(user)
	sid := u.session_id if u.session_id != "" else r.k.current_sid
	switch u.kind {
	case .Text:
		rpc_update(r, sid, fmt.tprintf(`{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":%s}}}}`, json_quote(u.text, context.temp_allocator)))
	case .Thinking:
		rpc_update(r, sid, fmt.tprintf(`{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":%s}}}}`, json_quote(u.text, context.temp_allocator)))
	case .Tool_Call:
		if u.tool_id == "" do return // inner Codemode/plugin calls are not top-level tool calls
		rpc_update(r, sid, fmt.tprintf(`{{"sessionUpdate":"tool_call","toolCallId":%s,"title":%s,"kind":%q,"status":"in_progress"}}`,
			json_quote(u.tool_id, context.temp_allocator), json_quote(fmt.tprintf("%s %s", u.tool_name, first_line(u.text, 120)), context.temp_allocator), acp_tool_kind(u.tool_name)))
	case .Tool_Result:
		if u.tool_id == "" do return
		rpc_update(r, sid, fmt.tprintf(`{{"sessionUpdate":"tool_call_update","toolCallId":%s,"status":%q,"content":[{{"type":"content","content":{{"type":"text","text":%s}}}}]}}`,
			json_quote(u.tool_id, context.temp_allocator), u.is_error ? "failed" : "completed", json_quote(u.text, context.temp_allocator)))
	case .Notice, .Error:
		fmt.eprintfln("oi: %s", u.text)
	case .Turn_End:
	}
}

// session/request_permission round-trip; blocks the main thread (the reader
// thread keeps collecting messages meanwhile).
@(private)
rpc_ask :: proc(user: rawptr, sid, tool, summary: string) -> Ask_Answer {
	r := (^Rpc)(user)
	r.next_id += 1
	id := r.next_id
	rpc_write(r, fmt.tprintf(`{{"jsonrpc":"2.0","id":"oi-%d","method":"session/request_permission","params":{{"sessionId":%s,"toolCall":{{"toolCallId":"perm-%d","title":%s,"kind":%q,"status":"pending"}},"options":[{{"optionId":"allow","name":"Allow","kind":"allow_once"}},{{"optionId":"always","name":"Always allow %s","kind":"allow_always"}},{{"optionId":"reject","name":"Reject","kind":"reject_once"}}]}}}}`,
		id, json_quote(sid, context.temp_allocator), id, json_quote(summary, context.temp_allocator), acp_tool_kind(tool), tool))
	want := fmt.tprintf("oi-%d", id)
	deadline := time.tick_now()._nsec + i64(10 * time.Minute)
	for {
		sync.mutex_lock(&r.in_mu)
		for i := 0; i < len(r.responses); i += 1 {
			v, ok := parse_json(r.responses[i], context.temp_allocator)
			if !ok || obj_str(v, "id") != want do continue
			ordered_remove(&r.responses, i)
			sync.mutex_unlock(&r.in_mu)
			res, _ := obj_get(v, "result")
			outcome, _ := obj_get(res, "outcome")
			if obj_str(outcome, "outcome") != "selected" do return .No
			switch obj_str(outcome, "optionId") {
			case "allow":  return .Yes
			case "always": return .Always
			}
			return .No
		}
		if r.eof || sync.atomic_load(&r.k.cancel) || time.tick_now()._nsec > deadline {
			sync.mutex_unlock(&r.in_mu)
			return .No
		}
		sync.cond_wait_with_timeout(&r.in_cond, &r.in_mu, 200 * time.Millisecond)
		sync.mutex_unlock(&r.in_mu)
	}
}
