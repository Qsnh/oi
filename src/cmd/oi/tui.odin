package main

// The pieces of the interactive UI that do not draw: the slash-command
// registry and its argument pickers, fuzzy matching, key decoding, and the
// composer's line editor. screen.odin draws them full screen.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import h "../../harness"

ACCENT :: "\x1b[36m"
BOLD   :: "\x1b[1m"
DIM    :: "\x1b[2m"
RESET  :: "\x1b[0m"

MENU_ROWS :: 8
HISTORY_MAX :: 500

// ---- slash commands -----------------------------------------------------------------

Choice :: struct {
	label, desc: string,
	current:     bool,
}

Slash_Command :: struct {
	name:    string,
	aliases: []string,
	args:    string,
	desc:    string,
	noun:    string, // header of the argument picker
	// Argument picker entries. `query` is what follows the command, so
	// sources that are large by default (the model catalog) can widen with it.
	choices: proc(k: ^h.Kernel, sid, query: string) -> []Choice,
}

SLASH_COMMANDS := [?]Slash_Command{
	{name = "help", desc = "Show commands and keyboard shortcuts"},
	{name = "new", aliases = {"clear"}, desc = "Start a fresh session"},
	{name = "resume", args = "[session]", desc = "Resume a session from this directory", noun = "Sessions", choices = session_choices},
	{name = "provider", args = "[provider]", desc = "Choose a provider and connect it with an API key", noun = "Providers", choices = provider_choices},
	{name = "logout", args = "[provider]", desc = "Remove a provider's key from the OS keychain", noun = "Stored keys", choices = logout_choices},
	{name = "model", args = "[provider/model]", desc = "Choose a model, or pass provider/model", noun = "Models", choices = model_choices},
	{name = "effort", args = "[level]", desc = "Set the reasoning effort for the current model", noun = "Effort levels", choices = effort_choices},
	{name = "mode", args = "[ask|auto|read-only]", desc = "Set the permission mode", noun = "Permission modes", choices = mode_choices},
	{name = "status", aliases = {"session"}, desc = "Show the session, model, permissions and sandbox"},
	{name = "tree", desc = "Show this session's event tree"},
	{name = "rewind", args = "<event>", desc = "Move the head back; the next message branches from there", noun = "Events", choices = event_choices},
	{name = "tools", desc = "List the tools the model can see right now"},
	{name = "plugins", desc = "List loaded plugins"},
	{name = "reload", desc = "Hot-reload all plugins"},
	{name = "exit", aliases = {"quit"}, desc = "Exit oi"},
}

find_command :: proc(name: string) -> ^Slash_Command {
	for &c in SLASH_COMMANDS {
		if c.name == name do return &c
		for a in c.aliases do if a == name do return &c
	}
	return nil
}

mode_name :: proc(m: h.Permission_Mode) -> string {
	switch m {
	case .Ask:       return "ask"
	case .Auto:      return "auto"
	case .Read_Only: return "read-only"
	}
	return ""
}

EFFORT_LEVELS :: []string{"none", "minimal", "low", "medium", "high", "xhigh", "max"}

effort_desc :: proc(level: string) -> string {
	switch level {
	case "none":    return "No reasoning"
	case "minimal": return "Barely any reasoning"
	case "low":     return "Fast, light reasoning"
	case "medium":  return "Balanced"
	case "high":    return "Thorough (oi default)"
	case "xhigh":   return "More thorough, slower"
	case "max":     return "Most reasoning, slowest"
	}
	return ""
}

// Set by a command to open the composer with this draft, e.g. /provider
// leaves "/model <provider>/" so the model picker shows that provider.
g_next_draft: string

g_keyed: [dynamic]string
g_keyed_at: time.Tick

// Keychain accounts, refreshed at most every 10 s: menus rebuild per key press.
keychain_cached :: proc() -> []string {
	if g_keyed_at == {} || time.duration_seconds(time.tick_since(g_keyed_at)) > 10 {
		for s in g_keyed do delete(s, runtime.heap_allocator())
		delete(g_keyed)
		g_keyed = h.keychain_accounts(runtime.heap_allocator())
		g_keyed_at = time.tick_now()
	}
	return g_keyed[:]
}

keychain_invalidate :: proc() {
	g_keyed_at = {}
}

