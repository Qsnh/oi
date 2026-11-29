package harness

// `oi serve`: local HTTP daemon (OpenAPI 3.1 at /openapi.json, SSE at /events).
//
// Threading: one accept thread, one thread per connection. Read-only routes
// open their own SQLite connection (WAL allows concurrent readers), so they
// answer even while a turn runs. Mutating routes are executed on the main
// thread, which owns the Kernel, through a command queue.
//
// Security: binds 127.0.0.1 only; every route except /health needs
// `Authorization: Bearer <token>` (random per start, printed and written to
// <data_dir>/serve.json with 0600 perms); the Host header must be a loopback
// name to defeat DNS rebinding.

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private)
Http_Server :: struct {
	k:        ^Kernel,
	token:    string,
	port:     int,
	cmd_mu:   sync.Mutex,
	cmd_cond: sync.Cond,
	cmds:     [dynamic]^Http_Cmd,
	perm_mu:  sync.Mutex,
	perms:    map[string]string, // permission id -> decision
	perm_seq: int,
}

@(private)
Http_Cmd :: struct {
	kind:   string, // prompt | new | rewind | import
	sid:    string,
	arg:    string,
	result: string,
	status: int,
	done:   sync.Sema,
}

@(private)
Http_Req :: struct {
	method:  string,
	path:    string,
	query:   string,
	headers: map[string]string,
	body:    string,
}

@(private)
Sse_Sub :: struct {
	mu:     sync.Mutex,
	cond:   sync.Cond,
	queue:  [dynamic]string,
	filter: string,
	closed: bool,
}

http_serve :: proc(k: ^Kernel, port: int) -> int {
	heap := runtime.heap_allocator()
	context.allocator = heap
	srv := new(Http_Server)
	srv.k = k
	srv.port = port
	srv.cmds = make([dynamic]^Http_Cmd)
	srv.perms = make(map[string]string)
	tok: [16]u8
	crypto.rand_bytes(tok[:])
	srv.token = strings.clone(string(hex.encode(tok[:], context.temp_allocator)))
	if t := os.get_env("OI_SERVE_TOKEN", context.temp_allocator); t != "" do srv.token = strings.clone(t)

	sock, err := net.listen_tcp(net.Endpoint{net.IP4_Loopback, port})
	if err != nil {
		fmt.eprintfln("oi serve: cannot listen on 127.0.0.1:%d: %v", port, err)
		return 1
	}
	if port == 0 {
		if ep, e := net.bound_endpoint(sock); e == nil do srv.port = ep.port
	}
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	info := fmt.tprintf(`{{"url":"http://127.0.0.1:%d","token":%q,"pid":%d}}`, srv.port, srv.token, os.get_pid())
	info_path := pjoin({k.cfg.data_dir, "serve.json"}, context.temp_allocator)
	os.make_directory_all(k.cfg.data_dir)
	_ = os.write_entire_file(info_path, transmute([]u8)info, {.Read_User, .Write_User})
	fmt.printfln("oi serve: http://127.0.0.1:%d  (token %s, also in %s)", srv.port, srv.token, info_path)
	fmt.println("  OpenAPI: GET /openapi.json · stream: GET /events · prompt: POST /session/{id}/prompt")
	os.flush(os.stdout)

	k.asker = Asker{http_ask, srv}
	acceptor := thread.create_and_start_with_poly_data2(srv, sock, http_accept_loop)
	_ = acceptor

	// Main thread: execute kernel commands in order.
	for {
		sync.mutex_lock(&srv.cmd_mu)
		for len(srv.cmds) == 0 {
			sync.cond_wait(&srv.cmd_cond, &srv.cmd_mu)
		}
		cmd := srv.cmds[0]
		ordered_remove(&srv.cmds, 0)
		sync.mutex_unlock(&srv.cmd_mu)
		http_exec(srv, cmd)
		sync.sema_post(&cmd.done)
		free_all(context.temp_allocator)
	}
}

