#+build !windows
package harness

// POSIX half of the few process and filesystem primitives that differ on
// Windows (platform_windows.odin).

import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

NULL_DEVICE :: "/dev/null"

// The argv the bash tool runs `cmd` with.
shell_argv :: proc(cmd: string) -> []string {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin do return slice.clone([]string{"/bin/bash", "-c", cmd})
	else do return slice.clone([]string{"sh", "-c", cmd})
}

shell_name :: proc() -> string { return "bash" }

// True when `r` has data or has reached EOF within timeout_ms.
pipe_ready :: proc(r: ^os.File, timeout_ms: int) -> bool {
	pfd := posix.pollfd{fd = posix.FD(os.fd(r)), events = {.IN}}
	return posix.poll(&pfd, 1, i32(timeout_ms)) > 0
}

// Stops `p` and its descendants. The sandbox helper makes each child a
// session leader, so the whole process group gets the signal.
kill_tree :: proc(p: os.Process, force: bool) {
	posix.kill(posix.pid_t(-p.pid), force ? .SIGKILL : .SIGTERM)
	_ = os.process_kill(p)
}

// The path with every symlink resolved; false when it does not exist.
real_path :: proc(path: string, allocator := context.allocator) -> (string, bool) {
	rp := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if rp == nil do return "", false
	defer posix.free(rawptr(rp))
	return strings.clone_from_cstring(rp, allocator), true
}

ignore_sigpipe :: proc() {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
}
