package harness

// The QuickJS plane: plugin lifecycle, reversible effect registries, hook
// chains, Codemode and deferred tool discovery. It attaches to the native
// kernel through the extension seams on Kernel, so the core loop runs the
// same with or without it.

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import qjs "../qjs"

Plugin_Runtime_VTable :: struct {
	load:      proc(rt: rawptr, handle: Plugin_Handle, name, src: string) -> string,
	invoke:    proc(rt: rawptr, handle: Plugin_Handle, fn_ref: u32, payload_json: string, cont: Cont),
	unload:    proc(rt: rawptr, handle: Plugin_Handle), // frees the isolate and its memory
	interrupt: proc(rt: rawptr, handle: Plugin_Handle),
	mem_used:  proc(rt: rawptr, handle: Plugin_Handle) -> (used: int, peak: int, cap: int),
}

// Default backend: quickjs-ng. A Wasm backend can implement the same vtable.
Plugin_Runtime :: struct {
	vtable: ^Plugin_Runtime_VTable,
	impl:   rawptr,
}

Tool_Entry :: struct {
	owner:       Plugin_Handle,
	name:        string,
	description: string,
	schema:      string, // input_schema JSON
	deferred:    bool,   // hidden until tool_search finds it
	fn_ref:      u32,
}

Hook_Entry :: struct {
	owner:  Plugin_Handle,
	hook:   string,
	fn_ref: u32,
}

Prompt_Entry :: struct {
	owner: Plugin_Handle,
	id:    string,
	text:  string,
}

Effect_Registries :: struct {
	tools:   [dynamic]Tool_Entry,
	hooks:   [dynamic]Hook_Entry,
	prompts: [dynamic]Prompt_Entry,
}

Plugin_Info :: struct {
	handle: Plugin_Handle,
	name:   string,
	path:   string,
	sha:    string,
	err:    string,
}

KNOWN_HOOKS :: []string{"before_model", "before_tool"}

Plane :: struct {
	k:          ^Kernel,
	registries: Effect_Registries,
	plugins:    Plugin_Runtime,
	qjs:        ^Qjs_Impl,
	infos:      [dynamic]Plugin_Info,
	next:       u32,
	mcp:        Mcp_Supervisor,
	announced:  map[string]bool, // sessions that have a plugin_load event this process
}

plane :: #force_inline proc(k: ^Kernel) -> ^Plane {
	return (^Plane)(k.plane)
}

plane_start :: proc(k: ^Kernel) -> string {
	if k.plane != nil do return ""
	context.allocator = runtime.heap_allocator()
	p := new(Plane)
	p.k = k
	p.qjs = new(Qjs_Impl)
	p.qjs.k = k
	p.qjs.plugins = make(map[Plugin_Handle]^Instance)
	p.qjs.isolates = make([dynamic]^Instance)
	p.qjs.graveyard = make([dynamic]^Instance)
	p.registries.tools = make([dynamic]Tool_Entry)
	p.registries.hooks = make([dynamic]Hook_Entry)
	p.registries.prompts = make([dynamic]Prompt_Entry)
	p.infos = make([dynamic]Plugin_Info)
	p.announced = make(map[string]bool)
	p.mcp.servers = make([dynamic]^Mcp_Server)
	p.plugins = Plugin_Runtime{&QJS_VTABLE, p.qjs}
	k.plane = p

	k.meta_enabled = true
	k.resolve_ext = plane_resolve
	k.start_ext = plane_start_tool
	k.transform_messages = plane_transform_messages
	k.extra_prompt = plane_extra_prompt
	k.extra_tools = plane_extra_tools
	k.before_tool = plane_before_tool
	k.pump_hook = plane_pump
	k.pending_js = proc(k: ^Kernel) -> bool { return jobs_pending(plane(k).qjs) }

	if e := mcp_load_config(&p.mcp, k); e != "" do return e
	if !k.cfg.no_plugins {
		for path in plugin_paths(k) {
			plane_load_file(k, path)
		}
	}
	return ""
}

plane_shutdown :: proc(k: ^Kernel) {
	p := plane(k)
	if p == nil do return
	for len(p.infos) > 0 {
		plane_unload(k, p.infos[len(p.infos) - 1].handle)
	}
	mcp_shutdown(&p.mcp)
	k.plane = nil
}

