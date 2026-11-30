//! `oi serve`: local HTTP daemon (OpenAPI 3.1 at /openapi.json, SSE at /events).
//!
//! Threading: one accept job, one job per connection. Read-only routes open
//! their own SQLite connection (WAL allows concurrent readers), so they
//! answer even while a turn runs. Mutating routes are executed on the main
//! thread, which owns the Kernel, through a command queue.
//!
//! Security: binds 127.0.0.1 only; every route except /health needs
//! `Authorization: Bearer <token>` (random per start, or OI_SERVE_TOKEN;
//! printed and written to <data_dir>/serve.json with 0600 perms); the Host
//! header must be a loopback name to defeat DNS rebinding.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const json = @import("json.zig");
const util = @import("util.zig");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const rewind = @import("rewind.zig");
const commands = @import("commands.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const version = @import("build_options").version;

const Server = struct {
    k: *Kernel,
    io: Io,
    gpa: Allocator,
    token: []const u8,
    port: u16,

    cmd_mu: Io.Mutex = .init,
    cmd_cond: Io.Condition = .init,
    cmds: std.ArrayList(*Cmd) = .empty,

    perm_mu: Io.Mutex = .init,
    /// Open approval requests: permission id ("p<n>") -> kernel ask id.
    perms: std.StringHashMapUnmanaged(u32) = .empty,

    conns: Io.Group = .init,
};

/// A kernel operation queued for the main thread. The connection job that
/// submitted it waits on `done`; `result` is owned by gpa.
const Cmd = struct {
    kind: Kind,
    sid: []const u8 = "",
    arg: []const u8 = "",
    status: u16 = 200,
    result: []u8 = &.{},
    done: Io.Event = .unset,

    const Kind = enum { new, prompt, rewind, @"export", import, cancel, children, commands };
};

/// A turn started by POST /session/{id}/prompt.
const Running = struct {
    srv: *Server,
    /// Set when the client waits for the result ("wait": true).
    cmd: ?*Cmd,
    sid: []const u8,
    model: []const u8,
    turn: ?*@import("Turn.zig") = null,

    fn done(r: *Running, k: *Kernel, _: Kernel.Result) void {
        const t = r.turn.?;
        const res = t.result;
        if (r.cmd) |cmd| {
            const gpa = r.srv.gpa;
            const err_json = if (res.err.len == 0) gpa.dupe(u8, "null") catch "" else json.quote(gpa, res.err) catch "\"error\"";
            defer gpa.free(err_json);
            cmd.result = std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"model\":{f},\"stop_reason\":{f},\"steps\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"error\":{s}}}", .{
                json.fmtString(r.sid), json.fmtString(r.model), json.fmtString(res.stop_reason), res.steps, res.tokens_in, res.tokens_out, res.cost_usd, err_json,
            }) catch &.{};
            cmd.done.set(k.io);
        }
        t.destroy();
        r.srv.gpa.free(r.sid);
        r.srv.gpa.free(r.model);
        r.srv.gpa.destroy(r);
    }
};

/// Runs the daemon until the process is killed.
pub fn run(k: *Kernel, port: u16) u8 {
    const io = k.io;
    const gpa = k.gpa;
    const a = k.arena.allocator();
    var srv: Server = .{ .k = k, .io = io, .gpa = gpa, .token = "", .port = port };

    var tok: [16]u8 = undefined;
    io.random(&tok);
    srv.token = a.dupe(u8, &std.fmt.bytesToHex(tok, .lower)) catch return 1;
    const env_tok = util.getenv(k.env, "OI_SERVE_TOKEN");
    if (env_tok.len > 0) srv.token = env_tok;

    const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = addr.listen(io, .{ .reuse_address = true }) catch |e| {
        std.debug.print("oi serve: cannot listen on 127.0.0.1:{d}: {s}\n", .{ port, @errorName(e) });
        return 1;
    };
    defer listener.deinit(io);
    srv.port = listener.socket.address.getPort();

    const info_path = util.join(a, &.{ k.cfg.data_dir, "serve.json" }) catch return 1;
    const info = std.fmt.allocPrint(a, "{{\"url\":\"http://127.0.0.1:{d}\",\"token\":{f},\"pid\":{d}}}", .{ srv.port, json.fmtString(srv.token), pid() }) catch return 1;
    writePrivate(io, k.cfg.data_dir, info_path, info) catch |e| {
        std.debug.print("oi serve: cannot write {s}: {s}\n", .{ info_path, @errorName(e) });
    };
    {
        var buf: [1024]u8 = undefined;
        var w = Io.File.stdout().writer(io, &buf);
        w.interface.print("oi serve: http://127.0.0.1:{d}  (token {s}, also in {s})\n", .{ srv.port, srv.token, info_path }) catch {};
        w.interface.writeAll("  OpenAPI: GET /openapi.json · stream: GET /events · prompt: POST /session/{id}/prompt\n") catch {};
        w.interface.flush() catch {};
    }

    k.asker = .init(&srv, ask, dismiss);
    defer k.asker = null;
    var acceptor = io.concurrent(acceptLoop, .{ &srv, &listener }) catch {
        std.debug.print("oi serve: cannot start the accept loop\n", .{});
        return 1;
    };
    defer {
        acceptor.cancel(io);
        srv.conns.cancel(io);
    }

    // Main thread: execute kernel commands in order, and pump the kernel
    // in between so turns on any number of sessions advance together.
    while (true) {
        srv.cmd_mu.lockUncancelable(io);
        var batch = srv.cmds;
        srv.cmds = .empty;
        srv.cmd_mu.unlock(io);
        for (batch.items) |cmd| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const deferred = exec(&srv, arena.allocator(), cmd) catch blk: {
                cmd.status = 500;
                cmd.result = gpa.dupe(u8, "{\"error\":\"out of memory\"}") catch &.{};
                break :blk false;
            };
            // a waited-for prompt answers when its turn ends
            if (!deferred) cmd.done.set(io);
        }
        batch.deinit(gpa);
        k.pumpFor(50);
    }
}

