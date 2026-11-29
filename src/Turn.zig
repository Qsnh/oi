//! One agent turn as a state machine. A turn never blocks: each state
//! starts asynchronous work (a model stream, a batch of tools, a hook chain)
//! and returns; the work's continuation advances the turn on the main
//! thread. Any number of turns (root agents on different sessions and their
//! sub-agents) can therefore advance side by side on one kernel pump.
//!
//!     step ─▶ compact? ─▶ model ─▶ no tool_use ─▶ finish
//!       ▲                   │ tool_use
//!       └──── record ◀── tools (all calls of the turn, in parallel)
//!
//! Each step rebuilds the model context from the session's event path, so
//! rewinds, branches and resumes need no extra state. A step's arena is
//! used by its stream worker or by the main thread, never both at once:
//! while a model call is in flight the turn touches nothing but the deltas,
//! which arrive as copies through the completion queue.

const Turn = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const util = @import("util.zig");
const llm = @import("llm.zig");
const dispatch = @import("dispatch.zig");
const agent = @import("agent.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");
const subagent = @import("subagent.zig");
const TurnResult = agent.TurnResult;

k: *Kernel,
/// Retained for the turn's lifetime.
scope: *Scope,
max_steps: u32,
step: u32 = 0,
/// Per-step allocations (reset at every step).
step_arena: std.heap.ArenaAllocator,
/// The final result's strings.
keep: std.heap.ArenaAllocator,
total: TurnResult = .{},
/// The current model call's result (in the step arena).
res: llm.Result = .{},
path: []const Store.Event = &.{},
messages: json.Value = .null,
slots: []Slot = &.{},
/// Slots still running, plus one while dispatch is in progress.
remaining: usize = 0,
/// The step budget ran out: one last step to write the report, tools off.
wrap_up: bool = false,
done: bool = false,
result: TurnResult = .{},
on_done: Kernel.Cont = .none,
stream_ctx: StreamCtx = undefined,
/// The user event this turn started with ("" when it continued the head).
user_event_id: []const u8 = "",
/// The current step's model message id (clients group deltas by it).
message_id: []const u8 = "",

pub const Options = struct {
    /// A new user message; null continues from the session head (after a
    /// steer event, or a sub-agent whose first event is already recorded).
    text: ?[]const u8 = null,
    /// Runs on the main thread when the turn finishes. Its owner reads
    /// `result` and then calls `destroy`. With no continuation, whoever
    /// polls `done` does.
    on_done: Kernel.Cont = .none,
    /// Stored on the user event (hex digest of an idempotency key), so a
    /// retried submission can be recognised.
    key: []const u8 = "",
};

pub const Error = error{ OutOfMemory, Busy, Store };

/// Starts a turn in `scope` (retained until the turn finishes). The first
/// step runs on the next pump tick.
pub fn start(k: *Kernel, scope: *Scope, opts: Options) Error!*Turn {
    if (scope.turn != null) return error.Busy;
    const t = try k.gpa.create(Turn);
    t.* = .{
        .k = k,
        .scope = scope,
        .max_steps = if (scope.max_steps > 0) scope.max_steps else k.cfg.max_steps,
        .step_arena = .init(k.gpa),
        .keep = .init(k.gpa),
        .on_done = opts.on_done,
    };
    t.stream_ctx = .{ .t = t };
    if (opts.text) |text| {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const payload = (if (opts.key.len > 0)
            std.fmt.allocPrint(a, "{{\"text\":{f},\"key\":{f}}}", .{ json.fmtString(text), json.fmtString(opts.key) })
        else
            std.fmt.allocPrint(a, "{{\"text\":{f}}}", .{json.fmtString(text)})) catch {
            t.destroy();
            return error.OutOfMemory;
        };
        const ev = k.store.append(a, scope.sid, "user", payload, .{}) catch {
            t.destroy();
            return error.Store;
        };
        t.user_event_id = t.keep.allocator().dupe(u8, ev.id) catch "";
        k.store.setTitle(scope.sid, util.firstLine(text, 80));
    }
    scope.retain();
    scope.turn = t;
    if (k.ext) |e| e.vtable.announce(e.ptr, scope.sid);
    k.complete(.init(t, begin), .success(""));
    return t;
}

