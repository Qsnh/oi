package harness

// MCP supervisor: a lazy pool of stdio MCP servers.
//
//  * Config lives in ~/.config/oi/mcp.json and <cwd>/.oi/mcp.json. Plaintext
//    credentials are rejected: env values must be {"env": "VAR"} or
//    {"keychain": "name"} refs unless the name and value are obviously not
//    secret.
//  * Servers are spawned only when tool_search needs a catalog that is not
//    cached in SQLite, or when one of their tools is actually called; they run
//    under the same OS sandbox as bash.
//  * All protocol I/O happens on worker threads, one mutex per server.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

MCP_PROTOCOL :: "2025-06-18"

Mcp_Env :: struct {
	name:     string,
	literal:  string,
	env:      string,
	keychain: string,
}

Mcp_Server :: struct {
	name:        string,
	command:     string,
	args:        [dynamic]string,
	env:         [dynamic]Mcp_Env,
	description: string,

	mu:          sync.Mutex,
	started:     bool,
	process:     os.Process,
	stdin_w:     ^os.File,
	stdout_r:    ^os.File,
	buf:         [dynamic]u8,
	next_id:     int,
	new_secrets: [dynamic]Secret, // resolved on a worker; drained into k.secrets on the main thread
}

Mcp_Supervisor :: struct {
	servers: [dynamic]^Mcp_Server,
}

mcp_load_config :: proc(sup: ^Mcp_Supervisor, k: ^Kernel) -> string {
	for path in ([]string{pjoin({config_home_dir(), "mcp.json"}, context.temp_allocator), pjoin({k.cfg.cwd, ".oi", "mcp.json"}, context.temp_allocator)}) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do continue
		v, ok := parse_json(string(data))
		if !ok do return fmt.aprintf("%s: invalid JSON", path)
		servers, has := obj_get(v, "servers")
		if !has do servers, has = obj_get(v, "mcpServers")
		obj, is_obj := servers.(json.Object)
		if !has || !is_obj do continue
		for name, sv in obj {
			if e := mcp_add_server(sup, name, sv); e != "" {
				return fmt.aprintf("%s: server %q: %s", path, name, e)
			}
		}
	}
	return ""
}

@(private)
mcp_add_server :: proc(sup: ^Mcp_Supervisor, name: string, sv: json.Value) -> string {
	for c in transmute([]u8)name {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-') {
			return "server names may only use [A-Za-z0-9-]"
		}
	}
	if obj_str(sv, "url") != "" && obj_str(sv, "command") == "" {
		return "only stdio servers (command/args) are supported in this build"
	}
	s := new(Mcp_Server)
	s.buf = make([dynamic]u8)
	s.new_secrets = make([dynamic]Secret)
	s.args = make([dynamic]string)
	s.env = make([dynamic]Mcp_Env)
	s.name = strings.clone(name)
	s.command = strings.clone(obj_str(sv, "command"))
	s.description = strings.clone(obj_str(sv, "description"))
	if s.command == "" do return "command is required"
	for a in obj_arr(sv, "args") {
		if as, ok := a.(json.String); ok do append(&s.args, strings.clone(as))
	}
	if envv, ok := obj_get(sv, "env"); ok {
		eo, _ := envv.(json.Object)
		for key, val in eo {
			e := Mcp_Env{name = strings.clone(key)}
			#partial switch x in val {
			case json.String:
				if is_secret_name(key) || looks_like_secret_value(x) {
					return fmt.aprintf(`env %s holds a plaintext credential; use {{"keychain": "<name>"}} (stored with oi secret set) or {{"env": "<VAR>"}}`, key)
				}
				e.literal = strings.clone(x)
			case json.Object:
				e.env = strings.clone(obj_str(val, "env"))
				e.keychain = strings.clone(obj_str(val, "keychain"))
				if e.env == "" && e.keychain == "" do return fmt.aprintf("env %s: expected {{\"env\": ...}} or {{\"keychain\": ...}}", key)
			case:
				return fmt.aprintf("env %s: unsupported value", key)
			}
			append(&s.env, e)
		}
	}
	append(&sup.servers, s)
	return ""
}

mcp_server :: proc(sup: ^Mcp_Supervisor, name: string) -> (^Mcp_Server, bool) {
	for s in sup.servers do if s.name == name do return s, true
	return nil, false
}

