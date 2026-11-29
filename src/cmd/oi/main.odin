package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import h "../../harness"

VERSION :: h.VERSION

USAGE :: `oi — a single-binary coding agent harness (Odin kernel + quickjs-ng plane)

usage:
  oi [flags]                      interactive session (full-screen terminal UI)
  oi [flags] -p "prompt"          one-shot: run a turn, print the answer, exit
  oi sessions                     list recent sessions
  oi log [session]                show a session's event tree (● on head path, ◉ head)
  oi rewind <event> [-s session]  move the head to an earlier event (next turn branches)
  oi checkpoint export <session> [file]
  oi checkpoint import <file>     restore a session exported elsewhere
  oi replay <session> [--plugin a.js ...] [--vs b.js ...]
                                  re-run a recorded session against other plugins
  oi rpc                          JSON-RPC 2.0 (ACP) agent over stdio
  oi serve [--port N]             local HTTP daemon (OpenAPI 3.1 + SSE)
  oi secret set <name>            store a secret in the OS keychain (reads stdin)
  oi models [query] [--refresh]   list models (built-in + models.dev); --refresh re-downloads
  oi doctor                       report sandbox, runtime and config status
  oi update [--check]             install the latest release (also automatic, daily)

flags:
  -s, --session <id>   resume a session          -c, --continue   resume the latest session
  -y, --yes            auto-approve (permission_mode=auto)
      --read-only      deny writes, shell and MCP
  -m, --model <ref>    provider/model (default anthropic/claude-opus-5-5), e.g.
                       openai/gpt-6.2-sol, google/gemini-pro-latest, opencode/claude-opus-5-5
      --effort <lvl>   low|medium|high|xhigh|max (default high)
      --no-net         deny outbound network to shell / MCP children
      --sandbox <m>    auto|require|off
      --write-root <d> extra writable root (repeatable)
      --plugin <file>  load a plugin (repeatable); --no-plugins disables all
      --db <path>      event store (default ~/.local/share/oi/oi.db)
`

g_kernel: ^h.Kernel
g_need_key: string // set by /provider when a key must be entered
g_busy: bool

Cli :: struct {
	tty:        bool,
	at_bol:     bool,
	in_think:   bool,
	quiet:      bool,
	sink_id:    int,
	last_call:  string, // tool id of the most recent Tool_Call line
	md:         Md,     // Markdown renderer for replies on a terminal
}

main :: proc() {
	console_init()
	args := os.args[1:]
	if len(args) > 0 && args[0] == "__sandbox" {
		os.exit(h.sandbox_main(args[1:]))
	}
	if len(args) > 0 && args[0] == "__update" {
		os.exit(update_main(args[1:]))
	}
	os.exit(run(args))
}

