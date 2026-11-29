package harness

// The Kernel: one struct that owns all I/O, state and enforcement. The CLI,
// the JSON-RPC (ACP) server, the HTTP daemon and the C-ABI library all drive
// this same engine.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import curl "vendor:curl"

Update_Kind :: enum {
	Text,
	Thinking,
	Tool_Call,
	Tool_Result,
	Notice,
	Error,
	Turn_End,
}

// A client-facing delta. Clients subscribe with kernel_subscribe.
Update :: struct {
	kind:       Update_Kind,
	session_id: string,
	text:       string,
	tool_id:    string,
	tool_name:  string,
	is_error:   bool,
}

Sink :: struct {
	fn:   proc(user: rawptr, u: Update),
	user: rawptr,
	id:   int,
}

Asker :: struct {
	fn:   proc(user: rawptr, sid, tool, summary: string) -> Ask_Answer,
	user: rawptr,
}

Kernel :: struct {
	cfg:          Config,
	store:        Store,
	secrets:      Secret_Set,
	catalog:      Catalog,
	model:        Model_Info, // the model the loop talks to (kernel_set_model)
	cred:         Credential, // cached credential for cred_for
	cred_for:     string,
	mock:         ^Mock_Provider,
	replay:       ^Replay_State, // set by `oi replay`: model + tool results come from a recording
	self_exe:     string,
	child_env:    []string, // scrubbed environment for shell / MCP children
	cancel:       bool,     // atomic: Ctrl-C, ACP session/cancel
	current_sid:  string,   // session of the running turn
	always_allow: map[string]struct{},
	asker:        Asker,

	sinks_mu:     sync.Mutex,
	sinks:        [dynamic]Sink,
	next_sink:    int,

	// event loop
	queue:        Completion_Queue,
	inflight:     int,
	pump_hook:    proc(k: ^Kernel),
	// Called while a turn waits on the model stream or on tools, so an
	// interactive client on this thread can read keys and redraw. It must not
	// call back into the kernel.
	tick_hook:    proc(k: ^Kernel),
	pending_js:   proc(k: ^Kernel) -> bool,

	// Extension seams filled in by the QuickJS plane (plugins.odin). The
	// native core works without them.
	meta_enabled:       bool,
	resolve_ext:        proc(k: ^Kernel, name: string) -> (Resolved_Tool, bool),
	start_ext:          proc(k: ^Kernel, dc: Dispatch_Ctx, tool: Resolved_Tool, input: Json_Value, cont: Cont),
	before_tool:        proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, input: Json_Value, cont: Cont) -> bool,
	transform_messages: proc(k: ^Kernel, sid: string, msgs: Json_Array) -> Json_Array,
	extra_prompt:       proc(k: ^Kernel, b: ^strings.Builder),
	extra_tools:        proc(k: ^Kernel, path: []Event, tools: ^Json_Array),
	plane:              rawptr, // ^Plane
}

kernel_open :: proc(cfg: Config) -> (k: ^Kernel, err: string) {
	k = new(Kernel)
	k.cfg = cfg
	// Long-lived containers must never pick up a per-step arena allocator on
	// their first append: give them the heap explicitly.
	heap := runtime.heap_allocator()
	k.queue.items = make([dynamic]Completion, heap)
	k.always_allow = make(map[string]struct{}, heap)
	k.sinks = make([dynamic]Sink, heap)
	k.secrets.items = make([dynamic]Secret, heap)
	if cfg.db_path != ":memory:" {
		os.make_directory_all(filepath.dir(cfg.db_path))
	}
	k.store, err = store_open(cfg.db_path)
	if err != "" do return nil, err

	secrets_from_env(&k.secrets)
	k.child_env = scrubbed_env()
	// The sandbox helper is this binary re-executed as `oi __sandbox`.
	// Embedders (libharness) point OI_SANDBOX_HELPER at an oi binary.
	if helper := os.get_env("OI_SANDBOX_HELPER", context.allocator); helper != "" {
		k.self_exe = helper
	} else if exe, e := os.get_executable_path(context.allocator); e == nil && is_oi_binary(exe) {
		k.self_exe = exe
	}
	@(static) curl_ready := false
	if !curl_ready {
		curl.global_init(3)
		curl_ready = true
	}
	catalog_init(&k.catalog)
	catalog_load_cache(&k.catalog)
	apply_base_url_env(&k.catalog)
	if cfg.providers != nil {
		if e := catalog_apply_config(&k.catalog, cfg.providers); e != "" do return nil, e
	}
	if cfg.provider == "mock" {
		if cfg.mock_script == "" do return nil, "provider=mock needs OI_MOCK_SCRIPT"
		k.mock, err = mock_load(cfg.mock_script)
		if err != "" do return nil, err
	}
	if e := kernel_set_model(k, cfg.model); e != "" {
		if k.mock == nil do return nil, e
		k.model = Model_Info{provider = "mock", id = "mock", api = .Anthropic_Messages, reasoning = true, max_output = 64000}
	}
	return k, ""
}