// "mcp__server__tool" -> (server, tool)
mcp_split_name :: proc(full: string) -> (server, tool: string, ok: bool) {
	if !strings.has_prefix(full, "mcp__") do return
	rest := full[5:]
	i := strings.index(rest, "__")
	if i <= 0 do return
	return rest[:i], rest[i + 2:], true
}

mcp_all_rows :: proc(sup: ^Mcp_Supervisor, k: ^Kernel) -> [dynamic]Catalog_Row {
	out := make([dynamic]Catalog_Row, context.temp_allocator)
	for s in sup.servers {
		rows, _ := catalog_get(&k.store, s.name)
		for r in rows do append(&out, r)
	}
	return out
}

mcp_lookup :: proc(sup: ^Mcp_Supervisor, k: ^Kernel, full: string) -> (Catalog_Row, bool) {
	server, tool, ok := mcp_split_name(full)
	if !ok do return {}, false
	rows, _ := catalog_get(&k.store, server)
	for r in rows do if r.name == tool do return r, true
	return {}, false
}

mcp_shutdown :: proc(sup: ^Mcp_Supervisor) {
	for s in sup.servers {
		sync.mutex_lock(&s.mu)
		mcp_stop(s)
		sync.mutex_unlock(&s.mu)
	}
}

@(private)
mcp_stop :: proc(s: ^Mcp_Server) {
	if !s.started do return
	s.started = false
	os.close(s.stdin_w)
	os.close(s.stdout_r)
	posix.kill(posix.pid_t(-s.process.pid), .SIGTERM)
	_ = os.process_kill(s.process)
	_, _ = os.process_wait(s.process, 2 * time.Second)
	clear(&s.buf)
}

// ---- catalog refresh -----------------------------------------------------------

@(private)
Catalog_Batch :: struct {
	k:         ^Kernel,
	remaining: int,
	errors:    strings.Builder,
	cont:      Cont,
}

@(private)
Catalog_Job :: struct {
	k:      ^Kernel,
	server: ^Mcp_Server,
	batch:  ^Catalog_Batch,
}

// Connects (in parallel) to every configured server whose catalog is not
// cached yet, stores the catalogs, then settles `cont`.
mcp_ensure_catalogs :: proc(sup: ^Mcp_Supervisor, k: ^Kernel, cont: Cont) {
	batch := new(Catalog_Batch)
	batch^ = Catalog_Batch{k = k, cont = cont, errors = strings.builder_make()}
	for s in sup.servers {
		if _, cached := catalog_get(&k.store, s.name); cached do continue
		batch.remaining += 1
		cj := new(Catalog_Job)
		cj^ = Catalog_Job{k, s, batch}
		spawn_job(k, catalog_job_run, cj, Cont{catalog_job_done, cj})
	}
	if batch.remaining == 0 {
		complete(k, cont, {true, ""})
		free(batch)
	}
}

@(private)
catalog_job_run :: proc(job: ^Job) -> Result {
	cj := (^Catalog_Job)(job.data)
	s := cj.server
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if e := mcp_ensure_started(s, cj.k); e != "" do return {false, e}
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	cursor := ""
	n := 0
	for page := 0; page < 20; page += 1 {
		params := cursor == "" ? "{}" : fmt.tprintf(`{{"cursor":%s}}`, json_quote(cursor))
		res, err := mcp_request(s, "tools/list", params, 30 * time.Second)
		if err != "" do return {false, err}
		for t in obj_arr(res, "tools") {
			if n > 0 do strings.write_byte(&b, ',')
			schema, _ := obj_get(t, "inputSchema")
			fmt.sbprintf(&b, `{{"name":%s,"description":%s,"schema":%s}}`, json_quote(obj_str(t, "name")), json_quote(obj_str(t, "description")), to_json(schema))
			n += 1
		}
		cursor = obj_str(res, "nextCursor")
		if cursor == "" do break
	}
	strings.write_byte(&b, ']')
	return {true, strings.to_string(b)}
}

