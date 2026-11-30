#!/usr/bin/env python3
"""Drives the full-screen UI in a pty for the harness features: the approval
popup's diff and "always" rule, kernel commands in the / menu, the @ file
picker, and an image attached by pasting its path."""
import codecs, fcntl, os, pty, re, select, struct, sys, termios, time, unicodedata

W, H = 110, 40
oi, png = sys.argv[1], sys.argv[2]
pid, fd = pty.fork()
if pid == 0:
    os.execv(oi, [oi])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", H, W, 0, 0))
cells = [[" "] * W for _ in range(H)]
cx = cy = 0; pend = ""; dec = codecs.getincrementaldecoder("utf-8")("replace")

def feed(data):
    global cx, cy, pend, cells
    t = pend + dec.decode(data); pend = ""; i = 0
    while i < len(t):
        ch = t[i]
        if t.startswith("\x1b]", i):
            j = t.find("\x07", i)
            if j < 0: pend = t[i:]; return
            i = j + 1; continue
        if ch == "\x1b":
            m = re.compile(r"\x1b\[([0-9;?<]*)([@-~])").match(t, i)
            if not m:
                if len(t) - i < 32: pend = t[i:]; return
                i += 1; continue
            ps, f = m.group(1), m.group(2); i = m.end()
            if f == "H":
                r, _, c = ps.partition(";"); cy, cx = int(r or 1) - 1, int(c or 1) - 1
            elif f == "J" and ps == "2":
                cells = [[" "] * W for _ in range(H)]
            continue
        i += 1
        if ch in "\r\n" or ord(ch) < 32: continue
        if 0 <= cy < H and 0 <= cx < W: cells[cy][cx] = ch
        cx += 2 if unicodedata.east_asian_width(ch) in "WF" else 1

def screen(): return "\n".join("".join(r) for r in cells)

def until(s, t=10):
    end = time.time() + t
    while s not in screen() and time.time() < end:
        if select.select([fd], [], [], 0.1)[0]:
            try: feed(os.read(fd, 65536))
            except OSError: break
    if s not in screen():
        print("missing:", s); print(screen()); sys.exit(1)

def keys(*ks):
    for k in ks:
        os.write(fd, k); time.sleep(0.15)

until("type / for commands")
# kernel commands join the menu
keys(b"/gre")
until("/greet")
print("menu-has-custom-command")
keys(b"\x1b", b"\x15")  # close, clear
# the @ picker completes a workspace file
keys(b"@note")
until("notes.txt")
keys(b"\t")
until("@notes.txt")
print("mention-completed")
# a pasted image path becomes an attachment
os.write(fd, b"\x1b[200~" + png.encode() + b"\x1b[201~"); time.sleep(0.2)
until("[image #1]")
print("image-attached")
keys(b"please edit", b"\r")
# the approval shows the diff and the rule "always" saves
until("Allow edit?", 15)
until("+new line")
until("Always allow edit(*)")
print("approval-diff")
keys(b"2")
until("always allowing edit(*)", 10)
until("Edited", 15)
until("done", 15)
print("approved-always")
keys(b"\x04")
_, status = os.waitpid(pid, 0)
print("exit", os.waitstatus_to_exitcode(status))
