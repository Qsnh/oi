package main

// Full-screen terminal UI on the alternate screen, drawn the way ratatui
// draws: each frame renders widgets into a cell buffer, and only the cells
// that changed since the previous frame are written to the terminal.
// Top to bottom: header, conversation, input box, status bar. The command
// menu, the approval prompt and API key entry pop up above the input box.
//
// The kernel is single-threaded (SQLite, QuickJS), so turns run on this
// thread. While a turn waits on the model stream or on tools the kernel
// calls tick_hook, which reads keys and redraws. stdout and stderr go to a
// pipe while the UI runs, so command output (and anything plugins print)
// lands in the conversation instead of over the screen.

import "base:runtime"
import "core:c"
import "core:encoding/base64"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import h "../../harness"

// ---- cells, styles, buffers ---------------------------------------------------------

Attr :: enum u8 {Bold, Dim, Italic, Underline, Reverse}

Style :: struct {
	fg, bg: u32, // 0 default, 1..256 palette index + 1, or 1<<24 | rgb
	attrs:  bit_set[Attr; u8],
}

Cell :: struct {
	r:  rune, // 0: right half of a wide rune
	st: Style,
}

pal :: proc(i: int) -> u32 {return u32(i) + 1}

RED, GREEN, YELLOW, BLUE, CYAN :: u32(2), u32(3), u32(4), u32(5), u32(7)
GRAY :: u32(246)
BORDER :: u32(241)
SEL_BG :: u32(237)
BAR_BG :: u32(236)

// Applies one SGR parameter list; 0 (and an empty list) resets to `base`.
sgr_apply :: proc(st: ^Style, params: string, base: Style) {
	ps := strings.split(params, ";", context.temp_allocator)
	for i := 0; i < len(ps); i += 1 {
		n, _ := strconv.parse_int(ps[i])
		switch n {
		case 0:         st^ = base
		case 1:         st.attrs += {.Bold}
		case 2:         st.attrs += {.Dim}
		case 3:         st.attrs += {.Italic}
		case 4:         st.attrs += {.Underline}
		case 7:         st.attrs += {.Reverse}
		case 22:        st.attrs -= {.Bold, .Dim}
		case 23:        st.attrs -= {.Italic}
		case 24:        st.attrs -= {.Underline}
		case 27:        st.attrs -= {.Reverse}
		case 30 ..= 37: st.fg = u32(n - 30) + 1
		case 39:        st.fg = base.fg
		case 40 ..= 47: st.bg = u32(n - 40) + 1
		case 49:        st.bg = base.bg
		case 90 ..= 97: st.fg = u32(n - 90 + 8) + 1
		case 100 ..= 107: st.bg = u32(n - 100 + 8) + 1
		case 38, 48:
			col: u32
			if i + 2 < len(ps) && ps[i + 1] == "5" {
				v, _ := strconv.parse_int(ps[i + 2])
				col = u32(v) + 1
				i += 2
			} else if i + 4 < len(ps) && ps[i + 1] == "2" {
				r, _ := strconv.parse_int(ps[i + 2])
				g, _ := strconv.parse_int(ps[i + 3])
				b, _ := strconv.parse_int(ps[i + 4])
				col = 1 << 24 | u32(r & 255) << 16 | u32(g & 255) << 8 | u32(b & 255)
				i += 4
			} else {
				continue
			}
			if n == 38 do st.fg = col
			else do st.bg = col
		}
	}
}

// Lays out text with SGR escapes into rows of at most `width` cells,
// wrapping at spaces where it can. Continuation rows start with `hang`
// spaces. Other escapes and control characters are dropped.
layout_ansi :: proc(out: ^[dynamic][]Cell, text: string, width: int, hang := 0, base := Style{}, alloc := context.allocator) {
	s := strings.trim_right(text, "\n")
	hang := hang if width > hang + 8 else 0
	st := base
	row := make([dynamic]Cell, 0, 16, alloc)
	put :: proc(out: ^[dynamic][]Cell, row: ^[dynamic]Cell, r: rune, st, base: Style, width, hang: int, alloc: runtime.Allocator) {
		w := rune_width(r)
		if len(row) + w > width {
			nr := make([dynamic]Cell, 0, 16, alloc)
			for _ in 0 ..< hang do append(&nr, Cell{' ', base})
			brk := -1
			for k := len(row) - 1; k > hang; k -= 1 {
				if row[k].r == ' ' {
					brk = k
					break
				}
			}
			if r != ' ' && brk > 0 && len(row) - brk - 1 + hang < width - 8 {
				append(&nr, ..row[brk + 1:])
				resize(row, brk)
			}
			append(out, row[:])
			row^ = nr
			if r == ' ' && len(row) == hang do return // no space at the start of a wrapped row
		}
		append(row, Cell{r, st})
		if w == 2 do append(row, Cell{0, st})
	}
	i := 0
	for i < len(s) {
		b := s[i]
		if b == 0x1b {
			if i + 1 < len(s) && s[i + 1] == '[' {
				j := i + 2
				for j < len(s) && !(s[j] >= 0x40 && s[j] <= 0x7e) do j += 1
				if j < len(s) && s[j] == 'm' do sgr_apply(&st, s[i + 2:j], base)
				i = j + 1
			} else {
				i += 2
			}
			continue
		}
		if b == '\n' {
			append(out, row[:])
			row = make([dynamic]Cell, 0, 16, alloc)
			i += 1
			continue
		}
		r, n := utf8.decode_rune_in_string(s[i:])
		i += n
		if r == '\t' {
			for _ in 0 ..< 4 do put(out, &row, ' ', st, base, width, hang, alloc)
			continue
		}
		if r < 0x20 || r == 0x7f || r == utf8.RUNE_ERROR do continue
		put(out, &row, r, st, base, width, hang, alloc)
	}
	append(out, row[:])
}

Buf :: struct {
	w, h:  int,
	cells: [dynamic]Cell,
}

buf_resize :: proc(b: ^Buf, w, h: int, fill: Cell) {
	b.w, b.h = w, h
	resize(&b.cells, w * h)
	for &c in b.cells do c = fill
}

// Writes s (plain text) at x, y in at most `width` columns, with an ellipsis
// when cut. Returns the column after the last one written.
buf_text :: proc(b: ^Buf, x, y: int, s: string, st: Style, width := max(int)) -> int {
	if y < 0 || y >= b.h do return x
	limit := b.w if width >= b.w - x else x + max(width, 0)
	fits := x + str_width(s) <= limit
	cx := x
	for r in s {
		w := rune_width(r)
		if !fits && cx + w > limit - 1 {
			if cx < limit && cx >= 0 do b.cells[y * b.w + cx] = Cell{'…', st}
			return cx + 1
		}
		if cx + w > limit do break
		if cx >= 0 {
			b.cells[y * b.w + cx] = Cell{' ' if r == '\t' else r, st}
			if w == 2 do b.cells[y * b.w + cx + 1] = Cell{0, st}
		}
		cx += w
	}
	return cx
}

buf_cells :: proc(b: ^Buf, x, y: int, cells: []Cell, width: int) {
	if y < 0 || y >= b.h do return
	for c, i in cells {
		if i >= width || x + i >= b.w do break
		if c.r != 0 && rune_width(c.r) == 2 && (i + 1 >= width || x + i + 1 >= b.w) do break
		b.cells[y * b.w + x + i] = c
	}
}

buf_fill :: proc(b: ^Buf, x, y, w, hh: int, st: Style) {
	for yy in max(y, 0) ..< min(y + hh, b.h) {
		for xx in max(x, 0) ..< min(x + w, b.w) do b.cells[yy * b.w + xx] = Cell{' ', st}
	}
}

