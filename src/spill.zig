//! Oversized tool output. A result larger than `tools.max_output` that is
//! headed for the model is saved whole under the data directory, and the
//! model gets a preview instead: its beginning and its end, cut at line
//! boundaries, and the file's path, which read (offset/limit) and grep can
//! page through. Nothing is lost, and one call costs at most about 16 KB of
//! context. Shell output keeps more of its end (errors and the exit code
//! come last); everything else keeps more of its beginning.
//!
//! Saved outputs live in <data_dir>/tool-output/<session>/ and are removed
//! once their session has been idle for `max_age_days`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("util.zig");

/// Preview sizes in bytes: (head, tail).
pub const shell_split = .{ 4 << 10, 12 << 10 };
pub const default_split = .{ 12 << 10, 4 << 10 };
pub const max_age_days = 14;

pub const Preview = struct {
    text: []const u8,
    total_lines: usize,
    shown_lines: usize,
};

fn lineCount(s: []const u8) usize {
    return std.mem.countScalar(u8, s, '\n') + @intFromBool(s.len > 0 and s[s.len - 1] != '\n');
}

/// The first `head_max` and last `tail_max` bytes of `s`, each cut back to
/// a whole line where there is one, around a marker that says how much was
/// left out. `s` must be longer than head_max + tail_max.
pub fn preview(a: Allocator, s: []const u8, head_max: usize, tail_max: usize) Allocator.Error!Preview {
    std.debug.assert(s.len > head_max + tail_max);
    var h = util.cutUtf8(s, head_max).len;
    if (std.mem.findScalarLast(u8, s[0..h], '\n')) |nl| {
        if (nl > 0) h = nl + 1;
    }
    var t = s.len - tail_max;
    while (t < s.len and util.isContinuation(s[t])) t += 1;
    if (std.mem.findScalar(u8, s[t..], '\n')) |nl| {
        if (t + nl + 1 < s.len) t += nl + 1;
    }
    const head = s[0..h];
    const tail = s[t..];
    const omitted = s[h..t];
    const total = lineCount(s);
    const shown = std.mem.countScalar(u8, head, '\n') + lineCount(tail);
    const text = try std.fmt.allocPrint(a, "{s}{s}[… {d} lines ({d} bytes) not shown …]\n{s}", .{
        head, if (head.len > 0 and head[head.len - 1] != '\n') "\n" else "", total -| shown, omitted.len, tail,
    });
    return .{ .text = text, .total_lines = total, .shown_lines = shown };
}

/// A file name from a provider's tool call id.
fn fileName(a: Allocator, call_id: []const u8) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (call_id[0..@min(call_id.len, 80)]) |c| {
        try b.append(a, if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_');
    }
    if (b.items.len == 0) try b.appendSlice(a, "output");
    try b.appendSlice(a, ".txt");
    return b.items;
}

pub const Spilled = struct {
    /// What the model sees in place of the output.
    preview: []const u8,
    /// Where to find the rest (goes outside the result's taint frame).
    note: []const u8,
};

/// Saves `content` for the model to page through and returns the preview
/// and note that replace it; null when it cannot be saved (the caller cuts
/// the output instead).
pub fn spill(a: Allocator, io: Io, data_dir: []const u8, sid: []const u8, call_id: []const u8, tool: []const u8, content: []const u8) ?Spilled {
    pruneOnce(io, data_dir);
    const dir = util.join(a, &.{ data_dir, "tool-output", if (sid.len > 0) sid else "none" }) catch return null;
    Io.Dir.cwd().createDirPath(io, dir) catch return null;
    const name = (if (call_id.len > 0) fileName(a, call_id) else util.newId(a, io, "out_")) catch return null;
    const path = util.join(a, &.{ dir, name }) catch return null;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content }) catch return null;
    const shell = std.mem.eql(u8, tool, "bash") or std.mem.eql(u8, tool, "bash_output");
    const split: [2]usize = if (shell) shell_split else default_split;
    const p = preview(a, content, split[0], split[1]) catch return null;
    const note = std.fmt.allocPrint(a, "[oi] The output above is {d} bytes ({d} lines), too long to show whole: only its beginning and end are shown. The full output is saved at {s}; page through it with read (offset/limit) or search it with grep (path).", .{
        content.len, p.total_lines, path,
    }) catch return null;
    return .{ .preview = p.text, .note = note };
}

var pruned = false;

/// Once per process: removes saved outputs of sessions idle for longer
/// than `max_age_days` (best effort).
fn pruneOnce(io: Io, data_dir: []const u8) void {
    if (pruned) return;
    pruned = true;
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const root = util.join(fba.allocator(), &.{ data_dir, "tool-output" }) catch return;
    prune(io, root, util.nowNs(io), max_age_days * std.time.ns_per_day);
}

pub fn prune(io: Io, root: []const u8, now_ns: i64, max_age_ns: i64) void {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names_buf: [64][256]u8 = undefined;
    var lens: [64]usize = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (n == names_buf.len) break;
        if (entry.kind != .directory or entry.name.len > 256) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        const age = @as(i96, now_ns) - st.mtime.toNanoseconds();
        if (age < max_age_ns) continue;
        @memcpy(names_buf[n][0..entry.name.len], entry.name);
        lens[n] = entry.name.len;
        n += 1;
    }
    for (0..n) |i| dir.deleteTree(io, names_buf[i][0..lens[i]]) catch {};
}

test preview {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: std.ArrayList(u8) = .empty;
    for (0..1000) |i| try b.print(a, "line {d:0>4}\n", .{i});
    // 10 bytes per line: 10_000 bytes
    const p = try preview(a, b.items, 105, 205);
    try std.testing.expect(std.mem.startsWith(u8, p.text, "line 0000\n"));
    try std.testing.expect(std.mem.endsWith(u8, p.text, "line 0999\n"));
    // whole lines only: 10 at the start, 20 at the end
    try std.testing.expect(std.mem.find(u8, p.text, "line 0009\n[… 970 lines (9700 bytes) not shown …]\nline 0980\n") != null);
    try std.testing.expectEqual(@as(usize, 1000), p.total_lines);
    try std.testing.expectEqual(@as(usize, 30), p.shown_lines);
    // one long line: cut inside it
    const long: [5000]u8 = @splat('q');
    const q = try preview(a, &long, 100, 100);
    try std.testing.expect(std.mem.find(u8, q.text, "(4800 bytes) not shown") != null);
}

test spill {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var b: std.ArrayList(u8) = .empty;
    for (0..5000) |i| try b.print(a, "row {d}\n", .{i});
    const s = spill(a, io, dd, "s_1", "toolu/01:x", "bash", b.items).?;
    const path = try util.join(a, &.{ dd, "tool-output", "s_1", "toolu_01_x.txt" });
    try std.testing.expectEqualStrings(b.items, util.readFile(a, io, path, 1 << 20).?);
    try std.testing.expect(std.mem.find(u8, s.note, path) != null);
    try std.testing.expect(std.mem.endsWith(u8, s.preview, "row 4999\n"));
    try std.testing.expect(s.preview.len < 17 << 10);
    // an old session's outputs go; a fresh one's stay
    const root = try util.join(a, &.{ dd, "tool-output" });
    prune(io, root, util.nowNs(io), std.time.ns_per_day);
    try std.testing.expect(util.exists(io, path));
    prune(io, root, util.nowNs(io) + 2 * std.time.ns_per_day, std.time.ns_per_day);
    try std.testing.expect(!util.exists(io, path));
}
