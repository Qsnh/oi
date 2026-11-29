package harness

// quickjs-ng implementation of the Plugin_Runtime vtable, plus the
// Promise bridge shared with Codemode isolates.
//
// Every isolate (a plugin, or one Codemode call) is its own JSRuntime whose
// allocator is bound to a byte ceiling enforced here, before QuickJS sees
// OOM; and whose interrupt handler checks a wall-clock deadline and the
// kernel-wide cancel flag. Guest JS has no syscalls: everything goes through
// three host functions (__host_sync, __host_call, __host_register).

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import qjs "../qjs"

Plugin_Handle :: distinct u32

Instance_Kind :: enum {
	Plugin,
	Codemode,
}

Instance :: struct {
	k:          ^Kernel,
	kind:       Instance_Kind,
	handle:     Plugin_Handle,
	name:       string,
	rt:         ^qjs.Runtime,
	ctx:        ^qjs.Context,
	mem_used:   int,
	mem_peak:   int,
	mem_cap:    int,
	deadline:   i64, // monotonic ns; 0 = none
	dead:       bool,
	freed:      bool,
	pending:    int, // continuations that will settle into this isolate
	fns:        [dynamic]qjs.Value, // fn_ref -> retained JS function
	logs:       strings.Builder,
	sid:        string,
	// Codemode only
	cm_cont:    Cont,
	cm_settled: bool,
	cm_calls:   int,
}

Qjs_Impl :: struct {
	k:         ^Kernel,
	plugins:   map[Plugin_Handle]^Instance,
	isolates:  [dynamic]^Instance, // live Codemode isolates
	graveyard: [dynamic]^Instance,
}

QJS_VTABLE := Plugin_Runtime_VTable{
	load      = qjs_load,
	invoke    = qjs_invoke,
	unload    = qjs_unload,
	interrupt = qjs_interrupt,
	mem_used  = qjs_mem_used,
}

PLUGIN_SLICE_MS :: 30_000 // max synchronous run time of one plugin entry

// ---- bounded allocator -----------------------------------------------------------

@(private)
HDR :: 16

@(private)
qa_malloc :: proc "c" (opaque: rawptr, n: c.size_t) -> rawptr {
	inst := (^Instance)(opaque)
	if inst.mem_used + int(n) > inst.mem_cap {
		return nil // QuickJS turns this into a catchable "out of memory"
	}
	p := ([^]u8)(libc.malloc(n + HDR))
	if p == nil do return nil
	(^c.size_t)(p)^ = n
	inst.mem_used += int(n)
	if inst.mem_used > inst.mem_peak do inst.mem_peak = inst.mem_used
	return p[HDR:]
}

@(private)
qa_calloc :: proc "c" (opaque: rawptr, count, size: c.size_t) -> rawptr {
	n := count * size
	p := qa_malloc(opaque, n)
	if p != nil do libc.memset(p, 0, n)
	return p
}

@(private)
qa_free :: proc "c" (opaque: rawptr, ptr: rawptr) {
	if ptr == nil do return
	inst := (^Instance)(opaque)
	base := ([^]u8)(ptr)[-HDR:]
	inst.mem_used -= int((^c.size_t)(base)^)
	libc.free(base)
}

@(private)
qa_realloc :: proc "c" (opaque: rawptr, ptr: rawptr, n: c.size_t) -> rawptr {
	if ptr == nil do return qa_malloc(opaque, n)
	inst := (^Instance)(opaque)
	if n == 0 {
		qa_free(opaque, ptr)
		return nil
	}
	base := ([^]u8)(ptr)[-HDR:]
	old := int((^c.size_t)(base)^)
	if inst.mem_used - old + int(n) > inst.mem_cap do return nil
	q := ([^]u8)(libc.realloc(base, n + HDR))
	if q == nil do return nil
	(^c.size_t)(q)^ = n
	inst.mem_used += int(n) - old
	if inst.mem_used > inst.mem_peak do inst.mem_peak = inst.mem_used
	return q[HDR:]
}

@(private)
qa_usable :: proc "c" (ptr: rawptr) -> c.size_t {
	if ptr == nil do return 0
	return (^c.size_t)(([^]u8)(ptr)[-HDR:])^
}

@(private)
QA_FUNCS := qjs.Malloc_Functions{qa_calloc, qa_malloc, qa_free, qa_realloc, qa_usable}

