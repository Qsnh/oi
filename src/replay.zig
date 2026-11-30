//! `oi replay`: open-loop re-execution of a recorded session against
//! different plugin sets. Model turns come from the recording (in order) and
//! loop tool calls are answered with their recorded results, so nothing
//! touches the network or the filesystem. What varies is everything the
//! harness controls: system prompt sections, before_model transforms,
//! before_tool policy, compaction. Each variant runs in an in-memory store.
//!
//! Sub-agents: by default a recorded `agent` call is answered with its
//! recorded report (and recorded background reports arrive where they did).
//! With `--deep` the variant runs each sub-agent's loop too, fed from that
//! child's own recorded session, so plugin policy is compared inside
//! children as well.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const llm = @import("llm.zig");
const dispatch = @import("dispatch.zig");
const Kernel = @import("Kernel.zig");
const Store = @import("Store.zig");
const agent = @import("agent.zig");
const plane = @import("plane/plane.zig");

/// One recorded session's model turns and tool results.
pub const Track = struct {
    /// Recorded assistant payloads, in order (owned by `arena`).
    assistants: []const json.Value = &.{},
    /// tool_use_id -> recorded tool_result payload JSON.
    results: std.array_hash_map.String([]const u8) = .empty,
    next: usize = 0,
    /// Recorded background reports: payload + how many model calls came
    /// before them on the branch (shallow replay re-delivers them there).
    reports: []const Report = &.{},
    delivered: usize = 0,
};

pub const Report = struct { after_calls: usize, payload: []const u8 };

pub const State = struct {
    /// The root session's recording.
    root: Track = .{},
    /// --deep: run sub-agents, each from its recorded child session.
    deep: bool = false,
    /// --deep: recorded child session per `agent` tool_use id.
    child_of_call: std.array_hash_map.String([]const u8) = .empty,
    /// --deep: recorded tracks by recorded child session id.
    recorded: std.array_hash_map.String(*Track) = .empty,
    /// --deep: variant session id -> the track that feeds it.
    bound: std.array_hash_map.String(*Track) = .empty,
    // metrics
    calls: usize = 0,
    req_bytes: usize = 0,
    max_bytes: usize = 0,
    system_bytes: usize = 0,
    blocked: usize = 0,
    compactions: usize = 0,
    /// Per model call: hash of the messages sent.
    hashes: std.ArrayList([]const u8) = .empty,
    arena: Allocator,
};

/// The recording that answers a session of the variant.
fn trackFor(st: *State, sid: []const u8) *Track {
    return st.bound.get(sid) orelse &st.root;
}

/// --deep: a variant sub-agent session starts; feed it from the recorded
/// child that answered the same tool call. False when there is none.
pub fn bindChild(k: *Kernel, call_id: []const u8, child_sid: []const u8) bool {
    const st = k.replay orelse return false;
    const rec = st.child_of_call.get(call_id) orelse return false;
    const t = st.recorded.get(rec) orelse return false;
    st.bound.put(st.arena, st.arena.dupe(u8, child_sid) catch return false, t) catch return false;
    return true;
}

/// Shallow replay: recorded background reports for `sid` that were
/// delivered by now (as many model calls made as before them).
pub fn dueReports(k: *Kernel, sid: []const u8) []const Report {
    const st = k.replay orelse return &.{};
    if (st.deep) return &.{};
    const t = trackFor(st, sid);
    var n = t.delivered;
    while (n < t.reports.len and t.reports[n].after_calls <= t.next) n += 1;
    defer t.delivered = n;
    return t.reports[t.delivered..n];
}