run :: proc(args: []string) -> int {
	cfg := h.config_default()
	if e := h.config_load(&cfg); e != "" {
		fmt.eprintln("oi:", e)
		return 2
	}
	prompt := ""
	session := ""
	cont := false
	model_flag := os.get_env("OI_MODEL", context.temp_allocator) != ""
	cmd := ""
	rest := make([dynamic]string)
	plugins := make([dynamic]string)

	i := 0
	for i < len(args) {
		a := args[i]
		next :: proc(args: []string, i: ^int) -> string {
			if i^ + 1 >= len(args) {
				fmt.eprintfln("oi: %s needs a value", args[i^])
				os.exit(2)
			}
			i^ += 1
			return args[i^]
		}
		switch a {
		case "-h", "--help":
			fmt.print(USAGE)
			return 0
		case "-v", "--version":
			fmt.printfln("oi %s", VERSION)
			return 0
		case "-p", "--print":       prompt = next(args, &i)
		case "-s", "--session":     session = next(args, &i)
		case "-c", "--continue":    cont = true
		case "-y", "--yes":         cfg.mode = .Auto
		case "--read-only":         cfg.mode = .Read_Only
		case "--model", "-m":
			cfg.model = next(args, &i)
			model_flag = true
		case "--effort":            cfg.effort = next(args, &i)
		case "--no-net":            cfg.network = false
		case "--db":                cfg.db_path = next(args, &i)
		case "--write-root":        append(&cfg.write_roots, next(args, &i))
		case "--plugin":            append(&plugins, next(args, &i))
		case "--no-plugins":        cfg.no_plugins = true
		case "--sandbox":
			switch next(args, &i) {
			case "auto":    cfg.sandbox = .Auto
			case "require": cfg.sandbox = .Require
			case "off":     cfg.sandbox = .Off
			case:
				fmt.eprintln("oi: --sandbox must be auto|require|off")
				return 2
			}
		case:
			if cmd == "" && !strings.has_prefix(a, "-") && prompt == "" {
				cmd = a
			} else {
				append(&rest, a)
			}
		}
		i += 1
	}
	for p in plugins do append(&cfg.plugin_dirs, p)

	switch cmd {
	case "", "sessions", "log", "rewind", "checkpoint", "doctor", "secret", "rpc", "serve", "replay", "models", "update":
	case:
		// `oi fix the tests` is a one-shot prompt
		prompt = strings.join(([]string{cmd} if len(rest) == 0 else append_all(cmd, rest[:])), " ")
		cmd = ""
	}

	if cmd == "secret" {
		return cmd_secret(rest[:])
	}
	update_cleanup()
	if cmd == "update" {
		return cmd_update(rest[:])
	}

	k, err := h.kernel_open(cfg)
	if err != "" {
		fmt.eprintln("oi:", err)
		return 1
	}
	defer h.kernel_close(k)
	g_kernel = k

	switch cmd {
	case "sessions":   return cmd_sessions(k)
	case "log":        return cmd_log(k, rest[:], session)
	case "rewind":     return cmd_rewind(k, rest[:], session)
	case "checkpoint": return cmd_checkpoint(k, rest[:])
	case "doctor":     return cmd_doctor(k)
	case "models":     return cmd_models(k, rest[:])
	case "rpc":        return h.rpc_serve(k)
	case "serve":      return cmd_serve(k, rest[:])
	case "replay":     return cmd_replay(k, rest[:])
	}

	cli := new(Cli)
	cli.tty = os.is_tty(os.stdout)
	cli.at_bol = true
	md_init(&cli.md)
	cli.sink_id = h.kernel_subscribe(k, cli_sink, cli)
	if e := h.plane_start(k); e != "" {
		fmt.eprintln("oi:", e)
		return 1
	}
	if os.is_tty(os.stdin) || tty_exists() {
		k.asker = h.Asker{cli_ask, cli}
	}
	install_sigint()

	sid := ""
	if session != "" {
		info, ok := h.session_get(&k.store, session)
		if !ok {
			fmt.eprintfln("oi: no session %s", session)
			return 1
		}
		sid = info.id
	} else if cont {
		for s in h.session_list(&k.store, 50) {
			if s.cwd == k.cfg.cwd {
				sid = s.id
				break
			}
		}
	}
	// a resumed session continues on the model it last used, unless -m was given
	if sid != "" && !model_flag && k.mock == nil {
		if ref := h.session_last_model(k, sid); ref != "" && ref != k.cfg.model {
			if h.kernel_set_model(k, ref) != "" {
				fmt.eprintfln("\x1b[2m[session was on %s, which is no longer available; using %s]\x1b[0m", ref, k.cfg.model)
			}
		}
	}

	if prompt != "" {
		if sid == "" {
			sid, err = h.kernel_new_session(k)
			if err != "" {
				fmt.eprintln("oi:", err)
				return 1
			}
		}
		g_busy = true
		res := h.kernel_prompt(k, sid, prompt)
		g_busy = false
		if !cli.at_bol do fmt.println()
		if res.err != "" {
			fmt.eprintfln("oi: %s", res.err)
			return 1
		}
		fmt.eprintfln("\x1b[2m[%s · session %s · %s · %d step%s%s]\x1b[0m", k.cfg.model, sid, res.stop_reason, res.steps, res.steps == 1 ? "" : "s", usage_suffix(res))
		return 0 if res.stop_reason != "cancelled" else 130
	}
	update_in_background(&k.cfg)
	code := repl(k, cli, sid)
	update_report(&k.cfg)
	return code
}

