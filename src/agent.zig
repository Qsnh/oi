//! The native agent loop. Each step rebuilds the model context from the
//! event path (so rewinds, branches and resumes need no extra state), lets
//! plugins transform it, streams one model turn, records it, and runs every
//! requested tool in parallel through the dispatcher.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const dispatch = @import("dispatch.zig");
const sandbox = @import("sandbox.zig");
const platform = @import("platform.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Event = Store.Event;

pub const TurnResult = struct {
    /// end_turn | refusal | max_tokens | max_steps | cancelled | error
    stop_reason: []const u8 = "",
    err: []const u8 = "",
    steps: u32 = 0,
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    /// Input tokens served from the prompt cache.
    cache_read: i64 = 0,
    cost_usd: f64 = 0,

    fn addUsage(t: *TurnResult, r: TurnResult) void {
        t.tokens_in += r.tokens_in;
        t.tokens_out += r.tokens_out;
        t.cache_read += r.cache_read;
        t.cost_usd += r.cost_usd;
    }
};

pub const base_prompt =
    \\You are oi, a coding agent working in the user's repository through a terminal harness.
    \\Work autonomously: inspect the code, make focused changes, and verify them (build, run, test) before you report back. Prefer the edit tool for changes to existing files. Keep the final reply short: what changed, how you verified it, anything left open.
;

/// Appends a human message and runs the loop until the model ends its turn.
/// `stop_reason` and `err` are allocated in `a`.
pub fn prompt(k: *Kernel, a: Allocator, sid: []const u8, text: []const u8) TurnResult {
    k.cancel.store(false, .seq_cst);
    k.current_sid = k.arena.allocator().dupe(u8, sid) catch sid;
    if (k.ext) |e| e.vtable.announce(e.ptr, sid);
    const payload = std.fmt.allocPrint(a, "{{\"text\":{f}}}", .{json.fmtString(text)}) catch return .{ .stop_reason = "error", .err = "out of memory" };
    _ = k.store.append(a, sid, "user", payload, .{}) catch return .{ .stop_reason = "error", .err = a.dupe(u8, k.store.errmsg()) catch "store error" };
    k.store.setTitle(sid, util.firstLine(text, 80));
    const res = run(k, a, sid);
    k.emit(.{ .kind = .turn_end, .session_id = sid, .text = res.stop_reason, .is_error = res.err.len > 0 });
    return res;
}

/// Runs the loop on a session's current head (after a user or steer event).
pub fn run(k: *Kernel, a: Allocator, sid: []const u8) TurnResult {
    var total: TurnResult = .{};
    var step: u32 = 0;
    while (step < k.cfg.max_steps) : (step += 1) {
        if (k.cancelled()) {
            total.stop_reason = "cancelled";
            total.steps = step;
            return total;
        }
        // Every step works in its own arena: context reconstruction, the
        // wire request and the model response are rebuilt each time.
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        var r, const done = loopStep(k, arena.allocator(), sid);
        total.addUsage(r);
        r.tokens_in = total.tokens_in;
        r.tokens_out = total.tokens_out;
        r.cache_read = total.cache_read;
        r.cost_usd = total.cost_usd;
        r.steps = step + 1;
        if (done) {
            // the result must outlive this step's arena
            r.stop_reason = a.dupe(u8, r.stop_reason) catch "error";
            r.err = a.dupe(u8, r.err) catch "";
            return r;
        }
    }
    total.stop_reason = "max_steps";
    total.steps = k.cfg.max_steps;
    return total;
}

fn loopStep(k: *Kernel, a: Allocator, sid: []const u8) struct { TurnResult, bool } {
    var path = k.store.headPath(a, sid) catch return .{ .{ .stop_reason = "error", .err = "session vanished" }, true };
    if (maybeCompact(k, a, sid, path)) {
        path = k.store.headPath(a, sid) catch path;
    }

    var messages = buildMessages(a, path) catch return oom();
    if (k.ext) |e| messages = e.vtable.transform_messages(e.ptr, a, sid, messages);
    const req: llm.Request = .{
        .system = systemPrompt(k, a) catch return oom(),
        .messages = messages,
        .tools = activeTools(k, a, path) catch return oom(),
    };
    var stream_ctx: StreamCtx = .{ .k = k, .sid = sid };
    const res = llm.complete(k, a, req, .{ .ctx = &stream_ctx, .on_text = StreamCtx.onText, .on_thinking = StreamCtx.onThinking });
    if (res.err.len > 0) {
        if (std.mem.eql(u8, res.err, "cancelled")) return .{ .{ .stop_reason = "cancelled" }, true };
        k.emit(.{ .kind = .@"error", .session_id = sid, .text = res.err, .is_error = true });
        return .{ .{ .stop_reason = "error", .err = res.err }, true };
    }

    // Record the assistant turn verbatim (thinking blocks and signatures
    // included: they must be echoed back unchanged).
    recordAssistant(k, a, sid, res) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        else => return .{ .{ .stop_reason = "error", .err = k.store.errmsg() }, true },
    };

    const usage: TurnResult = .{ .tokens_in = res.tokens_in, .tokens_out = res.tokens_out, .cache_read = res.cache_read, .cost_usd = res.cost_usd };
    if (std.mem.eql(u8, res.stop_reason, "refusal")) {
        k.emit(.{ .kind = .notice, .session_id = sid, .text = "the model declined this request (stop_reason: refusal)" });
        var r = usage;
        r.stop_reason = "refusal";
        return .{ r, true };
    }
    // server paused a long turn: send it back to continue
    if (std.mem.eql(u8, res.stop_reason, "pause_turn")) return .{ usage, false };

    const uses = toolUses(a, effectiveContent(a, res.content) catch res.content) catch return oom();
    if (uses.len == 0) {
        var r = usage;
        r.stop_reason = res.stop_reason;
        return .{ r, true };
    }

    // Run every tool_use in parallel; results are recorded in request order
    // so the history is deterministic regardless of completion order.
    const slots = a.alloc(Slot, uses.len) catch return oom();
    var batch: Batch = .{ .remaining = uses.len };
    for (uses, slots) |u, *slot| {
        slot.* = .{ .id = json.str(u, "id"), .name = json.str(u, "name"), .batch = &batch, .a = a };
        if (res.invalid_inputs.get(slot.id)) |raw| {
            slot.result = std.fmt.allocPrint(a, "{{\"content\":\"INVALID_JSON: the tool input could not be parsed ({d} bytes received). Re-issue the call with valid JSON.\",\"is_error\":true}}", .{raw.len}) catch "";
            batch.settle();
            continue;
        }
        if (std.mem.eql(u8, res.stop_reason, "max_tokens")) {
            slot.result = "{\"content\":\"the response hit max_tokens before this tool call was complete; it was not executed. Re-issue it.\",\"is_error\":true}";
            batch.settle();
            continue;
        }
        dispatch.start(k, .{ .sid = sid, .origin = .loop, .call_id = slot.id }, slot.name, json.get(u, "input") orelse json.emptyObject(), .init(slot, Slot.done));
    }
    if (!batch.all_done and !k.pumpUntil(&batch.all_done)) {
        return .{ .{ .stop_reason = "error", .err = "tool calls stalled (an awaited promise can never settle)" }, true };
    }
    for (slots) |s| {
        const v = json.parseOrNull(a, s.result) orelse json.emptyObject();
        const payload = std.fmt.allocPrint(a, "{{\"tool_use_id\":{f},\"name\":{f},\"content\":{f},\"is_error\":{}}}", .{
            json.fmtString(s.id), json.fmtString(s.name), json.fmtString(json.str(v, "content")), json.boolean(v, "is_error"),
        }) catch return oom();
        _ = k.store.append(a, sid, "tool_result", payload, .{ .tainted = true }) catch {};
    }
    if (k.cancelled()) {
        var r = usage;
        r.stop_reason = "cancelled";
        return .{ r, true };
    }
    return .{ usage, false };
}

