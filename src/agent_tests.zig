//! Kernel-level tests of the asynchronous loop and sub-agents, against the
//! scripted mock provider: concurrent turns, scope narrowing, parallel
//! children, cancellation, the concurrency queue and approvals.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const json = @import("json.zig");
const agent = @import("agent.zig");
const config = @import("config.zig");
const rules = @import("rules.zig");
const dispatch = @import("dispatch.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const Turn = @import("Turn.zig");

const TestKernel = struct {
    threaded: Io.Threaded,
    env: std.process.Environ.Map,
    k: *Kernel,
    tmp: std.testing.TmpDir,
    cwd: [:0]const u8,
    arena: std.heap.ArenaAllocator,

    fn init(t: *TestKernel, script: []const u8, cfg: Opts) !void {
        t.threaded = .init(testing.allocator, .{});
        const io = t.threaded.io();
        t.env = .init(testing.allocator);
        t.tmp = std.testing.tmpDir(.{});
        t.arena = .init(testing.allocator);
        t.cwd = try t.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        try t.env.put("XDG_CONFIG_HOME", t.cwd);
        try t.env.put("HOME", t.cwd);
        try t.env.put("OI_OFFLINE", "1");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "mock.jsonl", .data = script });
        const path = try std.fs.path.join(t.arena.allocator(), &.{ t.cwd, "mock.jsonl" });
        var diag: Kernel.Diagnostic = .{};
        t.k = Kernel.open(testing.allocator, io, &t.env, .{
            .cwd = t.cwd,
            .data_dir = t.cwd,
            .db_path = ":memory:",
            .provider = "mock",
            .mock_script = path,
            .mode = cfg.mode,
            .no_plugins = true,
            .sandbox = .off,
            .subagent_max_parallel = cfg.max_parallel,
        }, &diag) catch |e| {
            std.debug.print("kernel open failed: {s}\n", .{diag.message()});
            return e;
        };
    }

    const Opts = struct { mode: config.PermissionMode = .yolo, max_parallel: u32 = 6 };

    fn deinit(t: *TestKernel) void {
        t.k.close();
        t.env.deinit();
        testing.allocator.free(t.cwd);
        t.arena.deinit();
        t.tmp.cleanup();
        t.threaded.deinit();
    }

    fn a(t: *TestKernel) std.mem.Allocator {
        return t.arena.allocator();
    }

    /// Payloads of a session's events of one kind, in order.
    fn payloads(t: *TestKernel, sid: []const u8, kind: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (try t.k.store.allEvents(t.a(), sid)) |ev| {
            if (std.mem.eql(u8, ev.kind, kind)) try out.append(t.a(), ev.payload);
        }
        return out.items;
    }
};

const Done = struct {
    n: usize = 0,
    order: [8]u8 = undefined,
    fn hit(d: *Done, tag: u8) void {
        d.order[d.n] = tag;
        d.n += 1;
    }
};

test "two root turns interleave on one pump" {
    var t: TestKernel = undefined;
    // each turn's single model call takes 300 ms; run serially they would take 600
    try t.init(
        \\{"text":"one","delay_ms":300}
        \\{"text":"two","delay_ms":300}
    , .{});
    defer t.deinit();
    const k = t.k;
    const s1 = try k.newSession(t.a());
    const s2 = try k.newSession(t.a());
    const Ctx = struct {
        done: *Done,
        tag: u8,
        turn: ?*Turn = null,
        fn finished(c: *@This(), _: *Kernel, _: Kernel.Result) void {
            c.done.hit(c.tag);
            c.turn.?.destroy();
        }
    };
    var done: Done = .{};
    var c1: Ctx = .{ .done = &done, .tag = '1' };
    var c2: Ctx = .{ .done = &done, .tag = '2' };
    const t0 = @import("util.zig").monoMs(k.io);
    c1.turn = try agent.startPrompt(k, .{ .sid = s1, .text = "a" }, .init(&c1, Ctx.finished));
    c2.turn = try agent.startPrompt(k, .{ .sid = s2, .text = "b" }, .init(&c2, Ctx.finished));
    try testing.expectError(error.Busy, agent.startPrompt(k, .{ .sid = s1, .text = "again" }, .none));
    try testing.expectEqual(@as(usize, 2), k.runningTurns());
    while (done.n < 2) k.pumpFor(20);
    const elapsed = @import("util.zig").monoMs(k.io) - t0;
    try testing.expect(elapsed < 550);
    try testing.expectEqual(@as(usize, 1), (try t.payloads(s1, "assistant")).len);
    try testing.expectEqual(@as(usize, 1), (try t.payloads(s2, "assistant")).len);
    try testing.expectEqual(@as(usize, 0), k.runningTurns());
}