fn pid() i64 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return std.c.getpid();
}

/// Writes `data` to `path`, readable by the owner only.
fn writePrivate(io: Io, dir: []const u8, path: []const u8, data: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    const perms: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    var f = try cwd.createFile(io, path, .{ .permissions = perms });
    defer f.close(io);
    // an existing file keeps its mode on open; tighten it
    if (builtin.os.tag != .windows) f.setPermissions(io, perms) catch {};
    try f.writeStreamingAll(io, data);
}

/// Runs a command on the main thread. Returns true when the command's
/// `done` is set later (a prompt that waits for its turn).
fn exec(srv: *Server, a: Allocator, cmd: *Cmd) Allocator.Error!bool {
    const k = srv.k;
    const gpa = srv.gpa;
    switch (cmd.kind) {
        .cancel => {
            const ok = k.cancelSession(cmd.sid);
            cmd.status = if (ok) 202 else 409;
            cmd.result = try gpa.dupe(u8, if (ok) "{\"ok\":true}" else "{\"error\":\"no turn is running on this session\"}");
        },
        .children => {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(a, "{\"children\":[");
            for (k.store.children(a, cmd.sid) catch &.{}, 0..) |c, i| {
                var state: []const u8 = "done";
                for (k.agents.children.items) |live| if (std.mem.eql(u8, live.id, c.id)) {
                    state = @tagName(live.state);
                };
                if (i > 0) try b.append(a, ',');
                try b.print(a, "{{\"id\":{f},\"agent\":{f},\"title\":{f},\"state\":\"{s}\",\"events\":{d},\"spawn_event\":{f}}}", .{
                    json.fmtString(c.id), json.fmtString(c.agent), json.fmtString(c.title), state, c.n_events, json.fmtString(c.spawn_event),
                });
            }
            try b.appendSlice(a, "]}");
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .new => {
            const sid = k.store.createSession(a, if (cmd.arg.len > 0) cmd.arg else k.cfg.cwd, .{}) catch {
                cmd.status = 500;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(k.store.errmsg())});
                return false;
            };
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"id\":{f}}}", .{json.fmtString(sid)});
        },
        .prompt => {
            const info = (k.store.getSession(a, cmd.sid) catch null) orelse {
                cmd.status = 404;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"no such session\"}");
                return false;
            };
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            // explicit model, else the model this session last used, else the default
            var model_ref = json.str(v, "model");
            if (model_ref.len == 0) model_ref = k.sessionLastModel(a, info.id);
            var model = k.model;
            if (model_ref.len > 0) {
                if (k.catalog.resolve(model_ref)) |m| {
                    model = m;
                } else if (json.str(v, "model").len > 0) {
                    cmd.status = 400;
                    cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(try std.fmt.allocPrint(a, "unknown model \"{s}\"", .{model_ref}))});
                    return false;
                }
            }
            var why: []const u8 = "";
            const blocks = agent.imageBlocks(a, json.arr(v, "images"), &why) catch |e| {
                cmd.status = 400;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(if (e == error.Invalid) why else "out of memory")});
                return false;
            };
            const wait = json.boolean(v, "wait");
            const run_state = try gpa.create(Running);
            run_state.* = .{ .srv = srv, .cmd = if (wait) cmd else null, .sid = try gpa.dupe(u8, info.id), .model = try model.ref(gpa) };
            run_state.turn = agent.startPrompt(k, .{ .sid = info.id, .text = json.str(v, "text"), .model = model, .blocks = blocks }, .init(run_state, Running.done)) catch |e| {
                gpa.free(run_state.sid);
                gpa.free(run_state.model);
                gpa.destroy(run_state);
                cmd.status = if (e == error.Busy) 409 else 500;
                cmd.result = try gpa.dupe(u8, switch (e) {
                    error.Busy => "{\"error\":\"a turn is already running on this session\"}",
                    error.OutOfMemory => "{\"error\":\"out of memory\"}",
                    error.Store => "{\"error\":\"store error\"}",
                });
                return false;
            };
            if (wait) return true;
            cmd.status = 202;
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"model\":{f},\"status\":\"running\"}}", .{ json.fmtString(info.id), json.fmtString(run_state.model) });
        },
        .commands => {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(a, "{\"commands\":[");
            var n: usize = 0;
            for (commands.builtin) |c| {
                try b.print(a, "{s}{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":\"builtin\"}}", .{ if (n > 0) "," else "", json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.args) });
                n += 1;
            }
            for (k.commands.list.items) |c| try b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":{f}}}", .{ json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.argument_hint), json.fmtString(c.source) });
            for (k.skills.list.items) |sk| try b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":\"[task]\",\"source\":{f}}}", .{ json.fmtString(sk.name), json.fmtString(sk.description), json.fmtString(sk.path) });
            try b.appendSlice(a, "]}");
            cmd.result = try gpa.dupe(u8, b.items);
        },
        .rewind => {
            const v = json.parseOrNull(a, cmd.arg) orelse json.emptyObject();
            const ev = (k.store.getEvent(a, json.str(v, "event_id")) catch null) orelse return notInSession(srv, cmd);
            if (cmd.sid.len > 0 and !std.mem.startsWith(u8, ev.session_id, cmd.sid)) return notInSession(srv, cmd);
            if (k.scopeOf(ev.session_id) != null) {
                cmd.status = 409;
                cmd.result = try gpa.dupe(u8, "{\"error\":\"the session is busy\"}");
                return false;
            }
            const res = rewind.rewind(k, a, ev.session_id, ev.id, .{ .files = json.boolOr(v, "files", true), .force = json.boolean(v, "force") }) catch return notInSession(srv, cmd);
            const o = res.outcome;
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"head\":{f},\"restored\":{f},\"conflicts\":{f},\"failed\":{f}}}", .{
                json.fmtString(ev.session_id), json.fmtString(ev.id), json.fmtValue(try json.from(a, o.restored)), json.fmtValue(try json.from(a, o.conflicts)), json.fmtValue(try json.from(a, o.failed)),
            });
        },
        .@"export" => {
            const data = checkpoint.exportSession(k, a, cmd.sid) catch |e| {
                cmd.status = 404;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(errorText(e))});
                return false;
            };
            cmd.result = try gpa.dupe(u8, data);
        },
        .import => {
            const sid = checkpoint.importSession(k, a, cmd.arg, "") catch |e| {
                cmd.status = 400;
                cmd.result = try std.fmt.allocPrint(gpa, "{{\"error\":{f}}}", .{json.fmtString(errorText(e))});
                return false;
            };
            cmd.result = try std.fmt.allocPrint(gpa, "{{\"id\":{f}}}", .{json.fmtString(sid)});
        },
    }
    return false;
}

