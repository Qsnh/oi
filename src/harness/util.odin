package harness

import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:path/filepath"
import "core:time"

// Time-ordered ids: 16 hex chars of ns timestamp + 8 hex chars of randomness.
// Lexicographic order == creation order, which keeps `ORDER BY id` meaningful.
new_id :: proc(prefix: string, allocator := context.allocator) -> string {
	ts := u64(time.time_to_unix_nano(time.now()))
	rnd: [4]u8
	crypto.rand_bytes(rnd[:])
	return fmt.aprintf("%s%016x%s", prefix, ts, string(hex.encode(rnd[:], context.temp_allocator)), allocator = allocator)
}

now_ns :: proc() -> i64 {
	return time.time_to_unix_nano(time.now())
}

// ---- JSON helpers -------------------------------------------------------------

MARSHAL_OPTS :: json.Marshal_Options{sort_maps_by_key = true}

to_json :: proc(v: any, allocator := context.allocator) -> string {
	data, err := json.marshal(v, MARSHAL_OPTS, allocator)
	if err != nil {
		return "null"
	}
	return string(data)
}

parse_json :: proc(s: string, allocator := context.allocator) -> (json.Value, bool) {
	v, err := json.parse_string(s, json.DEFAULT_SPECIFICATION, true, allocator)
	return v, err == .None
}

// Quotes a string as a JSON string literal.
json_quote :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	json_quote_into(&b, s)
	return strings.to_string(b)
}

json_quote_into :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for r in s {
		switch r {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if r < 0x20 || r == 0x2028 || r == 0x2029 {
				fmt.sbprintf(b, `\u%04x`, int(r))
			} else if r == 0xFFFD {
				strings.write_string(b, `�`)
			} else {
				strings.write_rune(b, r)
			}
		}
	}
	strings.write_byte(b, '"')
}

obj_get :: proc(v: json.Value, key: string) -> (json.Value, bool) {
	o, ok := v.(json.Object)
	if !ok {
		return nil, false
	}
	r, found := o[key]
	return r, found
}

obj_str :: proc(v: json.Value, key: string, def := "") -> string {
	r, ok := obj_get(v, key)
	if !ok {
		return def
	}
	s, is_s := r.(json.String)
	return s if is_s else def
}

obj_int :: proc(v: json.Value, key: string, def: i64 = 0) -> i64 {
	r, ok := obj_get(v, key)
	if !ok {
		return def
	}
	#partial switch n in r {
	case json.Integer: return n
	case json.Float:   return i64(n)
	}
	return def
}

obj_bool :: proc(v: json.Value, key: string, def := false) -> bool {
	r, ok := obj_get(v, key)
	if !ok {
		return def
	}
	b, is_b := r.(json.Boolean)
	return b if is_b else def
}

obj_arr :: proc(v: json.Value, key: string) -> json.Array {
	r, ok := obj_get(v, key)
	if !ok {
		return nil
	}
	a, _ := r.(json.Array)
	return a
}

// ---- text helpers -------------------------------------------------------------

// Keeps head and tail of an oversized output so the model sees both the
// command echo and the final error lines.
truncate_middle :: proc(s: string, max_bytes: int, allocator := context.allocator) -> string {
	if len(s) <= max_bytes {
		return s
	}
	head := max_bytes * 2 / 3
	tail := max_bytes - head
	// back off to UTF-8 boundaries
	for head > 0 && (s[head] & 0xC0) == 0x80 do head -= 1
	start_tail := len(s) - tail
	for start_tail < len(s) && (s[start_tail] & 0xC0) == 0x80 do start_tail += 1
	return fmt.aprintf("%s\n\n[... %d bytes elided ...]\n\n%s", s[:head], start_tail - head, s[start_tail:], allocator = allocator)
}

first_line :: proc(s: string, max := 100) -> string {
	line := s
	if i := strings.index_byte(s, '\n'); i >= 0 {
		line = s[:i]
	}
	if len(line) > max {
		cut := max
		for cut > 0 && (line[cut] & 0xC0) == 0x80 do cut -= 1
		return line[:cut]
	}
	return line
}

approx_tokens :: proc(n_bytes: int) -> int {
	return n_bytes / 4
}

Json_Value :: json.Value
Json_Array :: json.Array
Json_Object :: json.Object

// filepath.join without the allocator-error return value.
// $HOME, or the user profile directory on Windows.
home_dir :: proc(allocator := context.allocator) -> string {
	d, _ := os.user_home_dir(allocator)
	return d
}

pjoin :: proc(parts: []string, allocator := context.allocator) -> string {
	s, _ := filepath.join(parts, allocator)
	return s
}