provider_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	keyed := keychain_cached()
	Row :: struct {
		p:  ^h.Provider_Info,
		st: Provider_Status,
	}
	rows := make([dynamic]Row)
	for _, p in k.catalog.providers {
		if p.api == .Unsupported || (len(p.models) == 0 && !h.is_local_url(p.base_url)) do continue
		append(&rows, Row{p, provider_status(p, keyed)})
	}
	slice.sort_by(rows[:], proc(a, b: Row) -> bool {
		if a.st.connected != b.st.connected do return a.st.connected
		ra, rb := provider_rank(a.p.id), provider_rank(b.p.id)
		if ra != rb do return ra < rb
		return a.p.id < b.p.id
	})
	out := make([dynamic]Choice, 0, len(rows))
	for r in rows {
		how := r.st.how if r.st.how != "" else "not connected · enter to add a key"
		if r.st.connected do how = fmt.tprintf("connected · %s", r.st.how)
		name := r.p.name if r.p.name != "" else r.p.id
		append(&out, Choice{r.p.id, fmt.tprintf("%s · %d model%s · %s", name, len(r.p.models), len(r.p.models) == 1 ? "" : "s", how), r.p.id == k.model.provider})
	}
	return out[:]
}

logout_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	out := make([dynamic]Choice)
	for a in keychain_cached() {
		if p, ok := k.catalog.providers[a]; ok {
			append(&out, Choice{a, fmt.tprintf("%s · key stored in the OS keychain", p.name if p.name != "" else a), a == k.model.provider})
		}
	}
	return out[:]
}

model_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	rows := model_rows(k, "", query != "", keychain_cached())
	out := make([dynamic]Choice, 0, len(rows) + 1)
	cur := -1
	for r in rows {
		desc := fmt.tprintf("%s · %s ctx%s%s", r.m.name if r.m.name != "" else r.m.id, human_tokens(i64(r.m.context_window)), r.m.reasoning ? " · reasoning" : "", r.cred ? "" : " · no key")
		if r.ref == k.cfg.model do cur = len(out)
		append(&out, Choice{r.ref, desc, r.ref == k.cfg.model})
	}
	if cur < 0 {
		// the current model may come from config or a local server and not be listed
		inject_at(&out, 0, Choice{k.cfg.model, fmt.tprintf("%s ctx", human_tokens(i64(k.model.context_window))), true})
	} else if cur > 0 {
		c := out[cur]
		ordered_remove(&out, cur)
		inject_at(&out, 0, c)
	}
	return out[:]
}

effort_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	levels := k.model.efforts if len(k.model.efforts) > 0 else []string{"low", "medium", "high", "xhigh", "max"}
	cur := h.model_effort(k.model, k.cfg.effort)
	out := make([dynamic]Choice)
	for l in levels do append(&out, Choice{l, effort_desc(l), l == cur})
	return out[:]
}

mode_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	out := make([dynamic]Choice)
	append(&out, Choice{"ask", "Reads run; writes, shell and MCP ask first", k.cfg.mode == .Ask})
	append(&out, Choice{"auto", "Approve everything the sandbox policy allows", k.cfg.mode == .Auto})
	append(&out, Choice{"read-only", "Deny writes, shell and MCP", k.cfg.mode == .Read_Only})
	return out[:]
}

session_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	out := make([dynamic]Choice)
	for s in h.session_list(&k.store, 50) {
		if s.cwd != k.cfg.cwd do continue
		buf: [32]u8
		day := time.to_string_yyyy_mm_dd(time.unix(0, s.created_ns), buf[:])
		title := h.first_line(s.title, 60) if s.title != "" else "(untitled)"
		append(&out, Choice{s.id, fmt.tprintf("%s · %s · %d events", strings.clone(day), title, s.n_events), s.id == sid})
	}
	return out[:]
}

event_choices :: proc(k: ^h.Kernel, sid, query: string) -> []Choice {
	if sid == "" do return nil
	info, ok := h.session_get(&k.store, sid)
	if !ok do return nil
	path := h.event_path(&k.store, info.head)
	out := make([dynamic]Choice)
	#reverse for ev in path {
		append(&out, Choice{h.short_id(ev.id), fmt.tprintf("%-11s %s", ev.kind, h.event_summary(ev, 70)), ev.id == info.head})
	}
	return out[:]
}

// ---- matching -----------------------------------------------------------------------

// 0 exact, 1 prefix, 2 substring, 3 letters in order; -1 no match.
match_rank :: proc(s, q: string) -> int {
	if q == "" do return 3
	ls := strings.to_lower(s, context.temp_allocator)
	if ls == q do return 0
	if strings.has_prefix(ls, q) do return 1
	if strings.contains(ls, q) do return 2
	rest := q
	for ch in ls {
		if len(rest) == 0 do break
		r, n := utf8.decode_rune_in_string(rest)
		if r == ch do rest = rest[n:]
	}
	return 3 if len(rest) == 0 else -1
}

