//! Tool dispatch. One entry point for every caller (native loop, Codemode
//! scripts, plugins): resolve the tool, run before_tool hooks, ask the
//! capability gate (permission rules and mode, approval with a diff for
//! file changes), run it on the right plane, run after_tool hooks, then
//! redact secrets and taint-frame the output before it can re-enter model
//! context. Write and edit calls record the file's contents before and
//! after, so a rewind can restore the workspace.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const tools = @import("tools.zig");
const search = @import("search.zig");
const web = @import("web.zig");
const shells = @import("shells.zig");
const media = @import("media.zig");
const diff = @import("diff.zig");
const hooks = @import("hooks.zig");
const sandbox = @import("sandbox.zig");
const platform = @import("platform.zig");
const replay = @import("replay.zig");
const secrets = @import("secrets.zig");
const subagent = @import("subagent.zig");
const reviewer = @import("reviewer.zig");
const spill = @import("spill.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Kind = enum { unknown, core, meta, plugin, mcp, agent };

pub const Resolved = struct {
    kind: Kind,
    class: gate.ToolClass = .meta,
    name: []const u8,
    /// Index into the plane's tool registry.
    plugin_tool: usize = 0,
    mcp_server: []const u8 = "",
    mcp_tool: []const u8 = "",
    /// Output is untrusted evidence.
    taint: bool = false,
    /// The tool's result text is a JSON envelope
    /// {"content", "images"?, "change"?} (core and MCP tools).
    envelope: bool = false,
};

pub const Origin = enum {
    /// The native agent loop (tool_use from the model).
    loop,
    /// An ephemeral Codemode isolate.
    codemode,
    /// A plugin calling oi.tools.call.
    plugin,

    pub fn name(o: Origin) []const u8 {
        return @tagName(o);
    }
};

pub const Ctx = struct {
    /// The agent the call is made for (its session, policy, cwd, cancel
    /// token). Must stay alive until the call's continuation runs; dispatch
    /// retains it while the call is in flight.
    scope: *Scope,
    origin: Origin = .loop,
    /// tool_use id when origin == .loop.
    call_id: []const u8 = "",

    pub fn sid(dc: Ctx) []const u8 {
        return dc.scope.sid;
    }
};

/// Built-in tools that are not in the turn-1 list: tool_search finds them
/// (or, without the QuickJS plane, they are always listed). A background
/// shell activates bash_output and bash_kill by itself.
pub const deferred_core = [_]struct { name: []const u8, schema: []const u8 }{
    .{ .name = "web_fetch", .schema = web.fetch_schema },
    .{ .name = "web_search", .schema = web.search_schema },
    .{ .name = "bash_output", .schema = shells.output_schema },
    .{ .name = "bash_kill", .schema = shells.kill_schema },
};

pub fn isDeferredCore(name: []const u8) bool {
    for (deferred_core) |d| if (std.mem.eql(u8, d.name, name)) return true;
    return false;
}

pub fn resolve(k: *Kernel, name: []const u8) Resolved {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "grep") or eql(u8, name, "glob")) return .{ .kind = .core, .class = .read, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return .{ .kind = .core, .class = .write, .name = name, .envelope = true };
    if (eql(u8, name, "bash")) return .{ .kind = .core, .class = .shell, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "bash_output")) return .{ .kind = .core, .class = .meta, .name = name, .taint = true, .envelope = true };
    if (eql(u8, name, "bash_kill")) return .{ .kind = .core, .class = .meta, .name = name, .envelope = true };
    if (eql(u8, name, "web_fetch") or eql(u8, name, "web_search")) return .{ .kind = .core, .class = .net, .name = name, .taint = true, .envelope = true };
    // a sub-agent's report is written after reading untrusted data
    if (eql(u8, name, subagent.tool_name)) return .{ .kind = .agent, .class = .meta, .name = name, .taint = true };
    if (k.ext) |e| {
        if (e.vtable.resolve(e.ptr, name)) |r| return r;
    }
    return .{ .kind = .unknown, .name = name };
}

