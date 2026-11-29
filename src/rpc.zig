//! `oi rpc`: an Agent Client Protocol (ACP) agent over stdio, JSON-RPC 2.0
//! with newline-delimited messages. A reader job owns stdin so that
//! `session/cancel` and permission replies are seen while a turn runs on
//! the main thread; all writes to stdout are serialised.
//!
//! Methods: initialize, session/new, session/load, session/prompt,
//! session/set_model, session/cancel (notification), plus oi/* extensions
//! (oi/models, oi/sessions, oi/tree, oi/rewind, oi/checkpoint/export,
//! oi/checkpoint/import). Agent -> client: session/update notifications and
//! session/request_permission requests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const agent = @import("agent.zig");
const checkpoint = @import("checkpoint.zig");
const dispatch = @import("dispatch.zig");
const plane = @import("plane/plane.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const version = @import("build_options").version;

pub const protocol_version = 1;

/// JSON-RPC error codes.
const Code = struct {
    const parse_error = -32700;
    const method_not_found = -32601;
    const invalid_params = -32602;
    const internal = -32603;
};

const Rpc = struct {
    k: *Kernel,
    io: Io,
    out_mu: Io.Mutex = .init,
    in_mu: Io.Mutex = .init,
    in_cond: Io.Condition = .init,
    /// Requests and notifications for the main thread (owned by k.gpa).
    inbox: std.ArrayList([]u8) = .empty,
    /// Replies to our own requests (session/request_permission).
    responses: std.ArrayList([]u8) = .empty,
    eof: bool = false,
    next_id: u32 = 0,

    fn deinit(r: *Rpc) void {
        for (r.inbox.items) |l| r.k.gpa.free(l);
        for (r.responses.items) |l| r.k.gpa.free(l);
        r.inbox.deinit(r.k.gpa);
        r.responses.deinit(r.k.gpa);
    }
};

/// Serves ACP on stdin/stdout until stdin closes.
pub fn serve(k: *Kernel) u8 {
    var diag: Kernel.Diagnostic = .{};
    plane.start(k, &diag) catch {
        std.debug.print("oi rpc: {s}\n", .{diag.message()});
        return 1;
    };
    var r: Rpc = .{ .k = k, .io = k.io };
    defer r.deinit();
    const sink_id = k.subscribe(.init(&r, sink));
    defer k.unsubscribe(sink_id);
    k.asker = .init(&r, ask);
    defer k.asker = null;

    var reader = k.io.concurrent(readLoop, .{&r}) catch {
        std.debug.print("oi rpc: cannot start the stdin reader\n", .{});
        return 1;
    };
    defer reader.cancel(k.io);

    while (true) {
        r.in_mu.lockUncancelable(r.io);
        while (r.inbox.items.len == 0 and !r.eof) {
            // Wake up now and then so the plane can run timers between requests.
            r.in_cond.waitTimeout(r.io, &r.in_mu, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
            if (r.inbox.items.len == 0 and !r.eof) {
                r.in_mu.unlock(r.io);
                k.pumpOnce();
                r.in_mu.lockUncancelable(r.io);
            }
        }
        if (r.inbox.items.len == 0) {
            r.in_mu.unlock(r.io);
            return 0;
        }
        const line = r.inbox.orderedRemove(0);
        r.in_mu.unlock(r.io);
        defer k.gpa.free(line);
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        handle(&r, arena.allocator(), line);
    }
}

/// Reader job: splits stdin into lines and routes them. `session/cancel` is
/// applied right here so it takes effect while a turn is running.
fn readLoop(r: *Rpc) void {
    const gpa = r.k.gpa;
    var buf: [64 * 1024]u8 = undefined;
    var fr = Io.File.stdin().readerStreaming(r.io, &buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        const at_end = blk: {
            _ = fr.interface.streamDelimiter(&line.writer, '\n') catch |e| switch (e) {
                error.EndOfStream => break :blk true,
                else => break :blk true,
            };
            fr.interface.toss(1);
            break :blk false;
        };
        const text = util.trimSpace(line.written());
        if (text.len > 0) route(r, text);
        if (at_end) break;
    }
    r.in_mu.lockUncancelable(r.io);
    r.eof = true;
    r.in_mu.unlock(r.io);
    r.in_cond.broadcast(r.io);
}

fn route(r: *Rpc, text: []const u8) void {
    const gpa = r.k.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = json.parseOrNull(arena.allocator(), text);
    const method = if (v) |x| json.str(x, "method") else "";
    if (v != null and std.mem.eql(u8, method, "session/cancel")) {
        r.k.requestCancel();
        return;
    }
    const copy = gpa.dupe(u8, text) catch return;
    r.in_mu.lockUncancelable(r.io);
    // A message without a method but with an id answers one of our requests;
    // anything unparseable goes to the main thread for a parse error.
    const is_response = v != null and method.len == 0 and json.get(v.?, "id") != null;
    const list = if (is_response) &r.responses else &r.inbox;
    list.append(gpa, copy) catch gpa.free(copy);
    r.in_mu.unlock(r.io);
    r.in_cond.broadcast(r.io);
}

// ---- output -----------------------------------------------------------------

fn write(r: *Rpc, msg: []const u8) void {
    r.out_mu.lockUncancelable(r.io);
    defer r.out_mu.unlock(r.io);
    var w = Io.File.stdout().writerStreaming(r.io, &.{});
    var parts = [_][]const u8{ msg, "\n" };
    w.interface.writeVecAll(&parts) catch {};
}

/// Formats one message and writes it as a line.
fn send(r: *Rpc, comptime fmt: []const u8, args: anytype) void {
    var aw: Io.Writer.Allocating = .init(r.k.gpa);
    defer aw.deinit();
    aw.writer.print(fmt, args) catch return;
    write(r, aw.written());
}

const Request = struct {
    r: *Rpc,
    /// null for notifications (no reply is sent).
    id: ?json.Value,

    fn reply(q: Request, comptime fmt: []const u8, args: anytype) void {
        const id = q.id orelse return;
        send(q.r, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":" ++ fmt ++ "}}", .{json.fmtValue(id)} ++ args);
    }

    fn fail(q: Request, code: i32, msg: []const u8) void {
        const id = q.id orelse return;
        send(q.r, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{ json.fmtValue(id), code, json.fmtString(msg) });
    }
};

fn update(r: *Rpc, sid: []const u8, comptime fmt: []const u8, args: anytype) void {
    send(r, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":{f},\"update\":" ++ fmt ++ "}}}}", .{json.fmtString(sid)} ++ args);
}

// ---- dispatch -----------------------------------------------------------------

const Method = enum {
    initialize,
    @"session/new",
    @"session/load",
    @"session/prompt",
    @"session/set_model",
    @"oi/set_model",
    @"oi/models",
    @"oi/sessions",
    @"oi/tree",
    @"oi/rewind",
    @"oi/checkpoint/export",
    @"oi/checkpoint/import",
};

fn handle(r: *Rpc, a: Allocator, line: []const u8) void {
    const v = json.parseOrNull(a, line) orelse {
        write(r, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}");
        return;
    };
    const q: Request = .{ .r = r, .id = json.get(v, "id") };
    const name = json.str(v, "method");
    const params = json.get(v, "params") orelse json.emptyObject();
    const method = std.meta.stringToEnum(Method, name) orelse {
        const msg = std.fmt.allocPrint(a, "method not found: {s}", .{name}) catch "method not found";
        return q.fail(Code.method_not_found, msg);
    };
    handleMethod(r, a, q, method, params) catch q.fail(Code.internal, "out of memory");
}

fn handleMethod(r: *Rpc, a: Allocator, q: Request, method: Method, params: json.Value) Allocator.Error!void {
    const k = r.k;
    switch (method) {
        .initialize => q.reply(
            "{{\"protocolVersion\":{d},\"agentCapabilities\":{{\"loadSession\":true,\"promptCapabilities\":{{\"image\":false,\"audio\":false,\"embeddedContext\":true}},\"mcpCapabilities\":{{\"http\":false,\"sse\":false}}}},\"authMethods\":[],\"agentInfo\":{{\"name\":\"oi\",\"version\":{f}}}}}",
            .{ protocol_version, json.fmtString(version) },
        ),
        .@"session/new" => {
            const sid = k.store.createSession(a, json.strOr(params, "cwd", k.cfg.cwd), null) catch return q.fail(Code.internal, k.store.errmsg());
            q.reply("{{\"sessionId\":{f}}}", .{json.fmtString(sid)});
        },
        .@"session/load" => {
            const info = (k.store.getSession(a, json.str(params, "sessionId")) catch null) orelse return q.fail(Code.invalid_params, "unknown sessionId");
            try replayHistory(r, a, info);
            // a loaded session continues on its last model (session/set_model overrides)
            const m = k.sessionLastModel(a, info.id);
            if (m.len > 0 and !std.mem.eql(u8, m, k.cfg.model)) {
                var d: Kernel.Diagnostic = .{};
                k.setModel(m, &d) catch {};
            }
            q.reply("null", .{});
        },
        .@"session/prompt" => {
            const info = (k.store.getSession(a, json.str(params, "sessionId")) catch null) orelse return q.fail(Code.invalid_params, "unknown sessionId");
            const text = try promptText(a, params);
            const res = agent.prompt(k, a, info.id, text);
            if (res.err.len > 0 and std.mem.eql(u8, res.stop_reason, "error")) return q.fail(Code.internal, res.err);
            q.reply("{{\"stopReason\":\"{s}\"}}", .{stopReason(res.stop_reason)});
        },
        .@"session/set_model", .@"oi/set_model" => {
            const model = json.strOr(params, "modelId", json.str(params, "model"));
            var d: Kernel.Diagnostic = .{};
            k.setModel(model, &d) catch return q.fail(Code.invalid_params, d.message());
            q.reply("{{\"modelId\":{f}}}", .{json.fmtString(k.cfg.model)});
        },
        .@"oi/models" => {
            var aw: Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            w.print("{{\"current\":{f},\"models\":[", .{json.fmtString(k.cfg.model)}) catch return error.OutOfMemory;
            var n: usize = 0;
            for (k.catalog.providers.values()) |p| {
                for (p.models.values()) |m| {
                    if (m.api == .unsupported) continue;
                    if (n > 0) w.writeByte(',') catch return error.OutOfMemory;
                    w.print("{{\"modelId\":{f},\"name\":{f},\"api\":\"{s}\",\"context\":{d}}}", .{
                        json.fmtString(try m.ref(a)), json.fmtString(m.name), m.api.name(), m.context_window,
                    }) catch return error.OutOfMemory;
                    n += 1;
                }
            }
            w.writeAll("]}") catch return error.OutOfMemory;
            q.reply("{s}", .{aw.written()});
        },
        .@"oi/sessions" => {
            var aw: Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            w.writeAll("{\"sessions\":[") catch return error.OutOfMemory;
            const list = k.store.listSessions(a, 50) catch return q.fail(Code.internal, k.store.errmsg());
            for (list, 0..) |s, i| {
                if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
                w.print("{{\"sessionId\":{f},\"title\":{f},\"cwd\":{f},\"events\":{d}}}", .{
                    json.fmtString(s.id), json.fmtString(s.title), json.fmtString(s.cwd), s.n_events,
                }) catch return error.OutOfMemory;
            }
            w.writeAll("]}") catch return error.OutOfMemory;
            q.reply("{s}", .{aw.written()});
        },
        .@"oi/tree" => {
            var aw: Io.Writer.Allocating = .init(a);
            checkpoint.renderTree(k, a, json.str(params, "sessionId"), &aw.writer) catch |e| return q.fail(Code.invalid_params, errorText(e));
            q.reply("{{\"tree\":{f}}}", .{json.fmtString(aw.written())});
        },
        .@"oi/rewind" => {
            const ev = (k.store.getEvent(a, json.str(params, "eventId")) catch null) orelse return q.fail(Code.invalid_params, "unknown eventId");
            k.store.setHead(ev.session_id, ev.id) catch return q.fail(Code.internal, k.store.errmsg());
            q.reply("{{\"sessionId\":{f},\"head\":{f}}}", .{ json.fmtString(ev.session_id), json.fmtString(ev.id) });
        },
        .@"oi/checkpoint/export" => {
            const data = checkpoint.exportSession(k, a, json.str(params, "sessionId")) catch |e| return q.fail(Code.invalid_params, errorText(e));
            q.reply("{s}", .{util.trimSpace(data)});
        },
        .@"oi/checkpoint/import" => {
            const doc = try json.stringify(a, json.get(params, "checkpoint") orelse .null);
            const sid = checkpoint.importSession(k, a, doc, json.str(params, "cwd")) catch |e| return q.fail(Code.invalid_params, errorText(e));
            q.reply("{{\"sessionId\":{f}}}", .{json.fmtString(sid)});
        },
    }
}

/// Flattens ACP prompt content blocks into one user message.
fn promptText(a: Allocator, params: json.Value) Allocator.Error![]const u8 {
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    for (json.arr(params, "prompt")) |blk| {
        const t = json.str(blk, "type");
        if (std.mem.eql(u8, t, "text")) {
            if (aw.written().len > 0) w.writeAll("\n\n") catch return error.OutOfMemory;
            w.writeAll(json.str(blk, "text")) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, t, "resource")) {
            const res = json.get(blk, "resource") orelse json.emptyObject();
            w.print("\n\n<resource uri={f}>\n{s}\n</resource>", .{ json.fmtString(json.str(res, "uri")), json.str(res, "text") }) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, t, "resource_link")) {
            w.print("\n\n(see {s})", .{json.str(blk, "uri")}) catch return error.OutOfMemory;
        }
    }
    return aw.written();
}