Menu :: struct {
	visible:   bool,
	cmd_phase: bool,           // choosing a command (no space typed yet)
	cmd:       ^Slash_Command, // argument phase: the command being completed
	items:     []Choice,
	cmds:      []int, // command phase: SLASH_COMMANDS index of each item
	noun:      string,
}

// While a turn runs, argument pickers stay closed: their sources read the
// kernel's store, which the kernel thread owns until the turn ends.
build_menu :: proc(e: ^Editor, k: ^h.Kernel, sid: string, busy: bool) -> (m: Menu) {
	if e.dismissed || len(e.draft) == 0 || e.draft[0] != '/' do return
	draft := utf8.runes_to_string(e.draft[:], context.temp_allocator)
	if strings.contains_rune(draft, '\n') do return
	Ranked :: struct {
		i, r: int,
	}
	ranked := make([dynamic]Ranked, context.temp_allocator)
	items := make([dynamic]Choice, context.temp_allocator)
	sp := strings.index_byte(draft, ' ')
	if sp < 0 {
		q := strings.to_lower(draft[1:], context.temp_allocator)
		for c, i in SLASH_COMMANDS {
			r := match_rank(c.name, q)
			for a in c.aliases {
				if ra := match_rank(a, q); ra >= 0 && (r < 0 || ra < r) do r = ra
			}
			if r >= 0 do append(&ranked, Ranked{i, r})
		}
		slice.stable_sort_by(ranked[:], proc(a, b: Ranked) -> bool {return a.r < b.r})
		cmds := make([dynamic]int, context.temp_allocator)
		for x in ranked {
			c := SLASH_COMMANDS[x.i]
			desc := c.desc
			if len(c.aliases) > 0 do desc = fmt.tprintf("%s  (/%s)", c.desc, strings.join(c.aliases, ", /", context.temp_allocator))
			append(&items, Choice{label = fmt.tprintf("/%s", c.name), desc = desc})
			append(&cmds, x.i)
		}
		m.cmd_phase, m.cmds, m.noun = true, cmds[:], "Commands"
	} else {
		cmd := find_command(draft[1:sp])
		if cmd == nil || cmd.choices == nil || busy do return
		q := strings.to_lower(strings.trim_left_space(draft[sp + 1:]), context.temp_allocator)
		// choice sources may use the store; keep their allocations in the per-frame arena
		context.allocator = context.temp_allocator
		all := cmd.choices(k, sid, q)
		for c, i in all {
			r := match_rank(c.label, q)
			if r < 0 && q != "" && strings.contains(strings.to_lower(c.desc, context.temp_allocator), q) do r = 4
			if r >= 0 do append(&ranked, Ranked{i, r})
		}
		slice.stable_sort_by(ranked[:], proc(a, b: Ranked) -> bool {return a.r < b.r})
		for x in ranked do append(&items, all[x.i])
		m.cmd, m.noun = cmd, cmd.noun
	}
	m.items = items[:]
	m.visible = len(items) > 0
	return
}

// ---- terminal -----------------------------------------------------------------------

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

Winsize :: struct {
	rows, cols, xpix, ypix: u16,
}

// The terminal the UI draws on; the full-screen UI points it at /dev/tty
// because stdout and stderr are redirected while it runs.
g_tty_fd: posix.FD = posix.STDERR_FILENO

term_size :: proc() -> (cols, rows: int) {
	TIOCGWINSZ :: 0x40087468 when ODIN_OS == .Darwin else 0x5413
	ws: Winsize
	if ioctl(c.int(g_tty_fd), TIOCGWINSZ, &ws) == 0 && ws.cols > 0 do return int(ws.cols), int(ws.rows)
	return 80, 24
}

term_raw :: proc(fd: posix.FD, saved: ^posix.termios) -> bool {
	if posix.tcgetattr(fd, saved) != .OK do return false
	r := saved^
	r.c_iflag -= {.BRKINT, .ICRNL, .INPCK, .ISTRIP, .IXON}
	r.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
	r.c_cc[.VMIN] = 1
	r.c_cc[.VTIME] = 0
	return posix.tcsetattr(fd, .TCSADRAIN, &r) == .OK
}

term_restore :: proc(fd: posix.FD, saved: ^posix.termios) {
	posix.tcsetattr(fd, .TCSADRAIN, saved)
}