// A rounded, titled block that clears its interior.
draw_box :: proc(b: ^Buf, x, y, w, hh: int, border: Style, title := "", title_st := Style{}, foot := "") {
	if w < 2 || hh < 2 do return
	buf_fill(b, x, y, w, hh, {})
	for xx in x + 1 ..< x + w - 1 {
		buf_text(b, xx, y, "─", border)
		buf_text(b, xx, y + hh - 1, "─", border)
	}
	for yy in y + 1 ..< y + hh - 1 {
		buf_text(b, x, yy, "│", border)
		buf_text(b, x + w - 1, yy, "│", border)
	}
	buf_text(b, x, y, "╭", border)
	buf_text(b, x + w - 1, y, "╮", border)
	buf_text(b, x, y + hh - 1, "╰", border)
	buf_text(b, x + w - 1, y + hh - 1, "╯", border)
	if title != "" do buf_text(b, x + 2, y, fmt.tprintf(" %s ", title), title_st, w - 4)
	if foot != "" {
		f := fmt.tprintf(" %s ", foot)
		buf_text(b, max(x + 2, x + w - 2 - str_width(f)), y + hh - 1, f, Style{fg = GRAY}, w - 4)
	}
}

write_sgr :: proc(sb: ^strings.Builder, st: Style) {
	color :: proc(sb: ^strings.Builder, v: u32, lo, hi, ext: int) {
		if v == 0 do return
		if v & (1 << 24) != 0 {
			fmt.sbprintf(sb, ";%d;2;%d;%d;%d", ext, (v >> 16) & 255, (v >> 8) & 255, v & 255)
			return
		}
		i := int(v) - 1
		switch {
		case i < 8:  fmt.sbprintf(sb, ";%d", lo + i)
		case i < 16: fmt.sbprintf(sb, ";%d", hi + i - 8)
		case:        fmt.sbprintf(sb, ";%d;5;%d", ext, i)
		}
	}
	strings.write_string(sb, "\x1b[0")
	if .Bold in st.attrs do strings.write_string(sb, ";1")
	if .Dim in st.attrs do strings.write_string(sb, ";2")
	if .Italic in st.attrs do strings.write_string(sb, ";3")
	if .Underline in st.attrs do strings.write_string(sb, ";4")
	if .Reverse in st.attrs do strings.write_string(sb, ";7")
	color(sb, st.fg, 30, 90, 38)
	color(sb, st.bg, 40, 100, 48)
	strings.write_byte(sb, 'm')
}

tty_write :: proc(fd: posix.FD, s: string) {
	b := transmute([]u8)s
	for len(b) > 0 {
		n := posix.write(fd, raw_data(b), c.size_t(len(b)))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			return
		}
		b = b[n:]
	}
}

// Writes the cells that differ from the previous frame, one span per row.
flush :: proc(ui: ^Ui) {
	cur, prev := &ui.cur, &ui.prev
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "\x1b[?2026h\x1b[?25l")
	st := Style{fg = max(u32)} // forces the first SGR
	for y in 0 ..< cur.h {
		row := cur.cells[y * cur.w:][:cur.w]
		old := prev.cells[y * cur.w:][:cur.w]
		first, last := -1, -1
		for x in 0 ..< cur.w {
			if row[x] != old[x] {
				if first < 0 do first = x
				last = x
			}
		}
		if first < 0 do continue
		if first > 0 && row[first].r == 0 do first -= 1
		fmt.sbprintf(&sb, "\x1b[%d;%dH", y + 1, first + 1)
		for x in first ..= last {
			cl := row[x]
			if cl.r == 0 do continue
			if cl.st != st {
				write_sgr(&sb, cl.st)
				st = cl.st
			}
			strings.write_rune(&sb, cl.r)
		}
	}
	strings.write_string(&sb, "\x1b[0m")
	if ui.cursor_on do fmt.sbprintf(&sb, "\x1b[%d;%dH\x1b[?25h", ui.cursor.y + 1, ui.cursor.x + 1)
	strings.write_string(&sb, "\x1b[?2026l")
	tty_write(ui.tty, strings.to_string(sb))
	copy(prev.cells[:], cur.cells[:])
}

// ---- conversation entries -----------------------------------------------------------

Entry_Kind :: enum {User, Assistant, Thinking, Tool, Text}
Tool_State :: enum {Running, Ok, Error}

Entry :: struct {
	kind:      Entry_Kind,
	text:      strings.Builder, // prompt, reply, thinking, tool preview, or preformatted ANSI
	tool_id:   string,
	tool_name: string,
	result:    string,
	state:     Tool_State,
	gap:       bool, // a blank row above
	version:   int,
	cache:     [dynamic][]Cell,
	cache_key: [3]int, // width, version, detail
}

Ui :: struct {
	k:          ^h.Kernel,
	tty:        posix.FD,
	saved:      posix.termios,
	keys:       Key_Reader,
	ed:         Editor,
	sid:        string,
	title:      string,
	entries:    [dynamic]^Entry,
	open:       ^Entry, // the reply or thinking block being streamed
	out_entry:  ^Entry, // the command output being appended to
	scroll:     int,    // rows scrolled up from the bottom; 0 follows new output
	last_total: int,
	detail:     bool,   // ctrl+o: full tool output and thinking
	// conversation layout of the last frame, for mouse hit tests
	tr:         struct {x, y, w, hh, total, start, max_scroll, thumb, pos: int},
	selecting:  bool,   // the left button went down in the conversation
	sel_on:     bool,   // a selection is shown
	sel_a:      [2]int, // where the drag started: conversation row, column
	sel_b:      [2]int, // where it is now
	drag_bar:   bool,   // the scrollbar thumb is being dragged
	drag_grab:  int,    // row within the thumb that was grabbed
	foot:       struct {y: int, spans: [3]struct {x0, x1: int, cmd: string}}, // clickable status bar items
	held:       string, // the prompt being typed when a status bar click opened a picker
	foot_pick:  bool,   // that picker is open; closing it puts `held` back
	cur, prev:  Buf,
	redraw:     bool,
	cursor:     struct {x, y: int},
	cursor_on:  bool,
	last_draw:  time.Tick,
	busy:       bool, // a turn is running
	in_kernel:  bool, // a turn or command is running; the kernel is not reentrant
	in_tick:    bool,
	started:    time.Tick,
	turn_error: bool,
	queue:      [dynamic]string,
	quit:       bool,
	hint:       string,
	hint_at:    time.Tick,
	toast:      string, // brief confirmation box at the top right, such as a clipboard copy
	toast_at:   time.Tick,
	// approval prompt
	asking:     bool,
	ask_tool:   string,
	ask_text:   string,
	ask_sel:    int,
	ask_answer: h.Ask_Answer,
	// API key entry
	key_for:    string,
	key_label:  string,
	key_hint:   string,
	key_buf:    [dynamic]rune,
	mode_seen:  h.Permission_Mode, // last mode written to config
	// captured stdout and stderr
	mu:         sync.Mutex,
	out_r:      posix.FD,
	saved_fds:  [2]posix.FD,
	out_buf:    [dynamic]u8, // filled by the reader thread
	out_part:   [dynamic]u8,
	tick_arena: virtual.Arena,
}

g_ui: ^Ui

heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

entry_new :: proc(ui: ^Ui, kind: Entry_Kind, gap := true) -> ^Entry {
	e := new(Entry, heap())
	e.kind, e.gap = kind, gap
	e.text = strings.builder_make(heap())
	e.cache = make([dynamic][]Cell, heap())
	append(&ui.entries, e)
	ui.out_entry = nil
	return e
}