fn oom() struct { TurnResult, bool } {
    return .{ .{ .stop_reason = "error", .err = "out of memory" }, true };
}

fn recordAssistant(k: *Kernel, a: Allocator, sid: []const u8, res: llm.Result) !void {
    var msg = try json.object(a, .{
        .content = res.content,
        .stop_reason = res.stop_reason,
        .model = res.model,
        .id = res.id,
        // provenance: which API/provider/model produced (and may replay)
        // the opaque reasoning artifacts in this turn
        .src = try k.model.src(a),
    });
    var usage = try json.object(a, .{
        .input_tokens = res.tokens_in,
        .output_tokens = res.tokens_out,
        .cache_read_input_tokens = res.cache_read,
        .cache_creation_input_tokens = res.cache_write,
    });
    if (res.cost_usd > 0) try usage.object.put(a, "cost_usd", .{ .float = res.cost_usd });
    try msg.object.put(a, "usage", usage);
    if (res.invalid_inputs.count() > 0) {
        var inv = json.emptyObject();
        var it = res.invalid_inputs.iterator();
        while (it.next()) |e| try inv.object.put(a, e.key_ptr.*, .{ .string = e.value_ptr.* });
        try msg.object.put(a, "invalid_inputs", inv);
    }
    _ = try k.store.append(a, sid, "assistant", try json.stringify(a, msg), .{ .tokens_in = res.tokens_in, .tokens_out = res.tokens_out });
}