// Project plugins (.oi/plugins), user plugins (~/.config/oi/plugins), then --plugin.
plugin_paths :: proc(k: ^Kernel) -> [dynamic]string {
	out := make([dynamic]string)
	for dir in ([]string{pjoin({config_home_dir(), "plugins"}), pjoin({k.cfg.cwd, ".oi", "plugins"})}) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do continue
		names := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if e.type != .Directory && strings.has_suffix(e.name, ".js") do append(&names, e.name)
		}
		slice.sort(names[:])
		for n in names do append(&out, pjoin({dir, n}))
	}
	for f in k.cfg.plugin_dirs do append(&out, canonical_path(k.cfg.cwd, f))
	return out
}

plane_load_file :: proc(k: ^Kernel, path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		msg := fmt.aprintf("cannot read plugin %s: %v", path, err)
		emit(k, Update{kind = .Error, text = msg, is_error = true})
		return msg
	}
	return plane_load_source(k, filepath.stem(path), path, string(data))
}

plane_load_source :: proc(k: ^Kernel, name, path, src: string) -> string {
	p := plane(k)
	context.allocator = runtime.heap_allocator()
	p.next += 1
	h := Plugin_Handle(p.next)
	digest := hash.hash_string(.SHA256, src, context.temp_allocator)
	info := Plugin_Info{handle = h, name = strings.clone(name), path = strings.clone(path), sha = strings.clone(string(hex.encode(digest[:8], context.temp_allocator)))}
	if e := p.plugins.vtable.load(p.plugins.impl, h, name, src); e != "" {
		// A failed load must not leave half its effects behind.
		info.err = strings.clone(e)
		append(&p.infos, info)
		plane_unload(k, h)
		msg := fmt.aprintf("plugin %s failed to load: %s", name, first_line(e, 300))
		emit(k, Update{kind = .Error, text = msg, is_error = true})
		return msg
	}
	append(&p.infos, info)
	return ""
}

// Deterministic unload: zero orphaned tools/hooks/prompts, isolate freed.
plane_unload :: proc(k: ^Kernel, h: Plugin_Handle) {
	p := plane(k)
	sweep :: proc(list: ^[dynamic]$T, h: Plugin_Handle) {
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].owner == h do ordered_remove(list, i)
		}
	}
	sweep(&p.registries.tools, h)
	sweep(&p.registries.hooks, h)
	sweep(&p.registries.prompts, h)
	p.plugins.vtable.unload(p.plugins.impl, h)
	for info, i in p.infos {
		if info.handle == h {
			ordered_remove(&p.infos, i)
			break
		}
	}
}

// Hot reload: unload everything (in reverse), then load from disk again.
plane_reload :: proc(k: ^Kernel, sid: string) -> string {
	p := plane(k)
	if p == nil do return "the plugin plane is not running"
	before := len(p.infos)
	for len(p.infos) > 0 do plane_unload(k, p.infos[len(p.infos) - 1].handle)
	errs := 0
	if !k.cfg.no_plugins {
		for path in plugin_paths(k) {
			if plane_load_file(k, path) != "" do errs += 1
		}
	}
	emit(k, Update{kind = .Notice, text = fmt.tprintf("reloaded plugins: %d unloaded, %d loaded%s", before, len(p.infos), errs > 0 ? fmt.tprintf(", %d failed", errs) : "")})
	if sid != "" {
		event_append(&k.store, sid, "plugin_reload", plugins_json(p))
	}
	return ""
}

plugins_json :: proc(p: ^Plane) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"plugins":[`)
	for info, i in p.infos {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"name":%s,"sha":%q}}`, json_quote(info.name, context.temp_allocator), info.sha)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