@(private)
http_exec :: proc(srv: ^Http_Server, cmd: ^Http_Cmd) {
	k := srv.k
	heap := runtime.heap_allocator()
	cmd.status = 200
	switch cmd.kind {
	case "new":
		sid, err := session_create(&k.store, cmd.arg != "" ? cmd.arg : k.cfg.cwd)
		if err != "" {
			cmd.status = 500
			cmd.result = fmt.aprintf(`{{"error":%s}}`, json_quote(err, context.temp_allocator), allocator = heap)
			return
		}
		cmd.result = fmt.aprintf(`{{"id":%s}}`, json_quote(sid, context.temp_allocator), allocator = heap)
	case "prompt":
		info, ok := session_get(&k.store, cmd.sid)
		if !ok {
			cmd.status = 404
			cmd.result = strings.clone(`{"error":"no such session"}`, heap)
			return
		}
		v, _ := parse_json(cmd.arg, context.temp_allocator)
		// explicit model, else the model this session last used
		model := obj_str(v, "model")
		if model == "" do model = session_last_model(k, info.id)
		if model != "" && model != k.cfg.model {
			if e := kernel_set_model(k, model); e != "" {
				cmd.status = 400
				cmd.result = fmt.aprintf(`{{"error":%s}}`, json_quote(e, context.temp_allocator), allocator = heap)
				return
			}
		}
		res := kernel_prompt(k, info.id, obj_str(v, "text"))
		cmd.result = fmt.aprintf(`{{"session_id":%s,"model":%s,"stop_reason":%q,"steps":%d,"tokens_in":%d,"tokens_out":%d,"cost_usd":%f,"error":%s}}`,
			json_quote(info.id, context.temp_allocator), json_quote(k.cfg.model, context.temp_allocator), res.stop_reason, res.steps, res.tokens_in, res.tokens_out, res.cost_usd,
			res.err == "" ? "null" : json_quote(res.err, context.temp_allocator), allocator = heap)
	case "rewind":
		ev, ok := event_get(&k.store, cmd.arg)
		if !ok || (cmd.sid != "" && !strings.has_prefix(ev.session_id, cmd.sid)) {
			cmd.status = 404
			cmd.result = strings.clone(`{"error":"no such event in this session"}`, heap)
			return
		}
		session_set_head(&k.store, ev.session_id, ev.id)
		cmd.result = fmt.aprintf(`{{"session_id":%s,"head":%s}}`, json_quote(ev.session_id, context.temp_allocator), json_quote(ev.id, context.temp_allocator), allocator = heap)
	case "export":
		data, err := checkpoint_export(k, cmd.sid)
		if err != "" {
			cmd.status = 404
			cmd.result = fmt.aprintf(`{{"error":%s}}`, json_quote(err, context.temp_allocator), allocator = heap)
			return
		}
		cmd.result = strings.clone(data, heap)
	case "import":
		sid, err := checkpoint_import(k, cmd.arg)
		if err != "" {
			cmd.status = 400
			cmd.result = fmt.aprintf(`{{"error":%s}}`, json_quote(err, context.temp_allocator), allocator = heap)
			return
		}
		cmd.result = fmt.aprintf(`{{"id":%s}}`, json_quote(sid, context.temp_allocator), allocator = heap)
	}
}

@(private)
http_submit :: proc(srv: ^Http_Server, kind, sid, arg: string) -> (int, string) {
	heap := runtime.heap_allocator()
	cmd := new(Http_Cmd, heap)
	cmd.kind = kind
	cmd.sid = strings.clone(sid, heap)
	cmd.arg = strings.clone(arg, heap)
	sync.mutex_lock(&srv.cmd_mu)
	append(&srv.cmds, cmd)
	sync.mutex_unlock(&srv.cmd_mu)
	sync.cond_signal(&srv.cmd_cond)
	sync.sema_wait(&cmd.done)
	return cmd.status, cmd.result
}

@(private)
http_accept_loop :: proc(srv: ^Http_Server, sock: net.TCP_Socket) {
	context = runtime.default_context()
	for {
		client, _, err := net.accept_tcp(sock)
		if err != nil do continue
		t := thread.create_and_start_with_poly_data2(srv, client, http_conn, self_cleanup = true)
		_ = t
	}
}