const StreamCtx = struct {
    k: *Kernel,
    sid: []const u8,

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.k.emit(.{ .kind = .text, .session_id = c.sid, .text = s });
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const c: *StreamCtx = @ptrCast(@alignCast(ctx.?));
        c.k.emit(.{ .kind = .thinking, .session_id = c.sid, .text = s });
    }
};

const Batch = struct {
    remaining: usize,
    all_done: bool = false,

    fn settle(b: *Batch) void {
        b.remaining -= 1;
        if (b.remaining == 0) b.all_done = true;
    }
};

const Slot = struct {
    id: []const u8,
    name: []const u8,
    result: []const u8 = "",
    batch: *Batch,
    a: Allocator,

    fn done(s: *Slot, _: *Kernel, r: Kernel.Result) void {
        // continuations run on the main thread between pumps: the step
        // arena is not in use by any worker here
        s.result = s.a.dupe(u8, r.text) catch "";
        s.batch.settle();
    }
};

/// After a server-side fallback, thinking / tool_use blocks that precede
/// the last `fallback` block belong to the declined attempt: they are
/// neither executed nor echoed back. The fallback block itself stays.
pub fn effectiveContent(a: Allocator, content: json.Value) Allocator.Error!json.Value {
    const blocks = json.items(content);
    var last_fb: ?usize = null;
    for (blocks, 0..) |b, i| {
        if (std.mem.eql(u8, json.str(b, "type"), "fallback")) last_fb = i;
    }
    const fb = last_fb orelse return content;
    var out = json.emptyArray(a);
    for (blocks, 0..) |b, i| {
        const t = json.str(b, "type");
        const declined = std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking") or
            std.mem.eql(u8, t, "tool_use") or std.mem.eql(u8, t, "server_tool_use");
        if (i < fb and declined) continue;
        try json.push(&out, b);
    }
    return out;
}

pub fn toolUses(a: Allocator, content: json.Value) Allocator.Error![]json.Value {
    var out: std.ArrayList(json.Value) = .empty;
    for (json.items(content)) |b| {
        if (std.mem.eql(u8, json.str(b, "type"), "tool_use")) try out.append(a, b);
    }
    return out.items;
}

// ---- context reconstruction -------------------------------------------------------