// Terminal columns a rune occupies (East Asian wide and emoji count 2).
rune_width :: proc(r: rune) -> int {
	switch r {
	case '\t':
		return 4
	case 0x1100 ..= 0x115F, 0x2E80 ..= 0xA4CF, 0xAC00 ..= 0xD7A3, 0xF900 ..= 0xFAFF, 0xFE30 ..= 0xFE4F, 0xFF00 ..= 0xFF60, 0xFFE0 ..= 0xFFE6, 0x1F300 ..= 0x1FAFF, 0x20000 ..= 0x3FFFD:
		return 2
	}
	return 1
}

str_width :: proc(s: string) -> int {
	n := 0
	for r in s do n += rune_width(r)
	return n
}

// Writes s clipped to `width` columns (with an ellipsis when cut); returns the columns used.
write_fit :: proc(b: ^strings.Builder, s: string, width: int) -> int {
	if width <= 0 do return 0
	if str_width(s) <= width {
		strings.write_string(b, s)
		return str_width(s)
	}
	used := 0
	for r in s {
		rw := rune_width(r)
		if used + rw > width - 1 do break
		strings.write_rune(b, r)
		used += rw
	}
	strings.write_string(b, "…")
	return used + 1
}

pad :: proc(b: ^strings.Builder, n: int) {
	for _ in 0 ..< n do strings.write_byte(b, ' ')
}

// ---- keys ---------------------------------------------------------------------------

Key_Kind :: enum {
	None, Rune, Paste, Enter, Newline, Tab, Shift_Tab, Backspace, Delete,
	Left, Right, Up, Down, Home, End, Word_Left, Word_Right, Word_Backspace, Word_Delete,
	Esc, Ctrl_C, Ctrl_D, Ctrl_K, Ctrl_U, Ctrl_L, Ctrl_Z, Ctrl_P, Ctrl_O, Eof,
	Page_Up, Page_Down, Wheel_Up, Wheel_Down, Mouse_Down, Mouse_Drag, Mouse_Up,
}

Key :: struct {
	kind: Key_Kind,
	r:    rune,
	text: string, // Paste
	x, y: int,    // mouse events: 0-based cell
}

Key_Reader :: struct {
	fd:  posix.FD,
	buf: [dynamic]u8,
}

// Reads more input; timeout_ms < 0 blocks. False on timeout or EOF.
key_fill :: proc(kr: ^Key_Reader, timeout_ms: int) -> (got: bool, eof: bool) {
	if timeout_ms >= 0 {
		pfd := posix.pollfd{fd = kr.fd, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(timeout_ms)) <= 0 do return false, false
	}
	chunk: [4096]u8
	for {
		n := posix.read(kr.fd, &chunk[0], len(chunk))
		if n > 0 {
			append(&kr.buf, ..chunk[:n])
			return true, false
		}
		if n < 0 && posix.errno() == .EINTR do continue
		return false, true
	}
}

key_take :: proc(kr: ^Key_Reader, n: int) {
	remove_range(&kr.buf, 0, min(n, len(kr.buf)))
}