test "scope policy only narrows" {
    var t: TestKernel = undefined;
    try t.init("", .{ .mode = .ask });
    defer t.deinit();
    const k = t.k;
    const root = try Scope.create(k, .{ .sid = "s_root" });
    defer root.release();
    const child = try Scope.create(k, .{ .sid = "s_child", .parent = root, .policy = .{ .ceiling = .auto, .tools = &.{ "read", "mcp__gh__*" }, .write_roots = &.{} } });
    defer child.release();
    const grandchild = try Scope.create(k, .{ .sid = "s_gc", .parent = child, .policy = .{ .tools = &.{ "read", "bash" } } });
    defer grandchild.release();
    // a child's "auto" ceiling cannot lift the root's ask mode
    try testing.expectEqual(config.PermissionMode.ask, child.mode());
    k.cfg.mode = .read_only;
    try testing.expectEqual(config.PermissionMode.read_only, child.mode());
    k.cfg.mode = .auto;
    try testing.expectEqual(config.PermissionMode.auto, child.mode());
    // allowlists intersect down the chain
    try testing.expect(child.allows("read") and child.allows("mcp__gh__issues"));
    try testing.expect(!child.allows("bash") and !child.allows("write"));
    try testing.expect(grandchild.allows("read") and !grandchild.allows("bash"));
    // an empty write-root list means no writes at all
    try testing.expectEqual(@as(usize, 0), (try child.writeRoots(t.a())).len);
    try testing.expect((try root.writeRoots(t.a())).len >= 1);
    // a child's cancel follows its parent; a parent's does not follow its child
    child.cancel.set();
    try testing.expect(grandchild.cancel.requested() and !root.cancel.requested());
    child.cancel.reset();
    root.cancel.set();
    try testing.expect(grandchild.cancel.requested());
    // the gate: a read-only child cannot write, whatever the mode above
    root.cancel.reset();
    const ro = try Scope.create(k, .{ .sid = "s_ro", .parent = root, .policy = .{ .ceiling = .read_only, .write_roots = &.{} } });
    defer ro.release();
    const v = try @import("gate.zig").check(k, t.a(), ro, .write, "write", try json.parse(t.a(), "{\"path\":\"x.txt\"}"));
    try testing.expectEqual(@import("gate.zig").Decision.deny, v.decision);
}

