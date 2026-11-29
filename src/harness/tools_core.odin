package harness

// The four built-in tools. These procedures run on worker threads: they get
// plain inputs and return plain outputs, never touching kernel state.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

Tool_Output :: struct {
	content:  string,
	is_error: bool,
}

MAX_TOOL_OUTPUT :: 30_000
READ_DEFAULT_LIMIT :: 2000

CORE_TOOLS_SCHEMA :: `[
{"name":"read","description":"Read a text file (returns numbered lines) or list a directory. Use offset/limit (1-based lines) for large files.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}},
{"name":"write","description":"Create or overwrite a file with the given content. Parent directories are created.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}},
{"name":"edit","description":"Replace an exact string in a file. old_string must match exactly once unless replace_all is true. Read the file first.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"}},"required":["path","old_string","new_string"]}},
{"name":"bash","description":"Run a shell command in the workspace inside the OS sandbox (writes limited to the workspace and temp dirs). Returns combined stdout/stderr and the exit code.","input_schema":{"type":"object","properties":{"command":{"type":"string"},"timeout_ms":{"type":"integer"}},"required":["command"]}}
]`

tool_read :: proc(cwd: string, input: json.Value) -> Tool_Output {
	p := obj_str(input, "path")
	if p == "" do return {"path is required", true}
	abs := canonical_path(cwd, p)
	fi, serr := os.stat(abs, context.allocator)
	if serr != nil {
		return {fmt.aprintf("cannot read %s: %v", p, serr), true}
	}
	if fi.type == .Directory {
		entries, derr := os.read_all_directory_by_path(abs, context.allocator)
		if derr != nil do return {fmt.aprintf("cannot list %s: %v", p, derr), true}
		b := strings.builder_make()
		names := make([dynamic]string)
		for e in entries {
			append(&names, e.type == .Directory ? fmt.aprintf("%s/", e.name) : e.name)
		}
		sort_strings(names[:])
		for n in names {
			strings.write_string(&b, n)
			strings.write_byte(&b, '\n')
		}
		return {strings.to_string(b), false}
	}
	data, rerr := os.read_entire_file(abs, context.allocator)
	if rerr != nil {
		return {fmt.aprintf("cannot read %s: %v", p, rerr), true}
	}
	probe := data[:min(len(data), 8192)]
	for c in probe {
		if c == 0 do return {fmt.aprintf("%s looks like a binary file (%d bytes); not shown", p, len(data)), true}
	}
	offset := max(int(obj_int(input, "offset", 1)), 1)
	limit := int(obj_int(input, "limit", READ_DEFAULT_LIMIT))
	if limit <= 0 do limit = READ_DEFAULT_LIMIT

	b := strings.builder_make()
	text := string(data)
	line_no := 0
	shown := 0
	total := strings.count(text, "\n") + (len(text) > 0 && !strings.has_suffix(text, "\n") ? 1 : 0)
	for line in strings.split_lines_iterator(&text) {
		line_no += 1
		if line_no < offset do continue
		if shown >= limit do break
		l := line
		if len(l) > 2000 do l = fmt.tprintf("%s… [line truncated]", l[:2000])
		fmt.sbprintf(&b, "%6d\t%s\n", line_no, l)
		shown += 1
		if strings.builder_len(b) > MAX_TOOL_OUTPUT * 2 do break
	}
	if total > offset - 1 + shown {
		fmt.sbprintf(&b, "[showing lines %d-%d of %d; use offset to read more]\n", offset, offset + shown - 1, total)
	}
	if total == 0 do strings.write_string(&b, "[empty file]\n")
	return {strings.to_string(b), false}
}

tool_write :: proc(cwd: string, input: json.Value) -> Tool_Output {
	p := obj_str(input, "path")
	if p == "" do return {"path is required", true}
	content, has := obj_get(input, "content")
	s, is_s := content.(json.String)
	if !has || !is_s do return {"content (string) is required", true}
	abs := canonical_path(cwd, p)
	if err := os.make_directory_all(filepath.dir(abs)); err != nil && err != .Exist {
		return {fmt.aprintf("cannot create parent of %s: %v", p, err), true}
	}
	existed := os.exists(abs)
	if err := os.write_entire_file(abs, transmute([]u8)s); err != nil {
		return {fmt.aprintf("cannot write %s: %v", p, err), true}
	}
	return {fmt.aprintf("%s %s (%d bytes, %d lines)", existed ? "Overwrote" : "Created", p, len(s), strings.count(s, "\n") + 1), false}
}