@(private)
qa_interrupt :: proc "c" (rt: ^qjs.Runtime, opaque: rawptr) -> c.int {
	inst := (^Instance)(opaque)
	if sync.atomic_load(&inst.k.cancel) do return 1
	if inst.deadline != 0 && time.tick_now()._nsec > inst.deadline do return 1
	return 0
}

// ---- isolate lifecycle ------------------------------------------------------------

instance_new :: proc(k: ^Kernel, kind: Instance_Kind, name: string, mem_cap_mb: int) -> (^Instance, string) {
	inst := new(Instance, runtime.heap_allocator())
	inst.k = k
	inst.kind = kind
	inst.name = strings.clone(name, runtime.heap_allocator())
	inst.mem_cap = mem_cap_mb * 1024 * 1024
	inst.logs = strings.builder_make(runtime.heap_allocator())
	inst.fns = make([dynamic]qjs.Value, runtime.heap_allocator())
	inst.rt = qjs.JS_NewRuntime2(&QA_FUNCS, inst)
	if inst.rt == nil do return nil, "JS_NewRuntime2 failed (memory cap too small?)"
	qjs.JS_SetMaxStackSize(inst.rt, 1024 * 1024)
	qjs.JS_SetInterruptHandler(inst.rt, qa_interrupt, inst)
	inst.ctx = qjs.JS_NewContext(inst.rt)
	if inst.ctx == nil {
		qjs.JS_FreeRuntime(inst.rt)
		return nil, "JS_NewContext failed"
	}
	qjs.JS_SetContextOpaque(inst.ctx, inst)

	g := qjs.JS_GetGlobalObject(inst.ctx)
	qjs.JS_SetPropertyStr(inst.ctx, g, "__host_sync", qjs.JS_NewCClosure(inst.ctx, host_sync, "__host_sync", nil, 2, 0, inst))
	qjs.JS_SetPropertyStr(inst.ctx, g, "__host_call", qjs.JS_NewCClosure(inst.ctx, host_call, "__host_call", nil, 2, 0, inst))
	if kind == .Plugin {
		qjs.JS_SetPropertyStr(inst.ctx, g, "__host_register", qjs.JS_NewCClosure(inst.ctx, host_register, "__host_register", nil, 3, 0, inst))
	}
	qjs.JS_FreeValue(inst.ctx, g)

	prelude := kind == .Plugin ? PLUGIN_PRELUDE : CODEMODE_PRELUDE
	if err := eval_script(inst, prelude, "<prelude>"); err != "" {
		instance_free(inst)
		return nil, fmt.aprintf("prelude: %s", err)
	}
	return inst, ""
}

// Frees the JSContext and JSRuntime. Every retained value is released
// first, so a clean plugin leaves exactly 0 bytes behind.
instance_free :: proc(inst: ^Instance) {
	if inst.freed do return
	inst.freed = true
	for f in inst.fns do qjs.JS_FreeValue(inst.ctx, f)
	clear(&inst.fns)
	qjs.JS_FreeContext(inst.ctx)
	qjs.JS_FreeRuntime(inst.rt)
	// Bytes still charged to the isolate after JS_FreeRuntime: 0 unless the
	// engine leaked. Surfaced by /plugins and the unit tests.
	g_last_free_leak = inst.mem_used
}

g_last_free_leak: int

instance_destroy :: proc(inst: ^Instance) {
	instance_free(inst)
	delete(inst.fns)
	strings.builder_destroy(&inst.logs)
	delete(inst.name, runtime.heap_allocator())
	free(inst, runtime.heap_allocator())
}

// Evaluates a classic script synchronously; returns the exception text.
eval_script :: proc(inst: ^Instance, src: string, filename: string) -> string {
	csrc := strings.clone_to_cstring(src, context.temp_allocator)
	cname := strings.clone_to_cstring(filename, context.temp_allocator)
	with_slice(inst)
	v := qjs.JS_Eval(inst.ctx, csrc, c.size_t(len(src)), cname, qjs.EVAL_TYPE_GLOBAL)
	end_slice(inst)
	if qjs.is_exception(v) {
		return take_exception(inst)
	}
	qjs.JS_FreeValue(inst.ctx, v)
	return ""
}

@(private)
with_slice :: proc(inst: ^Instance) {
	if inst.kind == .Plugin {
		inst.deadline = time.tick_now()._nsec + PLUGIN_SLICE_MS * 1_000_000
	}
}

@(private)
end_slice :: proc(inst: ^Instance) {
	if inst.kind == .Plugin do inst.deadline = 0
}