fn errorText(e: anyerror) []const u8 {
    return switch (e) {
        error.NoSession, error.NotFound => "no such session",
        error.NotACheckpoint => "not an oi checkpoint",
        error.NoSessionId => "checkpoint has no session id",
        error.SessionExists => "that session already exists in this store",
        error.OutOfMemory => "out of memory",
        else => @errorName(e),
    };
}

/// Maps a kernel stop reason onto ACP's StopReason.
pub fn stopReason(s: []const u8) []const u8 {
    const passthrough = [_][]const u8{ "end_turn", "max_tokens", "refusal", "cancelled" };
    for (passthrough) |p| if (std.mem.eql(u8, s, p)) return p;
    if (std.mem.eql(u8, s, "max_steps")) return "max_turn_requests";
    return "end_turn";
}

/// ACP ToolKind for a tool name.
pub fn toolKind(name: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, name, "read")) return "read";
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return "edit";
    if (eql(u8, name, "bash") or eql(u8, name, "codemode")) return "execute";
    if (eql(u8, name, "tool_search")) return "search";
    return "other";
}

/// Streams a session's current branch to the client as session/update
/// notifications (ACP session/load semantics).
fn replayHistory(r: *Rpc, a: Allocator, info: Store.SessionInfo) Allocator.Error!void {
    const events = r.k.store.path(a, info.head) catch return;
    for (events) |ev| {
        const v = json.parseOrNull(a, ev.payload) orelse continue;
        if (std.mem.eql(u8, ev.kind, "user")) {
            update(r, info.id, "{{\"sessionUpdate\":\"user_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}", .{json.fmtString(json.str(v, "text"))});
        } else if (std.mem.eql(u8, ev.kind, "assistant")) {
            for (json.arr(v, "content")) |blk| {
                const t = json.str(blk, "type");
                if (std.mem.eql(u8, t, "text")) {
                    update(r, info.id, "{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}", .{json.fmtString(json.str(blk, "text"))});
                } else if (std.mem.eql(u8, t, "tool_use")) {
                    const input = json.get(blk, "input") orelse json.emptyObject();
                    const name = json.str(blk, "name");
                    const title = try std.fmt.allocPrint(a, "{s} {s}", .{ name, dispatch.preview(a, name, input) });
                    update(r, info.id, "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":{f},\"title\":{f},\"kind\":\"{s}\",\"status\":\"pending\",\"rawInput\":{f}}}", .{
                        json.fmtString(json.str(blk, "id")), json.fmtString(title), toolKind(name), json.fmtValue(input),
                    });
                }
            }
        } else if (std.mem.eql(u8, ev.kind, "tool_result")) {
            update(r, info.id, "{{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":{f},\"status\":\"{s}\",\"content\":[{{\"type\":\"content\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}]}}", .{
                json.fmtString(json.str(v, "tool_use_id")), if (json.boolean(v, "is_error")) "failed" else "completed", json.fmtString(json.str(v, "content")),
            });
        }
    }
}