/// Starts a tool call; `cont` receives Result{ok=true, text={"content":..,"is_error":..}}.
/// before_tool hooks run first (they may deny or rewrite the input); the
/// capability gate always runs afterwards on whatever input survives.
/// `name`, `input` and `dc` strings must stay valid until `cont` runs.
pub fn start(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont) void {
    // held until `finish`: the call may outlive whoever started it
    dc.scope.retain();
    if (hooks.any(k, .before_tool)) {
        const st = k.gpa.create(Before) catch return startGated(k, dc, name, input, cont, "out of memory");
        st.* = .{ .dc = dc, .name = name, .input = input, .cont = cont };
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const s = dc.scope;
        const payload = json.object(a, .{
            .event = "before_tool",
            .name = name,
            .input = input,
            .origin = dc.origin.name(),
            .session_id = s.sid,
            // sub-agent calls: the profile and depth, so policies can differ
            .agent = s.agent,
            .depth = @as(i64, s.depth),
            .parent_session_id = if (s.parent) |par| par.sid else "",
        }) catch json.emptyObject();
        return hooks.run(k, s, .before_tool, payload, name, .init(st, Before.done));
    }
    startGated(k, dc, name, input, cont, "");
}

const Before = struct {
    dc: Ctx,
    name: []const u8,
    input: json.Value,
    cont: Cont,

    fn done(st: *Before, k: *Kernel, r: Result) void {
        defer k.gpa.destroy(st);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const v = json.parseOrNull(sa, r.text) orelse json.emptyObject();
        const reason = json.str(v, "deny");
        if (reason.len > 0) {
            // a hook that failed reports "before_tool hook failed: ..."
            const why = if (std.mem.startsWith(u8, reason, "before_tool hook failed"))
                reason
            else
                std.fmt.allocPrint(sa, "blocked by hook policy: {s}", .{reason}) catch "blocked by hook policy";
            return startGated(k, st.dc, st.name, st.input, st.cont, why);
        }
        if (json.get(v, "input")) |rewritten| {
            if (rewritten == .object) {
                // the rewritten input must outlive this continuation
                const owned = Owned.create(k, rewritten, st.cont) catch return startGated(k, st.dc, st.name, st.input, st.cont, "out of memory");
                return startGated(k, st.dc, st.name, owned.input, .init(owned, Owned.done), "");
            }
        }
        startGated(k, st.dc, st.name, st.input, st.cont, "");
    }
};

/// A tool input copied to the heap, freed when the tool finishes.
const Owned = struct {
    arena: std.heap.ArenaAllocator,
    input: json.Value,
    cont: Cont,

    fn create(k: *Kernel, v: json.Value, cont: Cont) !*Owned {
        const o = try k.gpa.create(Owned);
        o.* = .{ .arena = .init(k.gpa), .input = .null, .cont = cont };
        o.input = try json.clone(o.arena.allocator(), v);
        return o;
    }

    fn done(o: *Owned, k: *Kernel, r: Result) void {
        const cont = o.cont;
        o.arena.deinit();
        k.gpa.destroy(o);
        cont.run(k, r);
    }
};

/// Starts a tool on the next pump tick. Used by host functions so that tool
/// dispatch (and any hook it triggers) never runs re-entrantly inside JS.
pub fn startDeferred(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont) void {
    const st = k.gpa.create(Before) catch return cont.run(k, .failure("out of memory"));
    st.* = .{ .dc = dc, .name = name, .input = input, .cont = cont };
    dc.scope.retain();
    k.complete(.init(st, struct {
        fn run(s: *Before, kk: *Kernel, _: Result) void {
            const copy = s.*;
            kk.gpa.destroy(s);
            start(kk, copy.dc, copy.name, copy.input, copy.cont);
            copy.dc.scope.release();
        }
    }.run), .success(""));
}