take_exception :: proc(inst: ^Instance, allocator := context.allocator) -> string {
	e := qjs.JS_GetException(inst.ctx)
	defer qjs.JS_FreeValue(inst.ctx, e)
	return error_text(inst, e, allocator)
}

error_text :: proc(inst: ^Instance, e: qjs.Value, allocator := context.allocator) -> string {
	msg, _ := qjs.to_string(inst.ctx, e, allocator)
	if msg == "InternalError: interrupted" {
		if sync.atomic_load(&inst.k.cancel) do return strings.clone("cancelled", allocator)
		return strings.clone("interrupted: deadline exceeded", allocator)
	}
	if qjs.is_object(e) {
		st := qjs.JS_GetPropertyStr(inst.ctx, e, "stack")
		defer qjs.JS_FreeValue(inst.ctx, st)
		if qjs.is_string(st) {
			s, _ := qjs.to_string(inst.ctx, st, context.temp_allocator)
			s = strings.trim_space(s)
			if s != "" do return fmt.aprintf("%s\n%s", msg, s, allocator = allocator)
		}
	}
	return msg
}

// JSON.stringify(v); "" for undefined / functions.
stringify :: proc(inst: ^Instance, v: qjs.Value, allocator := context.allocator) -> string {
	if qjs.is_undefined(v) do return ""
	s := qjs.JS_JSONStringify(inst.ctx, v, qjs.UNDEFINED, qjs.UNDEFINED)
	defer qjs.JS_FreeValue(inst.ctx, s)
	if qjs.is_exception(s) {
		err := take_exception(inst, context.temp_allocator)
		return fmt.aprintf(`{{"error":%s}}`, json_quote(err, context.temp_allocator), allocator = allocator)
	}
	if qjs.is_undefined(s) do return ""
	out, _ := qjs.to_string(inst.ctx, s, allocator)
	return out
}

parse_into :: proc(inst: ^Instance, json_text: string) -> qjs.Value {
	if json_text == "" do return qjs.UNDEFINED
	buf := strings.clone_to_cstring(json_text, context.temp_allocator)
	v := qjs.JS_ParseJSON(inst.ctx, ([^]u8)(buf), c.size_t(len(json_text)), "<host>")
	if qjs.is_exception(v) {
		qjs.JS_FreeValue(inst.ctx, qjs.JS_GetException(inst.ctx))
		return qjs.new_string(inst.ctx, json_text)
	}
	return v
}

// ---- Promise bridge -------------------------------------------------------------

@(private)
Js_Resolver :: struct {
	inst:    ^Instance,
	resolve: qjs.Value,
	reject:  qjs.Value,
}

// A fresh Promise plus the continuation that settles it.
js_promise :: proc(inst: ^Instance) -> (qjs.Value, Cont) {
	funcs: [2]qjs.Value
	p := qjs.JS_NewPromiseCapability(inst.ctx, &funcs)
	r := new(Js_Resolver, runtime.heap_allocator())
	r^ = Js_Resolver{inst, funcs[0], funcs[1]}
	inst.pending += 1
	return p, Cont{resolver_done, r}
}

@(private)
resolver_done :: proc(user: rawptr, res: Result) {
	r := (^Js_Resolver)(user)
	inst := r.inst
	defer free(r, runtime.heap_allocator())
	inst.pending -= 1
	if inst.freed do return
	ctx := inst.ctx
	defer {
		qjs.JS_FreeValue(ctx, r.resolve)
		qjs.JS_FreeValue(ctx, r.reject)
	}
	if inst.dead do return
	arg: qjs.Value
	fn: qjs.Value
	if res.ok {
		arg = parse_into(inst, res.json)
		fn = r.resolve
	} else {
		arg = qjs.JS_NewError(ctx)
		qjs.JS_SetPropertyStr(ctx, arg, "message", qjs.new_string(ctx, res.json))
		fn = r.reject
	}
	ret := qjs.JS_Call(ctx, fn, qjs.UNDEFINED, 1, &arg)
	qjs.JS_FreeValue(ctx, ret)
	qjs.JS_FreeValue(ctx, arg)
}

@(private)
Await_State :: struct {
	inst: ^Instance,
	cont: Cont,
}