/// Kernel sink: live updates become session/update notifications.
fn sink(r: *Rpc, u: Kernel.Update) void {
    const sid = if (u.session_id.len > 0) u.session_id else r.k.current_sid;
    switch (u.kind) {
        .text => update(r, sid, "{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}", .{json.fmtString(u.text)}),
        .thinking => update(r, sid, "{{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}", .{json.fmtString(u.text)}),
        .tool_call => {
            if (u.tool_id.len == 0) return; // inner Codemode/plugin calls are not top-level tool calls
            var buf: [512]u8 = undefined;
            const title = std.fmt.bufPrint(&buf, "{s} {s}", .{ u.tool_name, util.firstLine(u.text, 120) }) catch u.tool_name;
            update(r, sid, "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":{f},\"title\":{f},\"kind\":\"{s}\",\"status\":\"in_progress\"}}", .{
                json.fmtString(u.tool_id), json.fmtString(title), toolKind(u.tool_name),
            });
        },
        .tool_result => {
            if (u.tool_id.len == 0) return;
            update(r, sid, "{{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":{f},\"status\":\"{s}\",\"content\":[{{\"type\":\"content\",\"content\":{{\"type\":\"text\",\"text\":{f}}}}}]}}", .{
                json.fmtString(u.tool_id), if (u.is_error) "failed" else "completed", json.fmtString(u.text),
            });
        },
        .notice, .@"error" => std.debug.print("oi: {s}\n", .{u.text}),
        .turn_end => {},
    }
}