fn notInSession(srv: *Server, cmd: *Cmd) Allocator.Error!bool {
    cmd.status = 404;
    cmd.result = try srv.gpa.dupe(u8, "{\"error\":\"no such event in this session\"}");
    return false;
}

fn errorText(e: anyerror) []const u8 {
    return switch (e) {
        error.NoSession, error.NotFound => "no such session",
        error.NotACheckpoint => "not an oi checkpoint",
        error.NoSessionId => "checkpoint has no session id",
        error.SessionExists => "that session already exists in this store",
        else => @errorName(e),
    };
}

/// Queues a command for the main thread and waits for it. The caller frees
/// `cmd.result` with gpa.
fn submit(srv: *Server, cmd: *Cmd) void {
    srv.cmd_mu.lockUncancelable(srv.io);
    srv.cmds.append(srv.gpa, cmd) catch {
        srv.cmd_mu.unlock(srv.io);
        cmd.status = 500;
        return;
    };
    srv.cmd_mu.unlock(srv.io);
    srv.cmd_cond.signal(srv.io);
    srv.k.wake();
    cmd.done.waitUncancelable(srv.io);
}

// ---- connections ----------------------------------------------------------------

fn acceptLoop(srv: *Server, listener: *net.Server) void {
    while (true) {
        const stream = listener.accept(srv.io) catch |e| switch (e) {
            error.Canceled => return,
            else => continue,
        };
        srv.conns.concurrent(srv.io, connection, .{ srv, stream }) catch {
            stream.close(srv.io);
        };
    }
}