entry_add :: proc(e: ^Entry, s: string) {
	strings.write_string(&e.text, s)
	e.version += 1
}

entry_free :: proc(e: ^Entry) {
	strings.builder_destroy(&e.text)
	delete(e.tool_id, heap())
	delete(e.tool_name, heap())
	delete(e.result, heap())
	for r in e.cache do delete(r, heap())
	delete(e.cache)
	free(e, heap())
}

add_text :: proc(ui: ^Ui, ansi: string, gap := true) {
	entry_add(entry_new(ui, .Text, gap), ansi)
	ui.open = nil
}

clear_entries :: proc(ui: ^Ui) {
	for e in ui.entries do entry_free(e)
	clear(&ui.entries)
	ui.open, ui.out_entry = nil, nil
	ui.scroll, ui.last_total = 0, 0
}

find_tool :: proc(ui: ^Ui, id: string) -> ^Entry {
	#reverse for e in ui.entries do if e.kind == .Tool && e.tool_id == id do return e
	return nil
}

add_tool :: proc(ui: ^Ui, id, name, preview: string) {
	prev_tool := len(ui.entries) > 0 && ui.entries[len(ui.entries) - 1].kind == .Tool
	e := entry_new(ui, .Tool, !prev_tool)
	e.tool_id = strings.clone(id, heap())
	e.tool_name = strings.clone(name, heap())
	entry_add(e, preview)
	ui.open = nil
}

set_result :: proc(e: ^Entry, content: string, is_error: bool) {
	delete(e.result, heap())
	e.result = strings.clone(content, heap())
	e.state = .Error if is_error else .Ok
	e.version += 1
}

md_render_text :: proc(text: string) -> string {
	md: Md
	md_init(&md)
	defer {
		delete(md.line)
		strings.builder_destroy(&md.out)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, md_feed(&md, text))
	tail, _ := md_finish(&md)
	strings.write_string(&b, tail)
	return strings.to_string(b)
}

Piece :: struct {
	text: string,
	hang: int,
}

entry_pieces :: proc(ui: ^Ui, e: ^Entry) -> []Piece {
	out := make([dynamic]Piece, context.temp_allocator)
	text := strings.to_string(e.text)
	switch e.kind {
	case .User:
		body, _ := strings.replace_all(strings.trim_space(text), "\n", "\n  ", context.temp_allocator)
		append(&out, Piece{fmt.tprintf("%s%s› %s%s%s%s", ACCENT, BOLD, RESET, BOLD, body, RESET), 2})
	case .Assistant:
		append(&out, Piece{md_render_text(strings.trim_left(text, "\n ")), 0})
	case .Thinking:
		lines := strings.split_lines(strings.trim_space(text), context.temp_allocator)
		n := len(lines) if ui.detail else min(len(lines), 3)
		body := strings.join(lines[:n], "\n  ", context.temp_allocator)
		more := ""
		if n < len(lines) do more = fmt.tprintf("\n  … %d more lines · ctrl+o", len(lines) - n)
		append(&out, Piece{fmt.tprintf("\x1b[2;3m∴ %s%s%s", body, more, RESET), 2})
	case .Tool:
		dot := "\x1b[33m●"
		if e.state == .Ok do dot = "\x1b[32m●"
		if e.state == .Error do dot = "\x1b[31m●"
		append(&out, Piece{fmt.tprintf("%s%s %s%s%s %s%s%s", dot, RESET, BOLD, e.tool_name, RESET, DIM, h.first_line(text, 300), RESET), 2})
		if e.state == .Running {
			append(&out, Piece{DIM + "  ⎿ running…" + RESET, 4})
			break
		}
		body := strings.trim_space(h.strip_taint(e.result))
		if body == "" do break
		lines := strings.split_lines(body, context.temp_allocator)
		n := min(len(lines), 200 if ui.detail else 3)
		color := "\x1b[31m" if e.state == .Error else DIM
		for l, i in lines[:n] {
			append(&out, Piece{fmt.tprintf("%s  %s %s%s", color, "⎿" if i == 0 else " ", l, RESET), 4})
		}
		if n < len(lines) do append(&out, Piece{fmt.tprintf("%s    … %d more lines · ctrl+o%s", DIM, len(lines) - n, RESET), 4})
	case .Text:
		append(&out, Piece{text, 0})
	}
	return out[:]
}

entry_rows :: proc(ui: ^Ui, e: ^Entry, width: int) -> [][]Cell {
	key := [3]int{width, e.version, int(ui.detail)}
	if e.cache_key == key && len(e.cache) > 0 do return e.cache[:]
	for r in e.cache do delete(r, heap())
	clear(&e.cache)
	for p in entry_pieces(ui, e) do layout_ansi(&e.cache, p.text, width, p.hang, {}, heap())
	blank :: proc(r: []Cell) -> bool {
		for c in r do if c.r != ' ' && c.r != 0 do return false
		return true
	}
	for len(e.cache) > 1 && blank(e.cache[len(e.cache) - 1]) {
		delete(pop(&e.cache), heap())
	}
	e.cache_key = key
	return e.cache[:]
}

// Rebuilds the conversation from the session's event path (resume, rewind).
load_transcript :: proc(ui: ^Ui) {
	clear_entries(ui)
	if ui.sid == "" do return
	k := ui.k
	context.allocator = context.temp_allocator
	info, ok := h.session_get(&k.store, ui.sid)
	if !ok do return
	delete(ui.title, heap())
	ui.title = strings.clone(h.first_line(info.title, 60), heap())
	for ev in h.event_path(&k.store, info.head, context.temp_allocator) {
		v, _ := h.parse_json(ev.payload, context.temp_allocator)
		switch ev.kind {
		case "user", "steer":
			entry_add(entry_new(ui, .User), h.obj_str(v, "text"))
		case "assistant":
			for blk in h.obj_arr(v, "content") {
				switch h.obj_str(blk, "type") {
				case "text":
					if t := strings.trim_space(h.obj_str(blk, "text")); t != "" do entry_add(entry_new(ui, .Assistant), t)
				case "tool_use":
					inp, _ := h.obj_get(blk, "input")
					name := h.obj_str(blk, "name")
					add_tool(ui, h.obj_str(blk, "id"), name, h.tool_preview(name, inp))
				}
			}
		case "tool_result":
			if e := find_tool(ui, h.obj_str(v, "tool_use_id")); e != nil {
				set_result(e, h.obj_str(v, "content"), h.obj_bool(v, "is_error"))
			}
		case "compaction":
			add_text(ui, fmt.tprintf("%s· earlier context compacted (%s)%s", DIM, h.event_summary(ev), RESET))
		}
	}
	ui.open = nil
}

// ---- kernel callbacks ---------------------------------------------------------------

tui_sink :: proc(user: rawptr, u: h.Update) {
	ui := (^Ui)(user)
	context.allocator = heap()
	#partial switch u.kind {
	case .Text, .Thinking:
		kind: Entry_Kind = .Assistant if u.kind == .Text else .Thinking
		text := u.text
		if ui.open == nil || ui.open.kind != kind {
			text = strings.trim_left(text, "\n")
			if text == "" do return
			ui.open = entry_new(ui, kind)
		}
		entry_add(ui.open, text)
	case .Tool_Call:
		add_tool(ui, u.tool_id, u.tool_name, u.text)
	case .Tool_Result:
		if e := find_tool(ui, u.tool_id); e != nil do set_result(e, u.text, u.is_error)
	case .Notice:
		add_text(ui, fmt.tprintf("\x1b[33m· %s%s", u.text, RESET))
	case .Error:
		add_text(ui, fmt.tprintf("\x1b[31m✗ %s%s", u.text, RESET))
		ui.turn_error = true
	case .Turn_End:
		ui.open = nil
	}
	tui_tick(ui.k)
}

