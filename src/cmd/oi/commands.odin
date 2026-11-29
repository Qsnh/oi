package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:slice"
import "core:time"
import h "../../harness"
import qjs "../../qjs"
import sq "../../sqlite"

cmd_sessions :: proc(k: ^h.Kernel) -> int {
	list := h.session_list(&k.store, 30)
	if len(list) == 0 {
		fmt.eprintln("no sessions yet")
		return 0
	}
	for s in list {
		t := time.unix(0, s.created_ns)
		buf: [32]u8
		fmt.printfln("%s  %s  %4d events  %-40s  %s", s.id, time.to_string_yyyy_mm_dd(t, buf[:]), s.n_events, h.first_line(s.title, 40), s.cwd)
	}
	return 0
}

resolve_session :: proc(k: ^h.Kernel, arg: string) -> (string, bool) {
	if arg != "" {
		info, ok := h.session_get(&k.store, arg)
		return info.id, ok
	}
	list := h.session_list(&k.store, 1)
	if len(list) == 0 do return "", false
	return list[0].id, true
}

cmd_log :: proc(k: ^h.Kernel, rest: []string, session: string) -> int {
	arg := session
	if len(rest) > 0 do arg = rest[0]
	sid, ok := resolve_session(k, arg)
	if !ok {
		fmt.eprintln("oi: no such session")
		return 1
	}
	b := strings.builder_make()
	if e := h.render_tree(k, sid, &b); e != "" {
		fmt.eprintln("oi:", e)
		return 1
	}
	fmt.print(strings.to_string(b))
	return 0
}

cmd_rewind :: proc(k: ^h.Kernel, rest: []string, session: string) -> int {
	if len(rest) < 1 {
		fmt.eprintln("usage: oi rewind <event-id> [-s session]")
		return 2
	}
	ev, ok := h.event_get(&k.store, rest[0])
	if !ok {
		fmt.eprintfln("oi: no event %s", rest[0])
		return 1
	}
	if session != "" {
		info, _ := h.session_get(&k.store, session)
		if info.id != ev.session_id {
			fmt.eprintln("oi: that event belongs to another session")
			return 1
		}
	}
	if e := h.session_set_head(&k.store, ev.session_id, ev.id); e != "" {
		fmt.eprintln("oi:", e)
		return 1
	}
	fmt.printfln("session %s head → %s (%s)", ev.session_id, h.short_id(ev.id), ev.kind)
	return 0
}

cmd_checkpoint :: proc(k: ^h.Kernel, rest: []string) -> int {
	if len(rest) < 2 {
		fmt.eprintln("usage: oi checkpoint export <session> [file] | oi checkpoint import <file>")
		return 2
	}
	switch rest[0] {
	case "export":
		sid, ok := resolve_session(k, rest[1])
		if !ok {
			fmt.eprintln("oi: no such session")
			return 1
		}
		data, err := h.checkpoint_export(k, sid)
		if err != "" {
			fmt.eprintln("oi:", err)
			return 1
		}
		if len(rest) >= 3 {
			if e := os.write_entire_file(rest[2], transmute([]u8)data); e != nil {
				fmt.eprintln("oi: write failed:", e)
				return 1
			}
			fmt.eprintfln("exported %s → %s (%d bytes)", sid, rest[2], len(data))
		} else {
			fmt.print(data)
		}
	case "import":
		data, e := os.read_entire_file(rest[1], context.allocator)
		if e != nil {
			fmt.eprintln("oi: read failed:", e)
			return 1
		}
		sid, err := h.checkpoint_import(k, string(data), k.cfg.cwd)
		if err != "" {
			fmt.eprintln("oi:", err)
			return 1
		}
		fmt.printfln("imported %s — resume with: oi -s %s", sid, sid)
	case:
		fmt.eprintln("usage: oi checkpoint export|import ...")
		return 2
	}
	return 0
}