// Only an oi executable understands `__sandbox`; a host program embedding
// libharness must not be re-executed with it.
is_oi_binary :: proc(path: string) -> bool {
	base := filepath.base(path)
	return base == "oi" || strings.has_prefix(base, "oi-") || strings.has_prefix(base, "oi.")
}

// SDK-style base URL overrides (ANTHROPIC_BASE_URL is given without /v1).
apply_base_url_env :: proc(cat: ^Catalog) {
	set :: proc(cat: ^Catalog, pid, env, suffix: string) {
		v := os.get_env(env, context.temp_allocator)
		if v == "" do return
		url := strings.trim_right(v, "/")
		if suffix != "" && !strings.has_suffix(url, suffix) do url = strings.concatenate({url, suffix}, context.temp_allocator)
		p := catalog_provider(cat, pid)
		p.base_url = strings.clone(url, runtime.heap_allocator())
		for id, &m in p.models {
			_ = id
			m.base_url = p.base_url
		}
	}
	set(cat, "anthropic", "ANTHROPIC_BASE_URL", "/v1")
	set(cat, "openai", "OPENAI_BASE_URL", "")
	set(cat, "google", "GOOGLE_GEMINI_BASE_URL", "")
}

// Switches the model the loop talks to. Unknown refs trigger a one-time
// refresh of the models.dev registry (unless OI_OFFLINE is set).
kernel_set_model :: proc(k: ^Kernel, ref: string) -> string {
	m, ok := catalog_resolve(&k.catalog, ref)
	if !ok && !k.catalog.loaded && os.get_env("OI_OFFLINE", context.temp_allocator) == "" {
		if e := catalog_refresh(k); e == "" {
			m, ok = catalog_resolve(&k.catalog, ref)
		}
	}
	if !ok do return fmt.aprintf("unknown model %q (try `oi models`, or use provider/model)", ref)
	if m.api == .Unsupported do return fmt.aprintf("%s uses an API oi does not speak yet", ref)
	k.model = m
	k.cfg.model = model_ref(m, runtime.heap_allocator()) // (may have been a literal: never freed)
	return ""
}

// The model that produced the last assistant turn on a session's branch.
session_last_model :: proc(k: ^Kernel, sid: string) -> string {
	info, ok := session_get(&k.store, sid)
	if !ok do return ""
	path := event_path(&k.store, info.head, context.temp_allocator)
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i].kind != "assistant" do continue
		v, _ := parse_json(path[i].payload, context.temp_allocator)
		src := obj_str(v, "src")
		if bar := strings.index_byte(src, '|'); bar >= 0 do return strings.clone(src[bar + 1:])
		return ""
	}
	return ""
}

kernel_close :: proc(k: ^Kernel) {
	if k.plane != nil {
		plane_shutdown(k)
	}
	store_close(&k.store)
	free(k)
}

kernel_subscribe :: proc(k: ^Kernel, fn: proc(user: rawptr, u: Update), user: rawptr) -> int {
	sync.mutex_lock(&k.sinks_mu)
	defer sync.mutex_unlock(&k.sinks_mu)
	k.next_sink += 1
	append(&k.sinks, Sink{fn, user, k.next_sink})
	return k.next_sink
}

kernel_unsubscribe :: proc(k: ^Kernel, id: int) {
	sync.mutex_lock(&k.sinks_mu)
	defer sync.mutex_unlock(&k.sinks_mu)
	for s, i in k.sinks {
		if s.id == id {
			ordered_remove(&k.sinks, i)
			return
		}
	}
}

emit :: proc(k: ^Kernel, u: Update) {
	sync.mutex_lock(&k.sinks_mu)
	defer sync.mutex_unlock(&k.sinks_mu)
	for s in k.sinks {
		s.fn(s.user, u)
	}
}

kernel_cancel :: proc(k: ^Kernel) {
	sync.atomic_store(&k.cancel, true)
}

kernel_new_session :: proc(k: ^Kernel) -> (string, string) {
	return session_create(&k.store, k.cfg.cwd)
}