// Settles `cont` with v's eventual value (JSON) or rejection (message).
// Takes ownership of v.
await_js :: proc(inst: ^Instance, v: qjs.Value, cont: Cont) {
	ctx := inst.ctx
	if !qjs.JS_IsPromise(v) {
		s := stringify(inst, v, context.temp_allocator)
		qjs.JS_FreeValue(ctx, v)
		complete(inst.k, cont, {true, s})
		return
	}
	st := new(Await_State, runtime.heap_allocator())
	st^ = Await_State{inst, cont}
	inst.pending += 1
	on_ok := qjs.JS_NewCClosure(ctx, await_settle, "onFulfilled", nil, 1, 0, st)
	on_err := qjs.JS_NewCClosure(ctx, await_settle, "onRejected", nil, 1, 1, st)
	p2 := qjs.JS_PromiseThen(ctx, v, on_ok, on_err)
	qjs.JS_FreeValue(ctx, p2)
	qjs.JS_FreeValue(ctx, on_ok)
	qjs.JS_FreeValue(ctx, on_err)
	qjs.JS_FreeValue(ctx, v)
}

@(private)
await_settle :: proc "c" (ctx: ^qjs.Context, this_val: qjs.Value, argc: c.int, argv: [^]qjs.Value, magic: c.int, opaque: rawptr) -> qjs.Value {
	context = runtime.default_context()
	st := (^Await_State)(opaque)
	inst := st.inst
	v := argc > 0 ? argv[0] : qjs.UNDEFINED
	if magic == 0 {
		complete(inst.k, st.cont, {true, stringify(inst, v, context.temp_allocator)})
	} else {
		complete(inst.k, st.cont, {false, error_text(inst, v, context.temp_allocator)})
	}
	inst.pending -= 1
	free(st, runtime.heap_allocator())
	return qjs.UNDEFINED
}

// Drains microtasks of every live isolate. Returns true if any job ran.
drain_jobs :: proc(impl: ^Qjs_Impl) -> bool {
	ran := false
	drain_one :: proc(inst: ^Instance, ran: ^bool) {
		if inst.freed do return
		with_slice(inst)
		defer end_slice(inst)
		for {
			pctx: ^qjs.Context
			r := qjs.JS_ExecutePendingJob(inst.rt, &pctx)
			if r == 0 do break
			ran^ = true
			if r < 0 {
				err := take_exception(inst, context.temp_allocator)
				emit(inst.k, Update{kind = .Notice, text = fmt.tprintf("%s: unhandled error in job: %s", inst.name, first_line(err, 300))})
			}
		}
	}
	for _, inst in impl.plugins do drain_one(inst, &ran)
	for inst in impl.isolates do drain_one(inst, &ran)
	return ran
}

// True while JS can still make progress on its own: queued microtasks, or a
// live Codemode isolate whose deadline will eventually settle it.
jobs_pending :: proc(impl: ^Qjs_Impl) -> bool {
	for inst in impl.isolates {
		if !inst.cm_settled do return true
	}
	for _, inst in impl.plugins {
		if !inst.freed && qjs.JS_IsJobPending(inst.rt) do return true
	}
	for inst in impl.isolates {
		if !inst.freed && qjs.JS_IsJobPending(inst.rt) do return true
	}
	return false
}

// ---- host functions ------------------------------------------------------------

@(private)
arg_string :: proc(ctx: ^qjs.Context, argc: c.int, argv: [^]qjs.Value, i: int) -> string {
	if int(argc) <= i do return ""
	s, _ := qjs.to_string(ctx, argv[i], context.temp_allocator)
	return s
}

// __host_sync(op, payload) -> string | undefined
@(private)
host_sync :: proc "c" (ctx: ^qjs.Context, this_val: qjs.Value, argc: c.int, argv: [^]qjs.Value, magic: c.int, opaque: rawptr) -> qjs.Value {
	context = runtime.default_context()
	inst := (^Instance)(opaque)
	op := arg_string(ctx, argc, argv, 0)
	payload := arg_string(ctx, argc, argv, 1)
	switch op {
	case "log":
		if inst.kind == .Codemode {
			if strings.builder_len(inst.logs) < MAX_TOOL_OUTPUT {
				strings.write_string(&inst.logs, payload)
				strings.write_byte(&inst.logs, '\n')
			}
		} else {
			emit(inst.k, Update{kind = .Notice, text = fmt.tprintf("%s: %s", inst.name, payload)})
		}
		return qjs.UNDEFINED
	case "prompt":
		if inst.kind != .Plugin do break
		v, _ := parse_json(payload, context.temp_allocator)
		plane_register_prompt(inst.k, inst.handle, obj_str(v, "id"), obj_str(v, "text"))
		return qjs.UNDEFINED
	case "config":
		k := inst.k
		return qjs.new_string(ctx, fmt.tprintf(`{{"cwd":%s,"model":%s,"mode":%q,"plugin":%s}}`,
			json_quote(k.cfg.cwd, context.temp_allocator), json_quote(k.cfg.model, context.temp_allocator),
			fmt.tprint(k.cfg.mode), json_quote(inst.name, context.temp_allocator)))
	case "version":
		return qjs.new_string(ctx, "oi/0.1")
	}
	return qjs.throw_error(ctx, fmt.tprintf("unknown host op %q", op))
}