const Pending = struct {
    dc: Ctx,
    tool: Resolved,
    cont: Cont,
    input: json.Value,
    /// The tool actually executed (vs. denied / unknown).
    ran: bool = false,
    /// Per-call state that must outlive the job (the bash argv, the
    /// approval summary, the result being post-processed).
    arena: std.heap.ArenaAllocator,
    /// Rules an "always" answer saves.
    suggested: []const []const u8 = &.{},
    /// The approval prompt's one-line summary.
    summary: []const u8 = "",
    /// The user is being asked because auto-mode review blocked or failed.
    after_review: bool = false,
    /// Post-processing state (after_tool hooks run in between).
    out: Post = .{},
};

/// A finished tool's result on its way back.
const Post = struct {
    content: []const u8 = "",
    is_error: bool = false,
    images: json.Value = .null,
    /// {"path","before","after"} entries recorded on the tool_result.
    files: json.Value = .null,
    /// Sub-agent report fields.
    footer: []const u8 = "",
    meta: ?json.Value = null,
};

fn startGated(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont, deny_reason: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const s = dc.scope;

    const tool = resolve(k, name);
    const p = k.gpa.create(Pending) catch {
        s.release();
        return cont.run(k, .failure("out of memory"));
    };
    p.* = .{ .dc = dc, .tool = tool, .cont = cont, .input = input, .arena = .init(k.gpa) };
    const pc: Cont = .init(p, finish);

    if (k.replay) |st| {
        // recorded results only (with --deep, sub-agents run from their recordings)
        if (!(st.deep and tool.kind == .agent and dc.origin == .loop and deny_reason.len == 0)) {
            const r = replay.tool(k, sa, dc, name, deny_reason);
            return k.complete(pc, r);
        }
    }
    if (tool.kind == .unknown) {
        const msg = std.fmt.allocPrint(sa, "unknown tool \"{s}\". Built-in tools: read, write, edit, bash, grep, glob{s}", .{ name, if (k.ext != null) "; use tool_search to discover more" else "" }) catch "unknown tool";
        return k.complete(pc, .failure(msg));
    }
    if (!s.allows(name)) {
        const msg = std.fmt.allocPrint(sa, "\"{s}\" is not available to the {s} agent", .{ name, if (s.agent.len > 0) s.agent else "current" }) catch "tool not available";
        return k.complete(pc, .failure(msg));
    }
    if (input != .object) return k.complete(pc, .failure("tool input must be a JSON object"));

    var v = gate.check(k, sa, s, tool.class, name, input) catch gate.Verdict{ .decision = .deny, .reason = "out of memory" };
    if (deny_reason.len > 0) v = .{ .decision = .deny, .reason = deny_reason };
    if (v.decision == .ask or v.decision == .review) {
        const pa = p.arena.allocator();
        p.summary = pa.dupe(u8, v.summary) catch "";
        p.suggested = dupeList(pa, v.suggest) catch &.{};
        if (v.decision == .review) return reviewer.start(k, s, name, input, dc.call_id, p, reviewed);
        return askUser(k, p);
    }
    proceed(k, p, v.decision == .allow, v.reason);
}

fn askUser(k: *Kernel, p: *Pending) void {
    const pa = p.arena.allocator();
    const s = p.dc.scope;
    const name = p.tool.name;
    const command = if (p.tool.class == .shell) (pa.dupe(u8, json.str(p.input, "command")) catch "") else "";
    const preview_diff = if (p.tool.class == .write) approvalDiff(k, pa, s, name, p.input) else "";
    hooks.notify(k, s, "approval", p.summary);
    k.requestApproval(s, name, p.summary, p.dc.call_id, command, .{ .diff = preview_diff, .rules = p.suggested }, .init(p, approved));
}

