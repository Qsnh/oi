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
const Kernel = @import("Kernel.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Kind = enum { unknown, core, meta, plugin, mcp };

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
    sid: []const u8 = "",
    origin: Origin = .loop,
    /// tool_use id when origin == .loop.
    call_id: []const u8 = "",
};

pub fn resolve(k: *Kernel, name: []const u8) Resolved {
    const eql = std.mem.eql;
    if (eql(u8, name, "read")) return .{ .kind = .core, .class = .read, .name = name, .taint = true };
    if (eql(u8, name, "write") or eql(u8, name, "edit")) return .{ .kind = .core, .class = .write, .name = name };
    if (eql(u8, name, "bash")) return .{ .kind = .core, .class = .shell, .name = name, .taint = true };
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
    k.complete(.init(st, struct {
        fn run(s: *Before, kk: *Kernel, _: Result) void {
            const copy = s.*;
            kk.gpa.destroy(s);
            start(kk, copy.dc, copy.name, copy.input, copy.cont);
        }
    }.run), .success(""));
}

const Pending = struct {
    dc: Ctx,
    tool: Resolved,
    cont: Cont,
    /// The tool actually executed (vs. denied / unknown).
    ran: bool = false,
    /// Per-call state that must outlive the job (the bash argv).
    arena: std.heap.ArenaAllocator,
};

fn startGated(k: *Kernel, dc: Ctx, name: []const u8, input: json.Value, cont: Cont, deny_reason: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const tool = resolve(k, name);
    const p = k.gpa.create(Pending) catch return cont.run(k, .failure("out of memory"));
    p.* = .{ .dc = dc, .tool = tool, .cont = cont, .arena = .init(k.gpa) };
    const pc: Cont = .init(p, finish);

    if (k.replay != null) {
        // recorded results only
        const r = replay.tool(k, sa, dc, name, deny_reason);
        return k.complete(pc, r);
    }
    if (tool.kind == .unknown) {
        const msg = std.fmt.allocPrint(sa, "unknown tool \"{s}\". Built-in tools: read, write, edit, bash{s}", .{ name, if (k.ext != null) "; use tool_search to discover more" else "" }) catch "unknown tool";
        return k.complete(pc, .failure(msg));
    }
    if (input != .object) return k.complete(pc, .failure("tool input must be a JSON object"));

    var v = gate.check(k, sa, tool.class, name, input) catch gate.Verdict{ .decision = .deny, .reason = "out of memory" };
    if (deny_reason.len > 0) v = .{ .decision = .deny, .reason = deny_reason };
    if (v.decision == .ask) {
        var ans: Kernel.AskAnswer = .no;
        if (k.asker) |asker| {
            ans = asker.ask(dc.sid, name, v.summary);
        } else {
            v.reason = "this call needs approval but no interactive client is attached (use --yes or permission_mode=auto)";
        }
        switch (ans) {
            .always => {
                k.allowAlways(name);
                v.decision = .allow;
            },
            .yes => v.decision = .allow,
            .no => {
                v.decision = .deny;
                if (v.reason.len == 0) v.reason = "the user denied this call";
            },
        }
    }
    const preview_text = preview(sa, name, input);
    k.emit(.{ .kind = .tool_call, .session_id = dc.sid, .tool_id = dc.call_id, .tool_name = name, .text = preview_text });
    if (v.decision == .deny) {
        const msg = std.fmt.allocPrint(sa, "permission denied: {s}", .{v.reason}) catch "permission denied";
        return k.complete(pc, .failure(msg));
    }
    p.ran = true;

    switch (tool.kind) {
        .core => {
            const job: CoreJob = .{
                .name = tool.name,
                .input = input,
                .env = .{ .io = k.io, .env = k.env, .cwd = k.cfg.cwd },
                .bash = if (std.mem.eql(u8, tool.name, "bash")) bashParams(k, p.arena.allocator(), input) catch return k.complete(pc, .failure("out of memory")) else null,
            };
            k.spawn(pc, runCore, job);
        },
        .meta, .plugin, .mcp => if (k.ext) |e| e.vtable.start(e.ptr, dc, tool, input, pc) else k.complete(pc, .failure("tool plane not available")),
        .unknown => unreachable,
    }
}

fn bashParams(k: *Kernel, a: Allocator, input: json.Value) !tools.BashParams {
    const cmd = try a.dupe(u8, json.str(input, "command"));
    const timeout = std.math.clamp(json.intOr(input, "timeout_ms", k.cfg.bash_timeout_ms), 1000, 30 * 60 * 1000);
    return .{
        .io = k.io,
        .cwd = k.cfg.cwd,
        .argv = try sandbox.wrap(k, a, try platform.shellArgv(a, k.io, k.env, cmd)),
        .env = &k.child_env,
        .timeout_ms = @intCast(timeout),
        .cancel = &k.cancel,
    };
}

/// The one-line preview clients show next to a tool call.
pub fn preview(a: Allocator, name: []const u8, input: json.Value) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, name, "read") or eql(u8, name, "write") or eql(u8, name, "edit")) return json.str(input, "path");
    if (eql(u8, name, "bash")) return util.firstLine(json.str(input, "command"), 200);
    if (eql(u8, name, "codemode")) return util.firstLine(json.str(input, "code"), 200);
    if (eql(u8, name, "tool_search")) return json.str(input, "query");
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
    var content = secrets.redact(&k.secrets, sa, k.io, r.text) catch r.text;
    content = util.truncateMiddle(sa, content, tools.max_output) catch content;
    // Only results headed straight back to the model are framed. Codemode
    // scripts and plugins get raw results; their own output is framed as a
    // whole when it reaches the model.
    if (p.tool.taint and p.ran and p.dc.origin == .loop) {
        content = gate.taintWrap(sa, name, content) catch content;
    }
    const is_error = !r.ok;
    k.emit(.{ .kind = .tool_result, .session_id = p.dc.sid, .tool_id = p.dc.call_id, .tool_name = name, .text = content, .is_error = is_error });
    if (p.dc.origin != .loop and p.dc.sid.len > 0) {
        // Inner calls (Codemode / plugins) are still part of the audit trail.
        const payload = std.fmt.allocPrint(sa, "{{\"name\":{f},\"origin\":\"{s}\",\"is_error\":{},\"content\":{f}}}", .{
            json.fmtString(name), p.dc.origin.name(), is_error, json.fmtString(content),
        }) catch "{}";
        _ = k.store.append(sa, p.dc.sid, "inner_tool_call", payload, .{ .tainted = p.tool.taint }) catch {};
    }
    const out = std.fmt.allocPrint(sa, "{{\"content\":{f},\"is_error\":{}}}", .{ json.fmtString(content), is_error }) catch "{\"content\":\"out of memory\",\"is_error\":true}";
    const cont = p.cont;
    p.arena.deinit();
    k.gpa.destroy(p);
    cont.run(k, .success(out));
}