/// Frees a finished turn.
pub fn destroy(t: *Turn) void {
    const k = t.k;
    t.step_arena.deinit();
    t.keep.deinit();
    k.gpa.destroy(t);
}

fn begin(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    if (t.scope.isRoot()) k.emitFor(t.scope, .{ .kind = .turn_start, .text = t.user_event_id });
    t.beginStep();
}

fn beginStep(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (s.cancel.requested()) return t.finish("cancelled", "");
    // follow-ups from a parent, finished background agents' reports
    subagent.beforeStep(k, s);
    if (k.cfg.budget_usd > 0 and rootCost(s) >= k.cfg.budget_usd) {
        k.noticeFor(s, "cost budget reached (${d:.2} of ${d:.2}); stopping", .{ rootCost(s), k.cfg.budget_usd });
        return t.finish("budget", "the cost budget (budget_usd) is used up");
    }
    if (t.step >= t.max_steps) {
        if (s.isRoot() or t.wrap_up) return t.finish("max_steps", "");
        // A sub-agent always gets to report: one more step, tools off.
        t.wrap_up = true;
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        _ = k.store.append(scratch.allocator(), s.sid, "steer", "{\"text\":\"Step budget reached. Do not call any more tools. Write your final report now: what you found, what you changed, and what is unfinished.\"}", .{}) catch {};
    }
    _ = t.step_arena.reset(.retain_capacity);
    t.res = .{};
    const a = t.step_arena.allocator();
    t.path = k.store.headPath(a, s.sid) catch return t.finish("error", "session vanished");
    if (agent.needsCompaction(k, t.path)) return t.startCompaction();
    t.startModel();
}

/// Cost so far of the agent tree this scope belongs to: every running turn
/// up the chain (each one already includes its finished children).
fn rootCost(s: *Scope) f64 {
    var sum: f64 = 0;
    var x: ?*Scope = s;
    while (x) |y| : (x = y.parent) {
        if (y.turn) |p| sum += @as(*Turn, @ptrCast(@alignCast(p))).total.cost_usd;
    }
    return sum;
}

// ---- compaction ------------------------------------------------------------------

fn startCompaction(t: *Turn) void {
    const k = t.k;
    const a = t.step_arena.allocator();
    const req = agent.compactionRequest(k, a, t.scope, t.path) catch return t.startModel();
    k.noticeFor(t.scope, "compacting context ({d} input tokens)", .{agent.lastInputTokens(t.path)});
    llm.start(k, a, req, .{}, &t.res, .init(t, compacted));
}

fn compacted(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const a = t.step_arena.allocator();
    if (t.res.err.len > 0) {
        k.noticeFor(t.scope, "compaction failed: {s}", .{t.res.err});
    } else {
        agent.recordCompaction(k, a, t.scope.sid, t.path, t.res) catch {};
        t.total.addUsage(usageOf(t.res));
        t.path = k.store.headPath(a, t.scope.sid) catch t.path;
    }
    t.res = .{};
    t.startModel();
}

// ---- the model call ----------------------------------------------------------------

fn startModel(t: *Turn) void {
    const k = t.k;
    const a = t.step_arena.allocator();
    t.messages = agent.buildMessages(a, t.path) catch return t.finish("error", "out of memory");
    if (k.ext) |e| {
        if (e.vtable.transform_messages(e.ptr, t.scope.sid, t.messages, .init(t, transformed))) return;
    }
    t.sendModel();
}