// Called by the kernel while a turn waits; reads keys and redraws.
tui_tick :: proc(k: ^h.Kernel) {
	ui := g_ui
	if ui == nil || ui.in_tick do return
	ui.in_tick = true
	defer ui.in_tick = false
	context.allocator = heap()
	context.temp_allocator = virtual.arena_allocator(&ui.tick_arena)
	defer free_all(context.temp_allocator)
	got := false
	for {
		key := next_key(&ui.keys, 0)
		if key.kind == .None && len(ui.keys.buf) == 0 do break
		ui_key(ui, key)
		got = true
	}
	if got || time.duration_milliseconds(time.tick_since(ui.last_draw)) >= 33 do frame(ui)
}

tui_ask :: proc(user: rawptr, sid, tool, summary: string) -> h.Ask_Answer {
	ui := (^Ui)(user)
	context.allocator = heap()
	context.temp_allocator = virtual.arena_allocator(&ui.tick_arena)
	ui.open = nil
	ui.asking = true
	ui.ask_tool = strings.clone(tool)
	ui.ask_text = strings.clone(strings.trim_prefix(summary, fmt.tprintf("%s: ", tool)))
	ui.ask_sel = 0
	ui.ask_answer = .No
	for ui.asking {
		free_all(context.temp_allocator)
		frame(ui)
		ui_key(ui, next_key(&ui.keys, 250))
	}
	delete(ui.ask_tool)
	delete(ui.ask_text)
	ui.ask_tool, ui.ask_text = "", ""
	return ui.ask_answer
}

// Moves what the redirected stdout/stderr received into the conversation.
drain_output :: proc(ui: ^Ui) {
	sync.mutex_lock(&ui.mu)
	if len(ui.out_buf) == 0 {
		sync.mutex_unlock(&ui.mu)
		return
	}
	append(&ui.out_part, ..ui.out_buf[:])
	clear(&ui.out_buf)
	sync.mutex_unlock(&ui.mu)
	for {
		i := strings.index_byte(string(ui.out_part[:]), '\n')
		if i < 0 do break
		line := string(ui.out_part[:i])
		e := ui.out_entry
		if e == nil || len(ui.entries) == 0 || ui.entries[len(ui.entries) - 1] != e {
			after_text := len(ui.entries) > 0 && ui.entries[len(ui.entries) - 1].kind == .Text
			e = entry_new(ui, .Text, !after_text)
			ui.out_entry = e
			ui.open = nil
		} else {
			entry_add(e, "\n")
		}
		entry_add(e, line)
		remove_range(&ui.out_part, 0, i + 1)
	}
}

out_reader :: proc(data: rawptr) {
	ui := (^Ui)(data)
	buf: [4096]u8
	for {
		n := posix.read(ui.out_r, &buf[0], len(buf))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return
		sync.mutex_lock(&ui.mu)
		append(&ui.out_buf, ..buf[:n])
		sync.mutex_unlock(&ui.mu)
	}
}

// ---- input --------------------------------------------------------------------------

input_width :: proc(ui: ^Ui) -> int {
	return max(ui.cur.w - 6, 10)
}

set_hint :: proc(ui: ^Ui, s: string) {
	delete(ui.hint, heap())
	ui.hint = strings.clone(s, heap())
	ui.hint_at = time.tick_now()
}

cancel_turn :: proc(ui: ^Ui) {
	sync.atomic_store(&ui.k.cancel, true)
	set_hint(ui, "cancelling…")
}

ui_key :: proc(ui: ^Ui, key: Key) {
	if key.kind == .None do return
	if ui.asking {
		approval_key(ui, key)
		return
	}
	if ui.key_for != "" {
		secret_key(ui, key)
		return
	}
	#partial switch key.kind {
	case .Mouse_Down, .Mouse_Drag, .Mouse_Up:
		mouse(ui, key)
		return
	case .Wheel_Up, .Wheel_Down, .Page_Up, .Page_Down:
	case:
		ui.sel_on = false
	}
	page := max(ui.cur.h - 8, 3)
	#partial switch key.kind {
	case .Page_Up:    ui.scroll += page; return
	case .Page_Down:  ui.scroll = max(ui.scroll - page, 0); return
	case .Wheel_Up:   ui.scroll += 3; return
	case .Wheel_Down: ui.scroll = max(ui.scroll - 3, 0); return
	case .Ctrl_O:
		ui.detail = !ui.detail
		return
	case .Ctrl_L:
		ui.redraw = true
		return
	case .Ctrl_Z:
		suspend(ui)
		return
	}
	menu := build_menu(&ui.ed, ui.k, ui.sid, ui.in_kernel)
	if ui.busy && len(ui.ed.draft) == 0 && !menu.visible {
		#partial switch key.kind {
		case .Ctrl_C:
			cancel_turn(ui)
			return
		case .Esc:
			if armed(ui.ed.esc_at, 1) {
				ui.ed.esc_at = {}
				cancel_turn(ui)
			} else {
				ui.ed.esc_at = time.tick_now()
			}
			return
		}
	}
	switch handle_key(&ui.ed, ui.k, &menu, key, input_width(ui)) {
	case .None:
	case .Submit:
		submit(ui)
	case .Exit:
		if ui.in_kernel do cancel_turn(ui)
		ui.quit = true
	}
	if ui.foot_pick && (len(ui.ed.draft) == 0 || ui.ed.dismissed) { // the picker was used or closed
		set_draft(&ui.ed, ui.held)
		ui.ed.dismissed = true
		delete(ui.held, heap())
		ui.held = ""
		ui.foot_pick = false
	}
}

// Opens a command's picker in the input box, as if "/cmd " had been typed.
// A prompt being typed is held and comes back when the picker closes.
open_picker :: proc(ui: ^Ui, cmd: string) {
	if ui.in_kernel {
		set_hint(ui, fmt.tprintf("/%s opens when the turn ends", cmd))
		return
	}
	draft := utf8.runes_to_string(ui.ed.draft[:], context.temp_allocator)
	if !ui.foot_pick {
		ui.held = strings.clone(draft if !strings.has_prefix(draft, "/") else "", heap())
		ui.foot_pick = true
	}
	set_draft(&ui.ed, fmt.tprintf("/%s ", cmd))
}

approval_key :: proc(ui: ^Ui, key: Key) {
	pick := -1
	#partial switch key.kind {
	case .Rune:
		switch key.r {
		case '1', 'y', 'Y': pick = 0
		case '2', 'a', 'A': pick = 1
		case '3', 'n', 'N': pick = 2
		}
	case .Left, .Up, .Shift_Tab: ui.ask_sel = (ui.ask_sel + 2) % 3
	case .Right, .Down, .Tab:    ui.ask_sel = (ui.ask_sel + 1) % 3
	case .Enter:                 pick = ui.ask_sel
	case .Esc, .Eof:             pick = 2
	case .Ctrl_C:
		pick = 2
		cancel_turn(ui)
	}
	if pick < 0 do return
	answers := [3]h.Ask_Answer{.Yes, .Always, .No}
	ui.ask_answer = answers[pick]
	switch pick {
	case 0: add_text(ui, fmt.tprintf("\x1b[32m✓%s allowed %s%s%s", RESET, BOLD, ui.ask_tool, RESET))
	case 1: add_text(ui, fmt.tprintf("\x1b[32m✓%s always allowing %s%s%s this session", RESET, BOLD, ui.ask_tool, RESET))
	case 2: add_text(ui, fmt.tprintf("\x1b[31m✗%s denied %s%s%s", RESET, BOLD, ui.ask_tool, RESET))
	}
	ui.asking = false
}