// Next key press; .None when `timeout_ms` passes first.
next_key :: proc(kr: ^Key_Reader, timeout_ms := -1) -> Key {
	if len(kr.buf) == 0 {
		got, eof := key_fill(kr, timeout_ms)
		if eof do return {kind = .Eof}
		if !got do return {}
	}
	b := kr.buf[0]
	switch b {
	case 0x1b:
		if len(kr.buf) == 1 do key_fill(kr, 30)
		if len(kr.buf) == 1 {
			key_take(kr, 1)
			return {kind = .Esc}
		}
		switch kr.buf[1] {
		case '[':
			return csi_key(kr)
		case 'O':
			if len(kr.buf) < 3 do key_fill(kr, 30)
			if len(kr.buf) < 3 {
				key_take(kr, 2)
				return {}
			}
			f := kr.buf[2]
			key_take(kr, 3)
			switch f {
			case 'A': return {kind = .Up}
			case 'B': return {kind = .Down}
			case 'C': return {kind = .Right}
			case 'D': return {kind = .Left}
			case 'H': return {kind = .Home}
			case 'F': return {kind = .End}
			}
			return {}
		case '\r', '\n':
			key_take(kr, 2)
			return {kind = .Newline}
		case 0x7f, 0x08:
			key_take(kr, 2)
			return {kind = .Word_Backspace}
		case 'b':
			key_take(kr, 2)
			return {kind = .Word_Left}
		case 'f':
			key_take(kr, 2)
			return {kind = .Word_Right}
		case 'd':
			key_take(kr, 2)
			return {kind = .Word_Delete}
		}
		key_take(kr, 1)
		return {kind = .Esc}
	case '\r':
		key_take(kr, 1)
		return {kind = .Enter}
	case '\n':
		key_take(kr, 1)
		return {kind = .Newline}
	case '\t':
		key_take(kr, 1)
		return {kind = .Tab}
	case 0x7f, 0x08:
		key_take(kr, 1)
		return {kind = .Backspace}
	}
	if b < 0x20 {
		key_take(kr, 1)
		switch b {
		case 0x01: return {kind = .Home}
		case 0x05: return {kind = .End}
		case 0x02: return {kind = .Left}
		case 0x06: return {kind = .Right}
		case 0x10: return {kind = .Ctrl_P}
		case 0x0f: return {kind = .Ctrl_O}
		case 0x0e: return {kind = .Down}
		case 0x03: return {kind = .Ctrl_C}
		case 0x04: return {kind = .Ctrl_D}
		case 0x0b: return {kind = .Ctrl_K}
		case 0x15: return {kind = .Ctrl_U}
		case 0x17: return {kind = .Word_Backspace}
		case 0x0c: return {kind = .Ctrl_L}
		case 0x1a: return {kind = .Ctrl_Z}
		}
		return {}
	}
	need := 1
	if b >= 0xf0 do need = 4
	else if b >= 0xe0 do need = 3
	else if b >= 0xc0 do need = 2
	for len(kr.buf) < need {
		if got, _ := key_fill(kr, 30); !got do break
	}
	r, n := utf8.decode_rune(kr.buf[:])
	key_take(kr, max(n, 1))
	if r == utf8.RUNE_ERROR do return {}
	return {kind = .Rune, r = r}
}

@(private = "file")
csi_key :: proc(kr: ^Key_Reader) -> Key {
	i := 2
	for {
		for i < len(kr.buf) && !(kr.buf[i] >= 0x40 && kr.buf[i] <= 0x7e) do i += 1
		if i < len(kr.buf) do break
		if got, _ := key_fill(kr, 30); !got {
			key_take(kr, len(kr.buf))
			return {}
		}
	}
	params := strings.clone(string(kr.buf[2:i]), context.temp_allocator) // key_take shifts buf
	final := kr.buf[i]
	key_take(kr, i + 1)
	if final == '~' && params == "200" do return read_paste(kr)
	if strings.has_prefix(params, "<") && (final == 'M' || final == 'm') { // SGR mouse
		f := strings.split(params[1:], ";", context.temp_allocator)
		if len(f) != 3 do return {}
		btn, _ := strconv.parse_int(f[0])
		mx, _ := strconv.parse_int(f[1])
		my, _ := strconv.parse_int(f[2])
		key := Key{x = mx - 1, y = my - 1}
		switch btn &~ 28 { // without the shift/alt/ctrl bits
		case 64: key.kind = .Wheel_Up
		case 65: key.kind = .Wheel_Down
		case 0:  key.kind = .Mouse_Up if final == 'm' else .Mouse_Down // left button
		case 32: key.kind = .Mouse_Drag // motion with the left button held
		}
		return key
	}
	mod := ""
	if j := strings.index_byte(params, ';'); j >= 0 do mod = params[j + 1:]
	word := mod == "5" || mod == "3"
	switch final {
	case 'A': return {kind = .Up}
	case 'B': return {kind = .Down}
	case 'C': return {kind = .Word_Right if word else .Right}
	case 'D': return {kind = .Word_Left if word else .Left}
	case 'H': return {kind = .Home}
	case 'F': return {kind = .End}
	case 'Z': return {kind = .Shift_Tab}
	case 'u':
		if strings.has_prefix(params, "13;") do return {kind = .Newline} // kitty: modified Enter
	case '~':
		switch params {
		case "1", "7": return {kind = .Home}
		case "4", "8": return {kind = .End}
		case "3":      return {kind = .Delete}
		case "5":      return {kind = .Page_Up}
		case "6":      return {kind = .Page_Down}
		case "3;5", "3;3": return {kind = .Word_Delete}
		case "27;2;13", "27;5;13", "27;3;13": return {kind = .Newline} // xterm modifyOtherKeys
		}
	}
	return {}
}

@(private = "file")
read_paste :: proc(kr: ^Key_Reader) -> Key {
	END :: "\x1b[201~"
	for {
		if i := strings.index(string(kr.buf[:]), END); i >= 0 {
			text := strings.clone(string(kr.buf[:i]), context.temp_allocator)
			key_take(kr, i + len(END))
			return {kind = .Paste, text = text}
		}
		if _, eof := key_fill(kr, -1); eof {
			text := strings.clone(string(kr.buf[:]), context.temp_allocator)
			key_take(kr, len(kr.buf))
			return {kind = .Paste, text = text}
		}
	}
}