const MsgBuilder = struct {
    a: Allocator,
    msgs: json.Value,
    /// tool_use ids still waiting for a result
    pending: std.ArrayList([]const u8) = .empty,
    /// tools activated by tool_search, not yet announced
    additions: std.ArrayList([]const u8) = .empty,

    fn init(a: Allocator) MsgBuilder {
        return .{ .a = a, .msgs = json.emptyArray(a) };
    }

    fn last(b: *MsgBuilder) ?*json.Value {
        const items = b.msgs.array.items;
        return if (items.len > 0) &items[items.len - 1] else null;
    }

    /// Announces tools activated since the last model turn as a canonical
    /// {"role":"system","_tool_additions":[names]} message. It sits after the
    /// tool results of the turn that called tool_search, i.e. right before
    /// the next assistant turn (or last). Adapters that support
    /// mid-conversation tool additions render it; the rest drop it and send
    /// the full tool list.
    fn flushAdditions(b: *MsgBuilder) Allocator.Error!void {
        if (b.additions.items.len == 0) return;
        try b.flushPending();
        const names = try json.from(b.a, b.additions.items);
        b.additions.clearRetainingCapacity();
        try json.push(&b.msgs, try json.object(b.a, .{ .role = "system", ._tool_additions = names }));
    }

    fn push(b: *MsgBuilder, role: []const u8, blocks: json.Value) Allocator.Error!void {
        if (json.items(blocks).len == 0) return;
        const eql = std.mem.eql;
        if (eql(u8, role, "assistant")) try b.flushAdditions();
        // A user turn may not follow a system message: keep a trailing
        // additions message last by inserting the user content before it.
        if (eql(u8, role, "user")) {
            if (b.last()) |l| if (eql(u8, json.str(l.*, "role"), "system")) {
                const sys = b.msgs.array.pop().?;
                try b.push(role, blocks);
                try json.push(&b.msgs, sys);
                return;
            };
        }
        if (!eql(u8, role, "user") or !allToolResults(blocks)) try b.flushPending();
        if (b.last()) |l| if (eql(u8, json.str(l.*, "role"), role)) {
            const content = l.object.getPtr("content").?;
            for (json.items(blocks)) |blk| try json.push(content, blk);
            return;
        };
        try json.push(&b.msgs, try json.object(b.a, .{ .role = role, .content = blocks }));
    }

    /// A tool_use without a recorded result (process killed mid-tool, or a
    /// rewind onto an assistant event) gets a synthetic error result so the
    /// history stays valid.
    fn flushPending(b: *MsgBuilder) Allocator.Error!void {
        if (b.pending.items.len == 0) return;
        var blocks = json.emptyArray(b.a);
        for (b.pending.items) |id| try json.push(&blocks, try resultBlock(b.a, id, "no result was recorded for this call (interrupted)", true));
        b.pending.clearRetainingCapacity();
        try b.push("user", blocks);
    }

    fn appendEvents(b: *MsgBuilder, events: []const Event) Allocator.Error!void {
        const eql = std.mem.eql;
        for (events) |ev| {
            if (eql(u8, ev.kind, "user") or eql(u8, ev.kind, "steer")) {
                const v = json.parseOrNull(b.a, ev.payload) orelse continue;
                try b.push("user", try textBlocks(b.a, json.str(v, "text")));
            } else if (eql(u8, ev.kind, "assistant")) {
                const v = json.parseOrNull(b.a, ev.payload) orelse continue;
                if (eql(u8, json.str(v, "stop_reason"), "refusal")) continue; // discard declined partial output
                const content = try effectiveContent(b.a, json.get(v, "content") orelse .null);
                if (json.items(content).len == 0) continue;
                // copy: push may append to this array when merging turns
                var owned = json.emptyArray(b.a);
                for (json.items(content)) |blk| try json.push(&owned, blk);
                try b.push("assistant", owned);
                // tag the message with its producer (adapters strip "_" keys)
                const l = b.last().?;
                if (l.object.get("_src") == null) {
                    var src = json.str(v, "src");
                    if (src.len == 0) src = try std.mem.concat(b.a, u8, &.{ "anthropic-messages|anthropic/", json.str(v, "model") }); // pre-provenance events
                    try l.object.put(b.a, "_src", .{ .string = src });
                }
                for (json.items(content)) |blk| {
                    if (eql(u8, json.str(blk, "type"), "tool_use")) try b.pending.append(b.a, json.str(blk, "id"));
                }
            } else if (eql(u8, ev.kind, "tools_activated")) {
                const v = json.parseOrNull(b.a, ev.payload) orelse continue;
                for (json.arr(v, "names")) |n| if (json.asStr(n)) |s| try b.additions.append(b.a, s);
            } else if (eql(u8, ev.kind, "tool_result")) {
                const v = json.parseOrNull(b.a, ev.payload) orelse continue;
                const id = json.str(v, "tool_use_id");
                const idx = for (b.pending.items, 0..) |p, i| {
                    if (eql(u8, p, id)) break i;
                } else continue; // orphaned result (rewound past its tool_use)
                _ = b.pending.orderedRemove(idx);
                var blocks = json.emptyArray(b.a);
                try json.push(&blocks, try resultBlock(b.a, id, json.str(v, "content"), json.boolean(v, "is_error")));
                try b.push("user", blocks);
            }
        }
    }

    fn finish(b: *MsgBuilder) Allocator.Error!json.Value {
        try b.flushPending();
        try b.flushAdditions();
        return b.msgs;
    }
};