test "auto mode sends risky calls to the reviewer" {
    var t: TestKernel = undefined;
    try t.init("", .{ .mode = .auto });
    defer t.deinit();
    const k = t.k;
    const gate = @import("gate.zig");
    const root = try Scope.create(k, .{ .sid = "s_root" });
    defer root.release();
    const decide = struct {
        fn f(tk: *TestKernel, s: *const Scope, class: gate.ToolClass, name: []const u8, input: []const u8) !gate.Decision {
            return (try gate.check(tk.k, tk.a(), s, class, name, try json.parse(tk.a(), input))).decision;
        }
    }.f;
    try testing.expectEqual(gate.Decision.allow, try decide(&t, root, .read, "read", "{\"path\":\"x.txt\"}"));
    try testing.expectEqual(gate.Decision.allow, try decide(&t, root, .write, "write", "{\"path\":\"x.txt\"}"));
    try testing.expectEqual(gate.Decision.review, try decide(&t, root, .write, "write", "{\"path\":\".oi/config.json\"}"));
    try testing.expectEqual(gate.Decision.review, try decide(&t, root, .shell, "bash", "{\"command\":\"ls\"}"));
    try testing.expectEqual(gate.Decision.review, try decide(&t, root, .net, "web_fetch", "{\"url\":\"https://example.com\"}"));
    // a broad allow rule doesn't skip the review; a narrow one does; deny still wins
    try k.cfg.permissions.add(t.a(), try rules.parse(.allow, "bash(*)"));
    try testing.expectEqual(gate.Decision.review, try decide(&t, root, .shell, "bash", "{\"command\":\"ls\"}"));
    try k.cfg.permissions.add(t.a(), try rules.parse(.allow, "bash(zig build *)"));
    try testing.expectEqual(gate.Decision.allow, try decide(&t, root, .shell, "bash", "{\"command\":\"zig build test\"}"));
    try k.cfg.permissions.add(t.a(), try rules.parse(.deny, "bash(rm *)"));
    try testing.expectEqual(gate.Decision.deny, try decide(&t, root, .shell, "bash", "{\"command\":\"rm x\"}"));
    // yolo runs it all; in ask mode the broad rule allows as written
    k.cfg.mode = .yolo;
    try testing.expectEqual(gate.Decision.allow, try decide(&t, root, .shell, "bash", "{\"command\":\"ls\"}"));
    k.cfg.mode = .ask;
    try testing.expectEqual(gate.Decision.allow, try decide(&t, root, .shell, "bash", "{\"command\":\"ls\"}"));
    try testing.expectEqual(gate.Decision.ask, try decide(&t, root, .net, "web_fetch", "{\"url\":\"https://example.com\"}"));
}

test "writes outside the write roots follow the permission mode" {
    var t: TestKernel = undefined;
    try t.init("", .{ .mode = .auto });
    defer t.deinit();
    const k = t.k;
    const gate = @import("gate.zig");
    const root = try Scope.create(k, .{ .sid = "s_root" });
    defer root.release();
    const check = struct {
        fn f(tk: *TestKernel, s: *const Scope, class: gate.ToolClass, name: []const u8, input: []const u8) !gate.Verdict {
            return gate.check(tk.k, tk.a(), s, class, name, try json.parse(tk.a(), input));
        }
    }.f;
    const out_write = "{\"path\":\"/opt/oi-test-out/x.txt\"}";
    const out_bash = "{\"command\":\"cp a /opt/oi-test-out/\",\"write_paths\":[\"/opt/oi-test-out\"]}";
    // auto: the reviewer judges, even when an allow rule covers the command
    try testing.expectEqual(gate.Decision.review, (try check(&t, root, .write, "write", out_write)).decision);
    try k.cfg.permissions.add(t.a(), try rules.parse(.allow, "bash(cp *)"));
    try testing.expectEqual(gate.Decision.allow, (try check(&t, root, .shell, "bash", "{\"command\":\"cp a b\"}")).decision);
    try testing.expectEqual(gate.Decision.review, (try check(&t, root, .shell, "bash", out_bash)).decision);
    // write_paths inside the workspace or the temp dir add nothing
    try testing.expectEqual(gate.Decision.allow, (try check(&t, root, .shell, "bash", "{\"command\":\"cp a b\",\"write_paths\":[\"sub\"]}")).decision);
    // a root that would cover a credential store or oi's config is denied
    try testing.expectEqual(gate.Decision.deny, (try check(&t, root, .shell, "bash", "{\"command\":\"cp a b\",\"write_paths\":[\"/\"]}")).decision);
    // ask: the user decides; "always" saves the command and the directory
    k.cfg.mode = .ask;
    try testing.expectEqual(gate.Decision.ask, (try check(&t, root, .write, "write", out_write)).decision);
    const v = try check(&t, root, .shell, "bash", out_bash);
    try testing.expectEqual(gate.Decision.ask, v.decision);
    try testing.expectEqual(@as(usize, 1), v.suggest.len);
    try testing.expectEqualStrings("edit(/opt/oi-test-out/**)", v.suggest[0]);
    try k.cfg.permissions.add(t.a(), try rules.parse(.allow, "edit(/opt/oi-test-out/**)"));
    try testing.expectEqual(gate.Decision.allow, (try check(&t, root, .write, "write", out_write)).decision);
    try testing.expectEqual(gate.Decision.allow, (try check(&t, root, .shell, "bash", out_bash)).decision);
    // yolo runs it; read-only and a sub-agent's own roots stay hard limits
    k.cfg.mode = .yolo;
    try testing.expectEqual(gate.Decision.allow, (try check(&t, root, .write, "write", "{\"path\":\"/opt/oi-other/x\"}")).decision);
    const wt = try Scope.create(k, .{ .sid = "s_wt", .parent = root, .policy = .{ .write_roots = &.{t.cwd} } });
    defer wt.release();
    try testing.expectEqual(gate.Decision.deny, (try check(&t, wt, .write, "write", out_write)).decision);
    try testing.expectEqual(gate.Decision.deny, (try check(&t, wt, .shell, "bash", out_bash)).decision);
    k.cfg.mode = .read_only;
    try testing.expectEqual(gate.Decision.deny, (try check(&t, root, .shell, "bash", out_bash)).decision);
}