usage_suffix :: proc(r: h.Turn_Result) -> string {
	if r.tokens_in == 0 && r.tokens_out == 0 do return ""
	s := fmt.tprintf(" · %s in / %s out", human_tokens(r.tokens_in), human_tokens(r.tokens_out))
	if r.cache_read > 0 && r.tokens_in > 0 {
		s = fmt.tprintf("%s · %d%% cached", s, int(f64(r.cache_read) * 100 / f64(r.tokens_in)))
	}
	if r.cost_usd > 0 do s = fmt.tprintf("%s · $%.4f", s, r.cost_usd)
	return s
}

human_tokens :: proc(n: i64) -> string {
	if n >= 1_000_000 do return fmt.tprintf("%.1fM", f64(n) / 1e6)
	if n >= 1000 do return fmt.tprintf("%.1fk", f64(n) / 1e3)
	return fmt.tprint(n)
}

append_all :: proc(first: string, rest: []string) -> []string {
	out := make([dynamic]string)
	append(&out, first)
	for r in rest do append(&out, r)
	return out[:]
}

// Ctrl+C during a turn cancels it; false means the process should exit.
sigint_cancels :: proc "contextless" () -> bool {
	if g_kernel != nil && sync.atomic_load(&g_busy) {
		sync.atomic_store(&g_kernel.cancel, true)
		return true
	}
	return false
}

tty_exists :: proc() -> bool {
	t, ok := tty_open()
	if ok do tty_close(t)
	return ok
}

// ---- REPL ---------------------------------------------------------------------------

repl :: proc(k: ^h.Kernel, cli: ^Cli, sid_in: string) -> int {
	if os.is_tty(os.stdin) && os.is_tty(os.stderr) {
		if code, ok := tui_run(k, cli, sid_in); ok do return code
	}
	// stdin is not a terminal: a plain line loop
	sid := sid_in
	print_banner(k, sid)
	reader: Line_Reader
	for {
		fmt.eprint("\x1b[1;32m› \x1b[0m")
		line, ok := read_line(&reader)
		if !ok {
			fmt.eprintln()
			return 0
		}
		line = strings.trim_space(line)
		if line == "" do continue
		if strings.has_prefix(line, "/") {
			if repl_command(k, &sid, line) do return 0
			if g_need_key != "" {
				fmt.eprintfln("run `oi secret set %s` to store its API key (reads stdin)", g_need_key)
				delete(g_need_key)
				g_need_key = ""
			}
			if g_next_draft != "" {
				delete(g_next_draft)
				g_next_draft = ""
			}
			continue
		}
		if sid == "" {
			s, err := h.kernel_new_session(k)
			if err != "" {
				fmt.eprintln("oi:", err)
				continue
			}
			sid = s
		}
		start := time.tick_now()
		sync.atomic_store(&g_busy, true)
		res := h.kernel_prompt(k, sid, line)
		sync.atomic_store(&g_busy, false)
		if !cli.at_bol {
			fmt.println()
			cli.at_bol = true
		}
		if res.err != "" do fmt.eprintfln("\x1b[31merror: %s\x1b[0m", res.err)
		if res.stop_reason == "cancelled" do fmt.eprintln("\x1b[33m[cancelled]\x1b[0m")
		secs := time.duration_seconds(time.tick_since(start))
		fmt.eprintfln("\x1b[2m%s · %d step%s · %.1fs%s\x1b[0m\n", k.cfg.model, res.steps, res.steps == 1 ? "" : "s", secs, usage_suffix(res))
		free_all(context.temp_allocator)
	}
}