// ---- editor -------------------------------------------------------------------------

Editor :: struct {
	draft:     [dynamic]rune,
	cur:       int,
	history:   [dynamic]string,
	hist_idx:  int,
	stash:     [dynamic]rune,
	hist_path: string,
	sel:       int, // highlighted menu item; -1 picks the current choice (or the first)
	scroll:    int,
	dismissed: bool, // Esc closed the menu until the draft changes
	ctrl_c_at: time.Tick,
	esc_at:    time.Tick,
}

Action :: enum {
	None, Submit, Exit,
}

editor_init :: proc(e: ^Editor, k: ^h.Kernel) {
	if k.cfg.db_path != ":memory:" {
		e.hist_path, _ = filepath.join({filepath.dir(k.cfg.db_path), "history"}, context.allocator)
		history_load(e)
	}
	e.hist_idx = len(e.history)
	e.sel = -1
}

history_load :: proc(e: ^Editor) {
	data, err := os.read_entire_file(e.hist_path, context.temp_allocator)
	if err != nil do return
	lines := strings.split_lines(string(data), context.temp_allocator)
	for l in lines[max(0, len(lines) - HISTORY_MAX):] {
		if l == "" do continue
		// entries are stored one per line with \ and newline escaped
		b := strings.builder_make()
		esc := false
		for ch in l {
			if esc {
				strings.write_rune(&b, '\n' if ch == 'n' else ch)
				esc = false
			} else if ch == '\\' {
				esc = true
			} else {
				strings.write_rune(&b, ch)
			}
		}
		append(&e.history, strings.to_string(b))
	}
}

history_add :: proc(e: ^Editor, line: string) {
	if len(e.history) > 0 && e.history[len(e.history) - 1] == line do return
	append(&e.history, strings.clone(line))
	if e.hist_path == "" do return
	f, err := os.open(e.hist_path, {.Write, .Create, .Append}, os.Permissions{.Read_User, .Write_User})
	if err != nil do return
	defer os.close(f)
	s, _ := strings.replace_all(line, "\\", "\\\\", context.temp_allocator)
	s, _ = strings.replace_all(s, "\n", "\\n", context.temp_allocator)
	os.write_string(f, s)
	os.write_string(f, "\n")
}

set_draft :: proc(e: ^Editor, s: string) {
	clear(&e.draft)
	for r in s do append(&e.draft, r)
	e.cur = len(e.draft)
	edited(e)
}

edited :: proc(e: ^Editor) {
	e.sel = -1
	e.scroll = 0
	e.dismissed = false
}

insert_text :: proc(e: ^Editor, s: string) {
	after_cr := false
	for r in s {
		ch := r
		if ch == '\n' && after_cr { // \r\n
			after_cr = false
			continue
		}
		after_cr = ch == '\r'
		if ch == '\r' do ch = '\n' // terminals paste line breaks as \r
		if ch < 0x20 && ch != '\n' && ch != '\t' do continue
		inject_at(&e.draft, e.cur, ch)
		e.cur += 1
	}
	edited(e)
}

is_word :: proc(r: rune) -> bool {
	return r != ' ' && r != '\n' && r != '\t' && r != '/' && r != '-' && r != '.'
}

word_left :: proc(e: ^Editor) -> int {
	i := e.cur
	for i > 0 && !is_word(e.draft[i - 1]) do i -= 1
	for i > 0 && is_word(e.draft[i - 1]) do i -= 1
	return i
}

word_right :: proc(e: ^Editor) -> int {
	i := e.cur
	for i < len(e.draft) && !is_word(e.draft[i]) do i += 1
	for i < len(e.draft) && is_word(e.draft[i]) do i += 1
	return i
}

// Splits the draft into screen rows of at most `w` columns (newlines start a
// row) and finds the cursor's row and column.
Row :: struct {
	start, end: int,
}

layout :: proc(d: []rune, cur, w: int) -> (rows: [dynamic]Row, crow, ccol: int) {
	rows = make([dynamic]Row, context.temp_allocator)
	start, col := 0, 0
	for r, i in d {
		if i == cur do crow, ccol = len(rows), col
		if r == '\n' {
			append(&rows, Row{start, i})
			start, col = i + 1, 0
			continue
		}
		rw := rune_width(r)
		if col + rw > w {
			append(&rows, Row{start, i})
			start, col = i, 0
			if i == cur do crow, ccol = len(rows), 0
		}
		col += rw
	}
	if cur == len(d) {
		if col >= w {
			append(&rows, Row{start, len(d)})
			start, col = len(d), 0
		}
		crow, ccol = len(rows), col
	}
	append(&rows, Row{start, len(d)})
	return
}