plane_list_plugins :: proc(k: ^Kernel) {
	p := plane(k)
	if p == nil || len(p.infos) == 0 {
		fmt.eprintln("no plugins loaded (put .js files in .oi/plugins or pass --plugin)")
		return
	}
	for info in p.infos {
		used, peak, cap := p.plugins.vtable.mem_used(p.plugins.impl, info.handle)
		nt, nh, np := 0, 0, 0
		for t in p.registries.tools do if t.owner == info.handle do nt += 1
		for x in p.registries.hooks do if x.owner == info.handle do nh += 1
		for x in p.registries.prompts do if x.owner == info.handle do np += 1
		fmt.eprintfln("  #%d %-18s sha %s  %d tools, %d hooks, %d prompts  heap %d KiB (peak %d / cap %d MiB)  %s",
			info.handle, info.name, info.sha, nt, nh, np, used / 1024, peak / 1024, cap / (1024 * 1024), info.path)
	}
}

doctor_plane :: proc(k: ^Kernel) {
	plane_start(k)
	p := plane(k)
	fmt.printfln("plugins     %d loaded", len(p.infos))
	for info in p.infos do fmt.printfln("            %s (%s)", info.name, info.path)
	fmt.printfln("mcp         %d server(s) configured", len(p.mcp.servers))
	for s in p.mcp.servers do fmt.printfln("            %s: %s", s.name, s.command)
}

// ---- registrations (called from host functions) ---------------------------------

plane_register_tool :: proc(k: ^Kernel, h: Plugin_Handle, spec: json.Value, fn_ref: u32) -> string {
	p := plane(k)
	context.allocator = runtime.heap_allocator()
	name := obj_str(spec, "name")
	if name == "" do return "tool name is required"
	for c in transmute([]u8)name {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok do return fmt.tprintf("invalid tool name %q (use [A-Za-z0-9_-])", name)
	}
	if r := resolve_tool(k, name); r.kind != .Unknown {
		return fmt.tprintf("tool %q is already registered", name)
	}
	schema, has := obj_get(spec, "input_schema")
	schema_s := has ? to_json(schema, context.temp_allocator) : `{"type":"object","properties":{}}`
	append(&p.registries.tools, Tool_Entry{
		owner       = h,
		name        = strings.clone(name),
		description = strings.clone(obj_str(spec, "description")),
		schema      = strings.clone(schema_s),
		deferred    = obj_bool(spec, "deferred"),
		fn_ref      = fn_ref,
	})
	return ""
}

plane_register_hook :: proc(k: ^Kernel, h: Plugin_Handle, hook: string, fn_ref: u32) -> string {
	p := plane(k)
	known := false
	for kh in KNOWN_HOOKS do if kh == hook do known = true
	if !known do return fmt.tprintf("unknown hook %q (known: %s)", hook, strings.join(KNOWN_HOOKS, ", ", context.temp_allocator))
	append(&p.registries.hooks, Hook_Entry{owner = h, hook = strings.clone(hook, runtime.heap_allocator()), fn_ref = fn_ref})
	return ""
}

plane_register_prompt :: proc(k: ^Kernel, h: Plugin_Handle, id, text: string) {
	p := plane(k)
	context.allocator = runtime.heap_allocator()
	for &e in p.registries.prompts {
		if e.owner == h && e.id == id {
			e.text = strings.clone(text)
			return
		}
	}
	append(&p.registries.prompts, Prompt_Entry{owner = h, id = strings.clone(id), text = strings.clone(text)})
}

// ---- hook chains --------------------------------------------------------------
// Each hook receives the current payload and may return a partial object that
// is shallow-merged into it (or undefined for no change). Chains run hooks in
// registration order, asynchronously, through the normal pump.

@(private)
Chain :: struct {
	k:       ^Kernel,
	hooks:   [dynamic]Hook_Entry,
	idx:     int,
	payload: json.Object,
	cont:    Cont,
	alloc:   runtime.Allocator,
}

has_hooks :: proc(k: ^Kernel, hook: string) -> bool {
	p := plane(k)
	if p == nil do return false
	for h in p.registries.hooks do if h.hook == hook do return true
	return false
}

chain_start :: proc(k: ^Kernel, hook: string, payload: json.Object, cont: Cont) {
	p := plane(k)
	ch := new(Chain)
	ch^ = Chain{k = k, payload = payload, cont = cont, alloc = context.allocator}
	ch.hooks = make([dynamic]Hook_Entry)
	for h in p.registries.hooks do if h.hook == hook do append(&ch.hooks, h)
	chain_step(ch)
}