test "parallel sub-agents: results in request order, usage rolled up" {
    var t: TestKernel = undefined;
    try t.init(
        \\{"tools":[{"name":"agent","input":{"task":"slow","type":"explore"}},{"name":"agent","input":{"task":"fast"}}]}
        \\{"agent":"explore","text":"slow report","delay_ms":250}
        \\{"agent":"general","text":"fast report"}
        \\{"text":"done"}
    , .{});
    defer t.deinit();
    const k = t.k;
    const sid = try k.newSession(t.a());
    const res = agent.prompt(k, t.a(), sid, "go");
    try testing.expectEqualStrings("end_turn", res.stop_reason);
    const results = try t.payloads(sid, "tool_result");
    try testing.expectEqual(@as(usize, 2), results.len);
    try testing.expect(std.mem.find(u8, results[0], "slow report") != null);
    try testing.expect(std.mem.find(u8, results[1], "fast report") != null);
    // 2 root steps + 2 child steps of usage
    var child_in: i64 = 0;
    for (try k.store.children(t.a(), sid)) |c| {
        for (try k.store.allEvents(t.a(), c.id)) |ev| child_in += ev.tokens_in;
    }
    var root_in: i64 = 0;
    for (try k.store.allEvents(t.a(), sid)) |ev| root_in += ev.tokens_in;
    try testing.expectEqual(root_in + child_in, res.tokens_in);
    try testing.expectEqual(@as(usize, 2), (try k.store.children(t.a(), sid)).len);
}

test "cancelling the parent cancels its foreground children" {
    var t: TestKernel = undefined;
    try t.init(
        \\{"tools":[{"name":"agent","input":{"task":"a"}},{"name":"agent","input":{"task":"b"}}]}
        \\{"agent":"general","text":"never seen","delay_ms":5000}
        \\{"agent":"general","text":"never seen","delay_ms":5000}
    , .{});
    defer t.deinit();
    const k = t.k;
    const sid = try k.newSession(t.a());
    const Ctx = struct {
        turn: ?*Turn = null,
        done: bool = false,
        fn finished(c: *@This(), _: *Kernel, _: Kernel.Result) void {
            c.done = true;
        }
    };
    var c: Ctx = .{};
    c.turn = try agent.startPrompt(k, .{ .sid = sid, .text = "go" }, .init(&c, Ctx.finished));
    // wait until both children run
    var spins: usize = 0;
    while (k.agents.running < 2 and spins < 200) : (spins += 1) k.pumpFor(10);
    try testing.expectEqual(@as(u32, 2), k.agents.running);
    const t0 = @import("util.zig").monoMs(k.io);
    try testing.expect(k.cancelSession(sid));
    while (!c.done) k.pumpFor(10);
    try testing.expect(@import("util.zig").monoMs(k.io) - t0 < 2000);
    try testing.expectEqualStrings("cancelled", c.turn.?.result.stop_reason);
    c.turn.?.destroy();
    try testing.expectEqual(@as(u32, 0), k.agents.running);
    try testing.expectEqual(@as(usize, 0), k.agents.children.items.len);
}

