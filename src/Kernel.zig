//! The Kernel: one struct that owns all I/O, state and enforcement. The CLI,
//! the ACP server, the HTTP daemon and the C ABI library all drive this
//! same engine.
//!
//! Threading: the thread that opened the kernel is its main thread. It is
//! the only one that touches the store, the catalog, a JS runtime or a
//! client sink. Blocking work (tools, MCP requests, model streams) runs as
//! jobs on `io`; each job reports back through the completion queue and its
//! continuation runs on the main thread inside `pumpUntil`.

const Kernel = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config = @import("config.zig");
const json = @import("json.zig");
const util = @import("util.zig");
const Store = @import("Store.zig");
const llm = @import("llm.zig");
const dispatch = @import("dispatch.zig");
const gate = @import("gate.zig");
const Catalog = @import("catalog.zig").Catalog;
const Model = @import("catalog.zig").Model;
const refreshCatalog = @import("catalog.zig").refresh;
const SecretSet = @import("secrets.zig").Set;
const secretsFromEnv = @import("secrets.zig").fromEnv;
const scrubbedEnv = @import("secrets.zig").scrubbedEnv;
const ReplayState = @import("replay.zig").State;

gpa: Allocator,
io: Io,
env: *const std.process.Environ.Map,
/// Process-lifetime allocations: config strings, the catalog, ids that
/// outlive a turn.
arena: std.heap.ArenaAllocator,

cfg: config.Config,
store: Store,
/// Shared HTTP(S) client for the model APIs (transport.zig).
http: std.http.Client,
secrets: SecretSet = .{},
catalog: Catalog = .{},
/// The model the loop talks to (`setModel`).
model: Model = .{ .provider = "", .id = "" },
/// Credential cache for `model` (see llm.credential).
cred: ?llm.Credential = null,
cred_for: []const u8 = "",
mock: ?*llm.Mock = null,
/// Set by `oi replay`: model turns and tool results come from a recording.
replay: ?*ReplayState = null,
/// The `oi __sandbox` helper ("" = run children unwrapped).
self_exe: []const u8 = "",
/// Scrubbed environment for shell and MCP children.
child_env: std.process.Environ.Map,
/// Ctrl+C, ACP session/cancel.
cancel: std.atomic.Value(bool) = .init(false),
/// Session of the running turn.
current_sid: []const u8 = "",
always_allow: std.StringHashMapUnmanaged(void) = .empty,
asker: ?Asker = null,

sinks_mu: Io.Mutex = .init,
sinks: std.ArrayList(Sink) = .empty,
next_sink: u32 = 0,

queue: Queue = .{},
/// Jobs started and not yet reaped by the pump.
inflight: usize = 0,
jobs: Io.Group = .init,
/// Called while a turn waits on the model or tools, so an interactive
/// client on the main thread can read keys and redraw. It must not call
/// back into the kernel.
tick_hook: ?Hook = null,

/// The QuickJS plane, when attached (plane.zig). The native core runs the
/// same without it.
ext: ?Extension = null,

// ---- client-facing types ----------------------------------------------------

/// A client-facing delta. Strings are borrowed for the duration of the sink call.
pub const Update = struct {
    kind: Kind,
    session_id: []const u8 = "",
    text: []const u8 = "",
    tool_id: []const u8 = "",
    tool_name: []const u8 = "",
    is_error: bool = false,

    /// Values are part of the C ABI (include/oi.h).
    pub const Kind = enum(c_int) { text = 0, thinking = 1, tool_call = 2, tool_result = 3, notice = 4, @"error" = 5, turn_end = 6 };
};

pub const Sink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, u: Update) void,
    id: u32 = 0,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), Update) void) Sink {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, u: Update) void {
                f(@as(P, @ptrCast(@alignCast(ctx))), u);
            }
        }.call };
    }
};

pub const AskAnswer = enum { no, yes, always };