/// before_model hooks settled: Result text is {"messages": [...]} when a
/// hook replaced them, "" when nothing changed; failures keep the original.
fn transformed(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    if (!r.ok) {
        k.noticeFor(t.scope, "before_model hook failed ({s}); using the unmodified context", .{util.firstLine(r.text, 200)});
    } else if (r.text.len > 0) {
        const a = t.step_arena.allocator();
        if (json.parseOrNull(a, r.text)) |v| if (json.get(v, "messages")) |m| {
            if (m == .array and m.array.items.len > 0) t.messages = m;
        };
    }
    t.sendModel();
}

fn sendModel(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    t.message_id = util.newId(a, k.io, "m_") catch "";
    const req: llm.Request = .{
        .system = agent.systemPrompt(k, a, s) catch return t.finish("error", "out of memory"),
        .messages = t.messages,
        .tools = agent.activeTools(k, a, s, t.path) catch return t.finish("error", "out of memory"),
        .model = s.model,
        .effort = s.effort,
        .cache_key = s.cache_key,
        .agent = s.agent,
        .session_id = s.sid,
        .cancel = &s.cancel,
    };
    llm.start(k, a, req, .{ .ctx = &t.stream_ctx, .on_text = StreamCtx.onText, .on_thinking = StreamCtx.onThinking }, &t.res, .init(t, modelDone));
}

fn usageOf(r: llm.Result) TurnResult {
    return .{ .tokens_in = r.tokens_in, .tokens_out = r.tokens_out, .cache_read = r.cache_read, .cost_usd = r.cost_usd };
}

fn modelDone(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const s = t.scope;
    const a = t.step_arena.allocator();
    const res = t.res;
    if (res.err.len > 0) {
        if (std.mem.eql(u8, res.err, "cancelled") or s.cancel.requested()) return t.finish("cancelled", "");
        k.emitFor(s, .{ .kind = .@"error", .text = res.err, .is_error = true });
        return t.finish("error", res.err);
    }
    // Record the assistant turn verbatim (thinking blocks and signatures
    // included: they must be echoed back unchanged).
    agent.recordAssistant(k, a, s, res, t.message_id) catch |e| switch (e) {
        error.OutOfMemory => return t.finish("error", "out of memory"),
        else => return t.finish("error", k.store.errmsg()),
    };
    t.total.addUsage(usageOf(res));

    if (std.mem.eql(u8, res.stop_reason, "refusal")) {
        k.emitFor(s, .{ .kind = .notice, .text = "the model declined this request (stop_reason: refusal)" });
        return t.finish("refusal", "");
    }
    // the server paused a long turn: send it back to continue
    if (std.mem.eql(u8, res.stop_reason, "pause_turn")) return t.nextStep();

    const uses = agent.toolUses(a, agent.effectiveContent(a, res.content) catch res.content) catch return t.finish("error", "out of memory");
    // after the step budget ran out, the report is the last step
    if (uses.len == 0) return t.finish(if (t.wrap_up) "max_steps" else res.stop_reason, "");

    // Run every tool_use in parallel; results are recorded in request order
    // so the history is deterministic regardless of completion order.
    t.slots = a.alloc(Slot, uses.len) catch return t.finish("error", "out of memory");
    t.remaining = uses.len + 1; // +1: dispatch in progress
    for (uses, t.slots) |u, *slot| {
        slot.* = .{ .t = t, .id = json.str(u, "id"), .name = json.str(u, "name") };
        if (res.invalid_inputs.get(slot.id)) |raw| {
            slot.result = std.fmt.allocPrint(a, "{{\"content\":\"INVALID_JSON: the tool input could not be parsed ({d} bytes received). Re-issue the call with valid JSON.\",\"is_error\":true}}", .{raw.len}) catch "";
            t.settleOne();
            continue;
        }
        if (std.mem.eql(u8, res.stop_reason, "max_tokens")) {
            slot.result = "{\"content\":\"the response hit max_tokens before this tool call was complete; it was not executed. Re-issue it.\",\"is_error\":true}";
            t.settleOne();
            continue;
        }
        if (t.wrap_up) {
            slot.result = "{\"content\":\"not executed: the step budget is used up. Report now without tools.\",\"is_error\":true}";
            t.settleOne();
            continue;
        }
        dispatch.start(k, .{ .scope = s, .origin = .loop, .call_id = slot.id }, slot.name, json.get(u, "input") orelse json.emptyObject(), .init(slot, Slot.done));
    }
    t.settleOne();
}

