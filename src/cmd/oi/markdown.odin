package main

// Streaming Markdown → ANSI for assistant replies on a terminal. Text is
// rendered as it arrives: only the start of a line (until its block kind is
// known) and a trailing '*' wait for more input. Inline styles end at the end
// of a line, so a stray marker cannot restyle the rest of the reply.

import "base:runtime"
import "core:fmt"
import "core:strings"

Md_Block :: enum {
	Para, Heading, Quote, Bullet, Code, Fence_Open, Fence_Close, Rule,
}

Md :: struct {
	line:    [dynamic]u8, // the current line, rendered up to `done`
	done:    int,
	start:   int, // where the block's text starts, after its markup
	block:   Md_Block,
	level:   int, // heading level
	decided: bool,
	col:     bool, // something visible is printed on the current line
	fence:   bool,
	bold, italic, code: bool,
	out:     strings.Builder,
}

md_init :: proc(md: ^Md) {
	md.line = make([dynamic]u8, runtime.heap_allocator())
	md.out = strings.builder_make(runtime.heap_allocator())
}

// Renders a chunk of streamed text; returns what to print.
md_feed :: proc(md: ^Md, text: string) -> string {
	strings.builder_reset(&md.out)
	append(&md.line, ..transmute([]u8)text)
	for {
		nl := strings.index_byte(string(md.line[:]), '\n')
		if nl < 0 {
			md_render(md, false)
			break
		}
		rest := strings.clone(string(md.line[nl + 1:]), context.temp_allocator)
		resize(&md.line, nl)
		md_render(md, true)
		md_end_line(md)
		clear(&md.line)
		append(&md.line, ..transmute([]u8)rest)
	}
	return strings.to_string(md.out)
}

// Renders whatever is held back and resets for the next reply. `mid_line`
// is true when the output does not end with a newline.
md_finish :: proc(md: ^Md) -> (s: string, mid_line: bool) {
	strings.builder_reset(&md.out)
	if len(md.line) > 0 do md_render(md, true)
	mid_line = md.col
	if md.col do strings.write_string(&md.out, RESET)
	clear(&md.line)
	md.done, md.decided, md.col, md.fence = 0, false, false, false
	md.bold, md.italic, md.code = false, false, false
	return strings.to_string(md.out), mid_line
}

@(private = "file")
md_render :: proc(md: ^Md, final: bool) {
	s := string(md.line[:])
	if !md.decided {
		block, skip, ok := md_classify(md, s, final)
		if !ok do return
		md.decided, md.block, md.done, md.start = true, block, skip, skip
		md_open_block(md, s)
	}
	#partial switch md.block {
	case .Fence_Open, .Fence_Close, .Rule:
		return // drawn at the end of the line
	case .Code:
		strings.write_string(&md.out, s[md.done:])
		md.done = len(s)
	case:
		md_inline(md, s, final)
	}
	md.col = true
}

// Block kind of a line, and how many bytes of markup to drop. ok is false
// while the line so far could still become a different kind.
@(private = "file")
md_classify :: proc(md: ^Md, s: string, final: bool) -> (block: Md_Block, skip: int, ok: bool) {
	t := strings.trim_left(s, " ")
	indent := len(s) - len(t)
	if !final && t == "" do return
	could_be_fence := !final && len(t) < 3 && strings.has_prefix("```", t)
	if md.fence {
		if could_be_fence do return
		return .Fence_Close if strings.has_prefix(t, "```") else .Code, 0, true
	}
	if could_be_fence do return
	if strings.has_prefix(t, "```") do return .Fence_Open, 0, true
	if t == "" do return .Para, 0, true
	switch t[0] {
	case '#':
		n := 0
		for n < len(t) && t[n] == '#' do n += 1
		if n == len(t) && !final do return
		if n < len(t) && n <= 6 && t[n] == ' ' {
			md.level = n
			return .Heading, indent + n + 1, true
		}
	case '-', '*', '+', '_':
		c := t[0]
		rule, count := true, 0
		for x in transmute([]u8)t {
			if x == c {
				count += 1
			} else if x != ' ' {
				rule = false
				break
			}
		}
		if rule && !final do return // "- " or "--" so far
		if rule && count >= 3 && c != '+' do return .Rule, 0, true
		if c != '_' && len(t) >= 2 && t[1] == ' ' do return .Bullet, indent + 2, true
	case '>':
		if len(t) == 1 && !final do return
		return .Quote, indent + (2 if len(t) > 1 && t[1] == ' ' else 1), true
	}
	return .Para, 0, true
}