cmd_doctor :: proc(k: ^h.Kernel) -> int {
	fmt.printfln("oi          %s", VERSION)
	fmt.printfln("binary      %s", k.self_exe)
	fmt.printfln("quickjs-ng  %s", qjs.JS_GetVersion())
	fmt.printfln("sqlite      %s", sq.sqlite3_libversion())
	fmt.printfln("store       %s", k.cfg.db_path)
	fmt.printfln("sandbox     %s (mode %v, network %s)", h.sandbox_describe(), k.cfg.sandbox, k.cfg.network ? "on" : "off")
	fmt.printfln("permission  %v", k.cfg.mode)
	m := k.model
	fmt.printfln("model       %s · %s · effort %s", k.cfg.model, h.WIRE_API_NAMES[m.api], h.model_effort(m, k.cfg.effort) if m.reasoning else "n/a")
	fmt.printfln("endpoint    %s", m.base_url)
	if c, e := h.credential_resolve(k, m, context.temp_allocator); e == "" {
		fmt.printfln("credential  %s", c.source)
	} else {
		fmt.printfln("credential  missing: %s", e)
	}
	age, cached := h.catalog_cache_age()
	n := 0
	for _, p in k.catalog.providers do n += len(p.models)
	fmt.printfln("catalog     %d models in %d providers (%s)", n, len(k.catalog.providers), cached ? fmt.tprintf("models.dev cache, %v old", age) : "built-in only; `oi models --refresh` for models.dev")
	fmt.printf("keys found ")
	any_key := false
	for pid in ([]string{"anthropic", "openai", "google", "opencode", "openrouter", "xai", "groq", "deepseek", "mistral"}) {
		p, ok := k.catalog.providers[pid]
		if !ok do continue
		for e in p.env {
			if os.get_env(e, context.temp_allocator) != "" {
				fmt.printf(" %s(%s)", pid, e)
				any_key = true
				break
			}
		}
	}
	fmt.println(any_key ? "" : " none in env")
	fmt.printfln("secrets     %d value(s) tracked for redaction", len(k.secrets.items))
	h.doctor_plane(k)
	return 0
}

cmd_secret :: proc(rest: []string) -> int {
	if len(rest) != 2 || rest[0] != "set" {
		fmt.eprintln("usage: oi secret set <name>   (value is read from stdin)")
		return 2
	}
	data, err := os.read_entire_file(os.stdin, context.allocator)
	if err != nil {
		fmt.eprintln("oi: could not read stdin")
		return 1
	}
	v := strings.trim_right(string(data), "\r\n")
	if v == "" {
		fmt.eprintln("oi: empty secret")
		return 1
	}
	if !h.keychain_set(rest[1], v) {
		fmt.eprintln("oi: keychain write failed (is secret-tool / security available?)")
		return 1
	}
	fmt.eprintfln("stored %s in the OS keychain (service oi)", rest[1])
	return 0
}

cmd_serve :: proc(k: ^h.Kernel, rest: []string) -> int {
	port := 4096
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == "--port" && i + 1 < len(rest) {
			port, _ = strconv.parse_int(rest[i + 1])
			i += 1
		}
	}
	if e := h.plane_start(k); e != "" {
		fmt.eprintln("oi:", e)
		return 1
	}
	return h.http_serve(k, port)
}

cmd_replay :: proc(k: ^h.Kernel, rest: []string) -> int {
	if len(rest) < 1 {
		fmt.eprintln("usage: oi replay <session> [--plugin a.js ...] [--vs b.js ...]")
		return 2
	}
	sid, ok := resolve_session(k, rest[0])
	if !ok {
		fmt.eprintln("oi: no such session")
		return 1
	}
	a := make([dynamic]string)
	b := make([dynamic]string)
	has_vs := false
	for i := 1; i < len(rest); i += 1 {
		switch rest[i] {
		case "--plugin":
			if i + 1 < len(rest) do append(&a, rest[i + 1])
			i += 1
		case "--vs":
			has_vs = true
			if i + 1 < len(rest) do append(&b, rest[i + 1])
			i += 1
		}
	}
	return h.replay_main(k, sid, a[:], b[:], has_vs)
}

