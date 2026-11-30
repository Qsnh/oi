//! Lifecycle hooks: plugin handlers (`oi.on(event, fn)`) and shell commands
//! from config (`hooks`), run at six points of the loop:
//!
//!   session_start  first turn of a session in this process   {context}
//!   user_prompt    before the model sees a user message      {block, context}
//!   before_tool    before the capability gate                {deny, input}
//!   after_tool     after a tool ran, before the model sees it {content, append}
//!   stop           when an agent is about to end its turn    {continue}
//!   notification   an approval waits, a turn ended           (ignored)
//!
//! Plugin hooks run first (in registration order), then shell hooks (in
//! config order). Each gets the event payload as JSON (shell hooks on
//! stdin, with OI_HOOK_EVENT, OI_SESSION_ID, OI_TOOL_NAME and OI_FILE set)
//! and may answer with a JSON object of the fields above. A shell hook's
//! exit status also speaks: 0 is success (stdout that is not JSON becomes
//! `context` for session_start / user_prompt), 2 blocks — denies the tool,
//! blocks the prompt, or (stop) sends stderr back to the model to keep
//! working — and anything else is reported to the user and ignored.
//!
//! Shell hooks run under the OS sandbox like `bash`. Hooks from a project's
//! shared .oi/config.json ask for approval before they first run (like any
//! shell command); hooks from your own config files do not.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const config = @import("config.zig");
const platform = @import("platform.zig");
const sandbox = @import("sandbox.zig");
const regex = @import("regex.zig");
const rules = @import("rules.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Event = config.HookEvent;

/// Upper bound on consecutive `stop` continuations in one turn.
pub const max_stop_continues = 8;

fn matches(a: Allocator, h: config.HookSpec, tool: []const u8) bool {
    if (h.matcher.len == 0 or tool.len == 0) return true;
    if (std.mem.eql(u8, h.matcher, "*")) return true;
    // the matcher must cover the whole name ("edit" is not "edit_notebook")
    const anchored = std.fmt.allocPrint(a, "^(?:{s})$", .{h.matcher}) catch return false;
    var re = regex.Regex.compile(a, anchored, .{}) catch return std.mem.eql(u8, h.matcher, tool);
    defer re.deinit(a);
    var m = re.matcher(a) catch return false;
    defer m.deinit();
    return m.isMatch(tool);
}

test matches {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h: config.HookSpec = .{ .event = .after_tool, .command = "x", .matcher = "edit|edit_notebook" };
    try std.testing.expect(matches(a, h, "edit_notebook"));
    try std.testing.expect(matches(a, h, "edit"));
    try std.testing.expect(!matches(a, h, "edits"));
}

/// True when any hook (plugin or shell) is registered for `event`.
pub fn any(k: *Kernel, event: Event) bool {
    for (k.cfg.hooks.items) |h| if (h.event == event) return true;
    if (k.ext) |e| return e.vtable.has_hook(e.ptr, @tagName(event));
    return false;
}

/// Runs every hook for `event`; `cont` receives the merged answer as a
/// JSON object ("{}" when no hook said anything). Never fails: a broken
/// hook is reported as a notice and skipped (before_tool plugin failures
/// deny, as before: policy fails closed).
pub fn run(k: *Kernel, s: *Scope, event: Event, payload: json.Value, tool: []const u8, cont: Cont) void {
    const r = k.gpa.create(Run) catch return k.complete(cont, .success("{}"));
    r.* = .{ .k = k, .scope = s, .event = event, .cont = cont, .arena = .init(k.gpa) };
    s.retain();
    const a = r.arena.allocator();
    r.payload = json.clone(a, payload) catch json.emptyObject();
    r.tool = a.dupe(u8, tool) catch "";
    r.payload_text = json.stringify(a, r.payload) catch "{}";
    for (k.cfg.hooks.items) |h| {
        if (h.event == event and matches(a, h, tool)) r.shell.append(a, h) catch {};
    }
    if (k.ext) |e| if (e.vtable.has_hook(e.ptr, @tagName(event))) {
        if (e.vtable.hook(e.ptr, @tagName(event), r.payload, .init(r, Run.pluginsDone))) return;
    };
    r.next();
}

const Run = struct {
    k: *Kernel,
    scope: *Scope,
    event: Event,
    cont: Cont,
    arena: std.heap.ArenaAllocator,
    payload: json.Value = .null,
    payload_text: []const u8 = "{}",
    tool: []const u8 = "",
    shell: std.ArrayList(config.HookSpec) = .empty,
    idx: usize = 0,
    merged: json.Value = json.emptyObject(),
    stopped: bool = false,
    /// The shell hook running now.
    current: config.HookSpec = undefined,
    /// The rule an "always" answer for the current hook saves.
    suggested: []const []const u8 = &.{},

    fn pluginsDone(r: *Run, k: *Kernel, res: Result) void {
        if (!res.ok) {
            if (r.event == .before_tool) {
                r.merge(json.object(r.arena.allocator(), .{ .deny = std.fmt.allocPrint(r.arena.allocator(), "before_tool hook failed: {s}", .{util.firstLine(res.text, 300)}) catch "before_tool hook failed" }) catch .null);
                return r.finish();
            }
            k.noticeFor(r.scope, "{s} plugin hook failed: {s}", .{ @tagName(r.event), util.firstLine(res.text, 200) });
        } else if (json.parseOrNull(r.arena.allocator(), res.text)) |v| {
            // the chain returns the whole payload with patches applied:
            // keep only the answer fields
            r.merge(v);
        }
        r.next();
    }

    /// Folds one hook's answer into the merged result.
    fn merge(r: *Run, v: json.Value) void {
        if (v != .object) return;
        const a = r.arena.allocator();
        const concat = [_][]const u8{ "context", "append", "continue" };
        inline for (concat) |key| {
            const add = json.str(v, key);
            if (add.len > 0) {
                const prev = json.str(r.merged, key);
                const joined = if (prev.len > 0) std.mem.concat(a, u8, &.{ prev, "\n", add }) catch add else add;
                r.merged.object.put(a, key, .{ .string = joined }) catch {};
            }
        }
        inline for (.{ "deny", "block" }) |key| {
            if (json.str(v, key).len > 0 and json.str(r.merged, key).len == 0) {
                r.merged.object.put(a, key, .{ .string = json.str(v, key) }) catch {};
                r.stopped = true;
            }
        }
        if (json.get(v, "content")) |c| if (json.asStr(c) != null) r.merged.object.put(a, "content", c) catch {};
        if (json.get(v, "input")) |in| if (in == .object) {
            r.merged.object.put(a, "input", in) catch {};
            // later hooks see the rewritten input
            r.payload.object.put(a, "input", in) catch {};
            r.payload_text = json.stringify(a, r.payload) catch r.payload_text;
        };
    }

    fn next(r: *Run) void {
        if (r.stopped or r.idx >= r.shell.items.len) return r.finish();
        const h = r.shell.items[r.idx];
        r.idx += 1;
        if (!h.trusted) return r.approve(h);
        r.spawnHook(h);
    }

    /// A hook from a project's shared config runs only once approved: by
    /// the user at the prompt, by one of the user's own `hook(<command>)`
    /// (or bare `hook`) allow rules, or by auto mode the user chose. The
    /// project's own rules and permission_mode cannot approve its hooks.
    fn approve(r: *Run, h: config.HookSpec) void {
        const k = r.k;
        const a = r.arena.allocator();
        const cmd = util.trimSpace(h.command);
        var allowed = false;
        for (k.cfg.permissions.rules.items) |rule| {
            if (!std.mem.eql(u8, rule.tool, "hook")) continue;
            if (rule.spec) |spec| if (!std.mem.eql(u8, spec, cmd)) continue;
            switch (rule.effect) {
                .deny => {
                    k.noticeFor(r.scope, "hook not run (denied by rule {s}): {s}", .{ rule.text, util.firstLine(h.command, 120) });
                    return r.next();
                },
                .allow => allowed = allowed or rule.trusted,
                .ask => {},
            }
        }
        if (allowed) return r.spawnHook(h);
        if (r.scope.mode() == .read_only) {
            k.noticeFor(r.scope, "project hook not run in read-only mode: {s}", .{util.firstLine(h.command, 120)});
            return r.next();
        }
        if (r.scope.mode() == .auto and !k.cfg.mode_from_project) return r.spawnHook(h);
        const summary = std.fmt.allocPrint(a, "{s} hook (from .oi/config.json): {s}", .{ @tagName(h.event), util.firstLine(h.command, 160) }) catch "project hook";
        const st = k.gpa.create(Approval) catch return r.next();
        st.* = .{ .r = r, .h = h };
        const rule_text = std.fmt.allocPrint(a, "hook({s})", .{cmd}) catch "";
        const suggested: []const []const u8 = if (rule_text.len > 0 and std.mem.findScalar(u8, cmd, '\n') == null) (a.dupe([]const u8, &.{rule_text}) catch &.{}) else &.{};
        r.suggested = suggested;
        k.requestApproval(r.scope, "hook", summary, "", h.command, .{ .rules = suggested }, .init(st, Approval.done));
    }

    const Approval = struct {
        r: *Run,
        h: config.HookSpec,

        fn done(st: *Approval, k: *Kernel, res: Result) void {
            const r = st.r;
            const h = st.h;
            k.gpa.destroy(st);
            const ans = res.text;
            if (std.mem.eql(u8, ans, "yes") or std.mem.eql(u8, ans, "always")) {
                if (std.mem.eql(u8, ans, "always")) k.allowAlways(r.arena.allocator(), r.scope.cwd, r.suggested);
                return r.spawnHook(h);
            }
            k.noticeFor(r.scope, "hook skipped: {s}", .{util.firstLine(h.command, 120)});
            r.next();
        }
    };

    fn spawnHook(r: *Run, h: config.HookSpec) void {
        const k = r.k;
        const a = r.arena.allocator();
        const shell_argv = platform.shellArgv(a, k.io, k.env, h.command) catch return r.next();
        const argv = sandbox.wrap(k, a, r.scope, shell_argv) catch return r.next();
        var env = k.child_env.clone(a) catch return r.next();
        env.put("OI_HOOK_EVENT", @tagName(r.event)) catch {};
        env.put("OI_SESSION_ID", r.scope.sid) catch {};
        if (r.tool.len > 0) env.put("OI_TOOL_NAME", r.tool) catch {};
        const input = json.get(r.payload, "input") orelse .null;
        const file = json.str(input, "path");
        if (file.len > 0) env.put("OI_FILE", file) catch {};
        if (json.str(r.payload, "message").len > 0) env.put("OI_MESSAGE", json.str(r.payload, "message")) catch {};
        const envp = a.create(std.process.Environ.Map) catch return r.next();
        envp.* = env;
        const cur = h;
        k.spawn(.init(r, Run.shellDone), runShell, Job{
            .io = k.io,
            .argv = argv,
            .cwd = r.scope.cwd,
            .env = envp,
            .stdin = r.payload_text,
            .timeout_ms = cur.timeout_ms,
            .cancel = &r.scope.cancel,
        });
        r.current = cur;
    }

    fn shellDone(r: *Run, k: *Kernel, res: Result) void {
        const a = r.arena.allocator();
        const v = json.parseOrNull(a, res.text) orelse json.emptyObject();
        const code = json.intOr(v, "code", -1);
        const out = util.trimSpace(json.str(v, "stdout"));
        const err = util.trimSpace(json.str(v, "stderr"));
        const label = util.firstLine(r.current.command, 80);
        if (json.boolean(v, "timed_out")) {
            k.noticeFor(r.scope, "{s} hook timed out: {s}", .{ @tagName(r.event), label });
        } else if (code == 0) {
            if (out.len > 0) {
                if (out[0] == '{') {
                    if (json.parseOrNull(a, out)) |ans| r.merge(ans) else r.plainOutput(out);
                } else r.plainOutput(out);
            }
        } else if (code == 2) {
            const why = if (err.len > 0) err else if (out.len > 0) out else "blocked by hook";
            switch (r.event) {
                .before_tool => r.merge(json.object(a, .{ .deny = why }) catch .null),
                .user_prompt => r.merge(json.object(a, .{ .block = why }) catch .null),
                .stop => r.merge(json.object(a, .{ .@"continue" = why }) catch .null),
                .after_tool => r.merge(json.object(a, .{ .append = why }) catch .null),
                else => k.noticeFor(r.scope, "{s} hook: {s}", .{ @tagName(r.event), util.firstLine(why, 300) }),
            }
        } else {
            k.noticeFor(r.scope, "{s} hook failed (exit {d}): {s}{s}{s}", .{ @tagName(r.event), code, label, if (err.len > 0) ": " else "", util.firstLine(err, 200) });
        }
        r.next();
    }

    fn plainOutput(r: *Run, out: []const u8) void {
        switch (r.event) {
            .session_start, .user_prompt => r.merge(json.object(r.arena.allocator(), .{ .context = out }) catch .null),
            else => r.k.noticeFor(r.scope, "{s} hook: {s}", .{ @tagName(r.event), util.firstLine(out, 300) }),
        }
    }

    fn finish(r: *Run) void {
        const k = r.k;
        const text = json.stringify(r.arena.allocator(), r.merged) catch "{}";
        const cont = r.cont;
        const s = r.scope;
        // the continuation reads `text` before we free it
        cont.run(k, .success(text));
        r.arena.deinit();
        k.gpa.destroy(r);
        s.release();
    }
};

const Job = struct {
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    stdin: []const u8,
    timeout_ms: u32,
    cancel: *const Scope.Cancel,
};

/// Runs one hook command: payload on stdin, stdout and stderr captured
/// separately. Result text: {"code", "stdout", "stderr", "timed_out"}.
fn runShell(a: Allocator, j: Job) Result {
    const io = j.io;
    var child = std.process.spawn(io, .{
        .argv = j.argv,
        .cwd = .{ .path = j.cwd },
        .environ_map = j.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| return .success(std.fmt.allocPrint(a, "{{\"code\":-1,\"stderr\":{f}}}", .{json.fmtString(@errorName(e))}) catch "{}");
    // stdin is written from its own thread while stdout and stderr drain:
    // a hook that answers before reading all its input cannot deadlock us
    const Writer = struct {
        fn run(wio: Io, f: Io.File, data: []const u8) void {
            f.writeStreamingAll(wio, data) catch {};
            f.close(wio);
        }
    };
    var writer: ?std.Thread = null;
    if (child.stdin) |f| {
        child.stdin = null;
        writer = std.Thread.spawn(.{}, Writer.run, .{ io, f, j.stdin }) catch blk: {
            Writer.run(io, f, j.stdin[0..@min(j.stdin.len, 16 << 10)]);
            break :blk null;
        };
    }
    defer if (writer) |t| t.join();
    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    var outs: [2]std.ArrayList(u8) = .{ .empty, .empty };
    const deadline = util.monoMs(io) + j.timeout_ms;
    var timed_out = false;
    while (true) {
        const eof = blk: {
            mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => break :blk false,
                else => break :blk true,
            };
            break :blk false;
        };
        for (0..2) |i| {
            const rd = mr.reader(i);
            const got = rd.buffered();
            if (outs[i].items.len < 1 << 20) outs[i].appendSlice(a, got[0..@min(got.len, (1 << 20) - outs[i].items.len)]) catch {};
            rd.tossBuffered();
        }
        if (eof) break;
        if (util.monoMs(io) > deadline or j.cancel.requested()) {
            timed_out = true;
            break;
        }
    }
    if (timed_out) platform.killTree(a, io, &child);
    const term = child.wait(io) catch null;
    const code: i64 = if (term) |t| switch (t) {
        .exited => |c| c,
        else => -1,
    } else -1;
    return .success(std.fmt.allocPrint(a, "{{\"code\":{d},\"stdout\":{f},\"stderr\":{f},\"timed_out\":{}}}", .{ code, json.fmtString(outs[0].items), json.fmtString(outs[1].items), timed_out }) catch "{}");
}

/// Fire-and-forget notification hooks (approval waiting, turn finished).
pub fn notify(k: *Kernel, s: *Scope, kind: []const u8, message: []const u8) void {
    if (!any(k, .notification)) return;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const payload = json.object(scratch.allocator(), .{ .kind = kind, .message = message, .session_id = s.sid }) catch return;
    run(k, s, .notification, payload, "", .none);
}