fn allToolResults(blocks: json.Value) bool {
    for (json.items(blocks)) |blk| {
        if (!std.mem.eql(u8, json.str(blk, "type"), "tool_result")) return false;
    }
    return true;
}

fn resultBlock(a: Allocator, id: []const u8, content: []const u8, is_error: bool) Allocator.Error!json.Value {
    return json.object(a, .{
        .type = "tool_result",
        .tool_use_id = id,
        .content = content,
        .is_error = if (is_error) @as(?bool, true) else null,
    });
}

pub fn textBlocks(a: Allocator, text: []const u8) Allocator.Error!json.Value {
    var arr = json.emptyArray(a);
    try json.push(&arr, try llm.textBlock(a, text));
    return arr;
}

/// The canonical (Anthropic-shaped) message list for a root-to-head path.
/// The latest compaction replaces everything before its keep_from event.
pub fn buildMessages(a: Allocator, path: []const Event) Allocator.Error!json.Value {
    var b: MsgBuilder = .init(a);
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (!std.mem.eql(u8, path[i].kind, "compaction")) continue;
        const v = json.parseOrNull(a, path[i].payload) orelse json.emptyObject();
        const keep = json.str(v, "keep_from");
        var start = i + 1;
        if (keep.len > 0) {
            for (path[0..i], 0..) |ev, j| if (std.mem.eql(u8, ev.id, keep)) {
                start = j;
                break;
            };
        }
        const summary = try std.fmt.allocPrint(a, "<conversation-summary>\nThe earlier part of this conversation was compacted. Summary:\n{s}\n</conversation-summary>", .{json.str(v, "summary")});
        try b.push("user", try textBlocks(a, summary));
        // events between keep_from and the compaction are replayed; skip the
        // compaction event itself
        var after: std.ArrayList(Event) = .empty;
        for (path[start..], start..) |ev, j| if (j != i) try after.append(a, ev);
        try b.appendEvents(after.items);
        return b.finish();
    }
    try b.appendEvents(path);
    return b.finish();
}

// ---- compaction -------------------------------------------------------------------

pub const compact_prompt =
    \\Do not call any tools for this request. Summarize this conversation so it can continue in a fresh context. Include: the user's goals and constraints, decisions made, files read or changed (with paths), commands run and their outcomes, the current state of the work, and the immediate next steps. Be specific and dense; omit pleasantries.
;

/// Event-sourced compaction: when the last model call's input crossed the
/// threshold, append a `compaction` event holding a model-written summary.
/// History is never rewritten; buildMessages starts from the summary.
pub fn maybeCompact(k: *Kernel, a: Allocator, sid: []const u8, path: []const Event) bool {
    var last_in: i64 = 0;
    var last_assistant: []const u8 = "";
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, path[i].kind, "compaction")) return false; // nothing new since
        if (std.mem.eql(u8, path[i].kind, "assistant")) {
            last_in = path[i].tokens_in;
            last_assistant = path[i].id;
            break;
        }
    }
    if (last_in < k.cfg.compact_threshold) return false;

    k.notice(sid, "compacting context ({d} input tokens)", .{last_in});
    // Same system prompt, tools and history as the loop's own requests, with
    // the instruction appended: the summary call reads the cached prefix
    // instead of paying for the whole conversation again.
    var mb: MsgBuilder = .init(a);
    mb.msgs = buildMessages(a, path) catch return false;
    mb.push("user", textBlocks(a, compact_prompt) catch return false) catch return false;
    const res = llm.complete(k, a, .{
        .purpose = .compaction,
        .system = systemPrompt(k, a) catch return false,
        .messages = mb.msgs,
        .tools = activeTools(k, a, path) catch return false,
        .max_tokens = 16000,
    }, .{});
    if (res.err.len > 0) {
        k.notice(sid, "compaction failed: {s}", .{res.err});
        return false;
    }
    var summary: std.ArrayList(u8) = .empty;
    for (res.contentItems()) |blk| {
        if (std.mem.eql(u8, json.str(blk, "type"), "text")) summary.appendSlice(a, json.str(blk, "text")) catch return false;
    }
    const payload = std.fmt.allocPrint(a, "{{\"summary\":{f},\"keep_from\":{f},\"replaced_tokens\":{d}}}", .{
        json.fmtString(summary.items), json.fmtString(last_assistant), last_in,
    }) catch return false;
    _ = k.store.append(a, sid, "compaction", payload, .{ .tokens_in = res.tokens_in, .tokens_out = res.tokens_out }) catch return false;
    return true;
}

