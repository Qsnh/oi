//! Reports to the terminal emulator: program status (OSC 7501) and program
//! resume (OSC 7577).
//!
//! Status tells the terminal whether oi is idle, working, finished, failed
//! or waiting on the user, so a tab or a sidebar can show it. Resume tells
//! the terminal how to start oi again, in this session and directory, after
//! the terminal itself restarts. Terminals that do not know a sequence ignore
//! it, so both are sent without a capability query; resume reports need the
//! `OSC7577_TOKEN` the terminal puts in the environment, and none are sent
//! without one.
//!
//! Specs: https://www.superlogical.com/rex/docs/build/program-status and
//! https://www.superlogical.com/rex/docs/build/program-resume

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const b64 = std.base64.standard.Encoder;

/// Both sequences end with BEL, like the OSC 52 copy.
const intro_status = "\x1b]7501;";
const intro_resume = "\x1b]7577;";
const end = "\x07";

/// The `app` key of every status report.
pub const app = "oi";

// ---- OSC 7501: program status --------------------------------------------------------

pub const State = enum { idle, working, done, blocked, @"error" };
pub const Kind = enum { permission, question, auth };

pub const Status = struct {
    state: State,
    /// Record id: "" is the root record (oi itself); a sub-agent reports
    /// under its session id.
    id: []const u8 = "",
    /// Why a `blocked` report waits.
    kind: ?Kind = null,
    title: []const u8 = "",
    msg: []const u8 = "",
};

/// Longest decoded `title` and `msg` the spec allows.
const title_max = 192;
const msg_max = 2048;

/// A status report always fits: the spec caps one at 4096 bytes.
pub const StatusBuf = [4096]u8;

/// The OSC 7501 report for `s`. An id outside the spec's grammar is dropped
/// (the report would address nothing), which falls back to the root record
/// only when `s.id` is empty.
pub fn status(buf: *StatusBuf, s: Status) []const u8 {
    var w: Io.Writer = .fixed(buf);
    w.print(intro_status ++ "state={t}", .{s.state}) catch unreachable;
    if (s.kind) |k| if (s.state == .blocked) w.print(":kind={t}", .{k}) catch unreachable;
    if (s.id.len > 0) {
        if (!validId(s.id)) return "";
        w.print(":id={s}", .{s.id}) catch unreachable;
    }
    w.writeAll(":app=" ++ app) catch unreachable;
    writeText(&w, "title", s.title, title_max);
    writeText(&w, "msg", s.msg, msg_max);
    w.writeAll(end) catch unreachable;
    return w.buffered();
}

/// Removes record `id` and those under it. There is no form for the root:
/// an id-less clear wipes every program's records on the terminal.
pub fn clearStatus(buf: *StatusBuf, id: []const u8) []const u8 {
    if (id.len == 0 or !validId(id)) return "";
    return std.fmt.bufPrint(buf, intro_status ++ "state=clear:id={s}" ++ end, .{id}) catch "";
}

/// `/`-joined segments of [A-Za-z0-9_.+-]{1,32}, at most 8 and 128 bytes.
fn validId(id: []const u8) bool {
    if (id.len > 128) return false;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, id, '/');
    while (it.next()) |seg| {
        n += 1;
        if (n > 8 or seg.len == 0 or seg.len > 32) return false;
        for (seg) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '+' or c == '-')) return false;
    }
    return true;
}

/// `:key=<base64>` of `text` made legal: control characters become spaces,
/// invalid UTF-8 becomes '?', and it is cut at a character boundary to `max`
/// bytes. Nothing is written for empty text.
fn writeText(w: *Io.Writer, key: []const u8, text: []const u8, max: usize) void {
    var clean: [msg_max]u8 = undefined;
    const t = sanitize(&clean, text, max);
    if (t.len == 0) return;
    var enc: [b64.calcSize(msg_max)]u8 = undefined;
    w.print(":{s}={s}", .{ key, b64.encode(&enc, t) }) catch {};
}

fn sanitize(out: []u8, text: []const u8, max: usize) []const u8 {
    const lim = @min(max, out.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const cp: ?u21 = if (len > 0 and i + len <= text.len) std.unicode.utf8Decode(text[i..][0..len]) catch null else null;
        var piece: []const u8 = "?";
        var adv: usize = 1;
        if (cp) |c| {
            adv = len;
            piece = if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) " " else text[i..][0..len];
        }
        if (n + piece.len > lim) break;
        @memcpy(out[n..][0..piece.len], piece);
        n += piece.len;
        i += adv;
    }
    return std.mem.trim(u8, out[0..n], " ");
}

// ---- OSC 7577: program resume --------------------------------------------------------

/// The variable a supporting terminal sets; it must never reach a child.
pub const token_var = "OSC7577_TOKEN";

/// The token from the environment, when it is well formed (22–64 of
/// [A-Za-z0-9_-]); "" otherwise, and then nothing is reported.
pub fn tokenFrom(value: []const u8) []const u8 {
    if (value.len < 22 or value.len > 64) return "";
    for (value) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return "";
    return value;
}

/// Terminals accept at least this much per report, intro and terminator included.
const resume_max = 2048;
const argv_max = 64;

pub const Resume = struct {
    pid: i64,
    /// Unix seconds.
    time: i64,
    /// The command to run again; empty clears the record.
    argv: []const []const u8 = &.{},
    /// Absolute working directory; "" leaves it to the terminal.
    cwd: []const u8 = "",
};