/// session/request_permission round trip. Blocks the main thread; the
/// reader job keeps collecting messages meanwhile.
fn ask(r: *Rpc, sid: []const u8, tool: []const u8, summary: []const u8) Kernel.AskAnswer {
    r.next_id += 1;
    const id = r.next_id;
    var always_buf: [256]u8 = undefined;
    const always = std.fmt.bufPrint(&always_buf, "Always allow {s}", .{tool}) catch "Always allow";
    send(r, "{{\"jsonrpc\":\"2.0\",\"id\":\"oi-{d}\",\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":{f},\"toolCall\":{{\"toolCallId\":\"perm-{d}\",\"title\":{f},\"kind\":\"{s}\",\"status\":\"pending\"}},\"options\":[{{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"}},{{\"optionId\":\"always\",\"name\":{f},\"kind\":\"allow_always\"}},{{\"optionId\":\"reject\",\"name\":\"Reject\",\"kind\":\"reject_once\"}}]}}}}", .{
        id, json.fmtString(sid), id, json.fmtString(summary), toolKind(tool), json.fmtString(always),
    });
    var want_buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "oi-{d}", .{id}) catch unreachable;
    const deadline = util.monoMs(r.io) + 10 * std.time.ms_per_min;
    var arena: std.heap.ArenaAllocator = .init(r.k.gpa);
    defer arena.deinit();
    r.in_mu.lockUncancelable(r.io);
    defer r.in_mu.unlock(r.io);
    while (true) {
        for (r.responses.items, 0..) |line, i| {
            const v = json.parseOrNull(arena.allocator(), line) orelse continue;
            if (!std.mem.eql(u8, json.str(v, "id"), want)) continue;
            r.k.gpa.free(r.responses.orderedRemove(i));
            const outcome = json.get(json.get(v, "result") orelse .null, "outcome") orelse .null;
            if (!std.mem.eql(u8, json.str(outcome, "outcome"), "selected")) return .no;
            const opt = json.str(outcome, "optionId");
            if (std.mem.eql(u8, opt, "allow")) return .yes;
            if (std.mem.eql(u8, opt, "always")) return .always;
            return .no;
        }
        if (r.eof or r.k.cancelled() or util.monoMs(r.io) > deadline) return .no;
        r.in_cond.waitTimeout(r.io, &r.in_mu, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
    }
}

test stopReason {
    try std.testing.expectEqualStrings("max_turn_requests", stopReason("max_steps"));
    try std.testing.expectEqualStrings("end_turn", stopReason("stop_sequence"));
    try std.testing.expectEqualStrings("cancelled", stopReason("cancelled"));
    try std.testing.expectEqualStrings("execute", toolKind("codemode"));
    try std.testing.expectEqualStrings("other", toolKind("mcp__x"));
}