/// The auto-mode reviewer's verdict on a call. A block goes back to the
/// agent with its reason; after too many blocks, or when the reviewer gives
/// no verdict, the user decides instead.
fn reviewed(p: *Pending, k: *Kernel, v: reviewer.Verdict) void {
    const s = p.dc.scope;
    const root = s.root();
    switch (v) {
        .allow => {
            root.review_blocks_row = 0;
            proceed(k, p, true, "");
        },
        .block => |reason| {
            root.review_blocks_row += 1;
            root.review_blocks_total += 1;
            k.noticeFor(s, "auto mode blocked {s}: {s}", .{ util.firstLine(p.summary, 120), util.firstLine(reason, 200) });
            if (root.review_blocks_row >= reviewer.max_blocks_in_row or root.review_blocks_total >= reviewer.max_blocks_total) {
                k.noticeFor(s, "auto mode blocked {d} calls in a row ({d} this session): asking you instead", .{ root.review_blocks_row, root.review_blocks_total });
                p.after_review = true;
                return askUser(k, p);
            }
            const msg = std.fmt.allocPrint(p.arena.allocator(), "{s}{s}. Do not try to get around this block; find a safer way, or ask the user to run or approve it.", .{ reviewer.blocked_prefix, reason }) catch reviewer.blocked_prefix;
            proceed(k, p, false, msg);
        },
        .unavailable => |why| {
            k.noticeFor(s, "auto-mode review unavailable ({s}): asking you instead", .{util.firstLine(why, 200)});
            p.after_review = true;
            askUser(k, p);
        },
    }
}