/// The OSC 7577 report for `r`, sealed with `token`. A command the spec
/// cannot carry (a control character, a relative argv[0], too long) is
/// reported as a clear instead, so an older command is not resumed.
pub fn resumeReport(a: Allocator, token: []const u8, r: Resume) Allocator.Error![]const u8 {
    if (r.argv.len > 0 and resumable(r)) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        try body.print(a, "pid={d}:time={d}:argv=", .{ r.pid, r.time });
        for (r.argv, 0..) |arg, i| {
            if (i > 0) try body.append(a, ',');
            try appendB64(a, &body, arg);
        }
        if (r.cwd.len > 0) {
            try body.appendSlice(a, ":cwd=");
            try appendB64(a, &body, r.cwd);
        }
        const out = try seal(a, token, body.items);
        if (out.len <= resume_max) return out;
        a.free(out);
    }
    var buf: [64]u8 = undefined;
    return seal(a, token, std.fmt.bufPrint(&buf, "pid={d}:time={d}:clear=1", .{ r.pid, r.time }) catch unreachable);
}

fn resumable(r: Resume) bool {
    if (r.argv.len > argv_max) return false;
    const cmd = r.argv[0];
    if (cmd.len == 0 or cmd[0] == '-') return false;
    // a bare name (looked up on PATH) or an absolute path
    if (std.mem.findAny(u8, cmd, "/\\") != null and !std.fs.path.isAbsolute(cmd)) return false;
    if (r.cwd.len > 0 and !std.fs.path.isAbsolute(r.cwd)) return false;
    for (r.argv) |arg| if (!plainText(arg)) return false;
    return plainText(r.cwd);
}

/// Valid UTF-8 without control characters.
fn plainText(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
    return true;
}

fn appendB64(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    const dst = try out.addManyAsSlice(a, b64.calcSize(s.len));
    _ = b64.encode(dst, s);
}

/// `ESC ] 7577 ; body :mac=<sha256(body ":" token)> BEL`. The mac is a plain
/// hash with the token at the end, as the spec defines it, not an HMAC.
fn seal(a: Allocator, token: []const u8, body: []const u8) Allocator.Error![]const u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    h.update(body);
    h.update(":");
    h.update(token);
    const mac = std.fmt.bytesToHex(h.finalResult(), .lower);
    return std.fmt.allocPrint(a, intro_resume ++ "{s}:mac={s}" ++ end, .{ body, mac });
}

// ---- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "status reports" {
    var buf: StatusBuf = undefined;
    try testing.expectEqualStrings("\x1b]7501;state=idle:app=oi\x07", status(&buf, .{ .state = .idle }));
    try testing.expectEqualStrings(
        "\x1b]7501;state=blocked:kind=permission:app=oi:title=Zml4IHRlc3Rz:msg=QWxsb3cgYmFzaD8=\x07",
        status(&buf, .{ .state = .blocked, .kind = .permission, .title = "fix tests", .msg = "Allow bash?" }),
    );
    // kind only goes with blocked
    try testing.expectEqualStrings("\x1b]7501;state=working:id=s_1/s_2:app=oi\x07", status(&buf, .{ .state = .working, .kind = .auth, .id = "s_1/s_2" }));
    try testing.expectEqualStrings("", status(&buf, .{ .state = .working, .id = "bad id" }));
    try testing.expectEqualStrings("\x1b]7501;state=clear:id=s_1\x07", clearStatus(&buf, "s_1"));
    try testing.expectEqualStrings("", clearStatus(&buf, ""));
}

test "status text is cleaned and capped" {
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("a b c", sanitize(&out, "a\tb\nc\x1b", 16));
    try testing.expectEqualStrings("x?y", sanitize(&out, "x\xffy", 16));
    // cut before a character that would not fit, never inside it
    try testing.expectEqualStrings("ab", sanitize(&out, "ab→", 4));
    var buf: StatusBuf = undefined;
    var long_buf: [6000]u8 = undefined;
    for (0..3000) |i| @memcpy(long_buf[i * 2 ..][0..2], "é");
    const long: []const u8 = &long_buf;
    const r = status(&buf, .{ .state = .done, .title = long, .msg = long });
    try testing.expect(r.len < 4096);
    try testing.expect(std.mem.find(u8, r, ":title=") != null);
}

test "resume reports are sealed as the spec's test vector" {
    const a = testing.allocator;
    const token = "dummy-token-replace-me";
    try testing.expectEqualStrings(token, tokenFrom(token));
    try testing.expectEqualStrings("", tokenFrom("short"));
    try testing.expectEqualStrings("", tokenFrom("has space in it, which is not allowed"));

    const clear = try resumeReport(a, token, .{ .pid = 74877, .time = 1795543200 });
    defer a.free(clear);
    try testing.expectEqualStrings("\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x07", clear);

    const r = try resumeReport(a, token, .{ .pid = 7, .time = 9, .argv = &.{ "oi", "-s", "s_1" }, .cwd = "/home/u/p" });
    defer a.free(r);
    try testing.expect(std.mem.startsWith(u8, r, "\x1b]7577;pid=7:time=9:argv=b2k=,LXM=,c18x:cwd=L2hvbWUvdS9w:mac="));
}

test "unreportable commands clear the record" {
    const a = testing.allocator;
    const token = "dummy-token-replace-me";
    const cases = [_]Resume{
        .{ .pid = 1, .time = 1, .argv = &.{ "oi", "a\nb" } },
        .{ .pid = 1, .time = 1, .argv = &.{"./oi"} },
        .{ .pid = 1, .time = 1, .argv = &.{"-oi"} },
        .{ .pid = 1, .time = 1, .argv = &.{"oi"}, .cwd = "rel" },
        .{ .pid = 1, .time = 1, .argv = &.{ "oi", &@as([2000]u8, @splat('x')) } },
    };
    for (cases) |c| {
        const r = try resumeReport(a, token, c);
        defer a.free(r);
        try testing.expect(std.mem.find(u8, r, ":clear=1:mac=") != null);
    }
}
