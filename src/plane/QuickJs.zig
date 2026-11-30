//! The quickjs-ng implementation of `PluginRuntime`: one Isolate per
//! plugin, keyed by handle.

const QuickJs = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Kernel = @import("../Kernel.zig");
const Isolate = @import("Isolate.zig");
const js = @import("js.zig");
const plane_mod = @import("plane.zig");
const Plane = plane_mod.Plane;
const PluginRuntime = plane_mod.PluginRuntime;
const Handle = plane_mod.Handle;
const Cont = Kernel.Cont;

k: *Kernel,
plane: *Plane,
plugins: std.AutoArrayHashMapUnmanaged(Handle, *Isolate) = .empty,

pub fn runtime(q: *QuickJs) PluginRuntime {
    return .{ .ptr = q, .vtable = &vtable };
}

const vtable: PluginRuntime.VTable = .{
    .load = load,
    .invoke = invoke,
    .unload = unload,
    .interrupt = interrupt,
    .mem_used = memUsed,
    .drain = drain,
    .pending = pending,
    .fire_timers = fireTimers,
    .next_timer = nextTimer,
};

fn self(ptr: *anyopaque) *QuickJs {
    return @ptrCast(@alignCast(ptr));
}

fn load(ptr: *anyopaque, a: Allocator, handle: Handle, name: []const u8, src: []const u8) ?[]const u8 {
    const q = self(ptr);
    const inst = Isolate.create(q.k, .plugin, name, q.k.cfg.plugin_mem_mb, q.plane) catch |e| return switch (e) {
        error.OutOfMemory => "out of memory",
        error.RuntimeFailed => "JS_NewRuntime2 failed (memory cap too small?)",
        error.PreludeFailed => "the plugin prelude failed to run (memory cap too small?)",
    };
    inst.handle = handle;
    q.plugins.put(q.k.gpa, handle, inst) catch {
        _ = inst.destroy();
        return "out of memory";
    };
    return inst.evalScript(a, src, name);
}

fn invoke(ptr: *anyopaque, handle: Handle, fn_ref: u32, payload_json: []const u8, cont: Cont) void {
    const q = self(ptr);
    const inst = q.plugins.get(handle) orelse return q.k.complete(cont, .failure("plugin is not loaded"));
    if (fn_ref >= inst.fns.items.len) return q.k.complete(cont, .failure("plugin is not loaded"));
    var scratch: std.heap.ArenaAllocator = .init(q.k.gpa);
    defer scratch.deinit();
    const ret = inst.callJson(scratch.allocator(), inst.fns.items[fn_ref], payload_json);
    if (js.isException(ret)) return q.k.complete(cont, .failure(inst.takeException(scratch.allocator())));
    inst.awaitValue(ret, cont, .{});
}

fn unload(ptr: *anyopaque, handle: Handle) usize {
    const q = self(ptr);
    const kv = q.plugins.fetchOrderedRemove(handle) orelse return 0;
    return kv.value.destroy();
}

fn interrupt(ptr: *anyopaque, handle: Handle) void {
    const q = self(ptr);
    // a deadline in the past: the next interrupt poll stops the script
    if (q.plugins.get(handle)) |inst| inst.deadline_ms = 1;
}

fn memUsed(ptr: *anyopaque, handle: Handle) Isolate.MemUsage {
    const q = self(ptr);
    const inst = q.plugins.get(handle) orelse return .{};
    return inst.memUsage();
}

fn drain(ptr: *anyopaque) bool {
    const q = self(ptr);
    var ran = false;
    for (q.plugins.values()) |inst| {
        if (inst.drainJobs()) ran = true;
    }
    return ran;
}

fn pending(ptr: *anyopaque) bool {
    const q = self(ptr);
    for (q.plugins.values()) |inst| if (inst.jobPending() or inst.oneShotArmed()) return true;
    return false;
}

fn fireTimers(ptr: *anyopaque, now: i64) void {
    const q = self(ptr);
    for (q.plugins.values()) |inst| inst.fireTimers(now);
}

fn nextTimer(ptr: *anyopaque) ?i64 {
    const q = self(ptr);
    var best: ?i64 = null;
    for (q.plugins.values()) |inst| if (inst.nextDue()) |d| {
        if (best == null or d < best.?) best = d;
    };
    return best;
}

pub fn deinit(q: *QuickJs) void {
    for (q.plugins.values()) |inst| _ = inst.destroy();
    q.plugins.deinit(q.k.gpa);
}
