//! Tool dispatch. One entry point for every caller (native loop, Codemode
//! scripts, plugins): resolve the tool, ask the capability gate, run it on
//! the right plane, then redact secrets and taint-frame the output before it
//! can re-enter model context.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const tools = @import("tools.zig");
const sandbox = @import("sandbox.zig");
const platform = @import("platform.zig");
const replay = @import("replay.zig");
const secrets = @import("secrets.zig");
const subagent = @import("subagent.zig");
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

pub fn resolve(k: *Kernel, name: []const u8) Resolved {
    const eql = std.mem.eql;
    if (eql(u8, name, "read")) return .{ .kind = .core, .class = .read, .name = name, .taint = true };
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return .{ .kind = .core, .class = .write, .name = name };
    if (eql(u8, name, "bash")) return .{ .kind = .core, .class = .shell, .name = name, .taint = true };
    // a sub-agent's report is written after reading untrusted data
    if (eql(u8, name, subagent.tool_name)) return .{ .kind = .agent, .class = .meta, .name = name, .taint = true };
    if (k.ext) |e| {
        if (e.vtable.resolve(e.ptr, name)) |r| return r;
    }
    return .{ .kind = .unknown, .name = name };
}

/// Starts a tool call; `cont` receives Result{ok=true, text={"content":..,"is_error":..}}.
/// Plugin before_tool hooks run first (they may deny or rewrite the input);
/// the capability gate always runs afterwards on whatever input survives.
/// `name`, `input` and `dc` strings must stay valid until `cont` runs.
pub fn start(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont) void {
    // held until `finish`: the call may outlive whoever started it
    dc.scope.retain();
    if (k.ext) |e| {
        const st = k.gpa.create(Before) catch return startGated(k, dc, name, input, cont, "out of memory");
        st.* = .{ .dc = dc, .name = name, .input = input, .cont = cont };
        if (e.vtable.before_tool(e.ptr, dc, name, input, .init(st, Before.done))) return;
        k.gpa.destroy(st);
    }
    startGated(k, dc, name, input, cont, "");
}

const Before = struct {
    dc: Ctx,
    name: []const u8,
    input: json.Value,
    cont: Cont,
    /// Keeps a rewritten input alive until the tool finishes.
    arena: ?std.heap.ArenaAllocator = null,

    fn done(st: *Before, k: *Kernel, r: Result) void {
        defer k.gpa.destroy(st);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        if (!r.ok) {
            // a throwing policy hook fails closed
            const why = std.fmt.allocPrint(sa, "before_tool hook failed: {s}", .{util.firstLine(r.text, 300)}) catch "before_tool hook failed";
            return startGated(k, st.dc, st.name, st.input, st.cont, why);
        }
        const v = json.parseOrNull(sa, r.text) orelse json.emptyObject();
        const reason = json.str(v, "deny");
        if (reason.len > 0) {
            const why = std.fmt.allocPrint(sa, "blocked by plugin policy: {s}", .{reason}) catch "blocked by plugin policy";
            return startGated(k, st.dc, st.name, st.input, st.cont, why);
        }
        if (json.get(v, "input")) |rewritten| {
            // the rewritten input must outlive this continuation
            const owned = Owned.create(k, rewritten, st.cont) catch return startGated(k, st.dc, st.name, st.input, st.cont, "out of memory");
            return startGated(k, st.dc, st.name, owned.input, .init(owned, Owned.done), "");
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
    /// approval summary).
    arena: std.heap.ArenaAllocator,
    reason: []const u8 = "",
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
        if (!(st.deep and tool.kind == .agent and deny_reason.len == 0)) {
            const r = replay.tool(k, sa, dc, name, deny_reason);
            return k.complete(pc, r);
        }
    }
    if (tool.kind == .unknown) {
        const msg = std.fmt.allocPrint(sa, "unknown tool \"{s}\". Built-in tools: read, write, edit, bash{s}", .{ name, if (k.ext != null) "; use tool_search to discover more" else "" }) catch "unknown tool";
        return k.complete(pc, .failure(msg));
    }
    if (!s.allows(name)) {
        const msg = std.fmt.allocPrint(sa, "\"{s}\" is not available to the {s} agent", .{ name, if (s.agent.len > 0) s.agent else "current" }) catch "tool not available";
        return k.complete(pc, .failure(msg));
    }
    if (input != .object) return k.complete(pc, .failure("tool input must be a JSON object"));

    var v = gate.check(k, sa, s, tool.class, name, input) catch gate.Verdict{ .decision = .deny, .reason = "out of memory" };
    if (deny_reason.len > 0) v = .{ .decision = .deny, .reason = deny_reason };
    if (v.decision == .ask) {
        const pa = p.arena.allocator();
        const summary = pa.dupe(u8, v.summary) catch "";
        const command = if (tool.class == .shell) (pa.dupe(u8, json.str(input, "command")) catch "") else "";
        return k.requestApproval(s, name, summary, dc.call_id, command, .init(p, approved));
    }
    proceed(k, p, v.decision == .allow, v.reason);
}

/// The client answered an approval request.
fn approved(p: *Pending, k: *Kernel, r: Result) void {
    const ans = r.text;
    if (std.mem.eql(u8, ans, "always")) {
        k.allowAlways(p.tool.name);
        return proceed(k, p, true, "");
    }
    if (std.mem.eql(u8, ans, "yes")) return proceed(k, p, true, "");
    if (std.mem.eql(u8, ans, "none")) return proceed(k, p, false, "this call needs approval but no interactive client is attached (use --yes or permission_mode=auto)");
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
        .core => {
            const job: CoreJob = .{
                .name = tool.name,
                .input = input,
                .env = .{ .io = k.io, .env = k.env, .cwd = s.cwd },
                .bash = if (std.mem.eql(u8, tool.name, "bash")) bashParams(k, p.arena.allocator(), s, input) catch return k.complete(pc, .failure("out of memory")) else null,
            };
            k.spawn(pc, runCore, job);
        },
        .agent => subagent.start(k, dc, input, pc),
        .meta, .plugin, .mcp => if (k.ext) |e| e.vtable.start(e.ptr, dc, tool, input, pc) else k.complete(pc, .failure("tool plane not available")),
        .unknown => unreachable,
    }
}

