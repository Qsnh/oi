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
const hooks = @import("hooks.zig");
const expand = @import("expand.zig");
const title = @import("title.zig");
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
/// `/compact`: this turn only compacts, with these focus instructions.
compact_only: ?[]const u8 = null,
/// `/mcp__server__prompt args`: fetched before the first step.
mcp_prompt: ?expand.McpPrompt = null,
/// The user message text, for user_prompt hooks ("" when none).
user_text: []const u8 = "",
/// Mentions that could not be attached (reported when the turn starts).
notes: []const u8 = "",
/// stop hooks that sent the agent back to work this turn.
stop_continues: u8 = 0,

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
    /// Content blocks sent with the text (images), canonical shape.
    blocks: json.Value = .null,
    /// Expand slash commands and @-mentions (messages typed by a user).
    expand: bool = false,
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
        const ka = t.keep.allocator();
        const exp: expand.Expanded = if (opts.expand)
            expand.expand(k, a, scope, text, opts.blocks) catch {
                t.destroy();
                return error.OutOfMemory;
            }
        else
            .{ .text = text, .blocks = opts.blocks };
        if (exp.compact) |note| {
            t.compact_only = ka.dupe(u8, note) catch "";
        } else {
            // a command may pin its own model for this turn
            if (exp.model.len > 0) if (k.catalog.resolve(exp.model)) |m| {
                scope.model = m;
            };
            var payload = json.object(a, .{ .text = exp.text }) catch {
                t.destroy();
                return error.OutOfMemory;
            };
            if (exp.blocks != .null) payload.object.put(a, "blocks", exp.blocks) catch {};
            if (exp.command.len > 0) payload.object.put(a, "command", .{ .string = exp.command }) catch {};
            if (opts.key.len > 0) payload.object.put(a, "key", .{ .string = opts.key }) catch {};
            const text_json = json.stringify(a, payload) catch {
                t.destroy();
                return error.OutOfMemory;
            };
            const ev = k.store.append(a, scope.sid, "user", text_json, .{}) catch {
                t.destroy();
                return error.Store;
            };
            t.user_event_id = ka.dupe(u8, ev.id) catch "";
            t.user_text = ka.dupe(u8, exp.text) catch "";
            t.notes = ka.dupe(u8, exp.notes) catch "";
            if (exp.mcp_prompt) |mp| t.mcp_prompt = .{ .name = ka.dupe(u8, mp.name) catch "", .args = ka.dupe(u8, mp.args) catch "" };
            if (scope.isRoot()) title.name(k, scope, text, exp.command);
        }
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
    const s = t.scope;
    if (s.isRoot()) k.emitFor(s, .{ .kind = .turn_start, .text = t.user_event_id });
    if (t.notes.len > 0) k.noticeFor(s, "{s}", .{t.notes});
    if (t.compact_only != null) return t.startCompaction();
    t.sessionStart();
}

// ---- before the first step: hooks and MCP prompts ------------------------------------

/// session_start hooks, once per session and process (root agents).
fn sessionStart(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (!s.isRoot() or k.started.contains(s.sid) or !hooks.any(k, .session_start)) {
        markStarted(k, s.sid);
        return t.userPrompt();
    }
    markStarted(k, s.sid);
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const path = k.store.headPath(a, s.sid) catch &.{};
    const resumed = path.len > @as(usize, if (t.user_event_id.len > 0) 1 else 0);
    const payload = json.object(a, .{ .event = "session_start", .session_id = s.sid, .source = if (resumed) "resume" else "startup", .cwd = s.cwd }) catch json.emptyObject();
    hooks.run(k, s, .session_start, payload, "", .init(t, sessionStarted));
}

fn markStarted(k: *Kernel, sid: []const u8) void {
    if (sid.len == 0 or k.started.contains(sid)) return;
    const key = k.gpa.dupe(u8, sid) catch return;
    k.started.put(k.gpa, key, {}) catch k.gpa.free(key);
}

fn sessionStarted(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    t.addContext(k, r.text, "session_start");
    t.userPrompt();
}

/// Appends a hook's `context` answer as context the model sees.
fn addContext(t: *Turn, k: *Kernel, answer: []const u8, source: []const u8) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const v = json.parseOrNull(a, answer) orelse return;
    const ctx = json.str(v, "context");
    if (ctx.len == 0) return;
    const text = std.fmt.allocPrint(a, "<hook-context source=\"{s}\">\n{s}\n</hook-context>", .{ source, ctx }) catch return;
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"source\":{f}}}", .{ json.fmtString(text), json.fmtString(source) }) catch return;
    _ = k.store.append(a, t.scope.sid, "context", payload, .{}) catch {};
}

/// user_prompt hooks: may block the message or add context.
fn userPrompt(t: *Turn) void {
    const k = t.k;
    const s = t.scope;
    if (t.user_text.len == 0 or !hooks.any(k, .user_prompt)) return t.fetchPrompt();
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const payload = json.object(scratch.allocator(), .{ .event = "user_prompt", .session_id = s.sid, .text = t.user_text, .agent = s.agent }) catch json.emptyObject();
    hooks.run(k, s, .user_prompt, payload, "", .init(t, userPrompted));
}

fn userPrompted(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const v = json.parseOrNull(scratch.allocator(), r.text) orelse json.emptyObject();
    const why = json.str(v, "block");
    if (why.len > 0) {
        // the message stays in the tree, on an abandoned branch
        if (k.store.getEvent(scratch.allocator(), t.user_event_id) catch null) |ev| k.store.setHead(t.scope.sid, ev.parent_id) catch {};
        k.noticeFor(t.scope, "prompt blocked by a user_prompt hook: {s}", .{util.firstLine(why, 300)});
        return t.finish("blocked", why);
    }
    t.addContext(k, r.text, "user_prompt");
    t.fetchPrompt();
}