secret_key :: proc(ui: ^Ui, key: Key) {
	close :: proc(ui: ^Ui) {
		for &r in ui.key_buf do r = 0
		clear(&ui.key_buf)
		delete(ui.key_for, heap())
		delete(ui.key_label, heap())
		delete(ui.key_hint, heap())
		ui.key_for, ui.key_label, ui.key_hint = "", "", ""
	}
	#partial switch key.kind {
	case .Rune:
		append(&ui.key_buf, key.r)
	case .Paste:
		for r in strings.trim_space(key.text) do if r >= 0x20 do append(&ui.key_buf, r)
	case .Backspace:
		if len(ui.key_buf) > 0 do pop(&ui.key_buf)
	case .Ctrl_U, .Word_Backspace:
		clear(&ui.key_buf)
	case .Enter:
		if len(ui.key_buf) == 0 do return
		k := utf8.runes_to_string(ui.key_buf[:], heap())
		defer {
			mem_zero(raw_data(k), len(k))
			delete(k, heap())
		}
		provider_save_key(ui.k, ui.key_for, k)
		close(ui)
		take_next_draft(ui)
	case .Esc, .Ctrl_C, .Ctrl_D, .Eof:
		add_text(ui, DIM + "key entry cancelled" + RESET, false)
		if ui.key_for == "opencode" do set_draft(&ui.ed, "/model opencode/")
		close(ui)
	}
}

mem_zero :: proc(p: rawptr, n: int) {
	b := ([^]u8)(p)
	for i in 0 ..< n do b[i] = 0
}

take_next_draft :: proc(ui: ^Ui) {
	if g_next_draft == "" do return
	set_draft(&ui.ed, g_next_draft)
	delete(g_next_draft)
	g_next_draft = ""
}

submit :: proc(ui: ^Ui) {
	text := strings.trim_space(utf8.runes_to_string(ui.ed.draft[:], context.temp_allocator))
	set_draft(&ui.ed, "")
	if text == "" do return
	history_add(&ui.ed, text)
	ui.ed.hist_idx = len(ui.ed.history)
	ui.scroll = 0
	if text[0] == '/' {
		run_command(ui, text)
		return
	}
	if ui.in_kernel {
		append(&ui.queue, strings.clone(text, heap()))
		set_hint(ui, "queued · runs when this turn ends")
		return
	}
	run_turn(ui, text)
}

run_command :: proc(ui: ^Ui, line: string) {
	name := strings.fields(line, context.temp_allocator)[0][1:]
	cmd := find_command(name)
	if ui.in_kernel && cmd != nil && cmd.name == "exit" {
		cancel_turn(ui)
		ui.quit = true
		return
	}
	if ui.in_kernel && (cmd == nil || cmd.name != "help") {
		set_hint(ui, "commands wait for the turn: ctrl+c cancels it")
		return
	}
	if cmd != nil && cmd.name == "new" {
		clear_entries(ui)
		delete(ui.title, heap())
		ui.title = ""
		delete(ui.sid, heap())
		ui.sid = ""
		return
	}
	add_text(ui, fmt.tprintf("%s› %s%s", DIM, line, RESET))
	ui.in_kernel = true
	sid := ui.sid
	quit := repl_command(ui.k, &sid, line)
	ui.in_kernel = false
	if sid != ui.sid {
		delete(ui.sid, heap())
		ui.sid = strings.clone(sid, heap())
	}
	if quit {
		ui.quit = true
		return
	}
	if cmd != nil && (cmd.name == "resume" || cmd.name == "rewind") {
		load_transcript(ui)
		add_text(ui, fmt.tprintf("%s› %s%s", DIM, line, RESET))
	}
	take_next_draft(ui)
	if g_need_key != "" {
		ui.key_for = g_need_key
		g_need_key = ""
		p := ui.k.catalog.providers[ui.key_for]
		ui.key_label = strings.clone(fmt.tprintf("%s API key", p.name if p.name != "" else p.id), heap())
		ui.key_hint = strings.clone(provider_key_hint(p), heap())
	}
}

run_turn :: proc(ui: ^Ui, text: string) {
	k := ui.k
	if ui.sid == "" {
		s, err := h.kernel_new_session(k)
		if err != "" {
			add_text(ui, fmt.tprintf("\x1b[31m✗ %s%s", err, RESET))
			return
		}
		ui.sid = strings.clone(s, heap())
	}
	if ui.title == "" do ui.title = strings.clone(h.first_line(text, 60), heap())
	entry_add(entry_new(ui, .User), text)
	ui.open = nil
	ui.busy, ui.in_kernel, ui.turn_error = true, true, false
	sync.atomic_store(&g_busy, true)
	ui.started = time.tick_now()
	frame(ui)
	res := h.kernel_prompt(k, ui.sid, text)
	sync.atomic_store(&g_busy, false)
	ui.busy, ui.in_kernel = false, false
	ui.open = nil
	if res.err != "" && !ui.turn_error do add_text(ui, fmt.tprintf("\x1b[31m✗ %s%s", res.err, RESET))
	if res.stop_reason == "cancelled" do add_text(ui, "\x1b[33m· cancelled" + RESET)
	secs := time.duration_seconds(time.tick_since(ui.started))
	add_text(ui, fmt.tprintf("%s%s · %d step%s · %.1fs%s%s", DIM, k.cfg.model, res.steps, res.steps == 1 ? "" : "s", secs, usage_suffix(res), RESET), res.stop_reason == "cancelled" ? false : true)
}

suspend :: proc(ui: ^Ui) {
	screen_leave(ui)
	term_restore(ui.tty, &ui.saved)
	posix.kill(posix.getpid(), .SIGTSTP)
	term_raw(ui.tty, &ui.saved)
	screen_enter(ui)
}

// ---- drawing ------------------------------------------------------------------------

SPINNER :: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"

spinner :: proc(t: time.Tick) -> string {
	i := int(time.duration_milliseconds(time.tick_since(t)) / 80) % 10
	frames := SPINNER
	return frames[i * 3:][:3]
}

home_path :: proc(p: string) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if home != "" && strings.has_prefix(p, home) do return fmt.tprintf("~%s", p[len(home):])
	return p
}