/// The model side of a replay: the next recorded assistant turn.
pub fn complete(k: *Kernel, a: Allocator, req: llm.Request) llm.Result {
    const st = k.replay.?;
    const tr = trackFor(st, req.session_id);
    var res: llm.Result = .{};
    var m = k.model;
    if (m.api == .unsupported) m.api = .anthropic_messages;
    const body = (llm.buildRequest(a, k, m, .{ .value = "replay" }, req) catch return .{ .err = "out of memory" }).body;
    res.request_bytes = body.len;
    if (req.purpose == .plugin) {
        // plugin model calls are not recorded: the variant gets a stand-in
        res.content = json.emptyArray(a);
        json.push(&res.content, llm.textBlock(a, "[replay: plugin model call]") catch return .{ .err = "out of memory" }) catch {};
        res.stop_reason = "end_turn";
        return res;
    }
    if (req.purpose == .compaction) {
        st.compactions += 1;
        res.content = json.emptyArray(a);
        json.push(&res.content, llm.textBlock(a, "[replay: synthetic compaction summary]") catch return .{ .err = "out of memory" }) catch {};
        res.stop_reason = "end_turn";
        return res;
    }
    st.calls += 1;
    st.req_bytes += body.len;
    st.max_bytes = @max(st.max_bytes, body.len);
    st.system_bytes = @max(st.system_bytes, req.system.len);
    const msgs = json.stringify(a, req.messages) catch "";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(msgs, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    st.hashes.append(st.arena, st.arena.dupe(u8, &hex) catch "") catch {};
    if (tr.next >= tr.assistants.len) {
        res.err = "replay: the variant made more model calls than were recorded";
        return res;
    }
    const v = tr.assistants[tr.next];
    tr.next += 1;
    res.content = json.get(v, "content") orelse json.emptyArray(a);
    res.stop_reason = json.str(v, "stop_reason");
    res.model = json.str(v, "model");
    res.tokens_in = util.approxTokens(body.len);
    return res;
}

/// The tool side of a replay: recorded results only.
pub fn tool(k: *Kernel, a: Allocator, dc: dispatch.Ctx, name: []const u8, deny_reason: []const u8) Kernel.Result {
    _ = name;
    const st = k.replay.?;
    if (deny_reason.len > 0) {
        st.blocked += 1;
        return .failure(std.fmt.allocPrint(a, "permission denied: {s}", .{deny_reason}) catch "permission denied");
    }
    if (dc.origin != .loop) return .failure("replay: inner tool calls are not re-executed");
    const payload = trackFor(st, dc.scope.sid).results.get(dc.call_id) orelse return .failure("replay: no recorded result for this call");
    const v = json.parseOrNull(a, payload) orelse return .failure("replay: unreadable recorded result");
    return .{ .ok = !json.boolean(v, "is_error"), .text = json.str(v, "content") };
}

/// The outcome of one variant.
const Variant = struct {
    label: []const u8,
    state: *State,
    err: []const u8 = "",
    turns: usize = 0,
};

/// `oi replay <session> [--plugin a.js ...] [--vs b.js ...]`: re-runs the
/// session's current branch once per plugin set and prints a comparison.
/// `--plugin` files may also arrive through `k.cfg.plugin_files` (the main
/// argument parser takes them).
pub fn main(k: *Kernel, a: Allocator, sid: []const u8, plugins_a: []const []const u8, plugins_b: []const []const u8, has_vs: bool, deep: bool) u8 {
    const info = (k.store.getSession(a, sid) catch null) orelse {
        std.debug.print("oi replay: no such session\n", .{});
        return 1;
    };
    const path = k.store.path(a, info.head) catch {
        std.debug.print("oi replay: {s}\n", .{k.store.errmsg()});
        return 1;
    };
    var n_users: usize = 0;
    var n_assist: usize = 0;
    var recorded_in: i64 = 0;
    for (path) |ev| {
        if (std.mem.eql(u8, ev.kind, "user")) n_users += 1;
        if (std.mem.eql(u8, ev.kind, "assistant")) {
            n_assist += 1;
            recorded_in += ev.tokens_in;
        }
    }
    if (n_users == 0) {
        std.debug.print("oi replay: the session has no user turns on its current branch\n", .{});
        return 1;
    }

    var buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(k.io, &buf);
    const w = &fw.interface;
    const status = report(k, a, w, info.id, path, .{
        .plugins_a = if (plugins_a.len > 0) plugins_a else k.cfg.plugin_files.items,
        .plugins_b = plugins_b,
        .has_vs = has_vs,
        .n_users = n_users,
        .n_assist = n_assist,
        .recorded_in = recorded_in,
        .deep = deep,
    }) catch |e| {
        w.flush() catch {};
        std.debug.print("oi replay: {s}\n", .{@errorName(e)});
        return 1;
    };
    w.flush() catch {};
    return status;
}

const ReportOptions = struct {
    plugins_a: []const []const u8,
    plugins_b: []const []const u8,
    has_vs: bool,
    n_users: usize,
    n_assist: usize,
    recorded_in: i64,
    deep: bool,
};

/// Runs the variants and prints the comparison; 1 when a variant failed.
fn report(k: *Kernel, a: Allocator, w: *Io.Writer, sid: []const u8, path: []const Store.Event, o: ReportOptions) !u8 {
    try w.print("replaying {s}: {d} user turn{s}, {d} model calls on the recorded branch\n", .{ sid, o.n_users, if (o.n_users == 1) "" else "s", o.n_assist });
    try w.flush();

    var results: std.ArrayList(Variant) = .empty;
    const label_a = if (o.plugins_a.len == 0 and !o.has_vs) "configured plugins" else try labelFor(a, o.plugins_a);
    if (o.deep) {
        const n = if (k.store.descendants(a, sid)) |d| d.len else |_| 0;
        try w.print("deep: sub-agents re-run from their {d} recorded session{s}\n", .{ n, if (n == 1) "" else "s" });
    }
    try results.append(a, try runVariant(k, a, sid, path, o.plugins_a, label_a, o.deep));
    if (o.has_vs) try results.append(a, try runVariant(k, a, sid, path, o.plugins_b, try labelFor(a, o.plugins_b), o.deep));

    try w.writeAll("\n");
    try pad(w, "", 26);
    for (results.items) |r| {
        try w.writeAll("  ");
        try pad(w, util.firstLine(r.label, 24), 24);
    }
    try w.writeAll("\n");
    const Metric = enum { calls, context, largest, system, blocked, compactions, status };
    const rows = [_]struct { []const u8, Metric }{
        .{ "model calls", .calls },
        .{ "context sent (≈tokens)", .context },
        .{ "largest request (≈tok)", .largest },
        .{ "system prompt (≈tokens)", .system },
        .{ "tool calls blocked", .blocked },
        .{ "compactions", .compactions },
        .{ "status", .status },
    };
    for (rows) |row| {
        try pad(w, row[0], 26);
        for (results.items) |r| {
            const st = r.state;
            var cell_buf: [32]u8 = undefined;
            const cell = switch (row[1]) {
                .calls => try std.fmt.bufPrint(&cell_buf, "{d}", .{st.calls}),
                .context => try std.fmt.bufPrint(&cell_buf, "{d}", .{util.approxTokens(st.req_bytes)}),
                .largest => try std.fmt.bufPrint(&cell_buf, "{d}", .{util.approxTokens(st.max_bytes)}),
                .system => try std.fmt.bufPrint(&cell_buf, "{d}", .{util.approxTokens(st.system_bytes)}),
                .blocked => try std.fmt.bufPrint(&cell_buf, "{d}", .{st.blocked}),
                .compactions => try std.fmt.bufPrint(&cell_buf, "{d}", .{st.compactions}),
                .status => if (r.err.len == 0) "ok" else util.firstLine(r.err, 24),
            };
            try w.writeAll("  ");
            try pad(w, cell, 24);
        }
        try w.writeAll("\n");
    }
    if (o.recorded_in > 0) {
        try pad(w, "recorded input tokens", 26);
        try w.print("  {d} (from usage on the recorded branch)\n", .{o.recorded_in});
    }
    if (o.has_vs) {
        if (firstDivergence(results.items[0].state.hashes.items, results.items[1].state.hashes.items)) |div| {
            try w.print("\nfirst divergence: model call #{d} (the two variants sent different context from there on)\n", .{div + 1});
        } else {
            try w.writeAll("\ncontexts identical at every model call\n");
        }
    }
    var status: u8 = 0;
    for (results.items) |r| {
        if (r.err.len == 0) continue;
        status = 1;
        // the table cell is cut short; show the whole message
        if (!std.mem.eql(u8, util.firstLine(r.err, 24), r.err)) std.debug.print("{s}: {s}\n", .{ r.label, r.err });
    }
    return status;
}

/// Index of the first model call whose context differs (or where one
/// variant stopped calling the model), null when identical.
pub fn firstDivergence(ha: []const []const u8, hb: []const []const u8) ?usize {
    const n = @min(ha.len, hb.len);
    for (0..n) |i| if (!std.mem.eql(u8, ha[i], hb[i])) return i;
    return if (ha.len != hb.len) n else null;
}

/// Left-aligns `s` in `width` columns (counting code points, not bytes).
fn pad(w: *Io.Writer, s: []const u8, width: usize) Io.Writer.Error!void {
    try w.writeAll(s);
    const cols = std.unicode.utf8CountCodepoints(s) catch s.len;
    if (cols < width) try w.splatByteAll(' ', width - cols);
}

fn labelFor(a: Allocator, files: []const []const u8) Allocator.Error![]const u8 {
    if (files.len == 0) return "no plugins";
    var names: std.ArrayList([]const u8) = .empty;
    for (files) |f| try names.append(a, util.basename(f));
    return std.mem.join(a, "+", names.items);
}

/// Replays the recorded branch in a fresh in-memory kernel that loads
/// exactly `plugins` (plus the user's plugin directories unless disabled).
/// A recorded session's branch as a Track (in `a`).
fn trackOf(a: Allocator, path: []const Store.Event, sid: []const u8) Allocator.Error!Track {
    var t: Track = .{};
    var assistants: std.ArrayList(json.Value) = .empty;
    var reports: std.ArrayList(Report) = .empty;
    for (path) |ev| {
        // a fork's inherited history is the parent's, not this session's
        if (!std.mem.eql(u8, ev.session_id, sid)) continue;
        if (std.mem.eql(u8, ev.kind, "assistant")) {
            try assistants.append(a, json.parseOrNull(a, ev.payload) orelse json.emptyObject());
        } else if (std.mem.eql(u8, ev.kind, "tool_result")) {
            const p = json.parseOrNull(a, ev.payload) orelse continue;
            try t.results.put(a, json.str(p, "tool_use_id"), ev.payload);
        } else if (std.mem.eql(u8, ev.kind, "agent_report")) {
            try reports.append(a, .{ .after_calls = assistants.items.len, .payload = ev.payload });
        }
    }
    t.assistants = assistants.items;
    t.reports = reports.items;
    return t;
}

fn runVariant(base: *Kernel, a: Allocator, sid_in: []const u8, path: []const Store.Event, plugins: []const []const u8, label: []const u8, deep: bool) Allocator.Error!Variant {
    var cfg = base.cfg;
    cfg.db_path = ":memory:";
    cfg.provider = ""; // never contacted: the replay provider answers first
    cfg.mode = .auto;
    cfg.plugin_files = .empty;
    try cfg.plugin_files.appendSlice(a, plugins);

    // Replay state outlives every loop step and the variant's kernel.
    const st = try a.create(State);
    st.* = .{ .arena = a, .deep = deep };
    var v: Variant = .{ .label = label, .state = st };
    st.root = try trackOf(a, path, sid_in);
    if (deep) {
        // every recorded descendant, and which tool call started it
        const kids: []const Store.SessionInfo = base.store.descendants(a, sid_in) catch &.{};
        for (kids) |c| {
            const cpath = base.store.headPath(a, c.id) catch continue;
            const t = try a.create(Track);
            t.* = try trackOf(a, cpath, c.id);
            try st.recorded.put(a, c.id, t);
            if (base.store.getEvent(a, c.spawn_event) catch null) |ev| {
                const p = json.parseOrNull(a, ev.payload) orelse continue;
                try st.child_of_call.put(a, json.str(p, "call_id"), c.id);
            }
        }
    }

    var diag: Kernel.Diagnostic = .{};
    const k = Kernel.open(base.gpa, base.io, base.env, cfg, &diag) catch |e| {
        v.err = if (e == error.OutOfMemory) "out of memory" else try a.dupe(u8, diag.message());
        return v;
    };
    defer k.close();
    k.replay = st;
    plane.start(k, &diag) catch {
        v.err = try a.dupe(u8, diag.message());
        return v;
    };
    const sid = k.newSession(a) catch {
        v.err = try a.dupe(u8, k.store.errmsg());
        return v;
    };
    for (path, 0..) |ev, i| {
        const is_user = std.mem.eql(u8, ev.kind, "user");
        // a recorded turn the kernel started on its own: a background
        // report woke the idle session (the report itself is re-delivered
        // by the step hook)
        const is_wake = !deep and std.mem.eql(u8, ev.kind, "agent_report") and i + 1 < path.len and
            std.mem.eql(u8, path[i + 1].kind, "assistant") and k.scopeOf(sid) == null;
        if (!is_user and !is_wake) continue;
        var turn: std.heap.ArenaAllocator = .init(base.gpa);
        defer turn.deinit();
        v.turns += 1;
        const res = if (is_user) blk: {
            const p = json.parseOrNull(a, ev.payload) orelse continue;
            break :blk agent.prompt(k, turn.allocator(), sid, json.str(p, "text"));
        } else agent.resumeTurn(k, turn.allocator(), sid);
        if (res.err.len > 0) {
            v.err = try a.dupe(u8, res.err);
            break;
        }
        agent.waitIdle(k, sid);
    }
    return v;
}

test firstDivergence {
    const x = [_][]const u8{ "a", "b", "c" };
    const y = [_][]const u8{ "a", "b", "d" };
    try std.testing.expectEqual(@as(?usize, 2), firstDivergence(&x, &y));
    try std.testing.expectEqual(@as(?usize, 2), firstDivergence(&x, x[0..2]));
    try std.testing.expectEqual(@as(?usize, null), firstDivergence(&x, &x));
}
