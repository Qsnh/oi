package harness

// Portable checkpoints: the whole session tree as one self-describing JSON
// document. Credentials never enter the event log (tool output is redacted at
// the gate), and export re-applies redaction to be safe, so a session paused
// on a laptop can be resumed on a remote sandbox with its own keychain.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

CHECKPOINT_FORMAT :: "oi-checkpoint"

checkpoint_export :: proc(k: ^Kernel, sid: string) -> (string, string) {
	info, ok := session_get(&k.store, sid)
	if !ok do return "", fmt.aprintf("no session %s", sid)
	events := event_all(&k.store, info.id)
	b := strings.builder_make()
	fmt.sbprintf(&b, `{{"format":%q,"version":1,"session":{{"id":%s,"cwd":%s,"head":%s,"title":%s,"created_ns":%d}},"events":[`,
		CHECKPOINT_FORMAT, json_quote(info.id), json_quote(info.cwd), json_quote(info.head), json_quote(info.title), info.created_ns)
	for ev, i in events {
		if i > 0 do strings.write_byte(&b, ',')
		payload := redact(&k.secrets, ev.payload)
		if _, pok := parse_json(payload, context.temp_allocator); !pok do payload = "{}"
		fmt.sbprintf(&b, "\n{{\"id\":%s,\"parent_id\":%s,\"ts_ns\":%d,\"kind\":%s,\"plugin_id\":%s,\"tokens_in\":%d,\"tokens_out\":%d,\"tainted\":%v,\"payload\":%s}}",
			json_quote(ev.id), json_quote(ev.parent_id), ev.ts_ns, json_quote(ev.kind), json_quote(ev.plugin_id), ev.tokens_in, ev.tokens_out, ev.tainted, payload)
	}
	strings.write_string(&b, "\n]}\n")
	return strings.to_string(b), ""
}

// Imports a checkpoint; returns the session id. The session keeps its id so
// that exporting again from the new host round-trips.
checkpoint_import :: proc(k: ^Kernel, data: string, cwd_override := "") -> (string, string) {
	v, ok := parse_json(data)
	if !ok || obj_str(v, "format") != CHECKPOINT_FORMAT {
		return "", "not an oi checkpoint"
	}
	s, _ := obj_get(v, "session")
	sid := obj_str(s, "id")
	if sid == "" do return "", "checkpoint has no session id"
	if _, exists := session_get(&k.store, sid); exists {
		if info, _ := session_get(&k.store, sid); info.id == sid {
			return "", fmt.aprintf("session %s already exists in this store", sid)
		}
	}
	cwd := cwd_override if cwd_override != "" else obj_str(s, "cwd")
	if _, err := session_create(&k.store, cwd, sid); err != "" do return "", err
	for e in obj_arr(v, "events") {
		payload, _ := obj_get(e, "payload")
		ev := Event{
			id         = obj_str(e, "id"),
			parent_id  = obj_str(e, "parent_id"),
			session_id = sid,
			ts_ns      = obj_int(e, "ts_ns"),
			kind       = obj_str(e, "kind"),
			plugin_id  = obj_str(e, "plugin_id"),
			tokens_in  = obj_int(e, "tokens_in"),
			tokens_out = obj_int(e, "tokens_out"),
			tainted    = obj_bool(e, "tainted"),
			payload    = to_json(payload),
		}
		if err := event_insert_raw(&k.store, ev); err != "" do return "", err
	}
	session_set_head(&k.store, sid, obj_str(s, "head"))
	session_set_title(&k.store, sid, obj_str(s, "title"))
	return sid, ""
}

// ---- tree rendering ---------------------------------------------------------------

event_summary :: proc(ev: Event, max := 90) -> string {
	v, _ := parse_json(ev.payload, context.temp_allocator)
	switch ev.kind {
	case "user", "steer":
		return first_line(obj_str(v, "text"), max)
	case "assistant":
		b := strings.builder_make(context.temp_allocator)
		for blk in obj_arr(v, "content") {
			switch obj_str(blk, "type") {
			case "text":
				if t := strings.trim_space(obj_str(blk, "text")); t != "" && strings.builder_len(b) == 0 {
					strings.write_string(&b, first_line(t, max))
				}
			case "tool_use":
				inp, _ := obj_get(blk, "input")
				fmt.sbprintf(&b, " [%s %s]", obj_str(blk, "name"), first_line(tool_preview(obj_str(blk, "name"), inp), 40))
			}
		}
		return first_line(strings.to_string(b), max)
	case "tool_result":
		return fmt.tprintf("%s%s → %s", obj_str(v, "name"), obj_bool(v, "is_error") ? " (error)" : "", first_line(strip_taint(obj_str(v, "content")), max - 20))
	case "compaction":
		return fmt.tprintf("summary of %d tokens", obj_int(v, "replaced_tokens"))
	case "inner_tool_call":
		return fmt.tprintf("%s via %s", obj_str(v, "name"), obj_str(v, "origin"))
	case "plugin_load", "plugin_unload":
		return obj_str(v, "name")
	}
	return first_line(ev.payload, max)
}

// The random suffix of an event id: unique enough to type, accepted by `oi rewind`.
short_id :: proc(id: string) -> string {
	return id[max(0, len(id) - 8):]
}

strip_taint :: proc(s: string) -> string {
	if strings.has_prefix(s, TAINT_OPEN) {
		if nl := strings.index_byte(s, '\n'); nl >= 0 {
			body := s[nl + 1:]
			return strings.trim_suffix(strings.trim_suffix(body, TAINT_CLOSE), "\n")
		}
	}
	return s
}

render_tree :: proc(k: ^Kernel, sid: string, b: ^strings.Builder) -> string {
	info, ok := session_get(&k.store, sid)
	if !ok do return fmt.aprintf("no session %s", sid)
	events := event_all(&k.store, info.id, context.temp_allocator)
	children := make(map[string][dynamic]int, context.temp_allocator)
	roots := make([dynamic]int, context.temp_allocator)
	for ev, i in events {
		if ev.parent_id == "" {
			append(&roots, i)
		} else {
			list := children[ev.parent_id]
			append(&list, i)
			children[ev.parent_id] = list
		}
	}
	on_head := make(map[string]bool, context.temp_allocator)
	for ev in event_path(&k.store, info.head, context.temp_allocator) do on_head[ev.id] = true

	fmt.sbprintf(b, "session %s  %s\n", info.id, info.title)
	walk :: proc(b: ^strings.Builder, events: []Event, children: map[string][dynamic]int, on_head: map[string]bool, head: string, idx: int, depth: int) {
		cur := idx
		d := depth
		for {
			ev := events[cur]
			marker := on_head[ev.id] ? "●" : "○"
			if ev.id == head do marker = "◉"
			fmt.sbprintf(b, "%s%s %s %-11s %s\n", strings.repeat("  ", d, context.temp_allocator), marker, short_id(ev.id), ev.kind, event_summary(ev))
			kids := children[ev.id]
			if len(kids) == 0 do return
			if len(kids) == 1 {
				cur = kids[0]
				continue
			}
			for kid in kids {
				walk(b, events, children, on_head, head, kid, d + 1)
			}
			return
		}
	}
	for r in roots do walk(b, events[:], children, on_head, info.head, r, 0)
	return ""
}

@(private)
_ :: json.Value