fn dupeList(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

/// The unified diff a write or edit would make, for the approval prompt.
fn approvalDiff(k: *Kernel, a: Allocator, s: *Scope, name: []const u8, input: json.Value) []const u8 {
    const p = json.str(input, "path");
    const abs = gate.canonicalPath(a, k.io, k.env, s.cwd, p) catch return "";
    const old: ?[]const u8 = Io.Dir.cwd().readFileAlloc(k.io, abs, a, .limited(8 << 20)) catch null;
    const new: []const u8 = if (std.mem.eql(u8, name, "write"))
        json.str(input, "content")
    else blk: {
        var n: usize = 0;
        const ed = tools.applyEdit(a, old orelse return "", json.str(input, "old_string"), json.str(input, "new_string"), json.boolean(input, "replace_all"), &n) catch return "";
        break :blk ed.text;
    };
    const u = diff.unified(a, old orelse "", new, .{ .path = gate.relToCwd(s.cwd, abs), .old_exists = old != null, .max_lines = 400 }) catch return "";
    // file contents go to a terminal: no control sequences
    const out = a.dupe(u8, u.text) catch return "";
    for (out) |*c| {
        if ((c.* < 0x20 and c.* != '\n' and c.* != '\t') or c.* == 0x7f) c.* = '?';
    }
    return out;
}

/// The client answered an approval request.
fn approved(p: *Pending, k: *Kernel, r: Result) void {
    const ans = r.text;
    const yes = std.mem.eql(u8, ans, "yes") or std.mem.eql(u8, ans, "always");
    // approving a call auto mode held back resumes auto mode
    if (yes and p.after_review) p.dc.scope.root().review_blocks_row = 0;
    if (std.mem.eql(u8, ans, "always")) {
        k.allowAlways(p.arena.allocator(), p.dc.scope.cwd, p.suggested);
        return proceed(k, p, true, "");
    }
    if (yes) return proceed(k, p, true, "");
    if (std.mem.eql(u8, ans, "none")) return proceed(k, p, false, if (p.after_review)
        "auto mode held this call back and no interactive client is attached to approve it"
    else
        "this call needs approval but no interactive client is attached (use --yes for auto mode, or --yolo to approve every call)");
    proceed(k, p, false, if (p.dc.scope.cancel.requested()) "cancelled" else "the user denied this call");
}

fn proceed(k: *Kernel, p: *Pending, allow: bool, reason: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const dc = p.dc;
    const s = dc.scope;
    const tool = p.tool;
    const input = p.input;
    const pc: Cont = .init(p, finish);
    // the agent tool announces itself (agent_start); others show a call line
    k.emitFor(s, .{ .kind = .tool_call, .tool_id = dc.call_id, .tool_name = tool.name, .text = preview(sa, tool.name, input), .raw = json.stringify(sa, input) catch "{}" });
    if (!allow) {
        const msg = std.fmt.allocPrint(sa, "permission denied: {s}", .{reason}) catch "permission denied";
        return k.complete(pc, .failure(msg));
    }
    p.ran = true;

    switch (tool.kind) {
        .core => startCore(k, p, pc),
        .agent => subagent.start(k, dc, input, pc),
        .meta, .plugin, .mcp => if (k.ext) |e| e.vtable.start(e.ptr, dc, tool, input, pc) else k.complete(pc, .failure("tool plane not available")),
        .unknown => unreachable,
    }
}

fn startCore(k: *Kernel, p: *Pending, pc: Cont) void {
    const eql = std.mem.eql;
    const s = p.dc.scope;
    const name = p.tool.name;
    const input = p.input;
    const pa = p.arena.allocator();
    const owner = s.root().sid;
    // background shells and their readers live on the main thread
    if (eql(u8, name, "bash") and json.boolean(input, "run_in_background")) {
        const cmd = json.str(input, "command");
        const argv = shellArgv(k, pa, s, input, cmd) catch return k.complete(pc, .failure("out of memory"));
        const out = shells.start(k, pa, owner, cmd, argv, s.cwd);
        // bash_output and bash_kill become callable on the next step
        if (!out.is_error and s.sid.len > 0) _ = k.store.append(pa, s.sid, "tools_activated", "{\"names\":[\"bash_kill\",\"bash_output\"]}", .{}) catch {};
        return k.complete(pc, envelopeResult(pa, out));
    }
    if (eql(u8, name, "bash_output")) return k.complete(pc, envelopeResult(pa, shells.output(k, pa, owner, input)));
    if (eql(u8, name, "bash_kill")) return k.complete(pc, envelopeResult(pa, shells.kill(k, pa, owner, input)));

    var job: CoreJob = .{
        .k = k,
        .name = name,
        .input = input,
        .env = .{ .io = k.io, .env = k.env, .cwd = s.cwd },
        .cancel = &s.cancel,
    };
    if (eql(u8, name, "bash")) {
        job.bash = bashParams(k, pa, s, input) catch return k.complete(pc, .failure("out of memory"));
    } else if (eql(u8, name, "grep") or eql(u8, name, "glob")) {
        // deny / ask rules apply to every file the search reads
        var list: std.ArrayList(@import("rules.zig").Rule) = .empty;
        for (k.cfg.permissions.rules.items) |r| if (r.effect != .allow) list.append(pa, r) catch {};
        job.search_rules = list.items;
    } else if (eql(u8, name, "web_fetch") or eql(u8, name, "web_search")) {
        job.trusted_hosts = dupeList(pa, k.cfg.permissions.trustedHosts(pa) catch &.{}) catch &.{};
    }
    k.spawn(pc, runCore, job);
}

/// The sandbox-wrapped argv for a bash call, its approved `write_paths`
/// added to the write roots.
fn shellArgv(k: *Kernel, a: Allocator, s: *Scope, input: json.Value, cmd: []const u8) Allocator.Error![]const []const u8 {
    const extra = try gate.extraWriteRoots(k, a, s, input);
    return sandbox.wrap(k, a, s, try platform.shellArgv(a, k.io, k.env, cmd), extra);
}

fn bashParams(k: *Kernel, a: Allocator, s: *Scope, input: json.Value) !tools.BashParams {
    const cmd = try a.dupe(u8, json.str(input, "command"));
    const timeout = std.math.clamp(json.intOr(input, "timeout_ms", k.cfg.bash_timeout_ms), 1000, 30 * 60 * 1000);
    return .{
        .io = k.io,
        .cwd = s.cwd,
        .argv = try shellArgv(k, a, s, input, cmd),
        .env = &k.child_env,
        .timeout_ms = @intCast(timeout),
        .cancel = &s.cancel,
    };
}

/// The one-line preview clients show next to a tool call.
pub fn preview(a: Allocator, name: []const u8, input: json.Value) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "write") or eql(u8, name, "edit")) return json.str(input, "path");
    if (eql(u8, name, "bash")) return util.firstLine(json.str(input, "command"), 200);
    if (eql(u8, name, "grep")) {
        const path = json.str(input, "path");
        return std.fmt.allocPrint(a, "{s}{s}{s}", .{ json.str(input, "pattern"), if (path.len > 0) " in " else "", path }) catch json.str(input, "pattern");
    }
    if (eql(u8, name, "glob")) return json.str(input, "pattern");
    if (eql(u8, name, "web_fetch")) return json.str(input, "url");
    if (eql(u8, name, "web_search")) return json.str(input, "query");
    if (eql(u8, name, "bash_output") or eql(u8, name, "bash_kill")) return json.str(input, "id");
    if (eql(u8, name, "codemode")) return util.firstLine(json.str(input, "code"), 200);
    if (eql(u8, name, "tool_search")) return json.str(input, "query");
    if (eql(u8, name, subagent.tool_name)) {
        const to = json.str(input, "to");
        if (to.len > 0) return std.fmt.allocPrint(a, "→ {s}{s}", .{ to, if (json.boolean(input, "stop")) " (stop)" else "" }) catch to;
        const d = json.str(input, "description");
        return std.fmt.allocPrint(a, "{s}{s} · {s}", .{ json.strOr(input, "type", "general"), if (json.boolean(input, "background")) " (background)" else "", if (d.len > 0) d else util.firstLine(json.str(input, "task"), 80) }) catch d;
    }
    return util.firstLine(json.stringify(a, input) catch "", 200);
}