/// The parts of a request the routes need, copied out of the head buffer.
const Req = struct {
    method: http.Method,
    path: []const u8,
    query: []const u8,
    host: []const u8 = "",
    authorization: []const u8 = "",
    body: []const u8 = "",
};

fn connection(srv: *Server, stream: net.Stream) void {
    const io = srv.io;
    defer stream.close(io);
    var arena: std.heap.ArenaAllocator = .init(srv.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [16 * 1024]u8 = undefined;
    var sr = stream.reader(io, &in_buf);
    var sw = stream.writer(io, &out_buf);
    var hs = http.Server.init(&sr.interface, &sw.interface);
    var request = hs.receiveHead() catch return;

    const target = a.dupe(u8, request.head.target) catch return;
    const q = std.mem.findScalar(u8, target, '?');
    var req: Req = .{
        .method = request.head.method,
        .path = if (q) |i| target[0..i] else target,
        .query = if (q) |i| target[i + 1 ..] else "",
    };
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) req.host = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) req.authorization = a.dupe(u8, h.value) catch return;
    }
    const has_body = request.head.content_length != null or request.head.transfer_encoding == .chunked;
    if (has_body) {
        var body_buf: [8192]u8 = undefined;
        const r = request.readerExpectContinue(&body_buf) catch return;
        req.body = r.allocRemaining(a, .limited(32 * 1024 * 1024)) catch return;
    }
    route(srv, a, &request, req);
}

fn respond(request: *http.Server.Request, status: u16, content_type: []const u8, body: []const u8) void {
    request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = content_type }},
    }) catch {};
}

fn respondJson(request: *http.Server.Request, status: u16, body: []const u8) void {
    respond(request, status, "application/json", body);
}

/// True for the names a browser uses for this machine.
pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return true;
    // strip the port; IPv6 literals keep their brackets
    const name = if (host[0] == '[')
        host[0 .. (std.mem.findScalar(u8, host, ']') orelse host.len - 1) + 1]
    else if (std.mem.findScalarLast(u8, host, ':')) |i| host[0..i] else host;
    const ok = [_][]const u8{ "127.0.0.1", "localhost", "[::1]" };
    for (ok) |o| if (std.mem.eql(u8, name, o)) return true;
    return false;
}

pub fn queryParam(query: []const u8, key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
        if (eq > 0 and std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
    }
    return "";
}

