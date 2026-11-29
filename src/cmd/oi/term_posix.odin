#+build !windows
package main

// POSIX terminal and stdio plumbing; term_windows.odin is the console version.

import "core:c"
import "core:os"
import "core:sys/posix"

Tty :: posix.FD
Term_Saved :: posix.termios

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
g_tty: Tty = posix.STDERR_FILENO

console_init :: proc() {}

// The controlling terminal, whatever stdin and stdout are redirected to.
tty_open :: proc() -> (Tty, bool) {
	f, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return 0, false
	return posix.FD(os.fd(f)), true
}

tty_close :: proc(t: Tty) {
	posix.close(t)
}

term_size :: proc() -> (cols, rows: int) {
	TIOCGWINSZ :: 0x40087468 when ODIN_OS == .Darwin else 0x5413
	ws: Winsize
	if ioctl(c.int(g_tty), TIOCGWINSZ, &ws) == 0 && ws.cols > 0 do return int(ws.cols), int(ws.rows)
	return 80, 24
}

term_raw :: proc(fd: Tty, saved: ^Term_Saved) -> bool {
	if posix.tcgetattr(fd, saved) != .OK do return false
	r := saved^
	r.c_iflag -= {.BRKINT, .ICRNL, .INPCK, .ISTRIP, .IXON}
	r.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
	r.c_cc[.VMIN] = 1
	r.c_cc[.VTIME] = 0
	return posix.tcsetattr(fd, .TCSADRAIN, &r) == .OK
}

term_restore :: proc(fd: Tty, saved: ^Term_Saved) {
	posix.tcsetattr(fd, .TCSADRAIN, saved)
}

// Stops the process like Ctrl+Z in a shell; returns when it is resumed.
term_suspend :: proc() {
	posix.kill(posix.getpid(), .SIGTSTP)
}

tty_write :: proc(fd: Tty, s: string) {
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

// True when input is waiting within timeout_ms.
tty_wait :: proc(fd: Tty, timeout_ms: int) -> bool {
	pfd := posix.pollfd{fd = fd, events = {.IN}}
	return posix.poll(&pfd, 1, c.int(timeout_ms)) > 0
}

// Reads what is available; 0 or less at EOF.
tty_read :: proc(fd: Tty, buf: []u8) -> int {
	for {
		n := posix.read(fd, raw_data(buf), len(buf))
		if n < 0 && posix.errno() == .EINTR do continue
		return int(n)
	}
}

// stdout and stderr, redirected into a pipe while the full-screen UI runs.
Out_Capture :: struct {
	r:     posix.FD,
	saved: [2]posix.FD,
	on:    bool,
}

capture_start :: proc(oc: ^Out_Capture) -> bool {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return false
	oc.saved = {posix.dup(1), posix.dup(2)}
	posix.dup2(fds[1], 1)
	posix.dup2(fds[1], 2)
	posix.close(fds[1])
	oc.r = fds[0]
	oc.on = true
	return true
}

capture_read :: proc(oc: ^Out_Capture, buf: []u8) -> int {
	return tty_read(oc.r, buf)
}

capture_stop :: proc(oc: ^Out_Capture) {
	if !oc.on do return
	posix.dup2(oc.saved[0], 1)
	posix.dup2(oc.saved[1], 2)
	oc.on = false
}

// A new session: no controlling terminal, so hangups and Ctrl+C there no
// longer reach this process.
detach_from_terminal :: proc() {
	posix.setsid()
}

install_sigint :: proc() {
	posix.signal(.SIGINT, proc "c" (sig: posix.Signal) {
		if !sigint_cancels() do posix._exit(130)
	})
}