// Index in row `target` nearest to column `col`.
index_at_col :: proc(d: []rune, row: Row, col: int) -> int {
	c := 0
	for i in row.start ..< row.end {
		if c >= col do return i
		c += rune_width(d[i])
	}
	return row.end
}

armed :: proc(t: time.Tick, secs: f64) -> bool {
	return t != {} && time.duration_seconds(time.tick_since(t)) < secs
}

handle_key :: proc(e: ^Editor, k: ^h.Kernel, menu: ^Menu, key: Key, width: int) -> Action {
	n := len(menu.items)
	if menu.visible && e.sel < 0 do e.sel = default_sel(menu)
	if key.kind == .None do return .None // a redraw tick
	if key.kind != .Ctrl_C do e.ctrl_c_at = {}
	if key.kind != .Esc do e.esc_at = {}
	rows, crow, ccol := layout(e.draft[:], e.cur, width)

	#partial switch key.kind {
	case .Eof:
		return .Exit
	case .Rune:
		insert_text(e, utf8.runes_to_string({key.r}, context.temp_allocator))
	case .Paste:
		insert_text(e, key.text)
	case .Enter:
		if menu.visible {
			item := menu.items[e.sel]
			if menu.cmd_phase {
				c := &SLASH_COMMANDS[menu.cmds[e.sel]]
				if c.choices != nil || strings.has_prefix(c.args, "<") {
					set_draft(e, fmt.tprintf("/%s ", c.name)) // open its argument picker
					return .None
				}
				set_draft(e, item.label)
			} else {
				set_draft(e, fmt.tprintf("/%s %s", menu.cmd.name, item.label))
			}
			return .Submit
		}
		if e.cur > 0 && e.draft[e.cur - 1] == '\\' {
			e.draft[e.cur - 1] = '\n'
			return .None
		}
		for r in e.draft do if r != ' ' && r != '\n' && r != '\t' do return .Submit
	case .Newline:
		insert_text(e, "\n")
	case .Tab:
		if menu.visible {
			if menu.cmd_phase {
				c := SLASH_COMMANDS[menu.cmds[e.sel]]
				set_draft(e, fmt.tprintf("/%s%s", c.name, c.args != "" ? " " : ""))
			} else {
				set_draft(e, fmt.tprintf("/%s %s", menu.cmd.name, menu.items[e.sel].label))
			}
		}
	case .Shift_Tab:
		switch k.cfg.mode {
		case .Ask:       k.cfg.mode = .Auto
		case .Auto:      k.cfg.mode = .Read_Only
		case .Read_Only: k.cfg.mode = .Ask
		}
	case .Up:
		if menu.visible {
			e.sel = (e.sel - 1 + n) % n
		} else if crow > 0 {
			e.cur = index_at_col(e.draft[:], rows[crow - 1], ccol)
		} else if e.hist_idx > 0 {
			if e.hist_idx == len(e.history) {
				clear(&e.stash)
				append(&e.stash, ..e.draft[:])
			}
			e.hist_idx -= 1
			set_draft(e, e.history[e.hist_idx])
			e.dismissed = true // recalled commands don't reopen the menu
		}
	case .Down:
		if menu.visible {
			e.sel = (e.sel + 1) % n
		} else if crow < len(rows) - 1 {
			e.cur = index_at_col(e.draft[:], rows[crow + 1], ccol)
		} else if e.hist_idx < len(e.history) {
			e.hist_idx += 1
			if e.hist_idx == len(e.history) {
				set_draft(e, utf8.runes_to_string(e.stash[:], context.temp_allocator))
			} else {
				set_draft(e, e.history[e.hist_idx])
			}
			e.dismissed = true
		}
	case .Left:
		if e.cur > 0 do e.cur -= 1
	case .Right:
		if e.cur < len(e.draft) do e.cur += 1
	case .Home:
		e.cur = rows[crow].start
	case .End:
		e.cur = rows[crow].end
	case .Word_Left:
		e.cur = word_left(e)
	case .Word_Right:
		e.cur = word_right(e)
	case .Backspace:
		if e.cur > 0 {
			e.cur -= 1
			ordered_remove(&e.draft, e.cur)
			edited(e)
		}
	case .Delete:
		if e.cur < len(e.draft) {
			ordered_remove(&e.draft, e.cur)
			edited(e)
		}
	case .Word_Backspace:
		i := word_left(e)
		remove_range(&e.draft, i, e.cur)
		e.cur = i
		edited(e)
	case .Word_Delete:
		j := word_right(e)
		remove_range(&e.draft, e.cur, j)
		edited(e)
	case .Ctrl_U:
		s := rows[crow].start
		if s == e.cur && s > 0 do s -= 1 // at a line start: join with the line above
		remove_range(&e.draft, s, e.cur)
		e.cur = s
		edited(e)
	case .Ctrl_K:
		end := rows[crow].end
		if end == e.cur && end < len(e.draft) do end += 1
		remove_range(&e.draft, e.cur, end)
		edited(e)
	case .Esc:
		if menu.visible {
			e.dismissed = true
		} else if len(e.draft) > 0 {
			if armed(e.esc_at, 1) {
				set_draft(e, "")
				e.esc_at = {}
			} else {
				e.esc_at = time.tick_now()
			}
		}
	case .Ctrl_C:
		if len(e.draft) > 0 {
			set_draft(e, "")
			e.hist_idx = len(e.history)
		} else if armed(e.ctrl_c_at, 2) {
			return .Exit
		} else {
			e.ctrl_c_at = time.tick_now()
		}
	case .Ctrl_D:
		if len(e.draft) == 0 do return .Exit
		if e.cur < len(e.draft) {
			ordered_remove(&e.draft, e.cur)
			edited(e)
		}
	}
	return .None
}

