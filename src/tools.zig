//! The built-in file and shell tools. These run as jobs off the main
//! thread: they get plain inputs and return plain outputs, never touching
//! kernel state. (grep and glob live in search.zig, web_fetch and
//! web_search in web.zig, background shells in shells.zig.)

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const platform = @import("platform.zig");
const media = @import("media.zig");

/// A file a write or edit changed: what it held before (for rewinding the
/// workspace with the conversation) and after (to detect later edits).
pub const FileChange = struct {
    /// Canonical absolute path.
    path: []const u8,
    /// Previous contents; null when the file did not exist.
    before: ?[]const u8,
    after: []const u8,
};

pub const Output = struct {
    content: []const u8,
    is_error: bool = false,
    /// Images for the model (read of an image file, web_fetch of an image).
    images: []const media.Image = &.{},
    change: ?FileChange = null,

    fn err(a: Allocator, comptime fmt: []const u8, args: anytype) Output {
        return .{ .content = std.fmt.allocPrint(a, fmt, args) catch fmt, .is_error = true };
    }
    pub fn errFmt(a: Allocator, comptime fmt: []const u8, args: anytype) Output {
        return err(a, fmt, args);
    }
    fn ok(a: Allocator, comptime fmt: []const u8, args: anytype) Output {
        return .{ .content = std.fmt.allocPrint(a, fmt, args) catch fmt };
    }
};

pub const max_output = 30_000;
pub const read_default_limit = 2000;

/// Turn-1 core tools, in this order (the tool list is the front of the
/// cached prefix and must not change mid-session).
pub const schema =
    \\[
    \\{"name":"read","description":"Read a text file (returns numbered lines), view an image file (PNG, JPEG, GIF, WebP), or list a directory. Use offset/limit (1-based lines) for large files.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}},
    \\{"name":"write","description":"Create or overwrite a file with the given content. Parent directories are created.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}},
    \\{"name":"edit","description":"Replace an exact string in a file. old_string must match exactly once unless replace_all is true. Read the file first.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"}},"required":["path","old_string","new_string"]}},
    \\{"name":"bash","description":"Run a shell command in the workspace. Returns combined stdout/stderr and the exit code. When the OS sandbox is on (see <env>), writes are limited to the workspace and temp dirs: list any other existing directory the command must write to in write_paths (the call is then reviewed like a write there). Set run_in_background for servers and watchers: it returns a shell id at once; read its output with bash_output and stop it with bash_kill.","input_schema":{"type":"object","properties":{"command":{"type":"string"},"timeout_ms":{"type":"integer"},"run_in_background":{"type":"boolean"},"write_paths":{"type":"array","items":{"type":"string"},"description":"directories outside the workspace the command writes to"}},"required":["command"]}}
    \\]
;

/// What a file tool needs to resolve paths.
pub const Env = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
};

pub fn read(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const abs = gate.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    const st = Io.Dir.cwd().statFile(e.io, abs, .{}) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });
    if (st.kind == .directory) return listDir(a, e.io, p, abs);

    const data = Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(256 << 20)) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });
    if (media.sniff(data)) |fmt| {
        const img = media.fromBytes(a, data) catch |x| return Output.err(a, "cannot show {s}: {s}", .{ p, media.describeError(x) });
        const imgs = a.alloc(media.Image, 1) catch return .{ .content = "out of memory", .is_error = true };
        imgs[0] = img;
        const dims = if (media.dimensions(fmt, data)) |d| std.fmt.allocPrint(a, ", {d}x{d}", .{ d.width, d.height }) catch "" else "";
        return .{ .content = std.fmt.allocPrint(a, "[{s} image {s}, {d} bytes{s}]", .{ fmt.mediaType(), p, data.len, dims }) catch "", .images = imgs };
    }
    if (std.mem.findScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
        return Output.err(a, "{s} looks like a binary file ({d} bytes); not shown", .{ p, data.len });
    }
    const offset: usize = @intCast(@max(json.intOr(input, "offset", 1), 1));
    var limit = json.intOr(input, "limit", read_default_limit);
    if (limit <= 0) limit = read_default_limit;

    var out: std.ArrayList(u8) = .empty;
    const total = std.mem.countScalar(u8, data, '\n') + @intFromBool(data.len > 0 and data[data.len - 1] != '\n');
    var line_no: usize = 0;
    var shown: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        if (lines.index == null and raw.len == 0) break; // trailing newline
        line_no += 1;
        if (line_no < offset) continue;
        if (shown >= limit) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len > 2000) {
            out.print(a, "{d: >6}\t{s}… [line truncated]\n", .{ line_no, util.cutUtf8(line, 2000) }) catch break;
        } else {
            out.print(a, "{d: >6}\t{s}\n", .{ line_no, line }) catch break;
        }
        shown += 1;
        if (out.items.len > max_output * 2) break;
    }
    if (total > offset - 1 + shown) {
        out.print(a, "[showing lines {d}-{d} of {d}; use offset to read more]\n", .{ offset, offset + shown -| 1, total }) catch {};
    }
    if (total == 0) out.appendSlice(a, "[empty file]\n") catch {};
    return .{ .content = out.items };
}

