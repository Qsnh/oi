//! libharness: the oi kernel as a C-ABI shared library (see include/oi.h).
//! Build: `zig build lib` -> zig-out/lib/libharness.{so,dylib,dll} + zig-out/include/oi.h
//!
//! A library has no `std.process.Init`: each handle owns its own
//! `Io.Threaded` and an environment map copied from the C environment.
//! Returned strings are malloc'd (release with oi_free).

const std = @import("std");
const builtin = @import("builtin");
const oi = @import("oi");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Kernel = oi.Kernel;
const json = oi.json;

const gpa = std.heap.c_allocator;

const version_z = std.fmt.comptimePrint("{s}", .{oi.version});

/// What `oi_kernel *` points at.
const Handle = struct {
    threaded: Io.Threaded,
    env: std.process.Environ.Map,
    /// Config strings (they must outlive the kernel).
    arena: std.heap.ArenaAllocator,
    k: *Kernel,
};

/// void (*)(void *user, int kind, const char *session_id, const char *text, const char *tool_name, int is_error)
const EventCb = *const fn (user: ?*anyopaque, kind: c_int, session_id: [*:0]const u8, text: [*:0]const u8, tool_name: [*:0]const u8, is_error: c_int) callconv(.c) void;

fn handle(p: ?*anyopaque) ?*Handle {
    return @ptrCast(@alignCast(p orelse return null));
}

/// A malloc'd, NUL-terminated copy of `s` (null when out of memory).
fn cstr(s: []const u8) ?[*:0]u8 {
    const p: [*]u8 = @ptrCast(std.c.malloc(s.len + 1) orelse return null);
    @memcpy(p[0..s.len], s);
    p[s.len] = 0;
    return p[0..s.len :0];
}

fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(@as([*:null]const ?[*:0]const u8, @ptrCast(std.c.environ))) } };
}

export fn oi_version() [*:0]const u8 {
    return version_z;
}

/// options_json: same keys as .oi/config.json (permission_mode, model,
/// effort, sandbox, network, write_roots, ...). `err` receives a malloc'd
/// message on failure.
export fn oi_open(cwd: ?[*:0]const u8, db_path: ?[*:0]const u8, options_json: ?[*:0]const u8, err: ?*?[*:0]u8) ?*anyopaque {
    const h = gpa.create(Handle) catch return fail(err, "out of memory");
    h.threaded = .init(gpa, .{ .environ = processEnviron() });
    h.arena = .init(gpa);
    h.env = processEnviron().createMap(gpa) catch {
        h.arena.deinit();
        h.threaded.deinit();
        gpa.destroy(h);
        return fail(err, "cannot read the environment");
    };
    open(h, cwd, db_path, options_json, err) catch |e| {
        // every other error has already set its message
        if (e == error.OutOfMemory) _ = fail(err, "out of memory");
        h.env.deinit();
        h.arena.deinit();
        h.threaded.deinit();
        gpa.destroy(h);
        return null;
    };
    return h;
}

fn fail(err: ?*?[*:0]u8, msg: []const u8) ?*anyopaque {
    if (err) |e| e.* = cstr(msg);
    return null;
}

fn open(h: *Handle, cwd: ?[*:0]const u8, db_path: ?[*:0]const u8, options_json: ?[*:0]const u8, err: ?*?[*:0]u8) !void {
    const a = h.arena.allocator();
    const io = h.threaded.io();
    var cfg = try oi.config.defaults(a, io, &h.env);
    if (cwd) |c| cfg.cwd = try a.dupe(u8, std.mem.span(c));
    var diag: oi.config.Diagnostic = .{};
    oi.config.load(&cfg, a, io, &h.env, &diag) catch |e| {
        if (e == error.InvalidConfig) _ = fail(err, diag.message());
        return e;
    };
    if (db_path) |p| cfg.db_path = try a.dupe(u8, std.mem.span(p));
    if (options_json) |o| {
        const v = json.parseOrNull(a, try a.dupe(u8, std.mem.span(o))) orelse {
            _ = fail(err, "options_json is not valid JSON");
            return error.InvalidConfig;
        };
        oi.config.applyJson(&cfg, a, v, &diag) catch |e| {
            if (e == error.InvalidConfig) _ = fail(err, diag.message());
            return e;
        };
    }
    var kdiag: Kernel.Diagnostic = .{};
    h.k = Kernel.open(gpa, io, &h.env, cfg, &kdiag) catch |e| {
        if (e == error.OpenFailed) _ = fail(err, kdiag.message());
        return e;
    };
    errdefer h.k.close();
    oi.plane.start(h.k, &kdiag) catch |e| {
        _ = fail(err, kdiag.message());
        return e;
    };
}