/// `/mcp__server__prompt args`: the prompt's messages become context.
fn fetchPrompt(t: *Turn) void {
    const k = t.k;
    const mp = t.mcp_prompt orelse return t.beginStep();
    const e = k.ext orelse return t.beginStep();
    if (!e.vtable.mcp_prompt(e.ptr, mp.name, mp.args, .init(t, promptFetched))) {
        k.noticeFor(t.scope, "{s} is not an MCP prompt", .{mp.name});
        return t.beginStep();
    }
}

fn promptFetched(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (!r.ok) {
        k.noticeFor(t.scope, "MCP prompt failed: {s}", .{util.firstLine(r.text, 300)});
        return t.finish("error", r.text);
    }
    // {"text": framed prompt messages, "blocks": [images]}
    _ = k.store.append(a, t.scope.sid, "context", r.text, .{ .tainted = true }) catch {};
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
    if (t.compact_only != null) {
        t.path = k.store.headPath(a, t.scope.sid) catch return t.finish("error", "session vanished");
        if (agent.buildMessages(a, t.path) catch null) |m| if (json.items(m).len == 0) {
            k.noticeFor(t.scope, "nothing to compact yet", .{});
            return t.finish("end_turn", "");
        };
    }
    const req = agent.compactionRequest(k, a, t.scope, t.path, t.compact_only orelse "") catch return if (t.compact_only != null) t.finish("error", "out of memory") else t.startModel();
    if (t.compact_only != null) {
        k.noticeFor(t.scope, "compacting the conversation", .{});
    } else k.noticeFor(t.scope, "compacting context ({d} input tokens)", .{agent.lastInputTokens(t.path)});
    llm.start(k, a, req, .{}, &t.res, .init(t, compacted));
}

fn compacted(t: *Turn, k: *Kernel, _: Kernel.Result) void {
    const a = t.step_arena.allocator();
    if (t.res.err.len > 0) {
        k.noticeFor(t.scope, "compaction failed: {s}", .{t.res.err});
        if (t.compact_only != null) return t.finish(if (t.scope.cancel.requested()) "cancelled" else "error", t.res.err);
    } else {
        const replaced = agent.lastInputTokens(t.path);
        agent.recordCompaction(k, a, t.scope.sid, t.path, t.res) catch {};
        t.total.addUsage(usageOf(t.res));
        t.path = k.store.headPath(a, t.scope.sid) catch t.path;
        if (t.compact_only != null) {
            k.noticeFor(t.scope, "compacted ({d} input tokens summarized)", .{replaced});
            return t.finish("compacted", "");
        }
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
        .fast = s.fast,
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
    if (uses.len == 0) {
        if (t.wrap_up) return t.finish("max_steps", "");
        if (std.mem.eql(u8, res.stop_reason, "end_turn") and hooks.any(k, .stop) and t.stop_continues < hooks.max_stop_continues and t.step + 1 < t.max_steps) {
            return t.stopHooks(res);
        }
        return t.finish(res.stop_reason, "");
    }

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

/// stop hooks: `{continue: "..."}` sends the agent back to work with
/// that feedback (at most `hooks.max_stop_continues` times per turn).
fn stopHooks(t: *Turn, res: llm.Result) void {
    const k = t.k;
    const s = t.scope;
    const a = t.step_arena.allocator();
    var last: std.ArrayList(u8) = .empty;
    for (res.contentItems()) |blk| {
        if (std.mem.eql(u8, json.str(blk, "type"), "text")) last.appendSlice(a, json.str(blk, "text")) catch {};
    }
    const payload = json.object(a, .{
        .event = "stop",
        .session_id = s.sid,
        .agent = s.agent,
        .stop_reason = res.stop_reason,
        .last_message = last.items,
        .stop_hook_active = t.stop_continues > 0,
    }) catch json.emptyObject();
    hooks.run(k, s, .stop, payload, "", .init(t, stopped));
}

fn stopped(t: *Turn, k: *Kernel, r: Kernel.Result) void {
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const v = json.parseOrNull(a, r.text) orelse json.emptyObject();
    const more = json.str(v, "continue");
    if (more.len == 0 or t.scope.cancel.requested()) return t.finish(if (t.scope.cancel.requested()) "cancelled" else "end_turn", "");
    t.stop_continues += 1;
    k.noticeFor(t.scope, "a stop hook asked the agent to continue", .{});
    const text = std.fmt.allocPrint(a, "<stop-hook-feedback>\n{s}\n</stop-hook-feedback>\nAddress this, then finish.", .{more}) catch return t.finish("end_turn", "");
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f},\"source\":\"stop\"}}", .{json.fmtString(text)}) catch return t.finish("end_turn", "");
    _ = k.store.append(a, t.scope.sid, "context", payload, .{}) catch return t.finish("end_turn", "");
    t.nextStep();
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
        // images for the model; file snapshots for rewinding the workspace
        if (json.arr(v, "images").len > 0) payload.print(a, ",\"images\":{f}", .{json.fmtValue(json.get(v, "images").?)}) catch {};
        if (json.arr(v, "files").len > 0) payload.print(a, ",\"files\":{f}", .{json.fmtValue(json.get(v, "files").?)}) catch {};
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
        hooks.notify(k, s, "turn_end", r.stop_reason);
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