frame :: proc(ui: ^Ui) {
	drain_output(ui)
	if ui.k.cfg.mode != ui.mode_seen { // shift+tab or /mode: keep it for later runs
		ui.mode_seen = ui.k.cfg.mode
		if path, err := h.config_set(&ui.k.cfg, "permission_mode", mode_name(ui.k.cfg.mode)); err != "" {
			set_hint(ui, err)
		} else {
			set_hint(ui, fmt.tprintf("mode saved to %s", home_path(path)))
		}
	}
	cols, rows := term_size()
	if cols != ui.cur.w || rows != ui.cur.h || ui.redraw {
		buf_resize(&ui.cur, cols, rows, Cell{' ', {}})
		buf_resize(&ui.prev, cols, rows, Cell{-1, {}})
		tty_write(ui.tty, "\x1b[0m\x1b[2J")
		ui.redraw = false
	} else {
		for &cl in ui.cur.cells do cl = Cell{' ', {}}
	}
	b := &ui.cur
	W, H := b.w, b.h
	ui.cursor_on = false
	defer {
		flush(ui)
		ui.last_draw = time.tick_now()
	}
	if W < 24 || H < 8 {
		buf_text(b, 0, 0, "terminal too small", {fg = YELLOW})
		return
	}
	k := ui.k

	// input box
	iw := input_width(ui)
	lines, crow, ccol := layout(ui.ed.draft[:], ui.ed.cur, iw)
	max_in := max(1, min(8, H / 3))
	vs := clamp(crow - max_in + 1, 0, max(0, len(lines) - max_in))
	ve := min(len(lines), vs + max_in)
	box_h := ve - vs + 2
	status_y := H - 1
	box_y := status_y - box_h

	draw_header(ui, W)
	draw_transcript(ui, 2, 1, W - 4, box_y - 1)
	if ui.toast != "" && armed(ui.toast_at, 2) {
		msg := fmt.tprintf("✓ %s", ui.toast)
		tw := str_width(msg) + 4
		if tw < W - 4 && box_y > 4 {
			draw_box(b, W - 3 - tw, 1, tw, 3, {fg = GREEN})
			buf_text(b, W - 1 - tw, 2, msg, {fg = GREEN, attrs = {.Bold}})
		}
	}

	border := Style{fg = CYAN} if !ui.busy else Style{fg = BORDER}
	title, title_st := "", Style{}
	if ui.busy {
		title = fmt.tprintf("%s working %.0fs", spinner(ui.started), time.duration_seconds(time.tick_since(ui.started)))
		title_st = {fg = YELLOW}
	}
	foot := ""
	if len(ui.queue) > 0 do foot = fmt.tprintf("%d queued", len(ui.queue))
	draw_box(b, 0, box_y, W, box_h, border, title, title_st, foot)
	for ri in vs ..< ve {
		y := box_y + 1 + ri - vs
		if ri == 0 do buf_text(b, 2, y, "›", {fg = CYAN, attrs = {.Bold}})
		row := lines[ri]
		x := 4
		for i in row.start ..< row.end {
			x = buf_text(b, x, y, string_of(ui.ed.draft[i]), {}, W - 2 - x)
		}
	}
	if len(ui.ed.draft) == 0 {
		ph := "Ask anything, or type / for commands"
		if ui.in_kernel do ph = "Type to queue a follow-up · ctrl+c cancels the turn"
		buf_text(b, 4, box_y + 1, ph, {fg = GRAY}, W - 6)
	}
	ui.cursor = {4 + ccol, box_y + 1 + crow - vs}
	ui.cursor_on = true

	// pop-ups above the input box
	menu := build_menu(&ui.ed, k, ui.sid, ui.in_kernel)
	right := ""
	switch {
	case ui.asking:
		draw_approval(ui, box_y)
		ui.cursor_on = false
		right = "1/y yes · 2/a always · 3/n no"
	case ui.key_for != "":
		draw_key_entry(ui, box_y)
		right = "enter save · esc cancel"
	case menu.visible:
		draw_menu(ui, &menu, box_y)
		right = "↑↓ move · tab complete · enter select · esc close"
	}
	draw_status(ui, status_y, right)
}

string_of :: proc(r: rune) -> string {
	if r == '\t' do return "    "
	return utf8.runes_to_string({r}, context.temp_allocator)
}

draw_header :: proc(ui: ^Ui, W: int) {
	b := &ui.cur
	bar := Style{bg = BAR_BG}
	buf_fill(b, 0, 0, W, 1, bar)
	x := buf_text(b, 1, 0, "●", {fg = CYAN, bg = BAR_BG})
	x = buf_text(b, x + 1, 0, "oi", {bg = BAR_BG, attrs = {.Bold}})
	x = buf_text(b, x + 1, 0, VERSION, {fg = GRAY, bg = BAR_BG})
	x = buf_text(b, x + 2, 0, home_path(ui.k.cfg.cwd), {fg = GRAY, bg = BAR_BG}, W / 2 - x)
	if ui.title != "" {
		t := ui.title
		tw := min(str_width(t), W - x - 4)
		if tw > 8 do buf_text(b, W - 1 - tw, 0, t, {bg = BAR_BG}, tw)
	}
}

transcript_rows :: proc(ui: ^Ui, w: int) -> [dynamic][]Cell {
	rows := make([dynamic][]Cell, context.temp_allocator)
	for e, i in ui.entries {
		if e.gap && i > 0 do append(&rows, nil)
		append(&rows, ..entry_rows(ui, e, w))
	}
	return rows
}

// The selection as ordered (first, last) points, inclusive.
sel_range :: proc(ui: ^Ui) -> (a, b: [2]int) {
	a, b = ui.sel_a, ui.sel_b
	if b[0] < a[0] || (b[0] == a[0] && b[1] < a[1]) do a, b = b, a
	return
}

// The conversation area plus a 1-column scrollbar at its right edge.
draw_transcript :: proc(ui: ^Ui, x, y, w, hh: int) {
	ui.tr = {x = x, y = y, w = w, hh = hh}
	if hh <= 0 do return
	b := &ui.cur
	if len(ui.entries) == 0 {
		draw_welcome(ui, x, y, w, hh)
		return
	}
	rows := transcript_rows(ui, w)
	total := len(rows)
	if ui.scroll > 0 && total > ui.last_total do ui.scroll += total - ui.last_total
	ui.last_total = total
	max_scroll := max(0, total - hh)
	ui.scroll = clamp(ui.scroll, 0, max_scroll)
	start := max(0, total - hh - ui.scroll)
	for i in 0 ..< min(hh, total - start) do buf_cells(b, x, y + i, rows[start + i], w)
	if ui.sel_on {
		sa, sb := sel_range(ui)
		for i in 0 ..< min(hh, total - start) {
			r := start + i
			if r < sa[0] || r > sb[0] do continue
			c0 := sa[1] if r == sa[0] else 0
			c1 := sb[1] + 1 if r == sb[0] else max(len(rows[r]), 1)
			for cx in max(c0, 0) ..< min(c1, w) {
				cl := &b.cells[(y + i) * b.w + x + cx]
				cl.st.attrs ~= {.Reverse}
			}
		}
	}
	thumb, pos := 0, 0
	if total > hh {
		thumb = max(1, hh * hh / total)
		pos = (start * (hh - thumb)) / max(max_scroll, 1)
		for i in 0 ..< hh {
			on := i >= pos && i < pos + thumb
			bg := (pal(250) if ui.drag_bar else pal(244)) if on else BAR_BG
			buf_fill(b, x + w + 1, y + i, 1, 1, {bg = bg})
		}
	}
	ui.tr = {x, y, w, hh, total, start, max_scroll, thumb, pos}
}