@(private)
http_conn :: proc(srv: ^Http_Server, client: net.TCP_Socket) {
	context = runtime.default_context()
	defer net.close(client)
	defer free_all(context.temp_allocator)
	req, ok := http_read_request(client)
	if !ok do return

	host := req.headers["host"]
	host_name := host
	if i := strings.last_index_byte(host, ':'); i >= 0 do host_name = host[:i]
	if host != "" && host_name != "127.0.0.1" && host_name != "localhost" && host_name != "[::1]" {
		http_send(client, 403, "application/json", `{"error":"bad Host header"}`)
		return
	}
	if req.path == "/health" {
		http_send(client, 200, "application/json", `{"ok":true,"name":"oi","version":"0.1.0"}`)
		return
	}
	auth := req.headers["authorization"]
	tok_q := query_param(req.query, "token")
	if auth != fmt.tprintf("Bearer %s", srv.token) && tok_q != srv.token {
		http_send(client, 401, "application/json", `{"error":"missing or bad bearer token (see serve.json)"}`)
		return
	}

	parts := strings.split(strings.trim(req.path, "/"), "/", context.temp_allocator)
	route := fmt.tprintf("%s %s", req.method, len(parts) > 0 ? parts[0] : "")
	sid := len(parts) > 1 ? parts[1] : ""
	sub := len(parts) > 2 ? parts[2] : ""

	switch {
	case route == "GET openapi.json":
		http_send(client, 200, "application/json", OPENAPI_SPEC)
	case route == "GET events":
		http_sse(srv, client, query_param(req.query, "session"))
	case route == "GET session" && sid == "":
		http_with_store(srv, client, proc(s: ^Store, client: net.TCP_Socket, sid, sub: string) {
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, `{"sessions":[`)
			for info, i in session_list(s, 100) {
				if i > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, `{{"id":%s,"title":%s,"cwd":%s,"head":%s,"events":%d,"created_ns":%d}}`, json_quote(info.id, context.temp_allocator), json_quote(info.title, context.temp_allocator), json_quote(info.cwd, context.temp_allocator), json_quote(info.head, context.temp_allocator), info.n_events, info.created_ns)
			}
			strings.write_string(&b, "]}")
			http_send(client, 200, "application/json", strings.to_string(b))
		}, "", "")
	case route == "POST session" && sid == "":
		v, _ := parse_json(req.body, context.temp_allocator)
		st, body := http_submit(srv, "new", "", obj_str(v, "cwd"))
		http_send(client, st == 200 ? 201 : st, "application/json", body)
	case route == "GET session" && sub == "":
		http_with_store(srv, client, proc(s: ^Store, client: net.TCP_Socket, sid, sub: string) {
			info, ok := session_get(s, sid)
			if !ok {
				http_send(client, 404, "application/json", `{"error":"no such session"}`)
				return
			}
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, `{{"id":%s,"title":%s,"cwd":%s,"head":%s,"path":[`, json_quote(info.id, context.temp_allocator), json_quote(info.title, context.temp_allocator), json_quote(info.cwd, context.temp_allocator), json_quote(info.head, context.temp_allocator))
			for ev, i in event_path(s, info.head, context.temp_allocator) {
				if i > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, `{{"id":%s,"kind":%q,"ts_ns":%d,"tokens_in":%d,"tokens_out":%d,"tainted":%v,"payload":%s}}`, json_quote(ev.id, context.temp_allocator), ev.kind, ev.ts_ns, ev.tokens_in, ev.tokens_out, ev.tainted, ev.payload)
			}
			strings.write_string(&b, "]}")
			http_send(client, 200, "application/json", strings.to_string(b))
		}, sid, "")
	case route == "GET session" && sub == "tree":
		http_with_store(srv, client, proc(s: ^Store, client: net.TCP_Socket, sid, sub: string) {
			k := Kernel{store = s^}
			b := strings.builder_make(context.temp_allocator)
			if e := render_tree(&k, sid, &b); e != "" {
				http_send(client, 404, "text/plain", e)
				return
			}
			http_send(client, 200, "text/plain; charset=utf-8", strings.to_string(b))
		}, sid, "")
	case route == "GET session" && sub == "checkpoint":
		// via the main thread: export re-applies redaction with the live secret set
		st, body := http_submit(srv, "export", sid, "")
		http_send(client, st, "application/json", body)
	case route == "POST session" && sub == "prompt":
		v, _ := parse_json(req.body, context.temp_allocator)
		text := obj_str(v, "text")
		if text == "" {
			http_send(client, 400, "application/json", `{"error":"text is required"}`)
			return
		}
		st, body := http_submit(srv, "prompt", sid, req.body)
		http_send(client, st, "application/json", body)
	case route == "POST session" && sub == "cancel":
		sync.atomic_store(&srv.k.cancel, true)
		http_send(client, 202, "application/json", `{"ok":true}`)
	case route == "POST session" && sub == "rewind":
		v, _ := parse_json(req.body, context.temp_allocator)
		st, body := http_submit(srv, "rewind", sid, obj_str(v, "event_id"))
		http_send(client, st, "application/json", body)
	case route == "POST checkpoint":
		st, body := http_submit(srv, "import", "", req.body)
		http_send(client, st == 200 ? 201 : st, "application/json", body)
	case route == "POST permission" && sid != "":
		v, _ := parse_json(req.body, context.temp_allocator)
		decision := obj_str(v, "decision")
		if decision != "allow" && decision != "always" && decision != "reject" {
			http_send(client, 400, "application/json", `{"error":"decision must be allow|always|reject"}`)
			return
		}
		sync.mutex_lock(&srv.perm_mu)
		srv.perms[strings.clone(sid, runtime.heap_allocator())] = strings.clone(decision, runtime.heap_allocator())
		sync.mutex_unlock(&srv.perm_mu)
		http_send(client, 200, "application/json", `{"ok":true}`)
	case:
		http_send(client, 404, "application/json", `{"error":"not found"}`)
	}
}