fn route(srv: *Server, a: Allocator, request: *http.Server.Request, req: Req) void {
    if (!isLoopbackHost(req.host)) return respondJson(request, 403, "{\"error\":\"bad Host header\"}");
    if (std.mem.eql(u8, req.path, "/health")) {
        const body = std.fmt.allocPrint(a, "{{\"ok\":true,\"name\":\"oi\",\"version\":{f}}}", .{json.fmtString(version)}) catch return;
        return respondJson(request, 200, body);
    }
    const bearer = std.fmt.allocPrint(a, "Bearer {s}", .{srv.token}) catch return;
    if (!std.mem.eql(u8, req.authorization, bearer) and !std.mem.eql(u8, queryParam(req.query, "token"), srv.token)) {
        return respondJson(request, 401, "{\"error\":\"missing or bad bearer token (see serve.json)\"}");
    }

    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, req.path, "/"), '/');
    const first = parts.next() orelse "";
    const sid = parts.next() orelse "";
    const sub = parts.next() orelse "";
    const get = req.method == .GET;
    const post = req.method == .POST;
    const eql = std.mem.eql;

    if (get and eql(u8, first, "openapi.json")) return respondJson(request, 200, openapi_spec);
    if (get and eql(u8, first, "events")) return events(srv, request, queryParam(req.query, "session"));
    if (get and eql(u8, first, "commands")) return command(srv, request, .{ .kind = .commands }, 200);
    if (eql(u8, first, "session")) {
        if (get and sid.len == 0) return withStore(srv, a, request, sid, listSessions);
        if (post and sid.len == 0) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            return command(srv, request, .{ .kind = .new, .arg = json.str(v, "cwd") }, 201);
        }
        if (get and sub.len == 0) return withStore(srv, a, request, sid, showSession);
        if (get and eql(u8, sub, "tree")) return withStore(srv, a, request, sid, showTree);
        if (get and eql(u8, sub, "children")) return command(srv, request, .{ .kind = .children, .sid = sid }, 200);
        // via the main thread: export re-applies redaction with the live secret set
        if (get and eql(u8, sub, "checkpoint")) return command(srv, request, .{ .kind = .@"export", .sid = sid }, 200);
        if (post and eql(u8, sub, "prompt")) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            if (json.str(v, "text").len == 0) return respondJson(request, 400, "{\"error\":\"text is required\"}");
            return command(srv, request, .{ .kind = .prompt, .sid = sid, .arg = req.body }, 200);
        }
        if (post and eql(u8, sub, "cancel")) return command(srv, request, .{ .kind = .cancel, .sid = sid }, 202);
        if (post and eql(u8, sub, "rewind")) {
            const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
            if (json.str(v, "event_id").len == 0) return respondJson(request, 400, "{\"error\":\"event_id is required\"}");
            return command(srv, request, .{ .kind = .rewind, .sid = sid, .arg = req.body }, 200);
        }
    }
    if (post and eql(u8, first, "checkpoint") and sid.len == 0) return command(srv, request, .{ .kind = .import, .arg = req.body }, 201);
    if (post and eql(u8, first, "permission") and sid.len > 0) {
        const v = json.parseOrNull(a, req.body) orelse json.emptyObject();
        const decision = json.str(v, "decision");
        if (!eql(u8, decision, "allow") and !eql(u8, decision, "always") and !eql(u8, decision, "reject")) {
            return respondJson(request, 400, "{\"error\":\"decision must be allow|always|reject\"}");
        }
        srv.perm_mu.lockUncancelable(srv.io);
        const kv = srv.perms.fetchRemove(sid);
        srv.perm_mu.unlock(srv.io);
        const e = kv orelse return respondJson(request, 404, "{\"error\":\"no such permission request (answered, expired or cancelled)\"}");
        srv.gpa.free(e.key);
        srv.k.answer(e.value, if (eql(u8, decision, "allow")) .yes else if (eql(u8, decision, "always")) .always else .no);
        return respondJson(request, 200, "{\"ok\":true}");
    }
    respondJson(request, 404, "{\"error\":\"not found\"}");
}

/// Runs `cmd` on the main thread and sends its result; a 200 becomes `ok_status`.
fn command(srv: *Server, request: *http.Server.Request, cmd_in: Cmd, ok_status: u16) void {
    var cmd = cmd_in;
    submit(srv, &cmd);
    defer srv.gpa.free(cmd.result);
    respondJson(request, if (cmd.status == 200) ok_status else cmd.status, cmd.result);
}

const ReadRoute = fn (s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) anyerror!void;

/// Runs a read-only route on its own SQLite connection.
fn withStore(srv: *Server, a: Allocator, request: *http.Server.Request, sid: []const u8, comptime f: ReadRoute) void {
    var msg: [256]u8 = @splat(0);
    var s = Store.open(srv.io, srv.k.cfg.db_path, &msg) catch {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(std.mem.sliceTo(&msg, 0))}) catch return;
        return respondJson(request, 500, body);
    };
    defer s.close();
    f(&s, a, request, sid) catch |e| {
        const body = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(@errorName(e))}) catch return;
        respondJson(request, 500, body);
    };
}

fn listSessions(s: *Store, a: Allocator, request: *http.Server.Request, _: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("{\"sessions\":[");
    for (try s.listSessions(a, 100), 0..) |info, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"events\":{d},\"created_ns\":{d}}}", .{
            json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head), info.n_events, info.created_ns,
        });
    }
    try w.writeAll("]}");
    respondJson(request, 200, aw.written());
}

fn showSession(s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) !void {
    const info = (try s.getSession(a, sid)) orelse return respondJson(request, 404, "{\"error\":\"no such session\"}");
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"path\":[", .{
        json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head),
    });
    for (try s.path(a, info.head), 0..) |ev, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":{f},\"kind\":{f},\"ts_ns\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"tainted\":{},\"payload\":{s}}}", .{
            json.fmtString(ev.id), json.fmtString(ev.kind), ev.ts_ns, ev.tokens_in, ev.tokens_out, ev.tainted, ev.payload,
        });
    }
    try w.writeAll("]}");
    respondJson(request, 200, aw.written());
}

fn showTree(s: *Store, a: Allocator, request: *http.Server.Request, sid: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(a);
    checkpoint.renderStoreTree(s, a, sid, &aw.writer) catch |e| switch (e) {
        error.NoSession => return respond(request, 404, "text/plain", "no such session"),
        else => |x| return x,
    };
    respond(request, 200, "text/plain; charset=utf-8", aw.written());
}

// ---- SSE fan-out ------------------------------------------------------------------

