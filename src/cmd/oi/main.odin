package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import h "../../harness"

VERSION :: "0.1.0"

USAGE :: `oi — a single-binary coding agent harness (Odin kernel + quickjs-ng plane)

usage:
  oi [flags]                      interactive session (scrollback-native REPL)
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
g_busy: bool

Cli :: struct {
	tty:        bool,
	at_bol:     bool,
	in_think:   bool,
	quiet:      bool,
	last_call:  string, // tool id of the most recent Tool_Call line
}

main :: proc() {
	args := os.args[1:]
	if len(args) > 0 && args[0] == "__sandbox" {
		os.exit(h.sandbox_main(args[1:]))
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
	case "", "sessions", "log", "rewind", "checkpoint", "doctor", "secret", "rpc", "serve", "replay", "models":
	case:
		// `oi fix the tests` is a one-shot prompt
		prompt = strings.join(([]string{cmd} if len(rest) == 0 else append_all(cmd, rest[:])), " ")
		cmd = ""
	}

	if cmd == "secret" {
		return cmd_secret(rest[:])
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
	cli.tty = bool(posix.isatty(posix.STDOUT_FILENO))
	cli.at_bol = true
	h.kernel_subscribe(k, cli_sink, cli)
	if e := h.plane_start(k); e != "" {
		fmt.eprintln("oi:", e)
		return 1
	}
	if bool(posix.isatty(posix.STDIN_FILENO)) || os.exists("/dev/tty") {
		k.asker = h.Asker{cli_ask, cli}
	}
	posix.signal(.SIGINT, on_sigint)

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
	return repl(k, cli, sid)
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

on_sigint :: proc "c" (sig: posix.Signal) {
	if g_kernel != nil && sync.atomic_load(&g_busy) {
		sync.atomic_store(&g_kernel.cancel, true)
		return
	}
	posix._exit(130)
}

// ---- REPL ---------------------------------------------------------------------------

repl :: proc(k: ^h.Kernel, cli: ^Cli, sid_in: string) -> int {
	sid := sid_in
	fmt.eprintfln("\x1b[1moi\x1b[0m %s · %s · %v · sandbox: %s", VERSION, k.cfg.model, k.cfg.mode, k.cfg.sandbox == .Off ? "off" : h.sandbox_describe())
	if sid != "" {
		info, _ := h.session_get(&k.store, sid)
		fmt.eprintfln("resumed %s (%d events) — /tree to inspect, /rewind <id> to branch", info.id, info.n_events)
	}
	fmt.eprintln("\x1b[2m/help for commands · Ctrl-C cancels a turn · Ctrl-D exits\x1b[0m")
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
		sync.atomic_store(&g_busy, true)
		res := h.kernel_prompt(k, sid, line)
		sync.atomic_store(&g_busy, false)
		if !cli.at_bol {
			fmt.println()
			cli.at_bol = true
		}
		if res.err != "" do fmt.eprintfln("\x1b[31merror: %s\x1b[0m", res.err)
		if u := usage_suffix(res); u != "" do fmt.eprintfln("\x1b[2m[%s%s]\x1b[0m", k.cfg.model, u)
		if res.stop_reason == "cancelled" do fmt.eprintln("\x1b[33m[cancelled]\x1b[0m")
		free_all(context.temp_allocator)
	}
}

// Returns true when the REPL should exit.
repl_command :: proc(k: ^h.Kernel, sid: ^string, line: string) -> bool {
	parts := strings.fields(line, context.temp_allocator)
	switch parts[0] {
	case "/exit", "/quit":
		return true
	case "/help":
		fmt.eprintln(`/tree              show this session's event tree
