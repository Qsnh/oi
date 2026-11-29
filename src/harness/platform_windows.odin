#+build windows
package harness

// Windows half of the process and filesystem primitives in platform_posix.odin.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:time"

NULL_DEVICE :: "NUL"

// The bash tool uses Git for Windows' bash when it is installed, since models
// write bash; otherwise Windows PowerShell, which every Windows has.
shell_argv :: proc(cmd: string) -> []string {
	if bash := find_bash(); bash != "" do return slice.clone([]string{bash, "-c", cmd})
	return slice.clone([]string{"powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd})
}

shell_name :: proc() -> string {
	return "bash (Git for Windows)" if find_bash() != "" else "powershell"
}

@(private = "file")
find_bash :: proc() -> string {
	@(static) found: string
	@(static) looked: bool
	if looked do return found
	looked = true
	if v := os.get_env("OI_SHELL", context.temp_allocator); v != "" {
		found = strings.clone(v, runtime.heap_allocator())
		return found
	}
	// System32\bash.exe is the WSL launcher, which runs in another filesystem.
	candidates := make([dynamic]string, context.temp_allocator)
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ";", context.temp_allocator) {
		if dir == "" || strings.contains(strings.to_lower(dir, context.temp_allocator), "system32") do continue
		append(&candidates, strings.concatenate({strings.trim_right(dir, `\/`), `\bash.exe`}, context.temp_allocator))
	}
	for env in ([]string{"ProgramFiles", "ProgramW6432", "LOCALAPPDATA"}) {
		if base := os.get_env(env, context.temp_allocator); base != "" {
			append(&candidates, strings.concatenate({base, `\Git\bin\bash.exe`}, context.temp_allocator))
			append(&candidates, strings.concatenate({base, `\Programs\Git\bin\bash.exe`}, context.temp_allocator))
		}
	}
	for c in candidates {
		if os.is_file(c) {
			found = strings.clone(c, runtime.heap_allocator())
			break
		}
	}
	return found
}

// Anonymous pipes cannot be waited on, so this peeks every few milliseconds.
// A broken pipe counts as ready: the next read reports EOF.
pipe_ready :: proc(r: ^os.File, timeout_ms: int) -> bool {
	h := win.HANDLE(os.fd(r))
	deadline := time.tick_now()._nsec + i64(timeout_ms) * 1_000_000
	for {
		avail: u32
		if !win.PeekNamedPipe(h, nil, 0, nil, &avail, nil) do return true
		if avail > 0 do return true
		if time.tick_now()._nsec >= deadline do return false
		win.Sleep(5)
	}
}

// Windows has no process groups to signal: taskkill /T ends the descendants.
kill_tree :: proc(p: os.Process, force: bool) {
	_, _, _, _ = os.process_exec(os.Process_Desc{command = {"taskkill", "/F", "/T", "/PID", fmt.tprint(p.pid)}}, context.temp_allocator)
	_ = os.process_kill(p)
}

real_path :: proc(path: string, allocator := context.allocator) -> (string, bool) {
	h := win.CreateFileW(win.utf8_to_wstring(path), 0, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if h == win.INVALID_HANDLE_VALUE do return "", false
	defer win.CloseHandle(h)
	buf: [1024]u16
	n := win.GetFinalPathNameByHandleW(h, cstring16(&buf[0]), len(buf), 0)
	if n == 0 || int(n) >= len(buf) do return "", false
	s, err := win.utf16_to_utf8(buf[:n], context.temp_allocator)
	if err != nil do return "", false
	switch {
	case strings.has_prefix(s, `\\?\UNC\`): s = strings.concatenate({`\\`, s[8:]}, context.temp_allocator)
	case strings.has_prefix(s, `\\?\`):     s = s[4:]
	}
	return strings.clone(s, allocator), true
}

ignore_sigpipe :: proc() {}