@(private)
http_with_store :: proc(srv: ^Http_Server, client: net.TCP_Socket, fn: proc(s: ^Store, client: net.TCP_Socket, sid, sub: string), sid, sub: string) {
	s, err := store_open(srv.k.cfg.db_path)
	if err != "" {
		http_send(client, 500, "application/json", fmt.tprintf(`{{"error":%s}}`, json_quote(err, context.temp_allocator)))
		return
	}
	defer store_close(&s)
	fn(&s, client, sid, sub)
}

// ---- SSE fan-out --------------------------------------------------------------

@(private)
http_sse :: proc(srv: ^Http_Server, client: net.TCP_Socket, filter: string) {
	heap := runtime.heap_allocator()
	sub := new(Sse_Sub, heap)
	sub.queue = make([dynamic]string, heap)
	sub.filter = strings.clone(filter, heap)
	hdr := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n: oi event stream\n\n"
	if _, e := net.send_tcp(client, transmute([]u8)hdr); e != nil do return
	id := kernel_subscribe(srv.k, sse_sink, sub)
	defer kernel_unsubscribe(srv.k, id)
	last := time.tick_now()
	for {
		sync.mutex_lock(&sub.mu)
		if len(sub.queue) == 0 {
			sync.cond_wait_with_timeout(&sub.cond, &sub.mu, time.Second)
		}
		batch := make([dynamic]string, context.temp_allocator)
		for m in sub.queue do append(&batch, m)
		clear(&sub.queue)
		sync.mutex_unlock(&sub.mu)
		for m in batch {
			_, e := net.send_tcp(client, transmute([]u8)m)
			delete(m, heap)
			if e != nil do return
		}
		if len(batch) > 0 {
			last = time.tick_now()
		} else if time.tick_since(last) > 15 * time.Second {
			if _, e := net.send_tcp(client, transmute([]u8)string(": keepalive\n\n")); e != nil do return
			last = time.tick_now()
		}
		free_all(context.temp_allocator)
	}
}

@(private)
sse_sink :: proc(user: rawptr, u: Update) {
	sub := (^Sse_Sub)(user)
	if sub.filter != "" && u.session_id != "" && !strings.has_prefix(u.session_id, sub.filter) do return
	kind: string
	switch u.kind {
	case .Text:        kind = "text"
	case .Thinking:    kind = "thinking"
	case .Tool_Call:   kind = "tool_call"
	case .Tool_Result: kind = "tool_result"
	case .Notice:      kind = "notice"
	case .Error:       kind = "error"
	case .Turn_End:    kind = "turn_end"
	}
	msg := fmt.aprintf("event: %s\ndata: {{\"session_id\":%s,\"text\":%s,\"tool_id\":%s,\"tool_name\":%s,\"is_error\":%v}}\n\n",
		kind, json_quote(u.session_id, context.temp_allocator), json_quote(u.text, context.temp_allocator), json_quote(u.tool_id, context.temp_allocator), json_quote(u.tool_name, context.temp_allocator), u.is_error,
		allocator = runtime.heap_allocator())
	sync.mutex_lock(&sub.mu)
	append(&sub.queue, msg)
	sync.mutex_unlock(&sub.mu)
	sync.cond_signal(&sub.cond)
}