fn settleOne(t: *Turn) void {
    t.remaining -= 1;
    if (t.remaining == 0) t.toolsDone();
}

fn toolsDone(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    for (t.slots) |sl| {
        const v = json.parseOrNull(a, sl.result) orelse json.emptyObject();
        var payload: std.ArrayList(u8) = .empty;
        payload.print(a, "{{\"tool_use_id\":{f},\"name\":{f},\"content\":{f},\"is_error\":{}", .{
            json.fmtString(sl.id), json.fmtString(sl.name), json.fmtString(json.str(v, "content")), json.boolean(v, "is_error"),
        }) catch return t.finish("error", "out of memory");
        // sub-agent results carry the child session and its usage
        if (json.str(v, "child").len > 0) payload.print(a, ",\"child\":{f}", .{json.fmtString(json.str(v, "child"))}) catch {};
        if (json.get(v, "usage")) |u| payload.print(a, ",\"usage\":{f}", .{json.fmtValue(u)}) catch {};
        payload.append(a, '}') catch {};
        _ = k.store.append(a, s.sid, "tool_result", payload.items, .{ .tainted = true }) catch {};
    }
    if (s.cancel.requested()) return t.finish("cancelled", "");
    if (t.wrap_up) return t.finish("max_steps", "");
    t.nextStep();
}

fn nextStep(t: *Turn) void {
    t.step += 1;
    t.beginStep();
}

/// Adds a sub-agent's usage to this turn (the parent pays for its children).
pub fn addChildUsage(t: *Turn, r: TurnResult) void {
    t.total.addUsage(r);
}

fn finish(t: *Turn, stop_reason: []const u8, err: []const u8) void {
    const k = t.k;
    const s = t.scope;
    const ka = t.keep.allocator();
    var r = t.total;
    r.stop_reason = ka.dupe(u8, stop_reason) catch "error";
    r.err = ka.dupe(u8, err) catch "";
    r.steps = @min(t.step + 1, t.max_steps + @intFromBool(t.wrap_up));
    if (std.mem.eql(u8, stop_reason, "cancelled") and t.step == 0 and t.res.id.len == 0) r.steps = 0;
    t.result = r;
    t.done = true;
    s.turn = null;
    if (s.isRoot()) {
        k.emitFor(s, .{ .kind = .turn_end, .text = r.stop_reason, .is_error = r.err.len > 0, .tokens_in = r.tokens_in, .tokens_out = r.tokens_out, .cost_usd = r.cost_usd });
    }
    const cont = t.on_done;
    // release before the continuation: it may destroy the turn
    s.release();
    t.scope = undefined;
    cont.run(k, .success(""));
}

const Slot = struct {
    t: *Turn,
    id: []const u8,
    name: []const u8,
    result: []const u8 = "",

    fn done(sl: *Slot, _: *Kernel, r: Kernel.Result) void {
        // continuations run on the main thread while no model call is in
        // flight for this turn: the step arena is free to use
        sl.result = sl.t.step_arena.allocator().dupe(u8, r.text) catch "";
        sl.t.settleOne();
    }
};

const StreamCtx = struct {
    t: *Turn,

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.t.k.emitFor(c.t.scope, .{ .kind = .text, .text = s, .message_id = c.t.message_id });
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.t.k.emitFor(c.t.scope, .{ .kind = .thinking, .text = s, .message_id = c.t.message_id });
    }
};