export fn oi_close(p: ?*anyopaque) void {
    const h = handle(p) orelse return;
    h.k.close();
    h.env.deinit();
    h.arena.deinit();
    h.threaded.deinit();
    gpa.destroy(h);
}

export fn oi_free(p: ?*anyopaque) void {
    std.c.free(p);
}

export fn oi_session_new(p: ?*anyopaque) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sid = h.k.newSession(arena.allocator()) catch return null;
    return cstr(sid);
}

/// Forwards kernel updates to the embedder's callback.
const CbSink = struct {
    cb: ?EventCb,
    user: ?*anyopaque,

    fn sink(s: *CbSink, u: Kernel.Update) void {
        const cb = s.cb orelse return;
        const sid = gpa.dupeSentinel(u8, u.session_id, 0) catch return;
        defer gpa.free(sid);
        const text = gpa.dupeSentinel(u8, u.text, 0) catch return;
        defer gpa.free(text);
        const tool = gpa.dupeSentinel(u8, u.tool_name, 0) catch return;
        defer gpa.free(tool);
        cb(s.user, @backingInt(u.kind), sid, text, tool, @intFromBool(u.is_error));
    }
};

/// Runs one turn (blocking). Returns malloc'd JSON {stop_reason, steps, error}.
export fn oi_prompt(p: ?*anyopaque, session_id: ?[*:0]const u8, text: ?[*:0]const u8, cb: ?EventCb, user: ?*anyopaque) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const k = h.k;
    var sink: CbSink = .{ .cb = cb, .user = user };
    const id = k.subscribe(.init(&sink, CbSink.sink)); // unsubscribed before returning
    defer k.unsubscribe(id);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sid = if (session_id) |s| std.mem.span(s) else "";
    const info = (k.store.getSession(a, sid) catch null) orelse
        return cstr("{\"stop_reason\":\"error\",\"steps\":0,\"error\":\"no such session\"}");
    const res = oi.agent.prompt(k, a, info.id, if (text) |t| std.mem.span(t) else "");
    const err_json = if (res.err.len == 0) "null" else (json.quote(a, res.err) catch "\"out of memory\"");
    const out = std.fmt.allocPrint(a, "{{\"stop_reason\":{f},\"steps\":{d},\"error\":{s}}}", .{ json.fmtString(res.stop_reason), res.steps, err_json }) catch return null;
    return cstr(out);
}

/// Thread-safe: may be called from any thread while oi_prompt runs.
export fn oi_cancel(p: ?*anyopaque) void {
    const h = handle(p) orelse return;
    h.k.requestCancel();
}

export fn oi_tree(p: ?*anyopaque, session_id: ?[*:0]const u8) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(arena.allocator());
    oi.checkpoint.renderTree(h.k, arena.allocator(), std.mem.span(session_id orelse return null), &aw.writer) catch return null;
    return cstr(aw.written());
}

export fn oi_checkpoint_export(p: ?*anyopaque, session_id: ?[*:0]const u8) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const data = oi.checkpoint.exportSession(h.k, arena.allocator(), std.mem.span(session_id orelse return null)) catch return null;
    return cstr(data);
}

/// Returns the imported session id (malloc'd) or NULL.
export fn oi_checkpoint_import(p: ?*anyopaque, checkpoint_json: ?[*:0]const u8) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sid = oi.checkpoint.importSession(h.k, arena.allocator(), std.mem.span(checkpoint_json orelse return null), "") catch return null;
    return cstr(sid);
}