const CoreJob = struct {
    /// Read-only kernel state only (io, env, cfg, http, child_env).
    k: *Kernel,
    name: []const u8,
    input: json.Value,
    env: tools.Env,
    cancel: *const Scope.Cancel,
    bash: ?tools.BashParams = null,
    trusted_hosts: []const []const u8 = &.{},
    search_rules: []const @import("rules.zig").Rule = &.{},
};

/// The largest file whose before/after contents are kept for rewinding.
const max_snapshot = 16 << 20;

fn runCore(a: Allocator, job: CoreJob) Result {
    const eql = std.mem.eql;
    const n = job.name;
    const out: tools.Output = if (eql(u8, n, "read"))
        tools.read(a, job.env, job.input)
    else if (eql(u8, n, "write"))
        tools.write(a, job.env, job.input)
    else if (eql(u8, n, "edit"))
        tools.edit(a, job.env, job.input)
    else if (eql(u8, n, "grep"))
        search.grepTool(a, .{ .io = job.env.io, .env = job.env.env, .cwd = job.env.cwd, .cancel = job.cancel, .rules = job.search_rules, .tool = "grep" }, job.input)
    else if (eql(u8, n, "glob"))
        search.globTool(a, .{ .io = job.env.io, .env = job.env.env, .cwd = job.env.cwd, .cancel = job.cancel, .rules = job.search_rules, .tool = "glob" }, job.input)
    else if (eql(u8, n, "web_fetch"))
        web.fetchTool(a, .{ .k = job.k, .cancel = job.cancel, .trusted_hosts = job.trusted_hosts, .search = job.k.cfg.web_search }, job.input)
    else if (eql(u8, n, "web_search"))
        web.searchTool(a, .{ .k = job.k, .cancel = job.cancel, .search = job.k.cfg.web_search }, job.input)
    else
        tools.bash(a, job.bash.?);
    return envelopeResult(a, out);
}

/// A core tool's output as the dispatch envelope.
fn envelopeResult(a: Allocator, out: tools.Output) Result {
    var b: std.ArrayList(u8) = .empty;
    b.print(a, "{{\"content\":{f}", .{json.fmtString(out.content)}) catch return .failure("out of memory");
    if (out.images.len > 0) {
        b.appendSlice(a, ",\"images\":[") catch {};
        for (out.images, 0..) |img, i| b.print(a, "{s}{{\"media_type\":{f},\"data\":{f}}}", .{ if (i > 0) "," else "", json.fmtString(img.media_type), json.fmtString(img.data) }) catch {};
        b.append(a, ']') catch {};
    }
    if (out.change) |c| {
        const small = c.after.len <= max_snapshot and (c.before == null or c.before.?.len <= max_snapshot);
        b.print(a, ",\"change\":{{\"path\":{f}", .{json.fmtString(c.path)}) catch {};
        if (small) {
            if (c.before) |x| b.print(a, ",\"before\":{f}", .{json.fmtString(media.encodeBase64(a, x) catch "")}) catch {};
            b.print(a, ",\"after\":{f}", .{json.fmtString(media.encodeBase64(a, c.after) catch "")}) catch {};
        } else b.appendSlice(a, ",\"too_large\":true") catch {};
        b.append(a, '}') catch {};
    }
    b.append(a, '}') catch {};
    return .{ .ok = !out.is_error, .text = b.items };
}