// Left-button drags select conversation text (copied on release) or move
// the scrollbar thumb; a click on the scrollbar track jumps there.
mouse :: proc(ui: ^Ui, key: Key) {
	t := &ui.tr
	in_rows := key.y >= t.y && key.y < t.y + t.hh
	#partial switch key.kind {
	case .Mouse_Down:
		ui.sel_on = false
		if key.y == ui.foot.y {
			for sp in ui.foot.spans do if sp.cmd != "" && key.x >= sp.x0 && key.x < sp.x1 do open_picker(ui, sp.cmd)
			return
		}
		if t.total > t.hh && in_rows && key.x > t.x + t.w {
			off := key.y - t.y
			ui.drag_bar = true
			ui.drag_grab = off - t.pos if off >= t.pos && off < t.pos + t.thumb else t.thumb / 2
			scroll_to_thumb(ui, off)
			return
		}
		if in_rows && key.x >= t.x - 1 && key.x < t.x + t.w && len(ui.entries) > 0 {
			ui.selecting = true
			p := [2]int{t.start + key.y - t.y, max(key.x - t.x, 0)}
			ui.sel_a, ui.sel_b = p, p
		}
	case .Mouse_Drag:
		if ui.drag_bar {
			scroll_to_thumb(ui, key.y - t.y)
			return
		}
		if !ui.selecting do return
		y := key.y
		if y < t.y { // past the top or bottom edge: scroll along
			ui.scroll += 1
			y = t.y
		} else if y >= t.y + t.hh {
			ui.scroll = max(ui.scroll - 1, 0)
			y = t.y + t.hh - 1
		}
		ui.sel_b = {t.start + y - t.y, clamp(key.x - t.x, 0, t.w - 1)}
		ui.sel_on = ui.sel_b != ui.sel_a
	case .Mouse_Up:
		ui.drag_bar = false
		if ui.selecting {
			ui.selecting = false
			if ui.sel_on do copy_selection(ui)
		}
	}
}

scroll_to_thumb :: proc(ui: ^Ui, off: int) {
	t := &ui.tr
	span := max(t.hh - t.thumb, 1)
	pos := clamp(off - ui.drag_grab, 0, span)
	ui.scroll = t.max_scroll - pos * t.max_scroll / span
}

selection_text :: proc(ui: ^Ui) -> string {
	rows := transcript_rows(ui, ui.tr.w)
	sa, sb := sel_range(ui)
	out := strings.builder_make(context.temp_allocator)
	for r in max(sa[0], 0) ..= min(sb[0], len(rows) - 1) {
		row := rows[r]
		c0 := sa[1] if r == sa[0] else 0
		c1 := min(sb[1] + 1 if r == sb[0] else len(row), len(row))
		line := strings.builder_make(context.temp_allocator)
		for cx in max(c0, 0) ..< c1 do if row[cx].r != 0 do strings.write_rune(&line, row[cx].r)
		if r > sa[0] do strings.write_byte(&out, '\n')
		strings.write_string(&out, strings.trim_right(strings.to_string(line), " "))
	}
	return strings.to_string(out)
}

// Copies with OSC 52 (the terminal's clipboard, which also works over SSH)
// and with the desktop's clipboard tool when there is one.
copy_selection :: proc(ui: ^Ui) {
	text := selection_text(ui)
	if text == "" do return
	tty_write(ui.tty, fmt.tprintf("\x1b]52;c;%s\x07", base64.encode(transmute([]u8)text, allocator = context.temp_allocator)))
	tools: [][]string
	when ODIN_OS == .Darwin {
		tools = {{"pbcopy"}}
	} else {
		if os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" {
			tools = {{"wl-copy"}}
		} else if os.get_env("DISPLAY", context.temp_allocator) != "" {
			tools = {{"xclip", "-selection", "clipboard"}, {"xsel", "--clipboard", "--input"}}
		}
	}
	for cmd in tools {
		r, w, perr := os.pipe()
		if perr != nil do break
		p, err := os.process_start(os.Process_Desc{command = cmd, stdin = r})
		os.close(r)
		if err != nil {
			os.close(w)
			continue
		}
		os.write(w, transmute([]u8)text)
		os.close(w)
		_, _ = os.process_wait(p)
		break
	}
	n := utf8.rune_count(text)
	delete(ui.toast, heap())
	ui.toast = fmt.aprintf("Copied %d character%s to the clipboard", n, n == 1 ? "" : "s", allocator = heap())
	ui.toast_at = time.tick_now()
}

draw_welcome :: proc(ui: ^Ui, x, y, w, hh: int) {
	b := &ui.cur
	k := ui.k
	eff := h.model_effort(k.model, k.cfg.effort)
	model := k.cfg.model if eff == "" else fmt.tprintf("%s · %s", k.cfg.model, eff)
	Line :: struct {
		key, val: string,
	}
	info := []Line{
		{"model", model},
		{"mode", mode_name(k.cfg.mode)},
		{"sandbox", k.cfg.sandbox == .Off ? "off" : h.sandbox_describe()},
		{"cwd", home_path(k.cfg.cwd)},
	}
	keys := []Line{
		{"/", "browse commands"},
		{"/provider", "connect a model provider"},
		{"/resume", "pick up an earlier session"},
		{"shift+tab", "change the permission mode"},
	}
	n := 3 + len(info) + 1 + len(keys)
	bw := min(w, 60)
	bx := x + (w - bw) / 2
	by := y + max(0, (hh - n) / 2)
	cx := buf_text(b, bx, by, "●", {fg = CYAN})
	cx = buf_text(b, cx + 1, by, "oi", {attrs = {.Bold}})
	buf_text(b, cx + 1, by, VERSION, {fg = GRAY})
	buf_text(b, bx, by + 1, "a coding agent in one native binary", {fg = GRAY}, bw)
	row := by + 3
	for l in info {
		buf_text(b, bx, row, l.key, {fg = GRAY})
		buf_text(b, bx + 11, row, l.val, {}, bw - 11)
		row += 1
	}
	row += 1
	for l in keys {
		buf_text(b, bx, row, l.key, {fg = CYAN})
		buf_text(b, bx + 11, row, l.val, {fg = GRAY}, bw - 11)
		row += 1
	}
}

draw_menu :: proc(ui: ^Ui, menu: ^Menu, box_y: int) {
	b := &ui.cur
	e := &ui.ed
	n := len(menu.items)
	mrows := min(MENU_ROWS, n, max(box_y - 3, 1))
	if e.sel < 0 do e.sel = default_sel(menu)
	e.sel = clamp(e.sel, 0, n - 1)
	if e.sel < e.scroll do e.scroll = e.sel
	if e.sel >= e.scroll + mrows do e.scroll = e.sel - mrows + 1
	e.scroll = clamp(e.scroll, 0, n - mrows)
	hh := mrows + 2
	y := box_y - hh
	title := fmt.tprintf("%s %d", menu.noun, n)
	if menu.cmd_phase && len(e.draft) == 1 do title = fmt.tprintf("%s · type to filter", title)
	foot := ""
	if n > mrows do foot = fmt.tprintf("%d–%d of %d", e.scroll + 1, e.scroll + mrows, n)
	draw_box(b, 0, y, b.w, hh, {fg = BORDER}, title, {fg = CYAN, attrs = {.Bold}}, foot)
	lw := 0
	for i in e.scroll ..< e.scroll + mrows do lw = max(lw, str_width(menu.items[i].label))
	lw = min(lw, max(b.w / 2, 12))
	for i in e.scroll ..< e.scroll + mrows {
		it := menu.items[i]
		ry := y + 1 + i - e.scroll
		sel := i == e.sel
		bg: u32 = SEL_BG if sel else 0
		if sel do buf_fill(b, 1, ry, b.w - 2, 1, {bg = bg})
		buf_text(b, 2, ry, "›" if sel else " ", {fg = CYAN, bg = bg, attrs = {.Bold}})
		buf_text(b, 4, ry, it.label, {fg = CYAN if sel else 0, bg = bg, attrs = {.Bold} if sel else {}}, lw)
		x := 4 + lw + 3
		if !menu.cmd_phase {
			if it.current do buf_text(b, x, ry, "✓", {fg = GREEN, bg = bg})
			x += 2
		}
		buf_text(b, x, ry, it.desc, {fg = 0 if sel else GRAY, bg = bg}, b.w - 2 - x)
	}
}