// Permission requests go out on the SSE stream as `permission` events; any
// authenticated client answers with POST /permission/{id}.
@(private)
http_ask :: proc(user: rawptr, sid, tool, summary: string) -> Ask_Answer {
	srv := (^Http_Server)(user)
	srv.perm_seq += 1
	pid := fmt.tprintf("p%d", srv.perm_seq)
	emit(srv.k, Update{kind = .Notice, session_id = sid, tool_name = tool, tool_id = pid,
		text = fmt.tprintf("permission %s: %s (POST /permission/%s {{\"decision\":\"allow|always|reject\"}})", pid, summary, pid)})
	deadline := time.tick_now()._nsec + i64(5 * time.Minute)
	for time.tick_now()._nsec < deadline && !sync.atomic_load(&srv.k.cancel) {
		sync.mutex_lock(&srv.perm_mu)
		d, ok := srv.perms[pid]
		if ok do delete_key(&srv.perms, pid)
		sync.mutex_unlock(&srv.perm_mu)
		if ok {
			switch d {
			case "allow":  return .Yes
			case "always": return .Always
			}
			return .No
		}
		time.sleep(50 * time.Millisecond)
	}
	return .No
}

// ---- HTTP/1.1 plumbing -----------------------------------------------------------

@(private)
http_read_request :: proc(client: net.TCP_Socket) -> (req: Http_Req, ok: bool) {
	buf := make([dynamic]u8, context.temp_allocator)
	chunk: [8192]u8
	header_end := -1
	for header_end < 0 {
		n, err := net.recv_tcp(client, chunk[:])
		if n <= 0 || err != nil do return
		append(&buf, ..chunk[:n])
		header_end = strings.index(string(buf[:]), "\r\n\r\n")
		if len(buf) > 64 * 1024 && header_end < 0 do return
	}
	head := string(buf[:header_end])
	lines := strings.split(head, "\r\n", context.temp_allocator)
	first := strings.fields(lines[0], context.temp_allocator)
	if len(first) < 2 do return
	req.method = first[0]
	target := first[1]
	if q := strings.index_byte(target, '?'); q >= 0 {
		req.path = target[:q]
		req.query = target[q + 1:]
	} else {
		req.path = target
	}
	req.headers = make(map[string]string, context.temp_allocator)
	for l in lines[1:] {
		if c := strings.index_byte(l, ':'); c > 0 {
			req.headers[strings.to_lower(strings.trim_space(l[:c]), context.temp_allocator)] = strings.trim_space(l[c + 1:])
		}
	}
	clen := 0
	if v, has := req.headers["content-length"]; has {
		clen, _ = strconv.parse_int(v)
	}
	if clen > 32 * 1024 * 1024 do return
	body_start := header_end + 4
	for len(buf) - body_start < clen {
		n, err := net.recv_tcp(client, chunk[:])
		if n <= 0 || err != nil do return
		append(&buf, ..chunk[:n])
	}
	req.body = string(buf[body_start:body_start + clen])
	return req, true
}

@(private)
http_send :: proc(client: net.TCP_Socket, status: int, ctype, body: string) {
	reason := "OK"
	switch status {
	case 201: reason = "Created"
	case 202: reason = "Accepted"
	case 400: reason = "Bad Request"
	case 401: reason = "Unauthorized"
	case 403: reason = "Forbidden"
	case 404: reason = "Not Found"
	case 500: reason = "Internal Server Error"
	}
	hdr := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", status, reason, ctype, len(body))
	net.send_tcp(client, transmute([]u8)hdr)
	net.send_tcp(client, transmute([]u8)body)
}

@(private)
query_param :: proc(query, key: string) -> string {
	for kv in strings.split(query, "&", context.temp_allocator) {
		if eq := strings.index_byte(kv, '='); eq > 0 && kv[:eq] == key {
			return kv[eq + 1:]
		}
	}
	return ""
}