fn decodeB64(a: Allocator, s: []const u8) ?[]const u8 {
    const d = std.base64.standard.Decoder;
    const n = d.calcSizeForSlice(s) catch return null;
    const out = a.alloc(u8, n) catch return null;
    d.decode(out, s) catch return null;
    return out;
}

/// Main-thread post-processing shared by every tool kind: unpack the
/// result, store file snapshots, run after_tool hooks, then frame it.
fn finish(p: *Pending, k: *Kernel, r: Result) void {
    const pa = p.arena.allocator();
    const name = p.tool.name;
    var post: Post = .{ .content = r.text, .is_error = !r.ok };
    if (p.ran and p.tool.envelope and r.text.len > 0 and r.text[0] == '{') {
        if (json.parseOrNull(pa, r.text)) |v| if (json.get(v, "content")) |c| if (json.asStr(c)) |text| {
            post.content = text;
            if (json.arr(v, "images").len > 0) post.images = json.get(v, "images").?;
            if (json.get(v, "change")) |ch| post.files = recordChange(k, pa, p.dc.scope.cwd, ch);
        };
    }
    // A sub-agent reports {"report", "footer", "child", "usage"}: the
    // report is the content; the footer stays outside the taint frame.
    if (p.tool.kind == .agent and p.ran) {
        if (json.parseOrNull(pa, r.text)) |v| if (json.get(v, "report") != null) {
            post.content = json.str(v, "report");
            post.footer = json.str(v, "footer");
            post.meta = v;
        };
    }
    post.content = pa.dupe(u8, post.content) catch post.content;
    p.out = post;
    if (p.ran and hooks.any(k, .after_tool)) {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const s = p.dc.scope;
        const payload = json.object(scratch.allocator(), .{
            .event = "after_tool",
            .name = name,
            .input = p.input,
            .content = util.truncateMiddle(scratch.allocator(), post.content, 64 << 10) catch post.content,
            .is_error = post.is_error,
            .origin = p.dc.origin.name(),
            .session_id = s.sid,
            .agent = s.agent,
        }) catch json.emptyObject();
        return hooks.run(k, s, .after_tool, payload, name, .init(p, afterHooks));
    }
    deliver(p, k);
}

/// Stores a write/edit's snapshots; returns the `files` entry list.
fn recordChange(k: *Kernel, a: Allocator, cwd: []const u8, ch: json.Value) json.Value {
    var files = json.emptyArray(a);
    const path = json.str(ch, "path");
    if (path.len == 0 or json.boolean(ch, "too_large")) return .null;
    const before: ?[]const u8 = if (json.get(ch, "before")) |b| (if (json.asStr(b)) |x| decodeB64(a, x) else null) else null;
    const after = decodeB64(a, json.str(ch, "after")) orelse return .null;
    const bh: ?[64]u8 = if (before) |x| (k.store.putBlob(x) catch return .null) else null;
    const ah = k.store.putBlob(after) catch return .null;
    var entry = json.object(a, .{ .path = path, .after = a.dupe(u8, &ah) catch return .null }) catch return .null;
    // relative to the agent's directory, so a checkpoint restores elsewhere
    const rel = gate.relToCwd(cwd, path);
    if (rel.len < path.len) entry.object.put(a, "rel", .{ .string = rel }) catch {};
    entry.object.put(a, "before", if (bh) |h| .{ .string = a.dupe(u8, &h) catch return .null } else .null) catch {};
    json.push(&files, entry) catch {};
    return files;
}