@(private)
catalog_job_done :: proc(user: rawptr, r: Result) {
	cj := (^Catalog_Job)(user)
	k := cj.k
	batch := cj.batch
	mcp_drain_secrets(cj.server, k)
	if r.ok {
		v, _ := parse_json(r.json, context.temp_allocator)
		rows := make([dynamic]Catalog_Row, context.temp_allocator)
		for t in v.(json.Array) {
			schema := obj_str(t, "schema")
			if s, ok := obj_get(t, "schema"); ok do schema = to_json(s, context.temp_allocator)
			append(&rows, Catalog_Row{cj.server.name, obj_str(t, "name"), obj_str(t, "description"), schema})
		}
		catalog_put(&k.store, cj.server.name, rows[:])
	} else {
		fmt.sbprintf(&batch.errors, "%s%s: %s", strings.builder_len(batch.errors) > 0 ? "; " : "", cj.server.name, first_line(r.json, 200))
	}
	free(cj)
	batch.remaining -= 1
	if batch.remaining == 0 {
		errs := strings.to_string(batch.errors)
		cont := batch.cont
		if errs != "" {
			cont.fn(cont.user, {false, fmt.tprintf("some MCP servers are unavailable (%s)", errs)})
		} else {
			cont.fn(cont.user, {true, ""})
		}
		strings.builder_destroy(&batch.errors)
		free(batch)
	}
}

// ---- tool calls ----------------------------------------------------------------

@(private)
Mcp_Call :: struct {
	k:      ^Kernel,
	server: ^Mcp_Server,
	tool:   string,
	args:   string,
	cont:   Cont,
}

mcp_call :: proc(sup: ^Mcp_Supervisor, k: ^Kernel, server, tool: string, input: json.Value, cont: Cont) {
	s, ok := mcp_server(sup, server)
	if !ok {
		complete(k, cont, {false, fmt.tprintf("unknown MCP server %q", server)})
		return
	}
	mc := new(Mcp_Call)
	mc^ = Mcp_Call{k = k, server = s, tool = strings.clone(tool), args = to_json(input), cont = cont}
	spawn_job(k, mcp_call_run, mc, Cont{mcp_call_done, mc})
}

@(private)
mcp_call_run :: proc(job: ^Job) -> Result {
	mc := (^Mcp_Call)(job.data)
	s := mc.server
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if e := mcp_ensure_started(s, mc.k); e != "" do return {false, e}
	params := fmt.tprintf(`{{"name":%s,"arguments":%s}}`, json_quote(mc.tool), mc.args)
	res, err := mcp_request(s, "tools/call", params, 120 * time.Second)
	if err != "" do return {false, err}
	b := strings.builder_make()
	for blk in obj_arr(res, "content") {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
		switch obj_str(blk, "type") {
		case "text":
			strings.write_string(&b, obj_str(blk, "text"))
		case "image", "audio":
			fmt.sbprintf(&b, "[%s: %s]", obj_str(blk, "type"), obj_str(blk, "mimeType"))
		case "resource":
			r, _ := obj_get(blk, "resource")
			t := obj_str(r, "text")
			strings.write_string(&b, t != "" ? t : obj_str(r, "uri"))
		case "resource_link":
			strings.write_string(&b, obj_str(blk, "uri"))
		case:
			strings.write_string(&b, to_json(blk))
		}
	}
	if strings.builder_len(b) == 0 {
		if sc, ok := obj_get(res, "structuredContent"); ok do strings.write_string(&b, to_json(sc))
	}
	return {!obj_bool(res, "isError"), strings.to_string(b)}
}

@(private)
mcp_call_done :: proc(user: rawptr, r: Result) {
	mc := (^Mcp_Call)(user)
	mcp_drain_secrets(mc.server, mc.k)
	cont := mc.cont
	delete(mc.tool)
	delete(mc.args)
	free(mc)
	cont.fn(cont.user, r)
}

@(private)
mcp_drain_secrets :: proc(s: ^Mcp_Server, k: ^Kernel) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for sec in s.new_secrets do secrets_add(&k.secrets, sec.name, sec.value)
	clear(&s.new_secrets)
}

// ---- process + JSON-RPC (worker thread, server mutex held) ----------------------