print_banner :: proc(k: ^h.Kernel, sid: string) {
	sandbox := k.cfg.sandbox == .Off ? "off" : h.sandbox_describe()
	fmt.eprintfln("\x1b[1;36m●\x1b[0m \x1b[1moi\x1b[0m %s  \x1b[2m%s · %s · sandbox: %s\x1b[0m", VERSION, k.cfg.model, mode_name(k.cfg.mode), sandbox)
	if sid != "" {
		info, _ := h.session_get(&k.store, sid)
		fmt.eprintfln("  \x1b[2mresumed %s · %d events · %s\x1b[0m", info.id, info.n_events, h.first_line(info.title, 60))
	}
	fmt.eprintln("\x1b[2m/help for commands · Ctrl-C cancels a turn · Ctrl-D exits\x1b[0m")
	fmt.eprintln()
}

HELP_KEYS :: `
  enter              send · alt+enter, ctrl+j, or \ then enter for a newline
  /                  command menu: type to filter, ↑↓ move, tab complete, enter run
  ↑ ↓                move between lines, then through earlier prompts
  pgup pgdn, wheel   scroll the conversation          ctrl+o   full tool output and thinking
  shift+tab          cycle the permission mode: ask → auto → read-only
  ctrl+c             clear the draft · cancel a running turn · twice to exit
  esc esc            clear the draft, or cancel a running turn
  ctrl+d             exit             ctrl+l   redraw             ctrl+z   suspend
  typing during a turn queues the prompt for when it ends`