@(private)
chain_step :: proc(ch: ^Chain) {
	p := plane(ch.k)
	if ch.idx >= len(ch.hooks) {
		complete(ch.k, ch.cont, {true, to_json(json.Value(ch.payload), context.temp_allocator)})
		return
	}
	h := ch.hooks[ch.idx]
	ch.idx += 1
	p.plugins.vtable.invoke(p.plugins.impl, h.owner, h.fn_ref, to_json(json.Value(ch.payload), context.temp_allocator), Cont{chain_got, ch})
}

@(private)
chain_got :: proc(user: rawptr, r: Result) {
	ch := (^Chain)(user)
	context.allocator = ch.alloc
	if !r.ok {
		complete(ch.k, ch.cont, {false, r.json})
		return
	}
	if r.json != "" {
		if v, ok := parse_json(r.json); ok {
			if patch, is_obj := v.(json.Object); is_obj {
				for key, val in patch do ch.payload[key] = val
			}
		}
	}
	chain_step(ch)
}

// before_model: synchronous from the loop's point of view (the loop is not
// inside JS here, so pumping is safe).
plane_transform_messages :: proc(k: ^Kernel, sid: string, msgs: json.Array) -> json.Array {
	if !has_hooks(k, "before_model") do return msgs
	payload := make(json.Object)
	payload["session_id"] = json.String(sid)
	payload["messages"] = msgs
	Sync_Result :: struct {
		done: bool,
		r:    Result,
	}
	sr := new(Sync_Result)
	chain_start(k, "before_model", payload, Cont{proc(user: rawptr, r: Result) {
		s := (^Sync_Result)(user)
		s.r = Result{r.ok, strings.clone(r.json)}
		s.done = true
	}, sr})
	if !pump_until(k, &sr.done) {
		emit(k, Update{kind = .Notice, session_id = sid, text = "before_model hooks stalled; using the unmodified context"})
		return msgs
	}
	if !sr.r.ok {
		emit(k, Update{kind = .Notice, session_id = sid, text = fmt.tprintf("before_model hook failed (%s); using the unmodified context", first_line(sr.r.json, 200))})
		return msgs
	}
	v, _ := parse_json(sr.r.json)
	if arr, ok := obj_get(v, "messages"); ok {
		if a, is_arr := arr.(json.Array); is_arr && len(a) > 0 do return a
	}
	return msgs
}

// before_tool: async; can deny ({deny: "reason"}) or rewrite input. The
// capability gate still runs on the rewritten input: plugins can only make a
// call stricter, never bypass enforcement.
plane_before_tool :: proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, input: json.Value, cont: Cont) -> bool {
	if !has_hooks(k, "before_tool") do return false
	payload := make(json.Object, runtime.heap_allocator())
	payload["name"] = json.String(strings.clone(name, runtime.heap_allocator()))
	payload["input"] = json.clone_value(input, runtime.heap_allocator())
	payload["origin"] = json.String(dc.origin == .Loop ? "loop" : dc.origin == .Codemode ? "codemode" : "plugin")
	context.allocator = runtime.heap_allocator()
	chain_start(k, "before_tool", payload, cont)
	return true
}

// ---- tool surface ------------------------------------------------------------

META_TOOLS_SCHEMA :: `[
{"name":"tool_search","description":"Find more tools (plugin and MCP tools are not loaded up front). Returns matching tools; they become callable on your next turn.","input_schema":{"type":"object","properties":{"query":{"type":"string","description":"keywords, e.g. 'github issues' or 'database query'"},"limit":{"type":"integer"}},"required":["query"]}},
{"name":"codemode","description":"Run async JavaScript in an isolated sandbox (no fs/net; 64 MB, 60 s). Call tools with await tools.read({path}), tools.bash({command}), tools.call(name, input); each returns the result text or throws. console.log output and the return value come back to you. Use it to chain many calls, loop, or filter large outputs in one step.","input_schema":{"type":"object","properties":{"code":{"type":"string","description":"body of an async function"}},"required":["code"]}}
]`