@(private = "file")
md_open_block :: proc(md: ^Md, s: string) {
	#partial switch md.block {
	case .Bullet:
		indent := len(s) - len(strings.trim_left(s, " "))
		strings.write_string(&md.out, s[:indent])
		strings.write_string(&md.out, ACCENT + "•" + RESET + " ")
	case .Quote:
		strings.write_string(&md.out, DIM + "│ " + RESET)
	case .Code:
		strings.write_string(&md.out, DIM + "│ " + RESET)
	}
	md_style(md)
}

@(private = "file")
md_style :: proc(md: ^Md) {
	strings.write_string(&md.out, RESET)
	#partial switch md.block {
	case .Heading: strings.write_string(&md.out, "\x1b[1;4m" if md.level == 1 else BOLD)
	case .Quote:   strings.write_string(&md.out, "\x1b[2;3m")
	}
	if md.bold do strings.write_string(&md.out, BOLD)
	if md.italic do strings.write_string(&md.out, "\x1b[3m")
	if md.code do strings.write_string(&md.out, ACCENT)
}

@(private = "file")
md_inline :: proc(md: ^Md, s: string, final: bool) {
	is_word :: proc(c: u8) -> bool {
		return c >= 0x80 || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
	}
	i := md.done
	loop: for i < len(s) {
		ch := s[i]
		if md.code {
			if ch == '`' {
				md.code = false
				md_style(md)
			} else {
				strings.write_byte(&md.out, ch)
			}
			i += 1
			continue
		}
		switch ch {
		case '`':
			md.code = true
			md_style(md)
			i += 1
		case '*':
			if i + 1 >= len(s) && !final do break loop // "*" or "**"?
			if i + 1 < len(s) && s[i + 1] == '*' {
				if !md.bold {
					if i + 2 >= len(s) && !final do break loop
					if i + 2 < len(s) && s[i + 2] != ' ' {
						md.bold = true
						md_style(md)
						i += 2
						continue
					}
				} else if i > md.start && s[i - 1] != ' ' {
					md.bold = false
					md_style(md)
					i += 2
					continue
				}
				strings.write_string(&md.out, "**")
				i += 2
				continue
			}
			opens := !md.italic && i + 1 < len(s) && s[i + 1] != ' ' && (i == md.start || !is_word(s[i - 1]))
			closes := md.italic && i > md.start && s[i - 1] != ' '
			if opens || closes {
				md.italic = opens
				md_style(md)
			} else {
				strings.write_byte(&md.out, '*')
			}
			i += 1
		case:
			strings.write_byte(&md.out, ch)
			i += 1
		}
	}
	md.done = i
}

@(private = "file")
md_end_line :: proc(md: ^Md) {
	s := string(md.line[:])
	#partial switch md.block {
	case .Fence_Open:
		md.fence = true
		if lang := strings.trim_space(strings.trim_left(strings.trim_space(s), "`")); lang != "" {
			fmt.sbprintf(&md.out, "%s%s%s\n", DIM, lang, RESET)
		}
	case .Fence_Close:
		md.fence = false
	case .Rule:
		cols, _ := term_size()
		fmt.sbprintf(&md.out, "%s%s%s\n", DIM, strings.repeat("─", clamp(cols - 6, 10, 80), context.temp_allocator), RESET)
	case:
		strings.write_string(&md.out, RESET + "\n")
	}
	md.bold, md.italic, md.code = false, false, false
	md.done, md.decided, md.col = 0, false, false
}