@(private)
mcp_ensure_started :: proc(s: ^Mcp_Server, k: ^Kernel) -> string {
	if s.started do return ""
	env := make([dynamic]string)
	for kv in k.child_env do append(&env, kv)
	for e in s.env {
		value := e.literal
		if e.env != "" {
			value = os.get_env(e.env, context.allocator)
			if value == "" do return fmt.aprintf("MCP server %s: environment variable %s is not set", s.name, e.env)
		} else if e.keychain != "" {
			v, ok := keychain_get(e.keychain, context.allocator)
			if !ok do return fmt.aprintf("MCP server %s: keychain item %q not found (oi secret set %s)", s.name, e.keychain, e.keychain)
			value = v
		}
		if e.literal == "" {
			// injected credentials are redacted from every tool output
			heap := runtime.heap_allocator()
			append(&s.new_secrets, Secret{strings.clone(e.name, heap), strings.clone(value, heap)})
		}
		append(&env, fmt.aprintf("%s=%s", e.name, value))
	}
	argv := make([dynamic]string)
	append(&argv, s.command)
	for a in s.args do append(&argv, a)

	in_r, in_w, e1 := os.pipe()
	out_r, out_w, e2 := os.pipe()
	if e1 != nil || e2 != nil do return "pipe failed"
	null, _ := os.open("/dev/null", {.Write})
	p, err := os.process_start(os.Process_Desc{
		working_dir = k.cfg.cwd,
		command     = sandbox_wrap(k, argv[:]),
		env         = env[:],
		stdin       = in_r,
		stdout      = out_w,
		stderr      = null,
	})
	os.close(in_r)
	os.close(out_w)
	if null != nil do os.close(null)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		return fmt.aprintf("cannot start MCP server %s (%s): %v", s.name, s.command, err)
	}
	s.process = p
	s.stdin_w = in_w
	s.stdout_r = out_r
	s.started = true

	init := fmt.tprintf(`{{"protocolVersion":%q,"capabilities":{{}},"clientInfo":{{"name":"oi","version":"0.1.0"}}}}`, MCP_PROTOCOL)
	if _, e := mcp_request(s, "initialize", init, 30 * time.Second); e != "" {
		mcp_stop(s)
		return fmt.aprintf("MCP server %s failed to initialize: %s", s.name, e)
	}
	mcp_send(s, `{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	return ""
}

@(private)
mcp_send :: proc(s: ^Mcp_Server, line: string) -> bool {
	_, e1 := os.write_string(s.stdin_w, line)
	_, e2 := os.write_string(s.stdin_w, "\n")
	return e1 == nil && e2 == nil
}

@(private)
mcp_request :: proc(s: ^Mcp_Server, method, params: string, timeout: time.Duration) -> (json.Value, string) {
	s.next_id += 1
	id := s.next_id
	if !mcp_send(s, fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":%q,"params":%s}}`, id, method, params)) {
		mcp_stop(s)
		return nil, "MCP server closed its stdin"
	}
	deadline := time.tick_now()._nsec + i64(timeout)
	for {
		line, ok := mcp_read_line(s, deadline)
		if !ok {
			mcp_stop(s)
			return nil, fmt.tprintf("no response to %s (server exited or timed out)", method)
		}
		v, pok := parse_json(line)
		if !pok do continue // log noise on stdout
		if m := obj_str(v, "method"); m != "" {
			if rid, has := obj_get(v, "id"); has {
				// server->client request: we implement ping only
				if m == "ping" {
					mcp_send(s, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{}}}}`, to_json(rid, context.temp_allocator)))
				} else {
					mcp_send(s, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":"not supported by oi"}}}}`, to_json(rid, context.temp_allocator)))
				}
			}
			continue
		}
		if obj_int(v, "id", -1) != i64(id) do continue
		if e, has := obj_get(v, "error"); has {
			return nil, fmt.aprintf("%s error %d: %s", method, obj_int(e, "code"), obj_str(e, "message"))
		}
		r, _ := obj_get(v, "result")
		return r, ""
	}
}

@(private)
mcp_read_line :: proc(s: ^Mcp_Server, deadline: i64) -> (string, bool) {
	fd := posix.FD(os.fd(s.stdout_r))
	for {
		for c, i in s.buf {
			if c == '\n' {
				line := strings.clone(string(s.buf[:i]))
				remove_range(&s.buf, 0, i + 1)
				return line, true
			}
		}
		left := (deadline - time.tick_now()._nsec) / 1_000_000
		if left <= 0 do return "", false
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, i32(min(left, 1000))) <= 0 do continue
		chunk: [8192]u8
		n, err := os.read(s.stdout_r, chunk[:])
		if n <= 0 || err != nil do return "", false
		append(&s.buf, ..chunk[:n])
	}
}