plane_extra_tools :: proc(k: ^Kernel, path: []Event, tools: ^json.Array) {
	p := plane(k)
	meta, _ := parse_json(META_TOOLS_SCHEMA)
	for t in meta.(json.Array) do append(tools, t)
	activated := make(map[string]bool, context.temp_allocator)
	for ev in path {
		if ev.kind != "tools_activated" do continue
		v, _ := parse_json(ev.payload, context.temp_allocator)
		for n in obj_arr(v, "names") {
			if s, ok := n.(json.String); ok do activated[s] = true
		}
	}
	// Deterministic order (the tool list is the very front of the cached
	// prefix): always-on plugin tools by name, then tools activated by
	// tool_search by name, marked `_deferred` so adapters that support
	// mid-conversation tool additions can keep tools[] frozen.
	base := make([dynamic]^Tool_Entry, context.temp_allocator)
	for &t in p.registries.tools do if !t.deferred do append(&base, &t)
	slice.sort_by(base[:], proc(a, b: ^Tool_Entry) -> bool { return a.name < b.name })
	for t in base do append(tools, tool_json(t.name, t.description, t.schema))

	names := make([dynamic]string, context.temp_allocator)
	for name in activated do append(&names, name)
	slice.sort(names[:])
	for name in names {
		def: json.Value
		found := false
		for t in p.registries.tools {
			if t.name == name && t.deferred {
				def = tool_json(t.name, t.description, t.schema)
				found = true
				break
			}
		}
		if !found {
			if row, ok := mcp_lookup(&p.mcp, k, name); ok {
				def = tool_json(name, row.description, row.schema)
				found = true
			}
		}
		if !found do continue
		o := def.(json.Object)
		o["_deferred"] = json.Boolean(true)
		append(tools, o)
	}
}

tool_json :: proc(name, description, schema: string) -> json.Value {
	o := make(json.Object)
	o["name"] = json.String(strings.clone(name))
	o["description"] = json.String(strings.clone(description))
	s, ok := parse_json(schema)
	if !ok || s == nil {
		s, _ = parse_json(`{"type":"object","properties":{}}`)
	}
	o["input_schema"] = s
	return o
}

plane_extra_prompt :: proc(k: ^Kernel, b: ^strings.Builder) {
	p := plane(k)
	for e in p.registries.prompts {
		fmt.sbprintf(b, "\n\n%s", e.text)
	}
}

plane_resolve :: proc(k: ^Kernel, name: string) -> (Resolved_Tool, bool) {
	p := plane(k)
	for t, i in p.registries.tools {
		if t.name == name do return {kind = .Plugin, class = .Plugin, name = name, plugin_tool = i, taint = true}, true
	}
	if server, tool, ok := mcp_split_name(name); ok {
		if _, known := mcp_server(&p.mcp, server); known {
			return {kind = .Mcp, class = .Remote, name = name, mcp_server = server, mcp_tool = tool, taint = true}, true
		}
	}
	return {}, false
}

plane_start_tool :: proc(k: ^Kernel, dc: Dispatch_Ctx, tool: Resolved_Tool, input: json.Value, cont: Cont) {
	p := plane(k)
	switch tool.kind {
	case .Plugin:
		t := p.registries.tools[tool.plugin_tool]
		pt := new(Plugin_Tool_Call, runtime.heap_allocator())
		pt^ = Plugin_Tool_Call{k = k, cont = cont}
		p.plugins.vtable.invoke(p.plugins.impl, t.owner, t.fn_ref, to_json(input, context.temp_allocator), Cont{plugin_tool_done, pt})
	case .Mcp:
		mcp_call(&p.mcp, k, tool.mcp_server, tool.mcp_tool, input, cont)
	case .Meta:
		switch tool.name {
		case "codemode":    codemode_start(k, dc, input, cont)
		case "tool_search": tool_search_start(k, dc, input, cont)
		}
	case .Core, .Unknown:
		complete(k, cont, {false, "not an extension tool"})
	}
}

@(private)
Plugin_Tool_Call :: struct {
	k:    ^Kernel,
	cont: Cont,
}

