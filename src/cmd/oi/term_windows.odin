#+build windows
package main

// Windows console plumbing for the terminal UI (term_posix.odin is the POSIX
// version). The console runs in virtual-terminal mode both ways, so the UI
// sends and parses the same escape sequences as on a POSIX terminal.

import "core:os"
import win "core:sys/windows"
import "core:time"
import "core:unicode/utf16"

Tty :: struct {
	input, output: win.HANDLE,
}

Term_Saved :: struct {
	input, output: u32,
}

g_tty: Tty

@(private = "file")
ENABLE_EXTENDED_FLAGS :: 0x0080

foreign import kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	SetStdHandle :: proc(std: u32, h: win.HANDLE) -> win.BOOL ---
}

// UTF-8 output, and colours for the line-by-line modes.
console_init :: proc() {
	win.SetConsoleOutputCP(win.CODEPAGE(65001))
	win.SetConsoleCP(win.CODEPAGE(65001))
	for std in ([]u32{win.STD_OUTPUT_HANDLE, win.STD_ERROR_HANDLE}) {
		h := win.GetStdHandle(std)
		mode: u32
		if win.GetConsoleMode(h, &mode) {
			win.SetConsoleMode(h, mode | win.ENABLE_PROCESSED_OUTPUT | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
		}
	}
}

// The console, whatever stdin and stdout are redirected to.
tty_open :: proc() -> (Tty, bool) {
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	access := win.GENERIC_READ | win.GENERIC_WRITE
	in_h := win.CreateFileW(win.L("CONIN$"), access, share, nil, win.OPEN_EXISTING, 0, nil)
	if in_h == win.INVALID_HANDLE_VALUE do return {}, false
	out_h := win.CreateFileW(win.L("CONOUT$"), access, share, nil, win.OPEN_EXISTING, 0, nil)
	if out_h == win.INVALID_HANDLE_VALUE {
		win.CloseHandle(in_h)
		return {}, false
	}
	mode: u32
	if !win.GetConsoleMode(in_h, &mode) {
		win.CloseHandle(in_h)
		win.CloseHandle(out_h)
		return {}, false
	}
	return {in_h, out_h}, true
}

tty_close :: proc(t: Tty) {
	win.CloseHandle(t.input)
	win.CloseHandle(t.output)
}

term_size :: proc() -> (cols, rows: int) {
	h := g_tty.output if g_tty.output != nil else win.GetStdHandle(win.STD_ERROR_HANDLE)
	info: win.CONSOLE_SCREEN_BUFFER_INFO
	if win.GetConsoleScreenBufferInfo(h, &info) {
		w := int(info.srWindow.Right - info.srWindow.Left) + 1
		hh := int(info.srWindow.Bottom - info.srWindow.Top) + 1
		if w > 0 && hh > 0 do return w, hh
	}
	return 80, 24
}

// Raw VT input: no line editing or echo, Ctrl+C arrives as a byte, and
// Quick Edit is off so mouse reports reach the UI.
term_raw :: proc(t: Tty, saved: ^Term_Saved) -> bool {
	if !win.GetConsoleMode(t.input, &saved.input) do return false
	if !win.GetConsoleMode(t.output, &saved.output) do return false
	if !win.SetConsoleMode(t.input, win.ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_EXTENDED_FLAGS) do return false
	win.SetConsoleMode(t.output, saved.output | win.ENABLE_PROCESSED_OUTPUT | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING | win.DISABLE_NEWLINE_AUTO_RETURN)
	return true
}

term_restore :: proc(t: Tty, saved: ^Term_Saved) {
	win.SetConsoleMode(t.input, saved.input)
	win.SetConsoleMode(t.output, saved.output)
}

// Windows consoles have no job control.
term_suspend :: proc() {}

tty_write :: proc(t: Tty, s: string) {
	if len(s) == 0 do return
	buf := make([]u16, len(s) + 1, context.temp_allocator)
	n := utf16.encode_string(buf, s)
	w := buf[:n]
	for len(w) > 0 {
		done: u32
		if !win.WriteConsoleW(t.output, raw_data(w), u32(len(w)), &done, nil) || done == 0 do return
		w = w[done:]
	}
}

// True when key input is waiting within timeout_ms (< 0 waits forever).
// Focus, menu and resize records are dropped: they would make a read block.
tty_wait :: proc(t: Tty, timeout_ms: int) -> bool {
	deadline := time.tick_now()._nsec + i64(timeout_ms) * 1_000_000
	for {
		left := u32(win.INFINITE)
		if timeout_ms >= 0 {
			ms := (deadline - time.tick_now()._nsec) / 1_000_000
			if ms < 0 do ms = 0
			left = u32(ms)
		}
		if win.WaitForSingleObject(t.input, left) != win.WAIT_OBJECT_0 do return false
		recs: [64]win.INPUT_RECORD
		n: u32
		if !win.PeekConsoleInputW(t.input, &recs[0], len(recs), &n) || n == 0 do continue
		for r in recs[:n] {
			if r.EventType == .KEY_EVENT && r.Event.KeyEvent.bKeyDown && r.Event.KeyEvent.uChar.UnicodeChar != 0 do return true
		}
		win.ReadConsoleInputW(t.input, &recs[0], n, &n)
	}
}

// Reads what is available as UTF-8; 0 or less at EOF.
tty_read :: proc(t: Tty, buf: []u8) -> int {
	w: [1024]u16
	n: u32
	if !win.ReadConsoleW(t.input, &w[0], u32(min(len(w), len(buf) / 4)), &n, nil) do return -1
	return utf16.decode_to_utf8(buf, w[:n])
}

// stdout and stderr, redirected into a pipe while the full-screen UI runs.
Out_Capture :: struct {
	r, w:  ^os.File,
	saved: [2]^os.File,
	on:    bool,
}

capture_start :: proc(oc: ^Out_Capture) -> bool {
	r, w, err := os.pipe()
	if err != nil do return false
	oc.r, oc.w = r, w
	oc.saved = {os.stdout, os.stderr}
	os.stdout, os.stderr = w, w
	h := win.HANDLE(os.fd(w))
	SetStdHandle(win.STD_OUTPUT_HANDLE, h)
	SetStdHandle(win.STD_ERROR_HANDLE, h)
	oc.on = true
	return true
}

capture_read :: proc(oc: ^Out_Capture, buf: []u8) -> int {
	n, err := os.read(oc.r, buf)
	if err != nil do return -1
	return n
}

capture_stop :: proc(oc: ^Out_Capture) {
	if !oc.on do return
	os.stdout, os.stderr = oc.saved[0], oc.saved[1]
	SetStdHandle(win.STD_OUTPUT_HANDLE, win.HANDLE(os.fd(os.stdout)))
	SetStdHandle(win.STD_ERROR_HANDLE, win.HANDLE(os.fd(os.stderr)))
	oc.on = false
}

// Leaves the console, so closing it or Ctrl+C there no longer ends this process.
detach_from_terminal :: proc() {
	win.FreeConsole()
}

install_sigint :: proc() {
	win.SetConsoleCtrlHandler(proc "system" (ctrl: u32) -> win.BOOL {
		if ctrl == win.CTRL_C_EVENT && sigint_cancels() do return true
		win.ExitProcess(130)
	}, true)
}