// Returns true when the REPL should exit.
repl_command :: proc(k: ^h.Kernel, sid: ^string, line: string) -> bool {
	parts := strings.fields(line, context.temp_allocator)
	cmd := find_command(parts[0][1:])
	if cmd == nil {
		fmt.eprintfln("unknown command %s (/help lists them)", parts[0])
		return false
	}
	arg := len(parts) > 1 ? parts[1] : ""
	switch cmd.name {
	case "exit":
		return true
	case "help":
		fmt.eprintln("\x1b[1mcommands\x1b[0m")
		for c in SLASH_COMMANDS {
			name := fmt.tprintf("/%s %s", c.name, c.args)
			fmt.eprintfln("  \x1b[36m%-28s\x1b[0m %s", name, c.desc)
		}
		fmt.eprintfln("\x1b[1mkeys\x1b[0m\x1b[2m%s\x1b[0m", HELP_KEYS)
	case "tree":
		if sid^ == "" {
			fmt.eprintln("no session yet")
			return false
		}
		b := strings.builder_make(context.temp_allocator)
		h.render_tree(k, sid^, &b)
		fmt.eprint(strings.to_string(b))
	case "rewind":
		if arg == "" || sid^ == "" {
			fmt.eprintln("usage: /rewind <event-id>")
			return false
		}
		ev, ok := h.event_get(&k.store, arg)
		if !ok || ev.session_id != sid^ {
			fmt.eprintfln("no event %s in this session", arg)
			return false
		}
		h.session_set_head(&k.store, sid^, ev.id)
		fmt.eprintfln("head → %s (%s). The next message starts a new branch.", h.short_id(ev.id), ev.kind)
	case "new":
		sid^ = ""
		fmt.eprintln("new session")
	case "resume":
		if arg == "" {
			fmt.eprintln("usage: /resume <session>  (type /resume and a space to pick one)")
			return false
		}
		info, ok := h.session_get(&k.store, arg)
		if !ok {
			fmt.eprintfln("no session %s", arg)
			return false
		}
		sid^ = strings.clone(info.id)
		if ref := h.session_last_model(k, info.id); ref != "" && ref != k.cfg.model && k.mock == nil {
			h.kernel_set_model(k, ref)
		}
		fmt.eprintfln("resumed %s · %d events · %s · %s", info.id, info.n_events, h.first_line(info.title, 60), k.cfg.model)
	case "status":
		m := k.model
		fmt.eprintfln("session   %s", sid^ if sid^ != "" else "(new; created by the first message)")
		fmt.eprintfln("model     %s · %s · context %s · max out %s%s", k.cfg.model, h.WIRE_API_NAMES[m.api], human_tokens(i64(m.context_window)), human_tokens(i64(m.max_output)), m.reasoning ? " · reasoning" : "")
		if eff := h.model_effort(m, k.cfg.effort); eff != "" do fmt.eprintfln("effort    %s", eff)
		fmt.eprintfln("mode      %s", mode_name(k.cfg.mode))
		fmt.eprintfln("sandbox   %s%s", k.cfg.sandbox == .Off ? "off" : h.sandbox_describe(), k.cfg.network ? "" : " · no network")
		fmt.eprintfln("cwd       %s", k.cfg.cwd)
	case "provider":
		provider_command(k, arg)
	case "logout":
		id := arg if arg != "" else k.model.provider
		if h.keychain_delete(id) {
			keychain_invalidate()
			k.cred = {}
			fmt.eprintfln("removed the %s key from the OS keychain", id)
		} else {
			fmt.eprintfln("no %s key in the OS keychain (keys from environment variables or config stay)", id)
		}
	case "model":
		if arg == "" {
			m := k.model
			fmt.eprintfln("%s · %s · %s · context %d · max out %d%s", k.cfg.model, h.WIRE_API_NAMES[m.api], m.base_url, m.context_window, m.max_output, m.reasoning ? " · reasoning" : "")
			return false
		}
		if e := h.kernel_set_model(k, arg); e != "" {
			fmt.eprintln(e)
			return false
		}
		fmt.eprintfln("model → %s (%s)%s", k.cfg.model, h.WIRE_API_NAMES[k.model.api], save_setting(k, "model", k.cfg.model))
	case "effort":
		if arg == "" {
			eff := h.model_effort(k.model, k.cfg.effort)
			fmt.eprintfln("effort: %s", eff if eff != "" else "(this model does not reason)")
			return false
		}
		known := false
		for l in EFFORT_LEVELS do if l == arg do known = true
		if !known {
			fmt.eprintln("usage: /effort none|minimal|low|medium|high|xhigh|max")
			return false
		}
		k.cfg.effort = strings.clone(arg)
		eff := h.model_effort(k.model, k.cfg.effort)
		saved := save_setting(k, "effort", arg)
		if eff == "" {
			fmt.eprintfln("effort → %s (%s does not reason; applies when you switch models)%s", arg, k.cfg.model, saved)
		} else if eff != arg {
			fmt.eprintfln("effort → %s (%s accepts %s)%s", arg, k.cfg.model, eff, saved)
		} else {
			fmt.eprintfln("effort → %s%s", eff, saved)
		}
	case "mode":
		if arg == "" {
			fmt.eprintfln("permission mode: %s", mode_name(k.cfg.mode))
			return false
		}
		if m, ok := h.parse_mode(arg); ok {
			k.cfg.mode = m
			fmt.eprintfln("permission mode → %s", mode_name(m))
			return false
		}
		fmt.eprintln("usage: /mode ask|auto|read-only")
	case "tools":
		info, _ := h.session_get(&k.store, sid^)
		path := h.event_path(&k.store, info.head, context.temp_allocator)
		for t in h.active_tools(k, path[:]) {
			fmt.eprintfln("  %-28s %s", h.obj_str(t, "name"), h.first_line(h.obj_str(t, "description"), 70))
		}
	case "plugins":
		h.plane_list_plugins(k)
	case "reload":
		if e := h.plane_reload(k, sid^); e != "" {
			fmt.eprintln("reload failed:", e)
		}
	}
	return false
}