/// Asks the attached client to approve a tool call.
pub const Asker = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, sid: []const u8, tool: []const u8, summary: []const u8) AskAnswer,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8, []const u8, []const u8) AskAnswer) Asker {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, sid: []const u8, tool: []const u8, summary: []const u8) AskAnswer {
                return f(@as(P, @ptrCast(@alignCast(ctx))), sid, tool, summary);
            }
        }.call };
    }

    pub fn ask(a: Asker, sid: []const u8, tool: []const u8, summary: []const u8) AskAnswer {
        return a.func(a.ctx, sid, tool, summary);
    }
};

pub const Hook = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, k: *Kernel) void,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), *Kernel) void) Hook {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, k: *Kernel) void {
                f(@as(P, @ptrCast(@alignCast(ctx))), k);
            }
        }.call };
    }
};

// ---- continuations ------------------------------------------------------------

/// The outcome of an asynchronous operation: a JSON document (ok) or an
/// error message (!ok). The text is only valid during the continuation.
pub const Result = struct {
    ok: bool,
    text: []const u8 = "",

    pub fn success(text: []const u8) Result {
        return .{ .ok = true, .text = text };
    }
    pub fn failure(text: []const u8) Result {
        return .{ .ok = false, .text = text };
    }
};

/// A continuation: runs on the main thread with an operation's Result.
pub const Cont = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, k: *Kernel, r: Result) void = null,

    pub const none: Cont = .{};

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), *Kernel, Result) void) Cont {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: ?*anyopaque, k: *Kernel, r: Result) void {
                f(@as(P, @ptrCast(@alignCast(ctx.?))), k, r);
            }
        }.call };
    }

    pub fn run(c: Cont, k: *Kernel, r: Result) void {
        if (c.func) |f| f(c.ctx, k, r);
    }
};

// ---- extension seam ---------------------------------------------------------------

/// The interface the QuickJS plane implements (plane.zig). Every entry runs
/// on the main thread.
pub const Extension = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Plugin and MCP tool lookup.
        resolve: *const fn (ptr: *anyopaque, name: []const u8) ?dispatch.Resolved,
        /// Runs a meta, plugin or MCP tool; `cont` receives the dispatch result.
        start: *const fn (ptr: *anyopaque, dc: dispatch.Ctx, tool: dispatch.Resolved, input: json.Value, cont: Cont) void,
        /// Runs plugin `before_tool` hooks. Returns false when no hook is
        /// registered (the caller proceeds synchronously); otherwise `cont`
        /// later receives `{deny}` / `{input}` / nothing.
        before_tool: *const fn (ptr: *anyopaque, dc: dispatch.Ctx, name: []const u8, input: json.Value, cont: Cont) bool,
        /// Plugin `before_model` hooks; returns the (possibly replaced) messages.
        transform_messages: *const fn (ptr: *anyopaque, arena: Allocator, sid: []const u8, msgs: json.Value) json.Value,
        /// Appends plugin prompt sections to the system prompt.
        extra_prompt: *const fn (ptr: *anyopaque, w: *Io.Writer) Io.Writer.Error!void,
        /// Appends the meta tools and activated plugin / MCP tools.
        extra_tools: *const fn (ptr: *anyopaque, arena: Allocator, path: []const Store.Event, tools: *json.Value) void,
        /// Drains JS microtasks, enforces deadlines; called every pump tick.
        pump: *const fn (ptr: *anyopaque) void,
        /// True while JS jobs can still make progress.
        pending: *const fn (ptr: *anyopaque) bool,
        /// Records which plugins are loaded on a session (once per process).
        announce: *const fn (ptr: *anyopaque, sid: []const u8) void,
        shutdown: *const fn (ptr: *anyopaque) void,
    };
};

// ---- lifecycle ------------------------------------------------------------------

pub const OpenError = error{ OpenFailed, OutOfMemory };

/// A message explaining why `open` (or another fallible kernel call) failed.
pub const Diagnostic = config.Diagnostic;