fn bashParams(k: *Kernel, a: Allocator, s: *Scope, input: json.Value) !tools.BashParams {
    const cmd = try a.dupe(u8, json.str(input, "command"));
    const timeout = std.math.clamp(json.intOr(input, "timeout_ms", k.cfg.bash_timeout_ms), 1000, 30 * 60 * 1000);
    return .{
        .io = k.io,
        .cwd = s.cwd,
        .argv = try sandbox.wrap(k, a, s, try platform.shellArgv(a, k.io, k.env, cmd)),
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
    name: []const u8,
    input: json.Value,
    env: tools.Env,
    bash: ?tools.BashParams,
};

fn runCore(a: Allocator, job: CoreJob) Result {
    const eql = std.mem.eql;
    const out: tools.Output = if (eql(u8, job.name, "read"))
        tools.read(a, job.env, job.input)
    else if (eql(u8, job.name, "write"))
        tools.write(a, job.env, job.input)
    else if (eql(u8, job.name, "edit"))
        tools.edit(a, job.env, job.input)
    else
        tools.bash(a, job.bash.?);
    return .{ .ok = !out.is_error, .text = out.content };
}

/// Main-thread post-processing shared by every tool kind.
fn finish(p: *Pending, k: *Kernel, r: Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const name = p.tool.name;
    // A sub-agent reports {"report", "footer", "child", "usage"}: the report
    // is the content; the footer stays outside the taint frame.
    var raw = r.text;
    var footer: []const u8 = "";
    var meta: ?json.Value = null;
    if (p.tool.kind == .agent and p.ran) {
        if (json.parseOrNull(sa, r.text)) |v| if (json.get(v, "report") != null) {
            raw = json.str(v, "report");
            footer = json.str(v, "footer");
            meta = v;
        };
    }
    var content = secrets.redact(&k.secrets, sa, k.io, raw) catch raw;
    content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    // Only results headed straight back to the model are framed. Codemode
    // scripts and plugins get raw results; their own output is framed as a
    // whole when it reaches the model.
    if (p.tool.taint and p.ran and p.dc.origin == .loop) {
        const source = if (meta) |v| (std.fmt.allocPrint(sa, "agent:{s}", .{json.str(v, "agent")}) catch name) else name;
        content = gate.taintWrap(sa, source, content) catch content;
    }
    if (footer.len > 0) content = std.mem.concat(sa, u8, &.{ content, "\n", footer }) catch content;
    const is_error = !r.ok;
    const s = p.dc.scope;
    k.emitFor(s, .{ .kind = .tool_result, .tool_id = p.dc.call_id, .tool_name = name, .text = content, .is_error = is_error });
    if (p.dc.origin != .loop and s.sid.len > 0) {
        // Inner calls (Codemode / plugins) are still part of the audit trail.
        const payload = std.fmt.allocPrint(sa, "{{\"name\":{f},\"origin\":\"{s}\",\"is_error\":{},\"content\":{f}}}", .{
            json.fmtString(name), p.dc.origin.name(), is_error, json.fmtString(content),
        }) catch "{}";
        _ = k.store.append(sa, s.sid, "inner_tool_call", payload, .{ .tainted = p.tool.taint }) catch {};
    }
    var out: std.ArrayList(u8) = .empty;
    out.print(sa, "{{\"content\":{f},\"is_error\":{}", .{ json.fmtString(content), is_error }) catch {};
    // a sub-agent's result names its session and usage (recorded on the
    // tool_result event)
    if (meta) |v| {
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