// __host_call(op, payload) -> Promise
@(private)
host_call :: proc "c" (ctx: ^qjs.Context, this_val: qjs.Value, argc: c.int, argv: [^]qjs.Value, magic: c.int, opaque: rawptr) -> qjs.Value {
	context = runtime.default_context()
	inst := (^Instance)(opaque)
	op := arg_string(ctx, argc, argv, 0)
	payload := arg_string(ctx, argc, argv, 1)
	switch op {
	case "tool.call":
		v, ok := parse_json(payload, runtime.heap_allocator())
		if !ok do return qjs.throw_error(ctx, "tool.call: payload must be JSON")
		name := obj_str(v, "name")
		if name == "" do return qjs.throw_error(ctx, "tool.call: name is required")
		if inst.kind == .Codemode && name == "codemode" {
			return qjs.throw_error(ctx, "codemode cannot call itself")
		}
		input, has := obj_get(v, "input")
		if !has do input = make(Json_Object, runtime.heap_allocator())
		if inst.kind == .Codemode do inst.cm_calls += 1
		p, cont := js_promise(inst)
		sid := inst.sid if inst.sid != "" else inst.k.current_sid
		origin := inst.kind == .Codemode ? Dispatch_Origin.Codemode : Dispatch_Origin.Plugin
		// Dispatch on the next pump tick, never re-entrantly inside JS.
		defer_start_tool(inst.k, Dispatch_Ctx{sid = strings.clone(sid, runtime.heap_allocator()), origin = origin}, strings.clone(name, runtime.heap_allocator()), input, cont)
		return p
	}
	return qjs.throw_error(ctx, fmt.tprintf("unknown host op %q", op))
}

// __host_register(kind, specJSON, fn)
@(private)
host_register :: proc "c" (ctx: ^qjs.Context, this_val: qjs.Value, argc: c.int, argv: [^]qjs.Value, magic: c.int, opaque: rawptr) -> qjs.Value {
	context = runtime.default_context()
	inst := (^Instance)(opaque)
	kind := arg_string(ctx, argc, argv, 0)
	spec := arg_string(ctx, argc, argv, 1)
	if argc < 3 || !qjs.JS_IsFunction(ctx, argv[2]) {
		return qjs.throw_error(ctx, "register: a function is required")
	}
	fn_ref := u32(len(inst.fns))
	append(&inst.fns, qjs.JS_DupValue(ctx, argv[2]))
	v, ok := parse_json(spec, context.temp_allocator)
	if !ok do return qjs.throw_error(ctx, "register: spec must be JSON")
	err := ""
	switch kind {
	case "tool": err = plane_register_tool(inst.k, inst.handle, v, fn_ref)
	case "hook": err = plane_register_hook(inst.k, inst.handle, obj_str(v, "hook"), fn_ref)
	case:        err = fmt.tprintf("unknown registration kind %q", kind)
	}
	if err != "" do return qjs.throw_error(ctx, err)
	return qjs.UNDEFINED
}

// ---- vtable implementation -------------------------------------------------------

@(private)
qjs_load :: proc(rt: rawptr, handle: Plugin_Handle, name, src: string) -> string {
	impl := (^Qjs_Impl)(rt)
	inst, err := instance_new(impl.k, .Plugin, name, impl.k.cfg.plugin_mem_mb)
	if err != "" do return err
	inst.handle = handle
	impl.plugins[handle] = inst
	if e := eval_script(inst, src, name); e != "" {
		return e
	}
	return ""
}