// Normalises a plugin handler's return value: string | {content, is_error} | any.
@(private)
plugin_tool_done :: proc(user: rawptr, r: Result) {
	pt := (^Plugin_Tool_Call)(user)
	defer free(pt, runtime.heap_allocator())
	if !r.ok {
		pt.cont.fn(pt.cont.user, {false, fmt.tprintf("plugin tool threw: %s", r.json)})
		return
	}
	v, ok := parse_json(r.json, context.temp_allocator)
	if !ok {
		pt.cont.fn(pt.cont.user, {true, r.json})
		return
	}
	#partial switch x in v {
	case json.String:
		pt.cont.fn(pt.cont.user, {true, x})
		return
	case json.Object:
		if c, has := x["content"]; has {
			s, is_s := c.(json.String)
			pt.cont.fn(pt.cont.user, {!obj_bool(v, "is_error"), is_s ? s : to_json(c, context.temp_allocator)})
			return
		}
	}
	pt.cont.fn(pt.cont.user, {true, r.json})
}

// ---- pump integration ---------------------------------------------------------

plane_pump :: proc(k: ^Kernel) {
	p := plane(k)
	for drain_jobs(p.qjs) {}
	codemode_check_deadlines(k)
	reap_graveyard(p.qjs)
}

// Records which plugin versions shaped a session's turns (replay attribution).
plane_announce :: proc(k: ^Kernel, sid: string) {
	p := plane(k)
	if p == nil || p.announced[sid] || len(p.infos) == 0 do return
	p.announced[strings.clone(sid, runtime.heap_allocator())] = true
	event_append(&k.store, sid, "plugin_load", plugins_json(p))
}

// ---- Codemode ----------------------------------------------------------------

codemode_start :: proc(k: ^Kernel, dc: Dispatch_Ctx, input: json.Value, cont: Cont) {
	p := plane(k)
	code := obj_str(input, "code")
	if strings.trim_space(code) == "" {
		complete(k, cont, {false, "code is required"})
		return
	}
	inst, err := instance_new(k, .Codemode, "codemode", k.cfg.codemode_mem_mb)
	if err != "" {
		complete(k, cont, {false, err})
		return
	}
	inst.sid = strings.clone(dc.sid, runtime.heap_allocator())
	inst.cm_cont = cont
	inst.deadline = time.tick_now()._nsec + i64(k.cfg.codemode_ms) * 1_000_000
	append(&p.qjs.isolates, inst)

	src := fmt.tprintf("(async () => {{\n%s\n}})()", code)
	csrc := strings.clone_to_cstring(src, context.temp_allocator)
	v := qjs.JS_Eval(inst.ctx, csrc, c.size_t(len(src)), "<codemode>", qjs.EVAL_TYPE_GLOBAL)
	if qjs.is_exception(v) {
		codemode_finish(inst, {false, take_exception(inst, context.temp_allocator)})
		return
	}
	await_js(inst, v, Cont{codemode_settled, inst})
}

@(private)
codemode_settled :: proc(user: rawptr, r: Result) {
	codemode_finish((^Instance)(user), r)
}

@(private)
codemode_finish :: proc(inst: ^Instance, r: Result) {
	if inst.cm_settled do return
	inst.cm_settled = true
	inst.dead = true
	k := inst.k
	p := plane(k)
	b := strings.builder_make(context.temp_allocator)
	logs := strings.to_string(inst.logs)
	if logs != "" {
		strings.write_string(&b, logs)
	}
	if r.ok {
		if r.json != "" {
			if logs != "" do strings.write_string(&b, "\n")
			fmt.sbprintf(&b, "→ %s", r.json)
		} else if logs == "" {
			strings.write_string(&b, "(no output: use console.log or return a value)")
		}
	} else {
		if logs != "" do strings.write_string(&b, "\n")
		fmt.sbprintf(&b, "error: %s", r.json)
	}
	fmt.sbprintf(&b, "\n[codemode: %d tool call%s, peak heap %d KiB]", inst.cm_calls, inst.cm_calls == 1 ? "" : "s", inst.mem_peak / 1024)
	for x, i in p.qjs.isolates {
		if x == inst {
			unordered_remove(&p.qjs.isolates, i)
			break
		}
	}
	append(&p.qjs.graveyard, inst)
	cont := inst.cm_cont
	cont.fn(cont.user, {r.ok, strings.to_string(b)})
}