/rewind <event>    move the head back; your next message branches from there
/new               start a new session
/session           show the current session id
/tools             list the tools the model can see right now
/plugins           list loaded plugins
/reload            hot-reload all plugins (unload sweeps every effect they registered)
/model [provider/model]  show or switch the model (history is converted per provider)
/mode ask|auto|read-only
/exit`)
	case "/tree":
		if sid^ == "" {
			fmt.eprintln("no session yet")
			return false
		}
		b := strings.builder_make(context.temp_allocator)
		h.render_tree(k, sid^, &b)
		fmt.eprint(strings.to_string(b))
	case "/rewind":
		if len(parts) < 2 || sid^ == "" {
			fmt.eprintln("usage: /rewind <event-id>")
			return false
		}
		ev, ok := h.event_get(&k.store, parts[1])
		if !ok || ev.session_id != sid^ {
			fmt.eprintfln("no event %s in this session", parts[1])
			return false
		}
		h.session_set_head(&k.store, sid^, ev.id)
		fmt.eprintfln("head → %s (%s). The next message starts a new branch.", h.short_id(ev.id), ev.kind)
	case "/new":
		sid^ = ""
		fmt.eprintln("new session")
	case "/session":
		fmt.eprintln(sid^ if sid^ != "" else "(no session yet)")
	case "/model":
		if len(parts) < 2 {
			m := k.model
			fmt.eprintfln("%s · %s · %s · context %d · max out %d%s", k.cfg.model, h.WIRE_API_NAMES[m.api], m.base_url, m.context_window, m.max_output, m.reasoning ? " · reasoning" : "")
			return false
		}
		if e := h.kernel_set_model(k, parts[1]); e != "" {
			fmt.eprintln(e)
			return false
		}
		fmt.eprintfln("model → %s (%s)", k.cfg.model, h.WIRE_API_NAMES[k.model.api])
	case "/mode":
		if len(parts) == 2 {
			if m, ok := h.parse_mode(parts[1]); ok {
				k.cfg.mode = m
				fmt.eprintfln("permission mode: %v", m)
				return false
			}
		}
		fmt.eprintln("usage: /mode ask|auto|read-only")
	case "/tools":
		info, _ := h.session_get(&k.store, sid^)
		path := h.event_path(&k.store, info.head, context.temp_allocator)
		for t in h.active_tools(k, path[:]) {
			fmt.eprintfln("  %-28s %s", h.obj_str(t, "name"), h.first_line(h.obj_str(t, "description"), 70))
		}
	case "/plugins":
		h.plane_list_plugins(k)
	case "/reload":
		if e := h.plane_reload(k, sid^); e != "" {
			fmt.eprintln("reload failed:", e)
		}
	case:
		fmt.eprintfln("unknown command %s (/help)", parts[0])
	}
	return false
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

// ---- rendering ----------------------------------------------------------------------

cli_sink :: proc(user: rawptr, u: h.Update) {
	cli := (^Cli)(user)
	dim := cli.tty ? "\x1b[2m" : ""
	reset := cli.tty ? "\x1b[0m" : ""
	end_think :: proc(cli: ^Cli) {
		if cli.in_think {
			fmt.eprint("\x1b[0m\n")
			cli.in_think = false
		}
	}
	switch u.kind {
	case .Text:
		end_think(cli)
		fmt.print(u.text, flush = true)
		if len(u.text) > 0 do cli.at_bol = u.text[len(u.text) - 1] == '\n'
	case .Thinking:
		if !cli.tty do return
		if !cli.in_think {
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
		fmt.eprintfln("%s●%s %s %s%s%s", cli.tty ? "\x1b[36m" : "", reset, u.tool_name, dim, h.first_line(u.text, 120), reset)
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
	if cli.in_think {
		fmt.eprint("\x1b[0m\n")
		cli.in_think = false
	}
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return .No
	defer os.close(tty)
	fmt.fprintf(tty, "\x1b[1;33m? allow\x1b[0m %s  \x1b[2m[y]es / [n]o / [a]lways %s\x1b[0m ", summary, tool)
	buf: [64]u8
	n, _ := os.read(tty, buf[:])
	ans := strings.to_lower(strings.trim_space(string(buf[:max(n, 0)])), context.temp_allocator)
	switch ans {
	case "y", "yes": return .Yes
	case "a", "always": return .Always
	}
	return .No
}