tool_edit :: proc(cwd: string, input: json.Value) -> Tool_Output {
	p := obj_str(input, "path")
	old := obj_str(input, "old_string")
	new := obj_str(input, "new_string")
	all := obj_bool(input, "replace_all")
	if p == "" do return {"path is required", true}
	if old == "" do return {"old_string must not be empty (use write to create files)", true}
	if old == new do return {"old_string and new_string are identical", true}
	abs := canonical_path(cwd, p)
	data, rerr := os.read_entire_file(abs, context.allocator)
	if rerr != nil do return {fmt.aprintf("cannot read %s: %v", p, rerr), true}
	text := string(data)
	n := strings.count(text, old)
	if n == 0 {
		return {fmt.aprintf("old_string not found in %s. Read the file and copy the exact text, including whitespace.", p), true}
	}
	if n > 1 && !all {
		return {fmt.aprintf("old_string matches %d places in %s; add surrounding context to make it unique or set replace_all", n, p), true}
	}
	first := strings.index(text, old)
	out, _ := strings.replace(text, old, new, all ? -1 : 1)
	if err := os.write_entire_file(abs, transmute([]u8)out); err != nil {
		return {fmt.aprintf("cannot write %s: %v", p, err), true}
	}
	line := strings.count(text[:first], "\n") + 1
	return {fmt.aprintf("Edited %s: %d replacement%s (first at line %d)", p, all ? n : 1, (all && n > 1) ? "s" : "", line), false}
}

Bash_Params :: struct {
	cwd:        string,
	argv:       []string, // already sandbox-wrapped
	env:        []string,
	timeout_ms: int,
	cancel:     ^bool, // atomic; set by Ctrl-C / ACP cancel
}

tool_bash :: proc(bp: Bash_Params) -> Tool_Output {
	r, w, perr := os.pipe()
	if perr != nil do return {"pipe failed", true}
	null, _ := os.open("/dev/null", {.Read})
	proc_, err := os.process_start(os.Process_Desc{
		working_dir = bp.cwd,
		command     = bp.argv,
		env         = bp.env,
		stdout      = w,
		stderr      = w,
		stdin       = null,
	})
	os.close(w)
	if null != nil do os.close(null)
	if err != nil {
		os.close(r)
		return {fmt.aprintf("failed to start shell: %v", err), true}
	}
	defer os.close(r)

	out := strings.builder_make()
	deadline := time.tick_now()._nsec + i64(bp.timeout_ms) * 1_000_000
	timed_out, cancelled := false, false
	buf: [16384]u8
	fd := posix.FD(os.fd(r))
	for {
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		rc := posix.poll(&pfd, 1, 100)
		if rc > 0 {
			n, rerr := os.read(r, buf[:])
			if n > 0 {
				if strings.builder_len(out) < MAX_TOOL_OUTPUT * 4 {
					strings.write_bytes(&out, buf[:n])
				}
			}
			if rerr != nil || n == 0 do break
		}
		if time.tick_now()._nsec > deadline {
			timed_out = true
			break
		}
		if bp.cancel != nil && sync.atomic_load(bp.cancel) {
			cancelled = true
			break
		}
	}
	if timed_out || cancelled {
		// The sandbox helper made the shell a session leader: kill the group.
		posix.kill(posix.pid_t(-proc_.pid), .SIGKILL)
		_ = os.process_kill(proc_)
	}
	state, _ := os.process_wait(proc_)

	text := truncate_middle(strings.to_string(out), MAX_TOOL_OUTPUT)
	switch {
	case timed_out:
		return {fmt.aprintf("%s\n[timed out after %d ms; process group killed]", text, bp.timeout_ms), true}
	case cancelled:
		return {fmt.aprintf("%s\n[cancelled]", text), true}
	}
	code := state.exit_code
	return {fmt.aprintf("%s%s[exit code %d]", text, len(text) > 0 && !strings.has_suffix(text, "\n") ? "\n" : "", code), code != 0}
}

sort_strings :: proc(a: []string) {
	// insertion sort: directory listings are small
	for i in 1 ..< len(a) {
		j := i
		for j > 0 && a[j - 1] > a[j] {
			a[j - 1], a[j] = a[j], a[j - 1]
			j -= 1
		}
	}
}