/// One /events subscriber. The kernel sink (main thread) queues formatted
/// events; the connection job writes them out.
const Subscriber = struct {
    gpa: Allocator,
    io: Io,
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    /// Session id prefix ("" = every session).
    filter: []const u8,

    fn sink(sub: *Subscriber, u: Kernel.Update) void {
        // a session filter also matches its sub-agents' sessions
        if (sub.filter.len > 0 and u.session_id.len > 0 and !std.mem.startsWith(u8, u.session_id, sub.filter) and
            !(u.root_session_id.len > 0 and std.mem.startsWith(u8, u.root_session_id, sub.filter))) return;
        const kind = u.kind.name();
        const msg = std.fmt.allocPrint(sub.gpa, "event: {s}\ndata: {{\"session_id\":{f},\"text\":{f},\"tool_id\":{f},\"tool_name\":{f},\"is_error\":{},\"parent_session_id\":{f},\"parent_tool_id\":{f},\"root_session_id\":{f},\"agent\":{f},\"depth\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"raw\":{f}}}\n\n", .{
            kind,                                json.fmtString(u.session_id),     json.fmtString(u.text),            json.fmtString(u.tool_id), json.fmtString(u.tool_name), u.is_error,
            json.fmtString(u.parent_session_id), json.fmtString(u.parent_tool_id), json.fmtString(u.root_session_id), json.fmtString(u.agent),   u.depth,                     u.tokens_in,
            u.tokens_out,                        u.cost_usd,                       json.fmtString(u.raw),
        }) catch return;
        sub.mu.lockUncancelable(sub.io);
        sub.queue.append(sub.gpa, msg) catch sub.gpa.free(msg);
        sub.mu.unlock(sub.io);
        sub.cond.signal(sub.io);
    }
};