default_sel :: proc(m: ^Menu) -> int {
	for c, i in m.items do if c.current do return i
	return 0
}

// ---- approval prompt ----------------------------------------------------------------

// One-key approval on the controlling terminal: 1/y yes, 2/a always, 3/n/esc no;
// arrows move, enter confirms. Ctrl-C answers no and cancels the turn.
ask_raw :: proc(tty: ^os.File, tool, summary: string) -> (h.Ask_Answer, bool) {
	fd := posix.FD(os.fd(tty))
	saved: posix.termios
	if !term_raw(fd, &saved) do return .No, false
	defer term_restore(fd, &saved)
	cols, _ := term_size()
	head := strings.builder_make(context.temp_allocator)
	strings.write_string(&head, "\x1b[1;33m?\x1b[0m allow " + BOLD)
	strings.write_string(&head, tool)
	strings.write_string(&head, RESET + "  ")
	sum := strings.trim_prefix(summary, fmt.tprintf("%s: ", tool))
	write_fit(&head, h.first_line(sum, 400), cols - 10 - str_width(tool))
	strings.write_string(&head, "\r\n")
	os.write_string(tty, strings.to_string(head))

	labels := [3]string{"yes", fmt.tprintf("always allow %s", tool), "no"}
	answers := [3]h.Ask_Answer{.Yes, .Always, .No}
	sel := 0
	kr := Key_Reader{fd = fd}
	defer delete(kr.buf)
	for {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "\r\x1b[K  ")
		for l, i in labels {
			if i == sel {
				fmt.sbprintf(&b, "%s%s› %d %s%s   ", ACCENT, BOLD, i + 1, l, RESET)
			} else {
				fmt.sbprintf(&b, "%s  %d %s%s   ", DIM, i + 1, l, RESET)
			}
		}
		strings.write_string(&b, DIM + "enter confirm · esc deny" + RESET)
		os.write_string(tty, strings.to_string(b))
		key := next_key(&kr)
		pick := -1
		#partial switch key.kind {
		case .Rune:
			switch key.r {
			case '1', 'y', 'Y': pick = 0
			case '2', 'a', 'A': pick = 1
			case '3', 'n', 'N': pick = 2
			}
		case .Left, .Up, .Shift_Tab:
			sel = (sel + 2) % 3
		case .Right, .Down, .Tab:
			sel = (sel + 1) % 3
		case .Enter:
			pick = sel
		case .Esc, .Eof:
			pick = 2
		case .Ctrl_C:
			pick = 2
			if g_kernel != nil do sync.atomic_store(&g_kernel.cancel, true)
		}
		if pick >= 0 {
			done := [3]string{"\x1b[32m✓ allowed", fmt.tprintf("\x1b[32m✓ always allowed %s", tool), "\x1b[31m✗ denied"}
			os.write_string(tty, fmt.tprintf("\r\x1b[K  %s%s\r\n", done[pick], RESET))
			return answers[pick], true
		}
	}
}