test "subagent_max_parallel queues the rest" {
    var t: TestKernel = undefined;
    try t.init(
        \\{"tools":[{"name":"agent","input":{"task":"a"}},{"name":"agent","input":{"task":"b"}},{"name":"agent","input":{"task":"c"}}]}
        \\{"agent":"general","text":"ra","delay_ms":50}
        \\{"agent":"general","text":"rb","delay_ms":50}
        \\{"agent":"general","text":"rc","delay_ms":50}
        \\{"text":"done"}
    , .{ .max_parallel = 1 });
    defer t.deinit();
    const k = t.k;
    const Peak = struct {
        var max: u32 = 0;
        fn sink(k2: *Kernel, _: Kernel.Update) void {
            max = @max(max, k2.agents.running);
        }
    };
    Peak.max = 0;
    const id = k.subscribe(.init(k, Peak.sink));
    defer k.unsubscribe(id);
    const sid = try k.newSession(t.a());
    const res = agent.prompt(k, t.a(), sid, "go");
    try testing.expectEqualStrings("end_turn", res.stop_reason);
    try testing.expectEqual(@as(u32, 1), Peak.max);
    try testing.expectEqual(@as(usize, 3), (try t.payloads(sid, "tool_result")).len);
}

test "approvals are asynchronous: other agents keep running while one asks" {
    var t: TestKernel = undefined;
    try t.init(
        \\{"tools":[{"name":"agent","input":{"task":"writes"}},{"name":"agent","input":{"task":"talks"}}]}
        \\{"agent":"general","tool":"write","input":{"path":"out.txt","content":"x"}}
        \\{"agent":"general","text":"talked"}
        \\{"agent":"general","text":"wrote"}
        \\{"text":"done"}
    , .{ .mode = .ask });
    defer t.deinit();
    const k = t.k;
    const Client = struct {
        pending: ?u32 = null,
        agent: [32]u8 = undefined,
        agent_len: usize = 0,
        fn ask(c: *@This(), _: *Kernel, q: Kernel.Ask) void {
            c.pending = q.id;
            c.agent_len = @min(q.agent.len, 32);
            @memcpy(c.agent[0..c.agent_len], q.agent[0..c.agent_len]);
        }
    };
    var client: Client = .{};
    k.asker = .init(&client, Client.ask, null);
    const sid = try k.newSession(t.a());
    const Ctx = struct {
        turn: ?*Turn = null,
        done: bool = false,
        fn finished(c: *@This(), _: *Kernel, _: Kernel.Result) void {
            c.done = true;
        }
    };
    var c: Ctx = .{};
    c.turn = try agent.startPrompt(k, .{ .sid = sid, .text = "go" }, .init(&c, Ctx.finished));
    var spins: usize = 0;
    while (client.pending == null and spins < 300) : (spins += 1) k.pumpFor(10);
    try testing.expect(client.pending != null);
    try testing.expectEqualStrings("general", client.agent[0..client.agent_len]);
    // the other child finishes while the approval waits
    spins = 0;
    while (k.agents.running > 1 and spins < 300) : (spins += 1) k.pumpFor(10);
    try testing.expectEqual(@as(u32, 1), k.agents.running);
    try testing.expect(k.askPending(client.pending.?));
    k.answer(client.pending.?, .yes);
    while (!c.done) k.pumpFor(10);
    c.turn.?.destroy();
    var buf: [8]u8 = undefined;
    const got = try t.tmp.dir.readFile(k.io, "out.txt", &buf);
    try testing.expectEqualStrings("x", got);
}