/// Opens the kernel. `cfg` strings must outlive the kernel; they are
/// copied into its arena.
pub fn open(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, cfg: config.Config, diag: *Diagnostic) OpenError!*Kernel {
    const k = try gpa.create(Kernel);
    errdefer gpa.destroy(k);
    k.* = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .arena = .init(gpa),
        .cfg = cfg,
        .store = undefined,
        .http = .{ .allocator = gpa, .io = io },
        .child_env = .init(gpa),
    };
    errdefer k.arena.deinit();
    const a = k.arena.allocator();

    if (!std.mem.eql(u8, cfg.db_path, ":memory:")) {
        Io.Dir.cwd().createDirPath(io, util.dirname(cfg.db_path)) catch {};
    }
    var msg: [256]u8 = undefined;
    @memset(&msg, 0);
    k.store = Store.open(io, cfg.db_path, &msg) catch {
        diag.set("{s}", .{std.mem.sliceTo(&msg, 0)}) catch {};
        return error.OpenFailed;
    };
    errdefer k.store.close();

    secretsFromEnv(&k.secrets, a, env) catch {};
    scrubbedEnv(&k.child_env, env) catch {};
    // The sandbox helper is this binary re-executed as `oi __sandbox`.
    // Embedders (libharness) point OI_SANDBOX_HELPER at an oi binary.
    const helper = util.getenv(env, "OI_SANDBOX_HELPER");
    if (helper.len > 0) {
        k.self_exe = helper;
    } else if (std.process.executablePathAlloc(io, a)) |exe| {
        if (isOiBinary(exe)) k.self_exe = exe;
    } else |_| {}

    k.catalog.init(a);
    k.catalog.loadCache(a, io, env);
    k.catalog.applyBaseUrlEnv(a, env) catch {};
    if (cfg.providers) |p| {
        k.catalog.applyConfig(a, p, diag) catch return error.OpenFailed;
    }
    if (std.mem.eql(u8, cfg.provider, "mock")) {
        if (cfg.mock_script.len == 0) {
            diag.set("provider=mock needs OI_MOCK_SCRIPT", .{}) catch {};
            return error.OpenFailed;
        }
        k.mock = llm.Mock.load(a, io, env, cfg.mock_script) catch {
            diag.set("cannot read mock script {s}", .{cfg.mock_script}) catch {};
            return error.OpenFailed;
        };
    }
    k.setModel(cfg.model, diag) catch {
        if (k.mock == null) return error.OpenFailed;
        k.model = .{ .provider = "mock", .id = "mock", .api = .anthropic_messages, .reasoning = true, .max_output = 64000 };
    };
    return k;
}

pub fn close(k: *Kernel) void {
    if (k.ext) |e| e.vtable.shutdown(e.ptr);
    k.ext = null;
    k.jobs.cancel(k.io);
    k.store.close();
    k.http.deinit();
    k.child_env.deinit();
    k.sinks.deinit(k.gpa);
    k.always_allow.deinit(k.gpa);
    k.queue.items.deinit(k.gpa);
    k.arena.deinit();
    k.gpa.destroy(k);
}

/// Only an oi executable understands `__sandbox`; a host program embedding
/// libharness must not be re-executed with it.
pub fn isOiBinary(path: []const u8) bool {
    const base = util.basename(path);
    return std.mem.eql(u8, base, "oi") or std.mem.startsWith(u8, base, "oi-") or std.mem.startsWith(u8, base, "oi.");
}