codemode_check_deadlines :: proc(k: ^Kernel) {
	p := plane(k)
	now := time.tick_now()._nsec
	for i := len(p.qjs.isolates) - 1; i >= 0; i -= 1 {
		inst := p.qjs.isolates[i]
		if inst.deadline != 0 && now > inst.deadline && !inst.cm_settled {
			codemode_finish(inst, {false, fmt.tprintf("timed out after %d ms (wall clock, including awaited tool calls)", k.cfg.codemode_ms)})
		}
	}
}

// ---- tool_search -------------------------------------------------------------

@(private)
Search_State :: struct {
	k:     ^Kernel,
	sid:   string,
	query: string,
	limit: int,
	cont:  Cont,
	alloc: runtime.Allocator,
}

tool_search_start :: proc(k: ^Kernel, dc: Dispatch_Ctx, input: json.Value, cont: Cont) {
	p := plane(k)
	st := new(Search_State, runtime.heap_allocator())
	st^ = Search_State{
		k     = k,
		sid   = strings.clone(dc.sid, runtime.heap_allocator()),
		query = strings.clone(obj_str(input, "query"), runtime.heap_allocator()),
		limit = clamp(int(obj_int(input, "limit", 8)), 1, 25),
		cont  = cont,
		alloc = runtime.heap_allocator(),
	}
	// Servers without a cached catalog are connected (on worker threads)
	// before searching; everything else is answered from SQLite.
	mcp_ensure_catalogs(&p.mcp, k, Cont{tool_search_run, st})
}

@(private)
Search_Hit :: struct {
	name, description: string,
	score:             int,
}

@(private)
tool_search_run :: proc(user: rawptr, r: Result) {
	st := (^Search_State)(user)
	defer free(st, runtime.heap_allocator())
	k := st.k
	p := plane(k)
	terms := strings.fields(strings.to_lower(st.query, context.temp_allocator), context.temp_allocator)
	hits := make([dynamic]Search_Hit, context.temp_allocator)
	score :: proc(terms: []string, name, desc: string) -> int {
		n := strings.to_lower(name, context.temp_allocator)
		d := strings.to_lower(desc, context.temp_allocator)
		s := 0
		for t in terms {
			if strings.contains(n, t) do s += 3
			if strings.contains(d, t) do s += 1
		}
		return s
	}
	for t in p.registries.tools {
		if !t.deferred do continue
		if sc := score(terms[:], t.name, t.description); sc > 0 || len(terms) == 0 {
			append(&hits, Search_Hit{t.name, t.description, sc})
		}
	}
	for row in mcp_all_rows(&p.mcp, k) {
		full := fmt.tprintf("mcp__%s__%s", row.server, row.name)
		if sc := score(terms[:], full, row.description); sc > 0 || len(terms) == 0 {
			append(&hits, Search_Hit{full, row.description, sc})
		}
	}
	slice.sort_by(hits[:], proc(a, b: Search_Hit) -> bool { return a.score > b.score || (a.score == b.score && a.name < b.name) })
	if len(hits) > st.limit do resize(&hits, st.limit)

	b := strings.builder_make(context.temp_allocator)
	if !r.ok && r.json != "" {
		fmt.sbprintf(&b, "note: %s\n", r.json)
	}
	if len(hits) == 0 {
		strings.write_string(&b, "No matching tools. Built-in tools (read, write, edit, bash, codemode) are always available.")
		st.cont.fn(st.cont.user, {true, strings.to_string(b)})
		return
	}
	names := strings.builder_make(context.temp_allocator)
	strings.write_string(&names, `{"names":[`)
	for h, i in hits {
		fmt.sbprintf(&b, "- %s: %s\n", h.name, first_line(h.description, 160))
		if i > 0 do strings.write_byte(&names, ',')
		strings.write_string(&names, json_quote(h.name, context.temp_allocator))
	}
	strings.write_string(&names, "]}")
	strings.write_string(&b, "These tools are now loaded and callable on your next turn.")
	if st.sid != "" {
		event_append(&k.store, st.sid, "tools_activated", strings.to_string(names))
	}
	st.cont.fn(st.cont.user, {true, strings.to_string(b)})
}