fn listDir(a: Allocator, io: Io, p: []const u8, abs: []const u8) Output {
    var dir = Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |x| return Output.err(a, "cannot list {s}: {s}", .{ p, @errorName(x) });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const n = if (entry.kind == .directory)
            std.fmt.allocPrint(a, "{s}/", .{entry.name}) catch continue
        else
            a.dupe(u8, entry.name) catch continue;
        names.append(a, n) catch break;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        out.appendSlice(a, n) catch break;
        out.append(a, '\n') catch break;
    }
    return .{ .content = out.items };
}

pub fn write(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const content = json.get(input, "content") orelse return .{ .content = "content (string) is required", .is_error = true };
    const s = json.asStr(content) orelse return .{ .content = "content (string) is required", .is_error = true };
    const abs = gate.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    Io.Dir.cwd().createDirPath(e.io, util.dirname(abs)) catch |x| return Output.err(a, "cannot create parent of {s}: {s}", .{ p, @errorName(x) });
    const before: ?[]const u8 = Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(256 << 20)) catch |x| switch (x) {
        error.FileNotFound => null,
        else => return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) }),
    };
    Io.Dir.cwd().writeFile(e.io, .{ .sub_path = abs, .data = s }) catch |x| return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) });
    var out = Output.ok(a, "{s} {s} ({d} bytes, {d} lines)", .{ if (before != null) "Overwrote" else "Created", p, s.len, std.mem.countScalar(u8, s, '\n') + 1 });
    out.change = .{ .path = abs, .before = before, .after = s };
    return out;
}

pub const Edited = struct {
    text: []const u8,
    count: usize,
    /// 1-based line of the first replacement.
    line: usize,
};

pub const EditError = error{ OutOfMemory, Empty, Identical, NotFound, Ambiguous };

/// Applies an edit to `text` in memory (the tool, and the approval diff).
pub fn applyEdit(a: Allocator, text: []const u8, old: []const u8, new: []const u8, all: bool, n_out: *usize) EditError!Edited {
    if (old.len == 0) return error.Empty;
    if (std.mem.eql(u8, old, new)) return error.Identical;
    const n = std.mem.count(u8, text, old);
    n_out.* = n;
    if (n == 0) return error.NotFound;
    if (n > 1 and !all) return error.Ambiguous;
    const first = std.mem.find(u8, text, old).?;
    const out = if (all)
        try std.mem.replaceOwned(u8, a, text, old, new)
    else
        try std.mem.concat(a, u8, &.{ text[0..first], new, text[first + old.len ..] });
    return .{ .text = out, .count = if (all) n else 1, .line = std.mem.countScalar(u8, text[0..first], '\n') + 1 };
}

pub fn edit(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    const old = json.str(input, "old_string");
    const new = json.str(input, "new_string");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const abs = gate.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    const text = Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(256 << 20)) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });
    var n: usize = 0;
    const ed = applyEdit(a, text, old, new, json.boolean(input, "replace_all"), &n) catch |x| return switch (x) {
        error.OutOfMemory => .{ .content = "out of memory", .is_error = true },
        error.Empty => .{ .content = "old_string must not be empty (use write to create files)", .is_error = true },
        error.Identical => .{ .content = "old_string and new_string are identical", .is_error = true },
        error.NotFound => Output.err(a, "old_string not found in {s}. Read the file and copy the exact text, including whitespace.", .{p}),
        error.Ambiguous => Output.err(a, "old_string matches {d} places in {s}; add surrounding context to make it unique or set replace_all", .{ n, p }),
    };
    Io.Dir.cwd().writeFile(e.io, .{ .sub_path = abs, .data = ed.text }) catch |x| return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) });
    var out = Output.ok(a, "Edited {s}: {d} replacement{s} (first at line {d})", .{ p, ed.count, if (ed.count > 1) "s" else "", ed.line });
    out.change = .{ .path = abs, .before = text, .after = ed.text };
    return out;
}