/// Switches the model the loop talks to. An unknown ref triggers a one-time
/// refresh of the models.dev registry (unless OI_OFFLINE is set).
pub fn setModel(k: *Kernel, ref: []const u8, diag: *Diagnostic) error{OpenFailed}!void {
    var m = k.catalog.resolve(ref);
    if (m == null and !k.catalog.loaded and util.getenv(k.env, "OI_OFFLINE").len == 0) {
        refreshCatalog(k) catch {};
        m = k.catalog.resolve(ref);
    }
    const model = m orelse {
        diag.set("unknown model \"{s}\" (try `oi models`, or use provider/model)", .{ref}) catch {};
        return error.OpenFailed;
    };
    if (model.api == .unsupported) {
        diag.set("{s} uses an API oi does not speak yet", .{ref}) catch {};
        return error.OpenFailed;
    }
    k.model = model;
    k.cfg.model = model.ref(k.arena.allocator()) catch ref;
}

/// The model that produced the last assistant turn on a session's branch
/// ("" when none). Allocated in `a`.
pub fn sessionLastModel(k: *Kernel, a: Allocator, sid: []const u8) []const u8 {
    const path = k.store.headPath(a, sid) catch return "";
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (!std.mem.eql(u8, path[i].kind, "assistant")) continue;
        const v = json.parseOrNull(a, path[i].payload) orelse return "";
        const src = json.str(v, "src");
        const bar = std.mem.findScalar(u8, src, '|') orelse return "";
        return src[bar + 1 ..];
    }
    return "";
}

pub fn newSession(k: *Kernel, a: Allocator) Store.Error![]const u8 {
    return k.store.createSession(a, k.cfg.cwd, null);
}

// ---- clients --------------------------------------------------------------------

pub fn subscribe(k: *Kernel, sink: Sink) u32 {
    k.sinks_mu.lockUncancelable(k.io);
    defer k.sinks_mu.unlock(k.io);
    k.next_sink += 1;
    var s = sink;
    s.id = k.next_sink;
    k.sinks.append(k.gpa, s) catch return 0;
    return s.id;
}

pub fn unsubscribe(k: *Kernel, id: u32) void {
    k.sinks_mu.lockUncancelable(k.io);
    defer k.sinks_mu.unlock(k.io);
    for (k.sinks.items, 0..) |s, i| {
        if (s.id == id) {
            _ = k.sinks.orderedRemove(i);
            return;
        }
    }
}

/// Delivers an update to every subscribed client (main thread).
pub fn emit(k: *Kernel, u: Update) void {
    k.sinks_mu.lockUncancelable(k.io);
    defer k.sinks_mu.unlock(k.io);
    for (k.sinks.items) |s| s.func(s.ctx, u);
}

/// Formats and emits a notice.
pub fn notice(k: *Kernel, sid: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    k.emit(.{ .kind = .notice, .session_id = sid, .text = std.fmt.bufPrint(&buf, fmt, args) catch fmt });
}

/// Requests cancellation of the running turn. Safe from any thread or a
/// signal handler.
pub fn requestCancel(k: *Kernel) void {
    k.cancel.store(true, .seq_cst);
}

pub fn cancelled(k: *const Kernel) bool {
    return k.cancel.load(.seq_cst);
}

pub fn allowAlways(k: *Kernel, tool: []const u8) void {
    const name = k.arena.allocator().dupe(u8, tool) catch return;
    k.always_allow.put(k.gpa, name, {}) catch {};
}

// ---- event loop -------------------------------------------------------------------

pub const Queue = struct {
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    items: std.ArrayList(Completion) = .empty,
};

pub const Completion = struct {
    cont: Cont,
    result: Result,
    /// A job finished (the pump decrements `inflight`).
    from_job: bool = false,
};

/// Queues `cont(r)` to run on the main thread at the next pump tick. Safe
/// from any thread. `r.text` is copied.
pub fn complete(k: *Kernel, cont: Cont, r: Result) void {
    k.post(cont, r, false);
}

fn post(k: *Kernel, cont: Cont, r: Result, from_job: bool) void {
    const text = k.gpa.dupe(u8, r.text) catch "out of memory";
    k.queue.mu.lockUncancelable(k.io);
    defer k.queue.mu.unlock(k.io);
    k.queue.items.append(k.gpa, .{ .cont = cont, .result = .{ .ok = r.ok, .text = text }, .from_job = from_job }) catch {
        k.gpa.free(text);
        return;
    };
    k.queue.cond.signal(k.io);
}