// ---- prompt & tool surface ---------------------------------------------------------

pub fn systemPrompt(k: *Kernel, a: Allocator) Allocator.Error![]const u8 {
    var aw: Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    writeSystemPrompt(k, a, w) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeSystemPrompt(k: *Kernel, a: Allocator, w: *Io.Writer) !void {
    try w.writeAll(base_prompt ++ "\n\n" ++ gate.taint_policy);
    if (k.ext != null) {
        try w.writeAll("\n\nOnly a few tools are loaded up front. Call tool_search to discover more (plugin and MCP tools); found tools become callable on your next turn. Use codemode to chain several tool calls, loops, or filtering in one step.");
    }
    // The date is the session's start date, not today's: the system prompt
    // sits at the front of the cached prefix and must not change mid-session.
    var ns = util.nowNs(k.io);
    if (k.store.getSession(a, k.current_sid) catch null) |info| {
        if (info.created_ns > 0) ns = info.created_ns;
    }
    const day = std.time.epoch.EpochSeconds{ .secs = @intCast(@divTrunc(ns, std.time.ns_per_s)) };
    const ymd = day.getEpochDay().calculateYearDay();
    const md = ymd.calculateMonthDay();
    var sb: [128]u8 = undefined;
    const sandbox_desc = if (k.cfg.sandbox == .off) "off" else sandbox.describe(&sb);
    try w.print("\n\n<env>\ncwd: {s}\nplatform: {s}\ndate: {d:0>4}-{d:0>2}-{d:0>2}\nsandbox: {s}, network {s}\n", .{
        k.cfg.cwd,    osName(),                           ymd.year, md.month.numeric(), md.day_index + 1,
        sandbox_desc, if (k.cfg.network) "on" else "off",
    });
    // the bash tool runs PowerShell on Windows without Git for Windows
    if (builtin.os.tag == .windows) try w.print("shell: {s}\n", .{platform.shellName(a, k.io, k.env)});
    try w.writeAll("</env>");

    const agents = [_][]const u8{
        try util.join(a, &.{ try util.configHome(a, k.env), "AGENTS.md" }),
        try util.join(a, &.{ k.cfg.cwd, "AGENTS.md" }),
    };
    for (agents) |p| {
        const data = util.readFile(a, k.io, p, 1 << 20) orelse continue;
        try w.print("\n\n<agents-md path=\"{s}\">\n{s}\n</agents-md>", .{ p, data });
    }
    if (k.ext) |e| try e.vtable.extra_prompt(e.ptr, w);
}

fn osName() []const u8 {
    return switch (builtin.os.tag) {
        .linux => "Linux",
        .macos => "Darwin",
        .windows => "Windows",
        else => @tagName(builtin.os.tag),
    };
}

/// Turn-1 surface: the four core tools (+ the two meta tools once the
/// QuickJS plane is up), plus anything tool_search activated on this path.
pub fn activeTools(k: *Kernel, a: Allocator, path: []const Event) Allocator.Error!json.Value {
    var list = json.parse(a, tools.schema) catch return error.OutOfMemory; // the schema is a valid literal
    if (k.ext) |e| e.vtable.extra_tools(e.ptr, a, path, &list);
    return list;
}

test buildMessages {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = [_]Event{
        .{ .id = "e1", .session_id = "s", .kind = "user", .payload = "{\"text\":\"hi\"}" },
        .{ .id = "e2", .session_id = "s", .kind = "assistant", .payload = "{\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"read\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"t2\",\"name\":\"read\",\"input\":{}}],\"src\":\"x|y/z\"}" },
        .{ .id = "e3", .session_id = "s", .kind = "tool_result", .payload = "{\"tool_use_id\":\"t1\",\"content\":\"ok\"}" },
    };
    const msgs = try buildMessages(a, &path);
    const items = json.items(msgs);
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("x|y/z", json.str(items[1], "_src"));
    // t1's real result and t2's synthetic one share the user message
    const results = json.arr(items[2], "content");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expect(json.boolean(results[1], "is_error"));
}