fn events(srv: *Server, request: *http.Server.Request, filter: []const u8) void {
    const io = srv.io;
    var bw = request.respondStreaming(&.{}, .{ .respond_options = .{
        .transfer_encoding = .none,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } }) catch return;
    bw.writer.writeAll(": oi event stream\n\n") catch return;
    bw.flush() catch return;

    var sub: Subscriber = .{ .gpa = srv.gpa, .io = io, .filter = filter };
    const id = srv.k.subscribe(.init(&sub, Subscriber.sink));
    defer {
        srv.k.unsubscribe(id);
        for (sub.queue.items) |m| srv.gpa.free(m);
        sub.queue.deinit(srv.gpa);
    }
    var batch: std.ArrayList([]u8) = .empty;
    defer batch.deinit(srv.gpa);
    var last = util.monoMs(io);
    while (true) {
        sub.mu.lockUncancelable(io);
        if (sub.queue.items.len == 0) {
            sub.cond.waitTimeout(io, &sub.mu, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch |e| switch (e) {
                error.Canceled => {
                    sub.mu.unlock(io);
                    return;
                },
                else => {},
            };
        }
        std.mem.swap(std.ArrayList([]u8), &batch, &sub.queue);
        sub.mu.unlock(io);
        var failed = false;
        for (batch.items) |m| {
            if (!failed) bw.writer.writeAll(m) catch {
                failed = true;
            };
            srv.gpa.free(m);
        }
        const n = batch.items.len;
        batch.clearRetainingCapacity();
        if (failed) return;
        if (n > 0) {
            bw.flush() catch return;
            last = util.monoMs(io);
        } else if (util.monoMs(io) - last > 15 * std.time.ms_per_s) {
            bw.writer.writeAll(": keepalive\n\n") catch return;
            bw.flush() catch return;
            last = util.monoMs(io);
        }
    }
}

/// Permission requests go out on the SSE stream as `permission` events
/// carrying a permission id; any authenticated client answers with
/// POST /permission/{id}. Other turns keep running meanwhile.
fn ask(srv: *Server, k: *Kernel, q: Kernel.Ask) void {
    var pid_buf: [16]u8 = undefined;
    const perm_id = std.fmt.bufPrint(&pid_buf, "p{d}", .{q.id}) catch unreachable;
    const key = srv.gpa.dupe(u8, perm_id) catch return k.answer(q.id, .no);
    srv.perm_mu.lockUncancelable(srv.io);
    srv.perms.put(srv.gpa, key, q.id) catch {
        srv.perm_mu.unlock(srv.io);
        srv.gpa.free(key);
        return k.answer(q.id, .no);
    };
    srv.perm_mu.unlock(srv.io);
    var text_buf: [1024]u8 = undefined;
    const label = if (q.label.len > 0) (std.fmt.allocPrint(srv.gpa, "[{s}] ", .{q.label}) catch "") else "";
    defer if (label.len > 0) srv.gpa.free(label);
    const text = std.fmt.bufPrint(&text_buf, "permission {s}: {s}{s} (POST /permission/{s} {{\"decision\":\"allow|always|reject\"}})", .{ perm_id, label, util.cutUtf8(q.summary, 800), perm_id }) catch q.summary;
    // details for clients that render approvals: the diff, the rules "always" saves
    var raw_arena: std.heap.ArenaAllocator = .init(srv.gpa);
    defer raw_arena.deinit();
    const ra = raw_arena.allocator();
    const raw = json.stringify(ra, json.object(ra, .{ .permission_id = perm_id, .command = q.command, .diff = q.diff, .rules = json.from(ra, q.rules) catch json.emptyArray(ra) }) catch json.emptyObject()) catch "";
    k.emit(.{ .kind = .notice, .session_id = q.session_id, .parent_session_id = q.parent_session_id, .agent = q.agent, .tool_name = q.tool, .tool_id = perm_id, .text = text, .raw = raw });
}

/// The agent was cancelled before the client answered.
fn dismiss(srv: *Server, id: u32) void {
    var pid_buf: [16]u8 = undefined;
    const perm_id = std.fmt.bufPrint(&pid_buf, "p{d}", .{id}) catch return;
    srv.perm_mu.lockUncancelable(srv.io);
    const kv = srv.perms.fetchRemove(perm_id);
    srv.perm_mu.unlock(srv.io);
    if (kv) |e| srv.gpa.free(e.key);
}

test isLoopbackHost {
    try std.testing.expect(isLoopbackHost("127.0.0.1:4096"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("[::1]:80"));
    try std.testing.expect(!isLoopbackHost("evil.example"));
    try std.testing.expect(!isLoopbackHost("localhost.evil.example:80"));
    try std.testing.expectEqualStrings("abc", queryParam("x=1&token=abc", "token"));
    try std.testing.expectEqualStrings("", queryParam("tokenx=1", "token"));
}

pub const openapi_spec =
    \\{
    \\  "openapi": "3.1.0",
    \\  "info": {"title": "oi agent harness", "version": "0.1.2", "description": "Local daemon driving the oi session engine. All routes except /health require Authorization: Bearer <token>."},
    \\  "servers": [{"url": "http://127.0.0.1:4096"}],
    \\  "components": {
    \\    "securitySchemes": {"bearer": {"type": "http", "scheme": "bearer"}},
    \\    "schemas": {
    \\      "Session": {"type": "object", "properties": {"id": {"type": "string"}, "title": {"type": "string"}, "cwd": {"type": "string"}, "head": {"type": "string"}, "events": {"type": "integer"}, "created_ns": {"type": "integer"}}},
    \\      "Event": {"type": "object", "properties": {"id": {"type": "string"}, "kind": {"type": "string", "enum": ["user", "assistant", "tool_result", "inner_tool_call", "tools_activated", "compaction", "plugin_load", "plugin_reload", "steer", "agent_spawn", "agent_report"]}, "ts_ns": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "tainted": {"type": "boolean"}, "payload": {"type": "object"}}},
    \\      "Child": {"type": "object", "description": "A sub-agent session started by this session", "properties": {"id": {"type": "string"}, "agent": {"type": "string"}, "title": {"type": "string"}, "state": {"type": "string", "enum": ["queued", "running", "done"]}, "events": {"type": "integer"}, "spawn_event": {"type": "string"}}},
    \\      "Update": {"type": "object", "description": "Data of every /events message", "properties": {"session_id": {"type": "string"}, "text": {"type": "string"}, "tool_id": {"type": "string"}, "tool_name": {"type": "string"}, "is_error": {"type": "boolean"}, "parent_session_id": {"type": "string", "description": "set for a sub-agent's session"}, "parent_tool_id": {"type": "string", "description": "the parent's agent tool call"}, "root_session_id": {"type": "string"}, "agent": {"type": "string"}, "depth": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}, "raw": {"type": "string", "description": "JSON details: a tool_call's input; a permission notice's {permission_id, command, diff, rules}"}}},
    \\      "TurnResult": {"type": "object", "properties": {"session_id": {"type": "string"}, "model": {"type": "string"}, "stop_reason": {"type": "string"}, "steps": {"type": "integer"}, "tokens_in": {"type": "integer"}, "tokens_out": {"type": "integer"}, "cost_usd": {"type": "number"}, "error": {"type": ["string", "null"]}}},
    \\      "Error": {"type": "object", "properties": {"error": {"type": "string"}}}
    \\    }
    \\  },
    \\  "security": [{"bearer": []}],
    \\  "paths": {
    \\    "/health": {"get": {"security": [], "summary": "Liveness", "responses": {"200": {"description": "ok"}}}},
    \\    "/session": {
    \\      "get": {"summary": "List sessions", "responses": {"200": {"description": "sessions", "content": {"application/json": {"schema": {"type": "object", "properties": {"sessions": {"type": "array", "items": {"$ref": "#/components/schemas/Session"}}}}}}}}},
    \\      "post": {"summary": "Create a session", "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"cwd": {"type": "string"}}}}}}, "responses": {"201": {"description": "created", "content": {"application/json": {"schema": {"type": "object", "properties": {"id": {"type": "string"}}}}}}}}
    \\    },
    \\    "/session/{id}": {"get": {"summary": "Session with its current branch (root to head)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "session", "content": {"application/json": {"schema": {"allOf": [{"$ref": "#/components/schemas/Session"}, {"type": "object", "properties": {"path": {"type": "array", "items": {"$ref": "#/components/schemas/Event"}}}}]}}}}, "404": {"description": "not found"}}}},
    \\    "/session/{id}/tree": {"get": {"summary": "Event tree (text)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "tree", "content": {"text/plain": {}}}}}},
    \\    "/session/{id}/prompt": {"post": {"summary": "Start a turn (slash commands and @-mentions in the text are expanded). Returns 202 at once (deltas and turn_end stream on /events); with \"wait\": true it answers when the turn ends. Turns on different sessions run concurrently.", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"required": true, "content": {"application/json": {"schema": {"type": "object", "required": ["text"], "properties": {"text": {"type": "string"}, "model": {"type": "string", "description": "provider/model; defaults to the model the session last used"}, "wait": {"type": "boolean", "default": false}, "images": {"type": "array", "description": "images sent with the text (PNG, JPEG, GIF, WebP; at most 5 MB each)", "items": {"type": "object", "required": ["media_type", "data"], "properties": {"media_type": {"type": "string"}, "data": {"type": "string", "description": "base64"}}}}}}}}}, "responses": {"202": {"description": "turn started"}, "200": {"description": "turn finished (wait: true)", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/TurnResult"}}}}, "400": {"description": "missing text, unknown model or invalid image"}, "409": {"description": "a turn is already running on this session"}}}},
    \\    "/session/{id}/cancel": {"post": {"summary": "Cancel this session's running turn and the sub-agents it waits on (background sub-agents keep running)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"202": {"description": "cancelling"}, "409": {"description": "no turn is running"}}}},
    \\    "/session/{id}/children": {"get": {"summary": "The sub-agent sessions this session started", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "children", "content": {"application/json": {"schema": {"type": "object", "properties": {"children": {"type": "array", "items": {"$ref": "#/components/schemas/Child"}}}}}}}}}},
    \\    "/session/{id}/rewind": {"post": {"summary": "Move the head to an earlier event and restore the files oi wrote since", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "required": ["event_id"], "properties": {"event_id": {"type": "string"}, "files": {"type": "boolean", "default": true, "description": "also restore the workspace files"}, "force": {"type": "boolean", "default": false, "description": "overwrite files changed since oi wrote them"}}}}}}, "responses": {"200": {"description": "moved; lists restored, conflicting and failed files"}, "409": {"description": "the session is busy"}}}},
    \\    "/commands": {"get": {"summary": "Slash commands the agent expands: /compact, custom commands, skills", "responses": {"200": {"description": "{commands: [{name, description, argument_hint, source}]}"}}}},
    \\    "/session/{id}/checkpoint": {"get": {"summary": "Export a portable checkpoint (no credentials)", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "responses": {"200": {"description": "checkpoint document"}}}},
    \\    "/checkpoint": {"post": {"summary": "Import a checkpoint", "requestBody": {"content": {"application/json": {}}}, "responses": {"201": {"description": "imported"}}}},
    \\    "/permission/{id}": {"post": {"summary": "Answer a permission request announced on /events", "parameters": [{"name": "id", "in": "path", "required": true, "schema": {"type": "string"}}], "requestBody": {"content": {"application/json": {"schema": {"type": "object", "properties": {"decision": {"type": "string", "enum": ["allow", "always", "reject"]}}}}}}, "responses": {"200": {"description": "recorded"}}}},
    \\    "/events": {"get": {"summary": "Server-Sent Events (data: Update): text, thinking, tool_call, tool_result, notice, error, turn_start, turn_end, agent_start, agent_end, agent_status, title. ?session= also matches that session's sub-agents.", "parameters": [{"name": "session", "in": "query", "schema": {"type": "string"}}], "responses": {"200": {"description": "event stream", "content": {"text/event-stream": {}}}}}},
    \\    "/openapi.json": {"get": {"summary": "This document", "responses": {"200": {"description": "OpenAPI 3.1"}}}}
    \\  }
    \\}
;