/// Marks the start of a job that will report with `finishJob` (for jobs
/// that manage their own future, e.g. a cancellable model stream).
pub fn beginJob(k: *Kernel) void {
    k.inflight += 1;
}

/// Reports a job started with `beginJob`. Safe from any thread.
pub fn finishJob(k: *Kernel, cont: Cont, r: Result) void {
    k.post(cont, r, true);
}

/// Runs `func(arena, payload)` as a job off the main thread; `cont`
/// receives its Result on the main thread. The arena lives until the job
/// returns: anything the continuation needs must be in the Result text.
/// `payload` is copied; pointers in it must stay valid until `cont` runs.
pub fn spawn(k: *Kernel, cont: Cont, comptime func: anytype, payload: anytype) void {
    const P = @TypeOf(payload);
    const Job = struct {
        fn run(kk: *Kernel, c: Cont, p: P) void {
            var arena: std.heap.ArenaAllocator = .init(kk.gpa);
            defer arena.deinit();
            const r: Result = func(arena.allocator(), p);
            kk.post(c, r, true);
        }
    };
    k.inflight += 1;
    k.jobs.concurrent(k.io, Job.run, .{ k, cont, payload }) catch {
        // No unit of concurrency available: run it here. The continuation
        // still goes through the queue, so callers see the same ordering.
        Job.run(k, cont, payload);
    };
}

/// Pumps completions until `done.*` is true. Returns false when nothing can
/// make progress (no jobs in flight, nothing queued, no JS pending): the
/// awaited operation can never settle.
pub fn pumpUntil(k: *Kernel, done: *const bool) bool {
    return k.pump(done, false);
}

/// Like `pumpUntil`, but also returns (false) as soon as cancellation is
/// requested.
pub fn pumpUntilOrCancel(k: *Kernel, done: *const bool) bool {
    return k.pump(done, true);
}

fn pump(k: *Kernel, done: *const bool, stop_on_cancel: bool) bool {
    var batch: std.ArrayList(Completion) = .empty;
    defer batch.deinit(k.gpa);
    while (true) {
        if (k.ext) |e| e.vtable.pump(e.ptr);
        if (k.tick_hook) |h| h.func(h.ctx, k);
        if (done.*) return true;
        if (stop_on_cancel and k.cancelled()) return false;

        k.queue.mu.lockUncancelable(k.io);
        if (k.queue.items.items.len == 0) {
            const js = if (k.ext) |e| e.vtable.pending(e.ptr) else false;
            if (k.inflight == 0 and !js) {
                k.queue.mu.unlock(k.io);
                return false;
            }
            k.queue.cond.waitTimeout(k.io, &k.queue.mu, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
        std.mem.swap(std.ArrayList(Completion), &batch, &k.queue.items);
        k.queue.mu.unlock(k.io);

        for (batch.items) |c| {
            if (c.from_job) k.inflight -= 1;
            c.cont.run(k, c.result);
            k.gpa.free(c.result.text);
        }
        batch.clearRetainingCapacity();
    }
}

/// Runs queued continuations without waiting.
pub fn pumpOnce(k: *Kernel) void {
    const done = true;
    _ = k.pumpUntil(&done);
    // pumpUntil returns before draining when done is already set; drain here.
    var batch: std.ArrayList(Completion) = .empty;
    defer batch.deinit(k.gpa);
    k.queue.mu.lockUncancelable(k.io);
    std.mem.swap(std.ArrayList(Completion), &batch, &k.queue.items);
    k.queue.mu.unlock(k.io);
    for (batch.items) |c| {
        if (c.from_job) k.inflight -= 1;
        c.cont.run(k, c.result);
        k.gpa.free(c.result.text);
    }
}

test {
    _ = gate;
}