fn afterHooks(p: *Pending, k: *Kernel, r: Result) void {
    const pa = p.arena.allocator();
    if (json.parseOrNull(pa, r.text)) |v| {
        if (json.get(v, "content")) |c| if (json.asStr(c)) |text| {
            p.out.content = pa.dupe(u8, text) catch p.out.content;
        };
        const add = json.str(v, "append");
        if (add.len > 0) p.out.content = std.fmt.allocPrint(pa, "{s}\n[after_tool hook]\n{s}", .{ p.out.content, add }) catch p.out.content;
    }
    deliver(p, k);
}

fn deliver(p: *Pending, k: *Kernel) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const name = p.tool.name;
    const post = p.out;
    var content = secrets.redact(&k.secrets, sa, k.io, post.content) catch post.content;
    const s = p.dc.scope;
    // Output too long for the model's context is saved whole; the model
    // gets its beginning and end and the path to page through the rest.
    // (Codemode scripts and plugins filter output themselves: they get it
    // cut in the middle.)
    var note: []const u8 = "";
    if (p.dc.origin == .loop and content.len > tools.max_output) {
        if (spill.spill(sa, k.io, k.cfg.data_dir, s.sid, p.dc.call_id, name, content)) |sp| {
            content = sp.preview;
            note = sp.note;
        } else content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    } else content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    // Only results headed straight back to the model are framed. Codemode
    // scripts and plugins get raw results; their own output is framed as a
    // whole when it reaches the model.
    if (p.tool.taint and p.ran and p.dc.origin == .loop) {
        const source = if (post.meta) |v| (std.fmt.allocPrint(sa, "agent:{s}", .{json.str(v, "agent")}) catch name) else name;
        content = gate.taintWrap(sa, source, content) catch content;
    }
    // the caller's copy: plugins get the report alone (its usage is a field)
    const for_caller = content;
    // the harness's own note stays outside the frame
    if (note.len > 0) content = std.mem.concat(sa, u8, &.{ content, "\n", note }) catch content;
    if (post.footer.len > 0) content = std.mem.concat(sa, u8, &.{ content, "\n", post.footer }) catch content;
    const is_error = post.is_error;
    k.emitFor(s, .{ .kind = .tool_result, .tool_id = p.dc.call_id, .tool_name = name, .text = content, .is_error = is_error });
    if (p.dc.origin != .loop and s.sid.len > 0) {
        // Inner calls (Codemode / plugins) are still part of the audit trail
        // (and their file changes rewind like any other).
        var payload: std.ArrayList(u8) = .empty;
        payload.print(sa, "{{\"name\":{f},\"origin\":\"{s}\",\"is_error\":{},\"content\":{f}", .{
            json.fmtString(name), p.dc.origin.name(), is_error, json.fmtString(content),
        }) catch {};
        if (post.files != .null) payload.print(sa, ",\"files\":{f}", .{json.fmtValue(post.files)}) catch {};
        // a sub-agent started from Codemode or a plugin: rewind follows it
        if (post.meta) |v| payload.print(sa, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        payload.append(sa, '}') catch {};
        _ = k.store.append(sa, s.sid, "inner_tool_call", payload.items, .{ .tainted = p.tool.taint }) catch {};
    }
    var out: std.ArrayList(u8) = .empty;
    out.print(sa, "{{\"content\":{f},\"is_error\":{}", .{ json.fmtString(if (p.dc.origin == .plugin) for_caller else content), is_error }) catch {};
    if (post.images != .null and p.dc.origin == .loop) out.print(sa, ",\"images\":{f}", .{json.fmtValue(post.images)}) catch {};
    if (post.files != .null) out.print(sa, ",\"files\":{f}", .{json.fmtValue(post.files)}) catch {};
    // a sub-agent's result names its session and usage (recorded on the
    // tool_result event)
    if (post.meta) |v| {
        out.print(sa, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        if (json.get(v, "usage")) |u| out.print(sa, ",\"usage\":{f}", .{json.fmtValue(u)}) catch {};
    }
    out.append(sa, '}') catch {};
    const cont = p.cont;
    p.arena.deinit();
    k.gpa.destroy(p);
    s.release();
    cont.run(k, .success(out.items));
}
