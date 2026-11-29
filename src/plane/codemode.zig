//! Codemode: the model sends the body of an async function; it runs in a
//! fresh isolate with no filesystem or network access, a heap cap
//! (`codemode_mem_mb`) and a wall-clock deadline (`codemode_ms`) that also
//! counts time spent awaiting tools. Inner calls go through dispatch with
//! origin .codemode, so each one is gated and recorded on its own.

const std = @import("std");
const json = @import("../json.zig");
const util = @import("../util.zig");
const dispatch = @import("../dispatch.zig");
const Kernel = @import("../Kernel.zig");
const Isolate = @import("Isolate.zig");
const js = @import("js.zig");
const Plane = @import("plane.zig").Plane;
const Cont = Kernel.Cont;
const Result = Kernel.Result;

/// One running Codemode call. It owns its isolate; both are freed by
/// `finish`, which runs exactly once (settled, threw, timed out or
/// cancelled).
pub const Call = struct {
    p: *Plane,
    inst: *Isolate,
    cont: Cont,
    deadline_ms: i64,
    /// The script's promise settled and its result is queued: the deadline
    /// no longer applies.
    posted: bool = false,

    fn settled(cm: *Call, _: *Kernel, r: Result) void {
        cm.finish(r);
    }

    /// Formats the output, frees the isolate, and posts the result.
    fn finish(cm: *Call, r: Result) void {
        const p = cm.p;
        const k = p.k;
        for (p.codemodes.items, 0..) |x, i| if (x == cm) {
            _ = p.codemodes.orderedRemove(i);
            break;
        };
        var aw: std.Io.Writer.Allocating = .init(k.gpa);
        defer aw.deinit();
        const w = &aw.writer;
        const inst = cm.inst;
        const logs = inst.logs.items;
        const calls = inst.calls;
        const peak = inst.heap.peak;
        format(w, logs, r, calls, peak) catch {};
        p.last_leak = inst.destroy();
        k.complete(cm.cont, .{ .ok = r.ok, .text = aw.written() });
        k.gpa.destroy(cm);
    }
};

fn format(w: *std.Io.Writer, logs: []const u8, r: Result, calls: u32, peak: usize) std.Io.Writer.Error!void {
    if (logs.len > 0) try w.writeAll(logs);
    if (r.ok) {
        if (r.text.len > 0) {
            if (logs.len > 0) try w.writeAll("\n");
            try w.print("→ {s}", .{r.text});
        } else if (logs.len == 0) {
            try w.writeAll("(no output: use console.log or return a value)");
        }
    } else {
        if (logs.len > 0) try w.writeAll("\n");
        try w.print("error: {s}", .{r.text});
    }
    try w.print("\n[codemode: {d} tool call{s}, peak heap {d} KiB]", .{ calls, if (calls == 1) "" else "s", peak / 1024 });
}

pub fn start(p: *Plane, dc: dispatch.Ctx, input: json.Value, cont: Cont) void {
    const k = p.k;
    const code = json.str(input, "code");
    if (util.trimSpace(code).len == 0) return k.complete(cont, .failure("code is required"));
    const inst = Isolate.create(k, .codemode, "codemode", k.cfg.codemode_mem_mb, null) catch |e| return k.complete(cont, .failure(switch (e) {
        error.OutOfMemory => "out of memory",
        error.RuntimeFailed => "JS_NewRuntime2 failed (memory cap too small?)",
        error.PreludeFailed => "the Codemode prelude failed to run (codemode_mem_mb too small?)",
    }));
    const cm = k.gpa.create(Call) catch {
        _ = inst.destroy();
        return k.complete(cont, .failure("out of memory"));
    };
    cm.* = .{ .p = p, .inst = inst, .cont = cont, .deadline_ms = util.monoMs(k.io) + k.cfg.codemode_ms };
    inst.deadline_ms = cm.deadline_ms;
    inst.setScope(dc.scope);
    p.codemodes.append(k.gpa, cm) catch {
        _ = inst.destroy();
        k.gpa.destroy(cm);
        return k.complete(cont, .failure("out of memory"));
    };

    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const src = std.fmt.allocPrint(a, "(async () => {{\n{s}\n}})()", .{code}) catch return cm.finish(.failure("out of memory"));
    const v = inst.evalValue(a, src, "<codemode>") catch return cm.finish(.failure("out of memory"));
    if (js.isException(v)) return cm.finish(.failure(inst.takeException(a)));
    // A timeout must not race a queued settlement: `posted` tells the
    // deadline check to wait for it, and the isolate's teardown drops the
    // pending await silently.
    inst.awaitValue(v, .init(cm, Call.settled), .{ .notify_on_drop = false, .posted = &cm.posted });
}

/// Fails calls past their wall-clock deadline, and all calls on cancel.
pub fn checkDeadlines(p: *Plane) void {
    const k = p.k;
    if (p.codemodes.items.len == 0) return;
    const now = util.monoMs(k.io);
    var i = p.codemodes.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= p.codemodes.items.len) continue;
        const cm = p.codemodes.items[i];
        if (cm.posted) continue;
        const cancelled = if (cm.inst.scope) |s| s.cancel.requested() else k.cancelled();
        if (cancelled) {
            cm.finish(.failure("cancelled"));
        } else if (now > cm.deadline_ms) {
            var buf: [128]u8 = undefined;
            cm.finish(.failure(std.fmt.bufPrint(&buf, "timed out after {d} ms (wall clock, including awaited tool calls)", .{k.cfg.codemode_ms}) catch "timed out"));
        }
    }
}

/// Runs queued microtasks of every live Codemode isolate.
pub fn drain(p: *Plane) bool {
    var ran = false;
    for (p.codemodes.items) |cm| {
        if (cm.inst.drainJobs()) ran = true;
    }
    return ran;
}

/// A live call always makes progress eventually: its deadline settles it.
pub fn pending(p: *const Plane) bool {
    return p.codemodes.items.len > 0;
}

pub fn deinit(p: *Plane) void {
    while (p.codemodes.items.len > 0) {
        p.codemodes.items[p.codemodes.items.len - 1].finish(.failure("shutting down"));
    }
    p.codemodes.deinit(p.k.gpa);
}