OPENAPI_SPEC :: `{
  "openapi": "3.1.0",
  "info": {"title": "oi agent harness", "version": "0.1.0", "description": "Local daemon driving the oi session engine. All routes except /health require Authorization: Bearer <token>."},
  "servers": [{"url": "http://127.0.0.1:4096"}],
  "components": {
    "securitySchemes": {"bearer": {"type": "http", "scheme": "bearer"}},
    "schemas": {
      "Session": {"type": "object", "properties": {"id": {"type": "string"}, "title": {"type": "string"}, "cwd": {"type": "string"}, "head": {"type": "string"}, "events": {"type": "integer"}, "created_ns": {"type": "integer"}}},
      "Event": {"type": "object", "properties": {"id": {"type": "string"}, "kind": {"type": "string", "enum": ["user", "assistant", "tool_result", "inner_tool_call", "tools_activated", "compaction", "plugin_load", "plugin_reload", "steer"]}, "ts_ns": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "tainted": {"type": "boolean"}, "payload": {"type": "object"}}},
      "TurnResult": {"type": "object", "properties": {"session_id": {"type": "string"}, "model": {"type": "string"}, "stop_reason": {"type": "string"}, "steps": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}, "error": {"type": ["string", "null"]}}},
      "Error": {"type": "object", "properties": {"error": {"type": "string"}}}
    }
  },
  "security": [{"bearer": []}],
  "paths": {
    "/health": {"get": {"security": [], "summary": "Liveness", "responses": {"200": {"description": "ok"}}}},
    "/session": {
      "get": {"summary": "List sessions", "responses": {"200": {"description": "sessions", "content": {"application/json": {"schema": {"type": "object", "properties": {"sessions": {"type": "array", "items": {"$ref": "#/components/schemas/Session"}}}}}}}}},
      "post": {"summary": "Create a session", "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"cwd": {"type": "string"}}}}}}, "responses": {"201": {"description": "created", "content": {"application/json": {"schema": {"type": "object", "properties": {"id": {"type": "string"}}}}}}}}
    },
    "/session/{id}": {"get": {"summary": "Session with its current branch (root to head)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "session", "content": {"application/json": {"schema": {"allOf": [{"$ref": "#/components/schemas/Session"}, {"type": "object", "properties": {"path": {"type": "array", "items": {"$ref": "#/components/schemas/Event"}}}}]}}}}, "404": {"description": "not found"}}}},
    "/session/{id}/tree": {"get": {"summary": "Event tree (text)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "tree", "content": {"text/plain": {}}}}}},
    "/session/{id}/prompt": {"post": {"summary": "Run a turn (blocks until the model ends its turn; deltas stream on /events)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"required": true, "content": {"application/json": {"schema": {"type": "object", "required": ["text"], "properties": {"text": {"type": "string"}, "model": {"type": "string", "description": "provider/model; defaults to the model the session last used"}}}}}}, "responses": {"200": {"description": "turn finished", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/TurnResult"}}}}}}},
    "/session/{id}/cancel": {"post": {"summary": "Cancel the running turn", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"202": {"description": "cancelling"}}}},
    "/session/{id}/rewind": {"post": {"summary": "Move the head to an earlier event", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"event_id": {"type": "string"}}}}}}, "responses": {"200": {"description": "moved"}}}},
    "/session/{id}/checkpoint": {"get": {"summary": "Export a portable checkpoint (no credentials)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "checkpoint document"}}}},
    "/checkpoint": {"post": {"summary": "Import a checkpoint", "requestBody": {"content": {"application/json": {}}}, "responses": {"201": {"description": "imported"}}}},
    "/permission/{id}": {"post": {"summary": "Answer a permission request announced on /events", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"decision": {"type": "string", "enum": ["allow", "always", "reject"]}}}}}}, "responses": {"200": {"description": "recorded"}}}},
    "/events": {"get": {"summary": "Server-Sent Events: text, thinking, tool_call, tool_result, notice, error, turn_end", "parameters": [{"name": "session", "in": "query", "schema": {"type": "string"}}], "responses": {"200": {"description": "event stream", "content": {"text/event-stream": {}}}}}},
    "/openapi.json": {"get": {"summary": "This document", "responses": {"200": {"description": "OpenAPI 3.1"}}}}
  }
}`

@(private)
_ :: json.Value