pub const BashParams = struct {
    io: Io,
    cwd: []const u8,
    /// Already sandbox-wrapped.
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
    /// The calling agent's cancel token (Ctrl+C, ACP cancel, parent cancel).
    cancel: *const @import("Scope.zig").Cancel,
};

/// Runs a command with stdout and stderr merged into one pipe, under a
/// deadline; the process tree is killed on timeout or cancel.
pub fn bash(a: Allocator, bp: BashParams) Output {
    const io = bp.io;
    // POSIX: stdout and stderr share one pipe, so their output interleaves
    // exactly as a terminal would show it. Windows cannot hand an anonymous
    // pipe to a child through std (it reopens the handle, which pipes refuse),
    // so there the two streams get their own pipes and are read together.
    const merged = builtin.os.tag != .windows;
    const ends: [2]Io.File = if (merged)
        platform.pipe() catch return .{ .content = "pipe failed", .is_error = true }
    else
        undefined;
    var child = std.process.spawn(io, .{
        .argv = bp.argv,
        .cwd = .{ .path = bp.cwd },
        .environ_map = bp.env,
        .stdin = .ignore,
        .stdout = if (merged) .{ .file = ends[1] } else .pipe,
        .stderr = if (merged) .{ .file = ends[1] } else .pipe,
    }) catch |x| {
        if (merged) {
            ends[0].close(io);
            ends[1].close(io);
        }
        return Output.err(a, "failed to start shell: {s}", .{@errorName(x)});
    };
    if (merged) ends[1].close(io);
    defer if (merged) ends[0].close(io);
    const n_streams = if (merged) 1 else 2;
    const streams: [n_streams]Io.File = if (merged) .{ends[0]} else .{ child.stdout.?, child.stderr.? };

    var out: std.ArrayList(u8) = .empty;
    var timed_out = false;
    var cancelled = false;
    const deadline = util.monoMs(io) + bp.timeout_ms;

    var mr_buf: Io.File.MultiReader.Buffer(n_streams) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &streams);
    defer mr.deinit();
    while (true) {
        const done = blk: {
            mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |x| switch (x) {
                error.Timeout => break :blk false,
                else => break :blk true,
            };
            break :blk false;
        };
        for (0..n_streams) |i| {
            const r = mr.reader(i);
            const got = r.buffered();
            if (out.items.len < max_output * 4) out.appendSlice(a, got[0..@min(got.len, max_output * 4 - out.items.len)]) catch {};
            r.tossBuffered();
        }
        if (done) break;
        if (util.monoMs(io) > deadline) {
            timed_out = true;
            break;
        }
        if (bp.cancel.requested()) {
            cancelled = true;
            break;
        }
    }
    if (timed_out or cancelled) platform.killTree(a, io, &child);
    const term = child.wait(io) catch null;

    const text = util.truncateMiddle(a, out.items, max_output) catch out.items;
    if (timed_out) return Output.err(a, "{s}\n[timed out after {d} ms; process group killed]", .{ text, bp.timeout_ms });
    if (cancelled) return Output.err(a, "{s}\n[cancelled]", .{text});
    const code: i32 = if (term) |t| switch (t) {
        .exited => |c| c,
        .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
        else => -1,
    } else -1;
    const sep = if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "";
    return .{ .content = std.fmt.allocPrint(a, "{s}{s}[exit code {d}]", .{ text, sep, code }) catch text, .is_error = code != 0 };
}

test "read, write, edit" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    const e: Env = .{ .io = io, .env = &env, .cwd = cwd };
    const w = write(a, e, try json.parse(a, "{\"path\":\"d/f.txt\",\"content\":\"one\\ntwo\\n\"}"));
    try std.testing.expect(!w.is_error);
    const r = read(a, e, try json.parse(a, "{\"path\":\"d/f.txt\"}"));
    try std.testing.expectEqualStrings("     1\tone\n     2\ttwo\n", r.content);
    const ed = edit(a, e, try json.parse(a, "{\"path\":\"d/f.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}"));
    try std.testing.expectEqualStrings("Edited d/f.txt: 1 replacement (first at line 2)", ed.content);
    const miss = edit(a, e, try json.parse(a, "{\"path\":\"d/f.txt\",\"old_string\":\"zzz\",\"new_string\":\"2\"}"));
    try std.testing.expect(miss.is_error);
    const ls = read(a, e, try json.parse(a, "{\"path\":\".\"}"));
    try std.testing.expectEqualStrings("d/\n", ls.content);
}
