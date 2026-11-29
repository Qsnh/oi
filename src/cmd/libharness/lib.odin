// libharness: the oi kernel as a C-ABI shared library (see include/oi.h).
// Build: make lib  ->  build/libharness.so
package libharness

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:strings"
import h "../../harness"

Kernel_Handle :: struct {
	k:   ^h.Kernel,
	ctx: runtime.Context,
}

Event_Cb :: proc "c" (user: rawptr, kind: c.int, session_id: cstring, text: cstring, tool_name: cstring, is_error: c.int)

@(private)
cstr :: proc(s: string) -> cstring {
	p := ([^]u8)(libc.malloc(c.size_t(len(s) + 1)))
	if p == nil do return nil
	copy(p[:len(s)], s)
	p[len(s)] = 0
	return cstring(p)
}

@(export, link_name = "oi_version")
oi_version :: proc "c" () -> cstring {
	return h.VERSION
}

// options_json: same keys as .oi/config.json (permission_mode, model, effort,
// sandbox, network, write_roots, ...). err receives a malloc'd message.
@(export, link_name = "oi_open")
oi_open :: proc "c" (cwd: cstring, db_path: cstring, options_json: cstring, err: ^cstring) -> rawptr {
	context = runtime.default_context()
	cfg := h.config_default()
	if cwd != nil do cfg.cwd = strings.clone_from_cstring(cwd)
	if e := h.config_load(&cfg); e != "" {
		if err != nil do err^ = cstr(e)
		return nil
	}
	if db_path != nil do cfg.db_path = strings.clone_from_cstring(db_path)
	if options_json != nil {
		v, ok := h.parse_json(string(options_json))
		if !ok {
			if err != nil do err^ = cstr("options_json is not valid JSON")
			return nil
		}
		if e := h.config_apply_json(&cfg, v); e != "" {
			if err != nil do err^ = cstr(e)
			return nil
		}
	}
	k, e := h.kernel_open(cfg)
	if e != "" {
		if err != nil do err^ = cstr(e)
		return nil
	}
	if pe := h.plane_start(k); pe != "" {
		if err != nil do err^ = cstr(pe)
		h.kernel_close(k)
		return nil
	}
	hd := new(Kernel_Handle)
	hd.k = k
	hd.ctx = context
	return hd
}

@(export, link_name = "oi_close")
oi_close :: proc "c" (handle: rawptr) {
	hd := (^Kernel_Handle)(handle)
	if hd == nil do return
	context = hd.ctx
	h.kernel_close(hd.k)
	free(hd)
}

@(export, link_name = "oi_free")
oi_free :: proc "c" (p: rawptr) {
	libc.free(p)
}

@(export, link_name = "oi_session_new")
oi_session_new :: proc "c" (handle: rawptr) -> cstring {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	sid, err := h.kernel_new_session(hd.k)
	if err != "" do return nil
	return cstr(sid)
}

@(private)
Cb_Sink :: struct {
	cb:   Event_Cb,
	user: rawptr,
}

@(private)
cb_sink :: proc(user: rawptr, u: h.Update) {
	s := (^Cb_Sink)(user)
	if s.cb == nil do return
	sid := strings.clone_to_cstring(u.session_id, context.temp_allocator)
	text := strings.clone_to_cstring(u.text, context.temp_allocator)
	tool := strings.clone_to_cstring(u.tool_name, context.temp_allocator)
	s.cb(s.user, c.int(u.kind), sid, text, tool, u.is_error ? 1 : 0)
}

// Runs one turn (blocking). Returns malloc'd JSON {stop_reason, steps, error}.
@(export, link_name = "oi_prompt")
oi_prompt :: proc "c" (handle: rawptr, session_id: cstring, text: cstring, cb: Event_Cb, user: rawptr) -> cstring {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	defer free_all(context.temp_allocator)
	sink := Cb_Sink{cb, user}
	id := h.kernel_subscribe(hd.k, cb_sink, rawptr(&sink)) // unsubscribed before returning
	defer h.kernel_unsubscribe(hd.k, id)
	info, ok := h.session_get(&hd.k.store, string(session_id))
	if !ok do return cstr(`{"stop_reason":"error","steps":0,"error":"no such session"}`)
	res := h.kernel_prompt(hd.k, info.id, string(text))
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"stop_reason":`)
	strings.write_string(&b, h.json_quote(res.stop_reason, context.temp_allocator))
	strings.write_string(&b, `,"steps":`)
	strings.write_int(&b, res.steps)
	strings.write_string(&b, `,"error":`)
	strings.write_string(&b, res.err == "" ? "null" : h.json_quote(res.err, context.temp_allocator))
	strings.write_string(&b, "}")
	return cstr(strings.to_string(b))
}

// Thread-safe: may be called from any thread while oi_prompt runs.
@(export, link_name = "oi_cancel")
oi_cancel :: proc "c" (handle: rawptr) {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	h.kernel_cancel(hd.k)
}

@(export, link_name = "oi_tree")
oi_tree :: proc "c" (handle: rawptr, session_id: cstring) -> cstring {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	b := strings.builder_make(context.temp_allocator)
	defer free_all(context.temp_allocator)
	if e := h.render_tree(hd.k, string(session_id), &b); e != "" do return nil
	return cstr(strings.to_string(b))
}

@(export, link_name = "oi_checkpoint_export")
oi_checkpoint_export :: proc "c" (handle: rawptr, session_id: cstring) -> cstring {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	data, err := h.checkpoint_export(hd.k, string(session_id))
	if err != "" do return nil
	return cstr(data)
}

// Returns the imported session id (malloc'd) or NULL.
@(export, link_name = "oi_checkpoint_import")
oi_checkpoint_import :: proc "c" (handle: rawptr, checkpoint_json: cstring) -> cstring {
	hd := (^Kernel_Handle)(handle)
	context = hd.ctx
	sid, err := h.checkpoint_import(hd.k, string(checkpoint_json))
	if err != "" do return nil
	return cstr(sid)
}