// Writes a setting the user just chose to their config so later runs start
// with it, and returns a note for the confirmation line.
save_setting :: proc(k: ^h.Kernel, key, value: string) -> string {
	path, err := h.config_set(&k.cfg, key, value)
	if err != "" do return fmt.tprintf(" · not saved: %s", err)
	return fmt.tprintf(" · saved to %s", home_path(path))
}

provider_command :: proc(k: ^h.Kernel, id: string) {
	if id == "" {
		p := h.catalog_provider(&k.catalog, k.model.provider)
		st := provider_status(p, keychain_cached())
		fmt.eprintfln("provider: %s · %s", p.id, st.connected ? fmt.tprintf("connected via %s", st.how) : "not connected")
		fmt.eprintln("type /provider and a space to pick another")
		return
	}
	p, ok := k.catalog.providers[id]
	if !ok || p.api == .Unsupported {
		fmt.eprintfln("unknown provider %s (`oi models --refresh` updates the catalog)", id)
		return
	}
	name := p.name if p.name != "" else p.id
	st := provider_status(p, keychain_cached())
	if !st.connected && ODIN_OS == .Darwin {
		if _, found := h.keychain_get(p.id, context.temp_allocator); found do st = {true, "keychain"}
	}
	switch {
	case st.connected:
		fmt.eprintfln("%s is connected via %s", name, st.how)
	case p.api_key.env != "":
		fmt.eprintfln("%s: your config reads the key from $%s; set it and restart oi", name, p.api_key.env)
		return
	case:
		g_need_key = strings.clone(p.id) // the UI asks for the key, then calls provider_save_key
		return
	}
	g_next_draft = fmt.aprintf("/model %s/", p.id) // open the model picker on this provider
}

provider_key_hint :: proc(p: ^h.Provider_Info) -> string {
	hint := fmt.tprintf("stored in the OS keychain as \"%s\"", p.id)
	if len(p.env) > 0 do hint = fmt.tprintf("%s; or set %s instead", hint, strings.join(p.env, " or ", context.temp_allocator))
	if p.id == "opencode" do hint = fmt.tprintf("%s · free models work without one", hint)
	return hint
}

provider_save_key :: proc(k: ^h.Kernel, id, key: string) {
	p := k.catalog.providers[id]
	name := p.name if p.name != "" else p.id
	if !h.keychain_set(id, key) {
		fmt.eprintfln("could not write to the OS keychain (is secret-tool / security installed?)%s", len(p.env) > 0 ? fmt.tprintf("; set %s instead", p.env[0]) : "")
		return
	}
	keychain_invalidate()
	k.cred = {}
	fmt.eprintfln("%s connected · key stored in the OS keychain", name)
	g_next_draft = fmt.aprintf("/model %s/", id)
}

Line_Reader :: struct {
	buf: [dynamic]u8,
	pos: int,
}

read_line :: proc(r: ^Line_Reader) -> (string, bool) {
	for {
		if i := index_nl(r.buf[r.pos:]); i >= 0 {
			line := strings.clone(string(r.buf[r.pos:r.pos + i]), context.temp_allocator)
			r.pos += i + 1
			if r.pos > 4096 {
				remove_range(&r.buf, 0, r.pos)
				r.pos = 0
			}
			return line, true
		}
		chunk: [4096]u8
		n, err := os.read(os.stdin, chunk[:])
		if n <= 0 || err != nil {
			if r.pos < len(r.buf) {
				line := strings.clone(string(r.buf[r.pos:]), context.temp_allocator)
				r.pos = len(r.buf)
				return line, true
			}
			return "", false
		}
		append(&r.buf, ..chunk[:n])
	}
}

index_nl :: proc(b: []u8) -> int {
	for c, i in b {
		if c == '\n' do return i
	}
	return -1
}