cmd_models :: proc(k: ^h.Kernel, rest: []string) -> int {
	query := ""
	refresh, all := false, false
	for a in rest {
		switch a {
		case "--refresh": refresh = true
		case "--all":     all = true
		case:             query = strings.to_lower(a)
		}
	}
	if refresh || (!k.catalog.loaded && query != "") {
		if e := h.catalog_refresh(k); e != "" {
			fmt.eprintfln("oi: could not refresh the model registry: %s", e)
			if refresh do return 1
		} else if refresh {
			fmt.eprintfln("refreshed from models.dev → %s", h.catalog_cache_path(context.temp_allocator))
		}
	}
	rows := model_rows(k, query, all, h.keychain_accounts(context.temp_allocator)[:])
	if len(rows) == 0 {
		fmt.eprintln("no models match (providers with a key in the environment are shown by default; --all for everything)")
		return 1
	}
	fmt.printfln("%-46s %-20s %8s %8s %16s  %s", "MODEL", "API", "CONTEXT", "MAX OUT", "$/MTok in/out", "")
	for r in rows {
		cost := r.m.cost.input > 0 || r.m.cost.output > 0 ? fmt.tprintf("%.2f/%.2f", r.m.cost.input, r.m.cost.output) : "-"
		flags := strings.concatenate({r.m.reasoning ? "reasoning " : "", r.m.images ? "images " : "", r.cred ? "" : "(no key)", r.ref == k.cfg.model ? " ← current" : ""}, context.temp_allocator)
		fmt.printfln("%-46s %-20s %8s %8s %16s  %s", r.ref, h.WIRE_API_NAMES[r.m.api], human_tokens(i64(r.m.context_window)), human_tokens(i64(r.m.max_output)), cost, flags)
	}
	if !all && query == "" do fmt.eprintln("\x1b[2m(showing providers with credentials; `oi models <query>` searches everything, --all lists all)\x1b[0m")
	return 0
}

Model_Row :: struct {
	ref:  string,
	m:    h.Model_Info,
	cred: bool,
}

// Catalog models matching `query`, first-party providers first. With no query
// and !all, only providers with a credential (and the current one) are listed.
model_rows :: proc(k: ^h.Kernel, query: string, all: bool, keyed: []string) -> [dynamic]Model_Row {
	rows := make([dynamic]Model_Row)
	for pid, p in k.catalog.providers {
		has_cred := provider_status(p, keyed).connected
		for id, m in p.models {
			ref := fmt.tprintf("%s/%s", pid, id)
			if query != "" {
				if !strings.contains(strings.to_lower(ref, context.temp_allocator), query) && !strings.contains(strings.to_lower(m.name, context.temp_allocator), query) do continue
			} else if !all && !has_cred && pid != k.model.provider {
				continue
			}
			if m.api == .Unsupported do continue
			append(&rows, Model_Row{ref, m, has_cred})
		}
	}
	slice.sort_by(rows[:], proc(a, b: Model_Row) -> bool {
		ra, rb := provider_rank(a.m.provider), provider_rank(b.m.provider)
		if ra != rb do return ra < rb
		return a.ref < b.ref
	})
	return rows
}

// First-party providers and the main gateways first, then everything else.
provider_rank :: proc(pid: string) -> int {
	switch pid {
	case "anthropic": return 0
	case "openai":    return 1
	case "google":    return 2
	case "opencode":  return 3
	case "openrouter": return 4
	case "xai", "mistral", "deepseek", "groq": return 5
	case "ollama", "lmstudio": return 6
	}
	return 10
}

Provider_Status :: struct {
	connected: bool,
	how:       string, // where the credential comes from, or why none is needed
}

// How a provider authenticates right now, in credential_resolve's order.
// `keyed` lists keychain accounts (keychain_accounts); on macOS it is empty,
// so keychain keys show up only once checked by name.
provider_status :: proc(p: ^h.Provider_Info, keyed: []string) -> Provider_Status {
	if p.api_key.env != "" {
		if os.get_env(p.api_key.env, context.temp_allocator) != "" do return {true, p.api_key.env}
		return {false, fmt.tprintf("config expects $%s", p.api_key.env)}
	}
	if p.api_key.keychain != "" && slice.contains(keyed, p.api_key.keychain) do return {true, "keychain"}
	if p.id == "anthropic" && os.get_env("ANTHROPIC_AUTH_TOKEN", context.temp_allocator) != "" do return {true, "ANTHROPIC_AUTH_TOKEN"}
	for e in p.env do if os.get_env(e, context.temp_allocator) != "" do return {true, e}
	if slice.contains(keyed, p.id) do return {true, "keychain"}
	if p.id != "opencode" && h.is_local_url(p.base_url) do return {true, "local, no key needed"}
	if p.id == "opencode" do return {false, "free models work without a key"}
	return {}
}