@(private)
qjs_invoke :: proc(rt: rawptr, handle: Plugin_Handle, fn_ref: u32, payload_json: string, cont: Cont) {
	impl := (^Qjs_Impl)(rt)
	inst, ok := impl.plugins[handle]
	if !ok || inst.freed || int(fn_ref) >= len(inst.fns) {
		complete(impl.k, cont, {false, "plugin is not loaded"})
		return
	}
	arg := parse_into(inst, payload_json)
	with_slice(inst)
	ret := qjs.JS_Call(inst.ctx, inst.fns[fn_ref], qjs.UNDEFINED, 1, &arg)
	end_slice(inst)
	qjs.JS_FreeValue(inst.ctx, arg)
	if qjs.is_exception(ret) {
		complete(impl.k, cont, {false, take_exception(inst, context.temp_allocator)})
		return
	}
	await_js(inst, ret, cont)
}

@(private)
qjs_unload :: proc(rt: rawptr, handle: Plugin_Handle) {
	impl := (^Qjs_Impl)(rt)
	inst, ok := impl.plugins[handle]
	if !ok do return
	delete_key(&impl.plugins, handle)
	inst.dead = true
	if inst.pending == 0 {
		instance_destroy(inst)
	} else {
		append(&impl.graveyard, inst) // freed once in-flight host calls settle
	}
}

@(private)
qjs_interrupt :: proc(rt: rawptr, handle: Plugin_Handle) {
	impl := (^Qjs_Impl)(rt)
	if inst, ok := impl.plugins[handle]; ok {
		inst.deadline = 1 // already in the past
	}
}

@(private)
qjs_mem_used :: proc(rt: rawptr, handle: Plugin_Handle) -> (used: int, peak: int, cap: int) {
	impl := (^Qjs_Impl)(rt)
	if inst, ok := impl.plugins[handle]; ok {
		return inst.mem_used, inst.mem_peak, inst.mem_cap
	}
	return
}

reap_graveyard :: proc(impl: ^Qjs_Impl) {
	for i := len(impl.graveyard) - 1; i >= 0; i -= 1 {
		inst := impl.graveyard[i]
		if inst.pending <= 0 {
			instance_destroy(inst)
			unordered_remove(&impl.graveyard, i)
		}
	}
}

// ---- preludes ----------------------------------------------------------------

PLUGIN_PRELUDE :: `(function (sync, call, register) {
  "use strict";
  const fmt = (a) => a.map((x) => {
    if (typeof x === "string") return x;
    try { return JSON.stringify(x); } catch { return String(x); }
  }).join(" ");
  const log = (...a) => sync("log", fmt(a));
  globalThis.console = Object.freeze({ log, info: log, warn: log, error: log, debug: log });
  globalThis.oi = Object.freeze({
    version: sync("version", ""),
    config: JSON.parse(sync("config", "")),
    log,
    // Every registration is tagged with this plugin's handle in the kernel and
    // swept when the plugin is unloaded or reloaded.
    registerTool(spec, handler) {
      if (!spec || typeof spec.name !== "string") throw new TypeError("registerTool: spec.name is required");
      register("tool", JSON.stringify(spec), handler);
    },
    on(hook, fn) { register("hook", JSON.stringify({ hook }), fn); },
    registerPrompt(id, text) { sync("prompt", JSON.stringify({ id: String(id), text: String(text) })); },
    tools: Object.freeze({
      // -> Promise<{content: string, is_error: boolean}>; gated like any other call
      call: (name, input) => call("tool.call", JSON.stringify({ name, input: input ?? {} })),
    }),
  });
})(__host_sync, __host_call, __host_register);
delete globalThis.__host_sync; delete globalThis.__host_call; delete globalThis.__host_register;
`

CODEMODE_PRELUDE :: `(function (sync, call) {
  "use strict";
  const fmt = (a) => a.map((x) => {
    if (typeof x === "string") return x;
    try { return JSON.stringify(x, null, 2); } catch { return String(x); }
  }).join(" ");
  const log = (...a) => sync("log", fmt(a));
  globalThis.console = Object.freeze({ log, info: log, warn: log, error: log, debug: log });
  globalThis.print = log;
  const invoke = async (name, input) => {
    const r = await call("tool.call", JSON.stringify({ name: String(name), input: input ?? {} }));
    if (r.is_error) { const e = new Error(r.content); e.toolResult = r; throw e; }
    return r.content;
  };
  // tools.read({path}), tools.bash({command}), tools["mcp__srv__x"]({...}), tools.call(name, input)
  globalThis.tools = new Proxy(Object.create(null), {
    get: (_, name) => name === "call" ? invoke : (typeof name === "string" && name !== "then" ? (input) => invoke(name, input) : undefined),
  });
})(__host_sync, __host_call);
delete globalThis.__host_sync; delete globalThis.__host_call;
`