// Prints any reply text the Markdown renderer is holding back.
md_flush :: proc(cli: ^Cli) {
	if !cli.tty do return
	out, mid := md_finish(&cli.md)
	if out != "" do fmt.print(out, flush = true)
	if out != "" || mid do cli.at_bol = !mid
}

// ---- rendering ----------------------------------------------------------------------

cli_sink :: proc(user: rawptr, u: h.Update) {
	cli := (^Cli)(user)
	dim := cli.tty ? "\x1b[2m" : ""
	reset := cli.tty ? "\x1b[0m" : ""
	end_think :: proc(cli: ^Cli) {
		md_flush(cli)
		if cli.in_think {
			fmt.eprint("\x1b[0m\n")
			cli.in_think = false
		}
	}
	switch u.kind {
	case .Text:
		if cli.in_think {
			fmt.eprint("\x1b[0m\n")
			cli.in_think = false
		}
		if !cli.tty {
			fmt.print(u.text, flush = true)
			if len(u.text) > 0 do cli.at_bol = u.text[len(u.text) - 1] == '\n'
			return
		}
		fmt.print(md_feed(&cli.md, u.text), flush = true)
		cli.at_bol = !cli.md.col
	case .Thinking:
		if !cli.tty do return
		if !cli.in_think {
			md_flush(cli)
			fmt.eprint("\x1b[2;3m")
			cli.in_think = true
		}
		fmt.eprint(u.text)
	case .Tool_Call:
		end_think(cli)
		if !cli.at_bol {
			fmt.println()
			cli.at_bol = true
		}
		fmt.eprintfln("%s●%s %s%s%s %s%s%s", cli.tty ? "\x1b[36m" : "", reset, cli.tty ? "\x1b[1m" : "", u.tool_name, reset, dim, h.first_line(u.text, 120), reset)
		delete(cli.last_call)
		cli.last_call = strings.clone(u.tool_id)
	case .Tool_Result:
		body := strings.trim_space(h.strip_taint(u.text))
		lines := strings.split_lines(body, context.temp_allocator)
		color := u.is_error ? (cli.tty ? "\x1b[31m" : "") : dim
		if u.tool_id != cli.last_call {
			// output of a parallel call that is not the line right above
			fmt.eprintfln("%s  ⎿ (%s)%s", dim, u.tool_name, reset)
		}
		for l, i in lines {
			if i >= 3 {
				fmt.eprintfln("%s  ⎿ … %d more lines%s", dim, len(lines) - 3, reset)
				break
			}
			fmt.eprintfln("%s  ⎿ %s%s", color, h.first_line(l, 140), reset)
		}
	case .Notice:
		end_think(cli)
		fmt.eprintfln("%s[%s]%s", cli.tty ? "\x1b[33m" : "", u.text, reset)
	case .Error:
		end_think(cli)
		fmt.eprintfln("%serror: %s%s", cli.tty ? "\x1b[31m" : "", u.text, reset)
	case .Turn_End:
		end_think(cli)
	}
}

cli_ask :: proc(user: rawptr, sid, tool, summary: string) -> h.Ask_Answer {
	cli := (^Cli)(user)
	md_flush(cli)
	if cli.in_think {
		fmt.eprint("\x1b[0m\n")
		cli.in_think = false
	}
	tty, tty_ok := tty_open()
	if !tty_ok do return .No
	defer tty_close(tty)
	if !cli.at_bol {
		fmt.println()
		cli.at_bol = true
	}
	if ans, ok := ask_raw(tty, tool, summary); ok do return ans
	tty_write(tty, fmt.tprintf("\x1b[1;33m? allow\x1b[0m %s  \x1b[2m[y]es / [n]o / [a]lways %s\x1b[0m ", summary, tool))
	buf: [64]u8
	n := tty_read(tty, buf[:])
	ans := strings.to_lower(strings.trim_space(string(buf[:max(n, 0)])), context.temp_allocator)
	switch ans {
	case "y", "yes": return .Yes
	case "a", "always": return .Always
	}
	return .No
}