draw_approval :: proc(ui: ^Ui, box_y: int) {
	b := &ui.cur
	w := b.w
	rows := make([dynamic][]Cell, context.temp_allocator)
	layout_ansi(&rows, ui.ask_text, w - 6, 2, {}, context.temp_allocator)
	if len(rows) > 8 {
		resize(&rows, 8)
		rows[7] = nil
	}
	hh := len(rows) + 4
	y := max(1, box_y - hh)
	draw_box(b, 0, y, w, hh, {fg = YELLOW}, fmt.tprintf("Allow %s?", ui.ask_tool), {fg = YELLOW, attrs = {.Bold}}, "enter confirm · esc deny")
	for r, i in rows {
		if r == nil {
			buf_text(b, 3, y + 1 + i, "…", {fg = GRAY})
			continue
		}
		buf_cells(b, 3, y + 1 + i, r, w - 6)
	}
	labels := [3]string{"Yes", fmt.tprintf("Always allow %s", ui.ask_tool), "No"}
	x := 3
	oy := y + hh - 2
	for l, i in labels {
		sel := i == ui.ask_sel
		st := Style{fg = 0 if sel else GRAY, bg = SEL_BG if sel else 0, attrs = {.Bold} if sel else {}}
		x = buf_text(b, x, oy, fmt.tprintf(" %d %s ", i + 1, l), st, w - 4 - x) + 2
	}
}

draw_key_entry :: proc(ui: ^Ui, box_y: int) {
	b := &ui.cur
	w := b.w
	hh := 5
	y := max(1, box_y - hh)
	draw_box(b, 0, y, w, hh, {fg = CYAN}, ui.key_label, {fg = CYAN, attrs = {.Bold}}, "hidden · enter save · esc cancel")
	buf_text(b, 3, y + 1, ui.key_hint, {fg = GRAY}, w - 6)
	buf_text(b, 3, y + 3, "›", {fg = CYAN, attrs = {.Bold}})
	n := min(len(ui.key_buf), w - 8)
	x := 5
	for _ in 0 ..< n do x = buf_text(b, x, y + 3, "•", {})
	ui.cursor = {x, y + 3}
	ui.cursor_on = true
}

draw_status :: proc(ui: ^Ui, y: int, right_in: string) {
	b := &ui.cur
	k := ui.k
	W := b.w
	badge := Style{fg = pal(255), bg = pal(240)}
	switch k.cfg.mode {
	case .Ask:
	case .Auto:      badge = {fg = pal(16), bg = YELLOW}
	case .Read_Only: badge = {fg = pal(16), bg = BLUE}
	}
	x := buf_text(b, 0, y, fmt.tprintf(" %s ", mode_name(k.cfg.mode)), badge)
	left := k.cfg.model
	eff := h.model_effort(k.model, k.cfg.effort)
	if eff != "" do left = fmt.tprintf("%s · %s", left, eff)
	ui.foot.y = y
	ui.foot.spans[0] = {0, x, "mode"}
	mx := x + 1 + str_width(k.cfg.model)
	ui.foot.spans[1] = {x + 1, mx, "model"}
	ui.foot.spans[2] = {mx + 3, mx + 3 + str_width(eff), "effort"} if eff != "" else {}
	left = fmt.tprintf("%s · %s", left, ui.sid != "" ? h.short_id(ui.sid) : "new session")
	right := right_in
	switch {
	case armed(ui.ed.ctrl_c_at, 2): right = "press ctrl+c again to exit"
	case armed(ui.ed.esc_at, 1):    right = ui.busy && len(ui.ed.draft) == 0 ? "press esc again to cancel" : "press esc again to clear"
	case ui.hint != "" && armed(ui.hint_at, 3): right = ui.hint
	case right == "" && ui.scroll > 0: right = fmt.tprintf("↓ %d more lines · pgdn", ui.scroll)
	case right == "" && ui.busy:    right = "ctrl+c cancel · ctrl+o detail"
	case right == "":               right = "/ commands · shift+tab mode · ctrl+o detail"
	}
	rw := str_width(right)
	x = buf_text(b, x + 1, y, left, {fg = GRAY}, W - x - 1 - (rw + 2 if rw + 2 < W * 2 / 3 else 0))
	if x + 2 + rw <= W - 1 do buf_text(b, W - 1 - rw, y, right, {fg = GRAY})
}

// ---- lifecycle ----------------------------------------------------------------------

screen_enter :: proc(ui: ^Ui) {
	tty_write(ui.tty, "\x1b[?1049h\x1b[?7l\x1b[?25l\x1b[?2004h\x1b[?1002h\x1b[?1006h")
	ui.redraw = true
}

screen_leave :: proc(ui: ^Ui) {
	tty_write(ui.tty, "\x1b[?1006l\x1b[?1002l\x1b[?2004l\x1b[0m\x1b[?7h\x1b[?25h\x1b[?1049l")
}

// Runs the interactive session; ok is false when there is no terminal to use.
tui_run :: proc(k: ^h.Kernel, cli: ^Cli, sid: string) -> (code: int, ok: bool) {
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return 0, false
	ui := new(Ui)
	ui.k = k
	ui.tty = posix.FD(os.fd(tty))
	if !term_raw(ui.tty, &ui.saved) do return 0, false
	g_ui = ui
	g_tty_fd = ui.tty
	ui.keys.fd = ui.tty
	ui.entries = make([dynamic]^Entry, heap())
	ui.queue = make([dynamic]string, heap())
	ui.out_buf = make([dynamic]u8, heap())
	ui.out_part = make([dynamic]u8, heap())
	ui.key_buf = make([dynamic]rune, heap())
	_ = virtual.arena_init_growing(&ui.tick_arena)
	editor_init(&ui.ed, k)
	ui.sid = strings.clone(sid, heap())

	// stdout and stderr feed the conversation while the screen is up
	fds: [2]posix.FD
	if posix.pipe(&fds) == .OK {
		ui.saved_fds = {posix.dup(1), posix.dup(2)}
		posix.dup2(fds[1], 1)
		posix.dup2(fds[1], 2)
		posix.close(fds[1])
		ui.out_r = fds[0]
		thread.create_and_start_with_data(ui, out_reader, self_cleanup = true)
	}
	ui.mode_seen = k.cfg.mode
	h.kernel_unsubscribe(k, cli.sink_id)
	h.kernel_subscribe(k, tui_sink, ui)
	k.asker = h.Asker{tui_ask, ui}
	k.tick_hook = tui_tick
	screen_enter(ui)
	if ui.sid != "" do load_transcript(ui)

	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	for !ui.quit {
		free_all(context.temp_allocator)
		if len(ui.queue) > 0 && !ui.in_kernel {
			text := ui.queue[0]
			ordered_remove(&ui.queue, 0)
			run_turn(ui, text)
			delete(text, heap())
			continue
		}
		frame(ui)
		timeout := 250
		if armed(ui.ed.ctrl_c_at, 2) || armed(ui.ed.esc_at, 1) || armed(ui.hint_at, 3) || armed(ui.toast_at, 2) do timeout = 100
		ui_key(ui, next_key(&ui.keys, timeout))
	}

	k.tick_hook = nil
	screen_leave(ui)
	term_restore(ui.tty, &ui.saved)
	if ui.saved_fds != {} {
		posix.dup2(ui.saved_fds[0], 1)
		posix.dup2(ui.saved_fds[1], 2)
	}
	if ui.sid != "" do fmt.eprintfln("\x1b[2msession %s · resume with: oi -s %s\x1b[0m", ui.sid, h.short_id(ui.sid))
	return 0, true
}
