package harness

// Incremental Server-Sent Events parser (WHATWG event-stream subset):
// `event:` and `data:` fields, multi-line data, CRLF tolerance, comments.

import "core:strings"

Sse_Handler :: proc(user: rawptr, event: string, data: string)

Sse_Parser :: struct {
	line:    [dynamic]u8,
	event:   strings.Builder,
	data:    strings.Builder,
	n_data:  int,
	handler: Sse_Handler,
	user:    rawptr,
}

sse_init :: proc(p: ^Sse_Parser, handler: Sse_Handler, user: rawptr) {
	p.handler = handler
	p.user = user
	p.event = strings.builder_make()
	p.data = strings.builder_make()
}

sse_destroy :: proc(p: ^Sse_Parser) {
	delete(p.line)
	strings.builder_destroy(&p.event)
	strings.builder_destroy(&p.data)
}

sse_feed :: proc(p: ^Sse_Parser, chunk: []u8) {
	for c in chunk {
		if c == '\n' {
			line := string(p.line[:])
			if strings.has_suffix(line, "\r") do line = line[:len(line) - 1]
			sse_line(p, line)
			clear(&p.line)
		} else {
			append(&p.line, c)
		}
	}
}

// Flushes a trailing event that was not terminated by a blank line.
sse_finish :: proc(p: ^Sse_Parser) {
	if len(p.line) > 0 {
		sse_line(p, string(p.line[:]))
		clear(&p.line)
	}
	sse_line(p, "")
}

@(private)
sse_line :: proc(p: ^Sse_Parser, line: string) {
	if line == "" {
		if p.n_data > 0 {
			ev := strings.to_string(p.event)
			p.handler(p.user, ev if ev != "" else "message", strings.to_string(p.data))
		}
		strings.builder_reset(&p.event)
		strings.builder_reset(&p.data)
		p.n_data = 0
		return
	}
	if line[0] == ':' do return
	field, value := line, ""
	if i := strings.index_byte(line, ':'); i >= 0 {
		field = line[:i]
		value = line[i + 1:]
		if strings.has_prefix(value, " ") do value = value[1:]
	}
	switch field {
	case "event":
		strings.builder_reset(&p.event)
		strings.write_string(&p.event, value)
	case "data":
		if p.n_data > 0 do strings.write_byte(&p.data, '\n')
		strings.write_string(&p.data, value)
		p.n_data += 1
	}
}
