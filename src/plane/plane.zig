//! The QuickJS plane: plugin lifecycle, reversible effect registries, hook
//! chains, Codemode and deferred tool discovery. It attaches to the native
//! kernel through `Kernel.Extension` (`k.ext`), so the agent loop runs the
//! same with or without it. QuickJS only runs plugin policy and Codemode
//! scripts: plugins shape the loop through hooks, tools and prompt
//! sections, never by replacing it.
//!
//! Scoped handles make plugins reversible: every tool, hook and prompt a
//! plugin registers is tagged with its handle, and unloading sweeps that
//! handle's entries and then frees the isolate (0 bytes stay charged to it).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../json.zig");
const util = @import("../util.zig");
const gate = @import("../gate.zig");
const dispatch = @import("../dispatch.zig");
const Store = @import("../Store.zig");
const Kernel = @import("../Kernel.zig");
const Isolate = @import("Isolate.zig");
const QuickJs = @import("QuickJs.zig");
const codemode = @import("codemode.zig");
const mcp = @import("mcp.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const Handle = u32;

/// The plugin backend seam. quickjs-ng (QuickJs.zig) is the only backend
/// today; a Wasm backend (quickjs-ng compiled to Wasm in a memory-isolated
/// sandbox) can implement the same interface without touching the plane,
/// the event log or the tools. Every entry runs on the main thread.
pub const PluginRuntime = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Creates the plugin's isolate and runs its source. Returns the
        /// error text (in `a`) on failure; the caller then unloads `handle`.
        load: *const fn (ptr: *anyopaque, a: Allocator, handle: Handle, name: []const u8, src: []const u8) ?[]const u8,
        /// Calls a registered function with a JSON payload; `cont` receives
        /// the JSON of its (awaited) return value, or the error text. Always
        /// asynchronous: `cont` never runs before `invoke` returns.
        invoke: *const fn (ptr: *anyopaque, handle: Handle, fn_ref: u32, payload_json: []const u8, cont: Cont) void,
        /// Frees the isolate and its memory; returns the bytes still charged
        /// to it afterwards (0 unless the engine leaked).
        unload: *const fn (ptr: *anyopaque, handle: Handle) usize,
        interrupt: *const fn (ptr: *anyopaque, handle: Handle) void,
        mem_used: *const fn (ptr: *anyopaque, handle: Handle) Isolate.MemUsage,
        /// Runs queued guest jobs (microtasks); true if any ran.
        drain: *const fn (ptr: *anyopaque) bool,
        /// True while guest jobs are queued.
        pending: *const fn (ptr: *anyopaque) bool,
    };

    pub fn load(r: PluginRuntime, a: Allocator, handle: Handle, name: []const u8, src: []const u8) ?[]const u8 {
        return r.vtable.load(r.ptr, a, handle, name, src);
    }
    pub fn invoke(r: PluginRuntime, handle: Handle, fn_ref: u32, payload_json: []const u8, cont: Cont) void {
        r.vtable.invoke(r.ptr, handle, fn_ref, payload_json, cont);
    }
    pub fn unload(r: PluginRuntime, handle: Handle) usize {
        return r.vtable.unload(r.ptr, handle);
    }
    pub fn memUsed(r: PluginRuntime, handle: Handle) Isolate.MemUsage {
        return r.vtable.mem_used(r.ptr, handle);
    }
};

pub const ToolEntry = struct {
    owner: Handle,
    name: []const u8,
    description: []const u8,
    /// input_schema JSON.
    schema: []const u8,
    /// Hidden until tool_search finds it.
    deferred: bool,
    fn_ref: u32,
};

pub const HookKind = enum { before_model, before_tool };

pub const HookEntry = struct {
    owner: Handle,
    hook: HookKind,
    fn_ref: u32,
};

pub const PromptEntry = struct {
    owner: Handle,
    id: []const u8,
    text: []const u8,
};

pub const PluginInfo = struct {
    handle: Handle,
    name: []const u8,
    path: []const u8,
    /// First 8 bytes of the source's SHA-256, hex.
    sha: [16]u8,
    /// Holds this plugin's info and registry strings; freed on unload.
    arena: *std.heap.ArenaAllocator,
};

const default_schema = "{\"type\":\"object\",\"properties\":{}}";

const meta_tools_schema =
    \\[
    \\{"name":"tool_search","description":"Find more tools (plugin and MCP tools are not loaded up front). Returns matching tools; they become callable on your next turn.","input_schema":{"type":"object","properties":{"query":{"type":"string","description":"keywords, e.g. 'github issues' or 'database query'"},"limit":{"type":"integer"}},"required":["query"]}},
    \\{"name":"codemode","description":"Run async JavaScript in an isolated sandbox (no fs/net; 64 MB, 60 s). Call tools with await tools.read({path}), tools.bash({command}), tools.call(name, input); each returns the result text or throws. console.log output and the return value come back to you. Use it to chain many calls, loop, or filter large outputs in one step.","input_schema":{"type":"object","properties":{"code":{"type":"string","description":"body of an async function"}},"required":["code"]}}
    \\]
;

pub const Plane = struct {
    k: *Kernel,
    runtime: PluginRuntime,
    qjs: *QuickJs,
    tools: std.ArrayList(ToolEntry) = .empty,
    hooks: std.ArrayList(HookEntry) = .empty,
    prompts: std.ArrayList(PromptEntry) = .empty,
    infos: std.ArrayList(PluginInfo) = .empty,
    next: Handle = 0,
    mcp: mcp.Supervisor = .{},
    /// Sessions that have a plugin_load event this process (gpa keys).
    announced: std.StringHashMapUnmanaged(void) = .empty,
    /// Live Codemode calls.
    codemodes: std.ArrayList(*codemode.Call) = .empty,
    /// Bytes still charged to the last isolate freed (tests, /plugins).
    last_leak: usize = 0,
    /// The message `loadSource` returns.
    last_error: [512]u8 = undefined,
    last_error_len: usize = 0,

    fn create(k: *Kernel) Allocator.Error!*Plane {
        const p = try k.gpa.create(Plane);
        errdefer k.gpa.destroy(p);
        const q = try k.gpa.create(QuickJs);
        q.* = .{ .k = k, .plane = p };
        p.* = .{ .k = k, .runtime = q.runtime(), .qjs = q };
        return p;
    }

    fn destroy(p: *Plane) void {
        const k = p.k;
        while (p.infos.items.len > 0) p.unload(p.infos.items[p.infos.items.len - 1].handle);
        codemode.deinit(p);
        p.mcp.shutdown(k);
        p.qjs.deinit();
        k.gpa.destroy(p.qjs);
        p.tools.deinit(k.gpa);
        p.hooks.deinit(k.gpa);
        p.prompts.deinit(k.gpa);
        p.infos.deinit(k.gpa);
        var it = p.announced.keyIterator();
        while (it.next()) |key| k.gpa.free(key.*);
        p.announced.deinit(k.gpa);
        k.gpa.destroy(p);
    }

    fn info(p: *Plane, h: Handle) ?*PluginInfo {
        for (p.infos.items) |*i| if (i.handle == h) return i;
        return null;
    }

    // ---- lifecycle ------------------------------------------------------------

    /// Project plugins are loaded after user plugins, then --plugin files.
    fn pluginPaths(p: *Plane, a: Allocator) Allocator.Error![]const []const u8 {
        const k = p.k;
        var out: std.ArrayList([]const u8) = .empty;
        const dirs = [_][]const u8{
            try util.join(a, &.{ try util.configHome(a, k.env), "plugins" }),
            try util.join(a, &.{ k.cfg.cwd, ".oi", "plugins" }),
        };
        for (dirs) |dir| {
            var d = Io.Dir.cwd().openDir(k.io, dir, .{ .iterate = true }) catch continue;
            defer d.close(k.io);
            var names: std.ArrayList([]const u8) = .empty;
            var it = d.iterate();
            while (it.next(k.io) catch null) |e| {
                if (e.kind == .directory or !std.mem.endsWith(u8, e.name, ".js")) continue;
                try names.append(a, try a.dupe(u8, e.name));
            }
            std.mem.sort([]const u8, names.items, {}, lessThan);
            for (names.items) |n| try out.append(a, try util.join(a, &.{ dir, n }));
        }
        for (k.cfg.plugin_files.items) |f| try out.append(a, try gate.canonicalPath(a, k.io, k.env, k.cfg.cwd, f));
        return out.items;
    }

    /// Loads every plugin from disk; returns how many failed.
    fn loadAll(p: *Plane) usize {
        if (p.k.cfg.no_plugins) return 0;
        var scratch: std.heap.ArenaAllocator = .init(p.k.gpa);
        defer scratch.deinit();
        const paths = p.pluginPaths(scratch.allocator()) catch return 0;
        var errs: usize = 0;
        for (paths) |path| {
            if (p.loadFile(path) != null) errs += 1;
        }
        return errs;
    }

    /// Returns the error message on failure (also emitted as an error update).
    pub fn loadFile(p: *Plane, path: []const u8) ?[]const u8 {
        const k = p.k;
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const data = Io.Dir.cwd().readFileAlloc(k.io, path, a, .limited(16 << 20)) catch |e| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "cannot read plugin {s}: {s}", .{ path, @errorName(e) }) catch "cannot read plugin";
            k.emit(.{ .kind = .@"error", .text = msg, .is_error = true });
            return "cannot read plugin";
        };
        return p.loadSource(std.fs.path.stem(path), path, data);
    }

    /// Loads a plugin from source. A failed load leaves none of its effects
    /// behind. Returns the error message (static or arena-lived until the
    /// next load) on failure.
    pub fn loadSource(p: *Plane, name: []const u8, path: []const u8, src: []const u8) ?[]const u8 {
        const k = p.k;
        const arena = k.gpa.create(std.heap.ArenaAllocator) catch return "out of memory";
        arena.* = .init(k.gpa);
        const a = arena.allocator();
        p.next += 1;
        const h = p.next;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(src, &digest, .{});
        const entry: PluginInfo = .{
            .handle = h,
            .name = a.dupe(u8, name) catch "",
            .path = a.dupe(u8, path) catch "",
            .sha = std.fmt.bytesToHex(digest[0..8].*, .lower),
            .arena = arena,
        };
        p.infos.append(k.gpa, entry) catch {
            arena.deinit();
            k.gpa.destroy(arena);
            return "out of memory";
        };
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        if (p.runtime.load(scratch.allocator(), h, name, src)) |e| {
            // A failed load must not leave half its effects behind.
            p.unload(h);
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "plugin {s} failed to load: {s}", .{ name, util.firstLine(e, 300) }) catch "plugin failed to load";
            k.emit(.{ .kind = .@"error", .text = msg, .is_error = true });
            p.last_error_len = @min(msg.len, p.last_error.len);
            @memcpy(p.last_error[0..p.last_error_len], msg[0..p.last_error_len]);
            return p.last_error[0..p.last_error_len];
        }
        return null;
    }

    /// Deterministic unload: zero orphaned tools, hooks or prompts; the
    /// isolate freed.
    pub fn unload(p: *Plane, h: Handle) void {
        sweep(ToolEntry, &p.tools, h);
        sweep(HookEntry, &p.hooks, h);
        sweep(PromptEntry, &p.prompts, h);
        p.k.agents.removeOwned(p.k, h);
        p.last_leak = p.runtime.unload(h);
        for (p.infos.items, 0..) |i, idx| if (i.handle == h) {
            const removed = p.infos.orderedRemove(idx);
            removed.arena.deinit();
            p.k.gpa.destroy(removed.arena);
            break;
        };
    }

    fn sweep(comptime T: type, list: *std.ArrayList(T), h: Handle) void {
        var i = list.items.len;
        while (i > 0) {
            i -= 1;
            if (list.items[i].owner == h) _ = list.orderedRemove(i);
        }
    }

    /// Hot reload: unload everything (in reverse), then load from disk again.
    pub fn reloadAll(p: *Plane, sid: []const u8) void {
        const k = p.k;
        const before = p.infos.items.len;
        while (p.infos.items.len > 0) p.unload(p.infos.items[p.infos.items.len - 1].handle);
        k.agents.loadProfiles(k);
        const errs = p.loadAll();
        var buf: [64]u8 = undefined;
        const failed = if (errs > 0) std.fmt.bufPrint(&buf, ", {d} failed", .{errs}) catch "" else "";
        k.notice(sid, "reloaded plugins: {d} unloaded, {d} loaded{s}", .{ before, p.infos.items.len, failed });
        if (sid.len > 0) {
            var scratch: std.heap.ArenaAllocator = .init(k.gpa);
            defer scratch.deinit();
            const payload = p.pluginsJson(scratch.allocator()) catch return;
            _ = k.store.append(scratch.allocator(), sid, "plugin_reload", payload, .{}) catch {};
        }
    }

    fn pluginsJson(p: *Plane, a: Allocator) Allocator.Error![]const u8 {
        var b: std.ArrayList(u8) = .empty;
        try b.appendSlice(a, "{\"plugins\":[");
        for (p.infos.items, 0..) |i, n| {
            if (n > 0) try b.append(a, ',');
            try b.print(a, "{{\"name\":{f},\"sha\":\"{s}\"}}", .{ json.fmtString(i.name), &i.sha });
        }
        try b.appendSlice(a, "]}");
        return b.items;
    }

    // ---- registrations (called from host functions) -----------------------------

    /// Returns why the tool was rejected (in `a`), or null.
    pub fn registerTool(p: *Plane, a: Allocator, h: Handle, spec: json.Value, fn_ref: u32) ?[]const u8 {
        const name = json.str(spec, "name");
        if (name.len == 0) return "tool name is required";
        for (name) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) {
                return std.fmt.allocPrint(a, "invalid tool name \"{s}\" (use [A-Za-z0-9_-])", .{name}) catch "invalid tool name";
            }
        }
        if (dispatch.resolve(p.k, name).kind != .unknown) {
            return std.fmt.allocPrint(a, "tool \"{s}\" is already registered", .{name}) catch "tool is already registered";
        }
        const owner = p.info(h) orelse return "plugin is not loaded";
        const pa = owner.arena.allocator();
        const schema = if (json.get(spec, "input_schema")) |s| json.stringify(pa, s) catch return "out of memory" else default_schema;
        p.tools.append(p.k.gpa, .{
            .owner = h,
            .name = pa.dupe(u8, name) catch return "out of memory",
            .description = pa.dupe(u8, json.str(spec, "description")) catch return "out of memory",
            .schema = schema,
            .deferred = json.boolean(spec, "deferred"),
            .fn_ref = fn_ref,
        }) catch return "out of memory";
        return null;
    }

    pub fn registerHook(p: *Plane, a: Allocator, h: Handle, hook: []const u8, fn_ref: u32) ?[]const u8 {
        const kind = std.meta.stringToEnum(HookKind, hook) orelse
            return std.fmt.allocPrint(a, "unknown hook \"{s}\" (known: before_model, before_tool)", .{hook}) catch "unknown hook";
        p.hooks.append(p.k.gpa, .{ .owner = h, .hook = kind, .fn_ref = fn_ref }) catch return "out of memory";
        return null;
    }

    pub fn registerPrompt(p: *Plane, h: Handle, id: []const u8, text: []const u8) Allocator.Error!void {
        const owner = p.info(h) orelse return;
        const pa = owner.arena.allocator();
        for (p.prompts.items) |*e| {
            if (e.owner == h and std.mem.eql(u8, e.id, id)) {
                e.text = try pa.dupe(u8, text);
                return;
            }
        }
        try p.prompts.append(p.k.gpa, .{ .owner = h, .id = try pa.dupe(u8, id), .text = try pa.dupe(u8, text) });
    }

    /// `oi.registerAgent(spec)`: a sub-agent profile owned by the plugin.
    pub fn registerAgent(p: *Plane, h: Handle, spec: json.Value) ?[]const u8 {
        const owner = p.info(h) orelse return "plugin is not loaded";
        return p.k.agents.addPluginProfile(p.k, h, owner.name, spec);
    }

    fn hasHooks(p: *const Plane, kind: HookKind) bool {
        for (p.hooks.items) |h| if (h.hook == kind) return true;
        return false;
    }

    fn findTool(p: *Plane, name: []const u8) ?*ToolEntry {
        for (p.tools.items) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }
};

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

// ---- hook chains ------------------------------------------------------------------
// Each hook receives the current payload and may return a partial object
// that is shallow-merged into it (or undefined for no change). Chains run
// hooks in registration order, asynchronously, through the normal pump.

const Chain = struct {
    p: *Plane,
    arena: std.heap.ArenaAllocator,
    /// Snapshot: a reload mid-chain must not shift the list under us.
    hooks: []HookEntry,
    idx: usize = 0,
    payload: json.Value,
    cont: Cont,
    /// Some hook returned `messages`.
    touched: bool = false,
    /// Receives `touched` when the chain ends, so before_model can keep the
    /// caller's own messages byte for byte instead of a JSON round trip.
    touched_out: ?*bool = null,

    fn create(p: *Plane, kind: HookKind, cont: Cont) Allocator.Error!*Chain {
        const ch = try p.k.gpa.create(Chain);
        ch.* = .{ .p = p, .arena = .init(p.k.gpa), .hooks = &.{}, .payload = json.emptyObject(), .cont = cont };
        const a = ch.arena.allocator();
        var list: std.ArrayList(HookEntry) = .empty;
        for (p.hooks.items) |h| if (h.hook == kind) list.append(a, h) catch {
            ch.destroy();
            return error.OutOfMemory;
        };
        ch.hooks = list.items;
        return ch;
    }

    fn destroy(ch: *Chain) void {
        const gpa = ch.p.k.gpa;
        ch.arena.deinit();
        gpa.destroy(ch);
    }

    fn step(ch: *Chain) void {
        const a = ch.arena.allocator();
        const text = json.stringify(a, ch.payload) catch return ch.end(.failure("out of memory"));
        if (ch.idx >= ch.hooks.len) return ch.end(.success(text));
        const h = ch.hooks[ch.idx];
        ch.idx += 1;
        ch.p.runtime.invoke(h.owner, h.fn_ref, text, .init(ch, got));
    }

    fn got(ch: *Chain, _: *Kernel, r: Result) void {
        if (!r.ok) return ch.end(.failure(r.text));
        const a = ch.arena.allocator();
        if (r.text.len > 0) {
            if (json.parseOrNull(a, r.text)) |patch| if (patch == .object) {
                var it = patch.object.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, "messages")) ch.touched = true;
                    ch.payload.object.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
                }
            };
        }
        ch.step();
    }

    fn end(ch: *Chain, r: Result) void {
        const k = ch.p.k;
        if (ch.touched_out) |t| t.* = ch.touched;
        k.complete(ch.cont, r);
        ch.destroy();
    }
};

// ---- the Extension vtable -----------------------------------------------------------

const ext_vtable: Kernel.Extension.VTable = .{
    .resolve = extResolve,
    .start = extStart,
    .before_tool = extBeforeTool,
    .transform_messages = extTransformMessages,
    .extra_prompt = extExtraPrompt,
    .extra_tools = extExtraTools,
    .pump = extPump,
    .pending = extPending,
    .announce = extAnnounce,
    .shutdown = extShutdown,
};

fn self(ptr: *anyopaque) *Plane {
    return @ptrCast(@alignCast(ptr));
}

/// The plane attached to `k`, if any.
pub fn of(k: *Kernel) ?*Plane {
    const e = k.ext orelse return null;
    if (e.vtable != &ext_vtable) return null;
    return self(e.ptr);
}

fn extResolve(ptr: *anyopaque, name: []const u8) ?dispatch.Resolved {
    const p = self(ptr);
    const eql = std.mem.eql;
    if (eql(u8, name, "tool_search")) return .{ .kind = .meta, .class = .meta, .name = name };
    if (eql(u8, name, "codemode")) return .{ .kind = .meta, .class = .meta, .name = name, .taint = true };
    for (p.tools.items, 0..) |t, i| {
        if (eql(u8, t.name, name)) return .{ .kind = .plugin, .class = .plugin, .name = name, .plugin_tool = i, .taint = true };
    }
    if (mcp.splitName(name)) |n| {
        if (p.mcp.server(n.server) != null) {
            return .{ .kind = .mcp, .class = .remote, .name = name, .mcp_server = n.server, .mcp_tool = n.tool, .taint = true };
        }
    }
    return null;
}

fn extStart(ptr: *anyopaque, dc: dispatch.Ctx, tool: dispatch.Resolved, input: json.Value, cont: Cont) void {
    const p = self(ptr);
    const k = p.k;
    switch (tool.kind) {
        .plugin => {
            // by name: a reload may have shifted the registry since resolve
            const t = p.findTool(tool.name) orelse return k.complete(cont, .failure("the plugin tool is no longer registered"));
            const pt = k.gpa.create(PluginToolCall) catch return k.complete(cont, .failure("out of memory"));
            pt.* = .{ .cont = cont };
            var scratch: std.heap.ArenaAllocator = .init(k.gpa);
            defer scratch.deinit();
            const payload = json.stringify(scratch.allocator(), input) catch "{}";
            p.runtime.invoke(t.owner, t.fn_ref, payload, .init(pt, PluginToolCall.done));
        },
        .mcp => p.mcp.call(k, tool.mcp_server, tool.mcp_tool, input, cont),
        .meta => {
            if (std.mem.eql(u8, tool.name, "codemode")) return codemode.start(p, dc, input, cont);
            if (std.mem.eql(u8, tool.name, "tool_search")) return Search.start(p, dc, input, cont);
            k.complete(cont, .failure("unknown meta tool"));
        },
        .core, .agent, .unknown => k.complete(cont, .failure("not an extension tool")),
    }
}

/// Normalises a plugin handler's return value: string | {content, is_error} | any.
const PluginToolCall = struct {
    cont: Cont,

    fn done(pt: *PluginToolCall, k: *Kernel, r: Result) void {
        const cont = pt.cont;
        k.gpa.destroy(pt);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (!r.ok) {
            return cont.run(k, .failure(std.fmt.allocPrint(a, "plugin tool threw: {s}", .{r.text}) catch "plugin tool threw"));
        }
        const v = json.parseOrNull(a, r.text) orelse return cont.run(k, .success(r.text));
        switch (v) {
            .string => |s| return cont.run(k, .success(s)),
            .object => if (json.get(v, "content")) |c| {
                const text = json.asStr(c) orelse (json.stringify(a, c) catch "");
                return cont.run(k, .{ .ok = !json.boolean(v, "is_error"), .text = text });
            },
            else => {},
        }
        cont.run(k, .success(r.text));
    }
};

/// before_tool: async; can deny ({deny: "reason"}) or rewrite input. The
/// capability gate still runs on the rewritten input: plugins can only
/// make a call stricter, never bypass enforcement.
fn extBeforeTool(ptr: *anyopaque, dc: dispatch.Ctx, name: []const u8, input: json.Value, cont: Cont) bool {
    const p = self(ptr);
    if (!p.hasHooks(.before_tool)) return false;
    const ch = Chain.create(p, .before_tool, cont) catch {
        p.k.complete(cont, .failure("out of memory"));
        return true;
    };
    const a = ch.arena.allocator();
    const s = dc.scope;
    ch.payload = json.object(a, .{
        .name = name,
        .input = json.clone(a, input) catch json.emptyObject(),
        .origin = dc.origin.name(),
        .session_id = s.sid,
        // sub-agent calls: the profile and depth, so policies can differ
        .agent = s.agent,
        .depth = @as(i64, s.depth),
        .parent_session_id = if (s.parent) |par| par.sid else "",
    }) catch json.emptyObject();
    ch.step();
    return true;
}

/// before_model: runs the hook chain asynchronously. Returns false when no
/// hook is registered; otherwise `cont` later receives "" (no change), the
/// chain's payload with the replaced `messages`, or the failure.
fn extTransformMessages(ptr: *anyopaque, sid: []const u8, msgs: json.Value, cont: Cont) bool {
    const p = self(ptr);
    const k = p.k;
    if (!p.hasHooks(.before_model)) return false;
    const Relay = struct {
        cont: Cont,
        touched: bool = false,

        fn got(rl: *@This(), kk: *Kernel, r: Result) void {
            const c = rl.cont;
            const touched = rl.touched;
            kk.gpa.destroy(rl);
            // untouched: keep the caller's messages byte for byte
            if (r.ok and !touched) return c.run(kk, .success(""));
            c.run(kk, r);
        }
    };
    const rl = k.gpa.create(Relay) catch return false;
    rl.* = .{ .cont = cont };
    const ch = Chain.create(p, .before_model, .init(rl, Relay.got)) catch {
        k.gpa.destroy(rl);
        return false;
    };
    const a = ch.arena.allocator();
    ch.payload = json.object(a, .{ .session_id = sid, .messages = json.clone(a, msgs) catch msgs }) catch json.emptyObject();
    ch.touched_out = &rl.touched;
    ch.step();
    return true;
}

fn extExtraPrompt(ptr: *anyopaque, w: *Io.Writer) Io.Writer.Error!void {
    const p = self(ptr);
    for (p.prompts.items) |e| try w.print("\n\n{s}", .{e.text});
}

/// The meta tools, always-on plugin tools, and the tools tool_search
/// activated on this path. Deterministic order (the tool list is the very
/// front of the cached prefix): plugin tools by name, then activated tools
/// by name, marked `_deferred` so adapters that support mid-conversation
/// tool additions can keep tools[] frozen.
fn extExtraTools(ptr: *anyopaque, a: Allocator, path: []const Store.Event, list: *json.Value) void {
    const p = self(ptr);
    addTools(p, a, path, list) catch {};
}

fn addTools(p: *Plane, a: Allocator, path: []const Store.Event, list: *json.Value) Allocator.Error!void {
    const meta = json.parseOrNull(a, meta_tools_schema) orelse return error.OutOfMemory;
    for (json.items(meta)) |t| try json.push(list, t);

    var base: std.ArrayList(*const ToolEntry) = .empty;
    for (p.tools.items) |*t| if (!t.deferred) try base.append(a, t);
    std.mem.sort(*const ToolEntry, base.items, {}, struct {
        fn lt(_: void, x: *const ToolEntry, y: *const ToolEntry) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    for (base.items) |t| try json.push(list, try toolJson(a, t.name, t.description, t.schema));

    var activated: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (path) |ev| {
        if (!std.mem.eql(u8, ev.kind, "tools_activated")) continue;
        const v = json.parseOrNull(a, ev.payload) orelse continue;
        for (json.arr(v, "names")) |n| if (json.asStr(n)) |s| try activated.put(a, s, {});
    }
    const names = try a.dupe([]const u8, activated.keys());
    std.mem.sort([]const u8, names, {}, lessThan);
    for (names) |name| {
        var def: json.Value = blk: {
            if (p.findTool(name)) |t| if (t.deferred) break :blk try toolJson(a, t.name, t.description, t.schema);
            if (p.mcp.lookup(p.k, a, name)) |row| break :blk try toolJson(a, name, row.description, row.schema);
            continue;
        };
        try def.object.put(a, "_deferred", .{ .bool = true });
        try json.push(list, def);
    }
}

fn toolJson(a: Allocator, name: []const u8, description: []const u8, schema: []const u8) Allocator.Error!json.Value {
    var s = json.parseOrNull(a, schema) orelse .null;
    if (s != .object) s = json.parseOrNull(a, default_schema) orelse return error.OutOfMemory;
    return json.object(a, .{ .name = name, .description = description, .input_schema = s });
}

fn extPump(ptr: *anyopaque) void {
    const p = self(ptr);
    while (true) {
        const a = p.runtime.vtable.drain(p.runtime.ptr);
        const b = codemode.drain(p);
        if (!a and !b) break;
    }
    codemode.checkDeadlines(p);
}

/// True while JS can still make progress on its own: queued microtasks, or
/// a live Codemode call whose deadline will eventually settle it.
fn extPending(ptr: *anyopaque) bool {
    const p = self(ptr);
    if (codemode.pending(p)) return true;
    return p.runtime.vtable.pending(p.runtime.ptr);
}

/// Records which plugin versions shaped a session's turns (replay attribution).
fn extAnnounce(ptr: *anyopaque, sid: []const u8) void {
    const p = self(ptr);
    const k = p.k;
    if (p.infos.items.len == 0 or sid.len == 0 or p.announced.contains(sid)) return;
    const key = k.gpa.dupe(u8, sid) catch return;
    p.announced.put(k.gpa, key, {}) catch {
        k.gpa.free(key);
        return;
    };
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const payload = p.pluginsJson(scratch.allocator()) catch return;
    _ = k.store.append(scratch.allocator(), sid, "plugin_load", payload, .{}) catch {};
}

fn extShutdown(ptr: *anyopaque) void {
    self(ptr).destroy();
}

// ---- tool_search ----------------------------------------------------------------

/// Keyword scoring over deferred plugin tools and the cached MCP catalogs.
/// Servers without a cached catalog are connected (on worker jobs) first.
/// Matches become callable on the next turn: the activation is an event on
/// the session, so rewinding past it undoes it.
const Search = struct {
    p: *Plane,
    arena: std.heap.ArenaAllocator,
    sid: []const u8,
    query: []const u8,
    limit: usize,
    cont: Cont,

    const Hit = struct {
        name: []const u8,
        description: []const u8,
        score: usize,

        fn better(_: void, x: Hit, y: Hit) bool {
            return x.score > y.score or (x.score == y.score and std.mem.lessThan(u8, x.name, y.name));
        }
    };

    fn start(p: *Plane, dc: dispatch.Ctx, input: json.Value, cont: Cont) void {
        const k = p.k;
        const st = k.gpa.create(Search) catch return k.complete(cont, .failure("out of memory"));
        st.* = .{ .p = p, .arena = .init(k.gpa), .sid = "", .query = "", .limit = 8, .cont = cont };
        const a = st.arena.allocator();
        st.sid = a.dupe(u8, dc.scope.sid) catch "";
        st.query = std.ascii.allocLowerString(a, json.str(input, "query")) catch "";
        st.limit = @intCast(std.math.clamp(json.intOr(input, "limit", 8), 1, 25));
        p.mcp.ensureCatalogs(k, .init(st, run));
    }

    fn score(a: Allocator, terms: []const []const u8, name: []const u8, desc: []const u8) usize {
        const n = std.ascii.allocLowerString(a, name) catch name;
        const d = std.ascii.allocLowerString(a, desc) catch desc;
        var s: usize = 0;
        for (terms) |t| {
            if (std.mem.find(u8, n, t) != null) s += 3;
            if (std.mem.find(u8, d, t) != null) s += 1;
        }
        return s;
    }

    fn run(st: *Search, k: *Kernel, r: Result) void {
        defer {
            st.arena.deinit();
            k.gpa.destroy(st);
        }
        const out = st.render(k, r) catch "out of memory";
        st.cont.run(k, .success(out));
    }

    fn render(st: *Search, k: *Kernel, r: Result) Allocator.Error![]const u8 {
        const p = st.p;
        const a = st.arena.allocator();
        var terms: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, st.query, " \t\r\n");
        while (it.next()) |t| try terms.append(a, t);

        var hits: std.ArrayList(Hit) = .empty;
        for (p.tools.items) |t| {
            if (!t.deferred) continue;
            const sc = score(a, terms.items, t.name, t.description);
            if (sc > 0 or terms.items.len == 0) try hits.append(a, .{ .name = t.name, .description = t.description, .score = sc });
        }
        for (p.mcp.allRows(k, a)) |row| {
            const full = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ row.server, row.name });
            const sc = score(a, terms.items, full, row.description);
            if (sc > 0 or terms.items.len == 0) try hits.append(a, .{ .name = full, .description = row.description, .score = sc });
        }
        std.mem.sort(Hit, hits.items, {}, Hit.better);
        if (hits.items.len > st.limit) hits.shrinkRetainingCapacity(st.limit);

        var b: std.ArrayList(u8) = .empty;
        if (!r.ok and r.text.len > 0) try b.print(a, "note: {s}\n", .{r.text});
        if (hits.items.len == 0) {
            try b.appendSlice(a, "No matching tools. Built-in tools (read, write, edit, bash, codemode) are always available.");
            return b.items;
        }
        var names: std.ArrayList(u8) = .empty;
        try names.appendSlice(a, "{\"names\":[");
        for (hits.items, 0..) |h, i| {
            try b.print(a, "- {s}: {s}\n", .{ h.name, util.firstLine(h.description, 160) });
            if (i > 0) try names.append(a, ',');
            try names.print(a, "{f}", .{json.fmtString(h.name)});
        }
        try names.appendSlice(a, "]}");
        try b.appendSlice(a, "These tools are now loaded and callable on your next turn.");
        if (st.sid.len > 0) _ = k.store.append(a, st.sid, "tools_activated", names.items, .{}) catch {};
        return b.items;
    }
};

// ---- public API ----------------------------------------------------------------

/// Starts the plane: MCP config, then plugins, then attaches to `k.ext`.
/// Idempotent. Fails only on a bad mcp.json; a plugin that fails to load
/// is reported as an error update and skipped.
pub fn start(k: *Kernel, diag: *Kernel.Diagnostic) error{Failed}!void {
    if (k.ext != null) return;
    const p = Plane.create(k) catch {
        diag.set("out of memory", .{}) catch {};
        return error.Failed;
    };
    p.mcp.loadConfig(k, diag) catch |e| {
        if (e == error.OutOfMemory) diag.set("out of memory", .{}) catch {};
        p.destroy();
        return error.Failed;
    };
    k.ext = .{ .ptr = p, .vtable = &ext_vtable };
    _ = p.loadAll();
}

/// Hot reload: unload every plugin, then load from disk again. Records a
/// `plugin_reload` event on `sid` (when not empty).
pub fn reload(k: *Kernel, sid: []const u8, diag: *Kernel.Diagnostic) error{Failed}!void {
    const p = of(k) orelse {
        diag.set("the plugin plane is not running", .{}) catch {};
        return error.Failed;
    };
    p.reloadAll(sid);
}

/// `/plugins`: one line per loaded plugin.
pub fn listPlugins(k: *Kernel, w: *Io.Writer) Io.Writer.Error!void {
    const p = of(k) orelse return w.writeAll("no plugins loaded (put .js files in .oi/plugins or pass --plugin)\n");
    if (p.infos.items.len == 0) return w.writeAll("no plugins loaded (put .js files in .oi/plugins or pass --plugin)\n");
    for (p.infos.items) |i| {
        const m = p.runtime.memUsed(i.handle);
        var nt: usize = 0;
        var nh: usize = 0;
        var np: usize = 0;
        for (p.tools.items) |t| nt += @intFromBool(t.owner == i.handle);
        for (p.hooks.items) |x| nh += @intFromBool(x.owner == i.handle);
        for (p.prompts.items) |x| np += @intFromBool(x.owner == i.handle);
        try w.print("  #{d} {s: <18} sha {s}  {d} tools, {d} hooks, {d} prompts  heap {d} KiB (peak {d} / cap {d} MiB)  {s}\n", .{
            i.handle, i.name, &i.sha, nt, nh, np, m.used / 1024, m.peak / 1024, m.cap / (1024 * 1024), i.path,
        });
    }
}

/// `oi doctor` section for the JS runtime, plugins and MCP servers.
pub fn doctor(k: *Kernel, w: *Io.Writer) Io.Writer.Error!void {
    var diag: Kernel.Diagnostic = .{};
    start(k, &diag) catch {
        try w.print("plugins     not started: {s}\n", .{diag.message()});
        return;
    };
    const p = of(k) orelse return;
    try w.print("plugins     {d} loaded\n", .{p.infos.items.len});
    for (p.infos.items) |i| try w.print("            {s} ({s})\n", .{ i.name, i.path });
    try w.print("mcp         {d} server(s) configured\n", .{p.mcp.servers.items.len});
    for (p.mcp.servers.items) |s| try w.print("            {s}: {s}\n", .{ s.name, s.command });
}

// ---- tests --------------------------------------------------------------------

test {
    _ = mcp;
    _ = codemode;
    _ = Isolate;
    _ = QuickJs;
}

const testing = std.testing;

const TestKernel = struct {
    threaded: Io.Threaded,
    env: std.process.Environ.Map,
    k: *Kernel,
    tmp: std.testing.TmpDir,
    cwd: [:0]const u8,

    fn init(t: *TestKernel) !void {
        t.threaded = .init(testing.allocator, .{});
        const io = t.threaded.io();
        t.env = .init(testing.allocator);
        t.tmp = std.testing.tmpDir(.{});
        t.cwd = try t.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        // keep plugin discovery and mcp.json inside the temp dir
        try t.env.put("XDG_CONFIG_HOME", t.cwd);
        try t.env.put("HOME", t.cwd);
        try t.env.put("OI_OFFLINE", "1");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "mock.jsonl", .data = "" });
        const script = try std.fs.path.join(testing.allocator, &.{ t.cwd, "mock.jsonl" });
        defer testing.allocator.free(script);
        var diag: Kernel.Diagnostic = .{};
        t.k = Kernel.open(testing.allocator, io, &t.env, .{
            .cwd = t.cwd,
            .data_dir = t.cwd,
            .db_path = ":memory:",
            .provider = "mock",
            .mock_script = script,
            .mode = .auto,
            .no_plugins = true,
        }, &diag) catch |e| {
            std.debug.print("kernel open failed: {s}\n", .{diag.message()});
            return e;
        };
    }

    fn deinit(t: *TestKernel) void {
        t.k.close();
        t.env.deinit();
        testing.allocator.free(t.cwd);
        t.tmp.cleanup();
        t.threaded.deinit();
    }
};

test "plugin unload is total" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    const src =
        \\oi.registerTool({name: "t1", description: "d", input_schema: {type: "object"}}, async () => "ok");
        \\oi.registerTool({name: "t2", description: "d", deferred: true}, () => "ok");
        \\oi.on("before_tool", () => {});
        \\oi.registerPrompt("p", "prompt section");
        \\globalThis.big = new Array(200000).fill("x").join("");
    ;
    try testing.expect(p.loadSource("fixture", "<test>", src) == null);
    try testing.expectEqual(@as(usize, 2), p.tools.items.len);
    try testing.expectEqual(@as(usize, 1), p.hooks.items.len);
    try testing.expectEqual(@as(usize, 1), p.prompts.items.len);
    try testing.expectEqual(dispatch.Kind.plugin, dispatch.resolve(k, "t1").kind);
    try testing.expect(p.runtime.memUsed(p.infos.items[0].handle).used > 200_000);

    p.unload(p.infos.items[0].handle);
    try testing.expectEqual(@as(usize, 0), p.tools.items.len);
    try testing.expectEqual(@as(usize, 0), p.hooks.items.len);
    try testing.expectEqual(@as(usize, 0), p.prompts.items.len);
    try testing.expectEqual(@as(usize, 0), p.infos.items.len);
    try testing.expectEqual(dispatch.Kind.unknown, dispatch.resolve(k, "t1").kind);
    // every byte charged to the isolate came back
    try testing.expectEqual(@as(usize, 0), p.last_leak);
}

test "plugin errors leave nothing behind" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    const e = p.loadSource("broken", "<test>", "oi.registerTool({name: \"half\"}, () => 1); throw new Error(\"boom\")").?;
    try testing.expect(std.mem.find(u8, e, "boom") != null);
    try testing.expectEqual(@as(usize, 0), p.tools.items.len);
    try testing.expectEqual(@as(usize, 0), p.last_leak);
    try testing.expect(p.loadSource("dup", "<test>", "oi.registerTool({name: \"bash\"}, () => 1)") != null);
    try testing.expect(p.loadSource("meta", "<test>", "oi.registerTool({name: \"codemode\"}, () => 1)") != null);
    try testing.expect(p.loadSource("hook", "<test>", "oi.on(\"nope\", () => 1)") != null);
    try testing.expect(p.loadSource("name", "<test>", "oi.registerTool({name: \"a b\"}, () => 1)") != null);
    try testing.expectEqual(@as(usize, 0), p.infos.items.len);
}

test "hot reload swaps registrations" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    const io = t.threaded.io();
    try t.tmp.dir.createDirPath(io, ".oi/plugins");
    try t.tmp.dir.writeFile(io, .{ .sub_path = ".oi/plugins/a.js", .data = "oi.registerTool({name: \"v1\"}, () => 1)" });
    k.cfg.no_plugins = false;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    try testing.expectEqual(dispatch.Kind.plugin, dispatch.resolve(k, "v1").kind);
    try t.tmp.dir.writeFile(io, .{ .sub_path = ".oi/plugins/a.js", .data = "oi.registerTool({name: \"v2\"}, () => 2)" });
    try reload(k, "", &diag);
    try testing.expectEqual(dispatch.Kind.unknown, dispatch.resolve(k, "v1").kind);
    try testing.expectEqual(dispatch.Kind.plugin, dispatch.resolve(k, "v2").kind);
}

test "hooks: before_tool denies, before_model transforms" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    const src =
        \\oi.on("before_tool", ({ name, input }) => {
        \\  if (name === "bash" && /rm -rf/.test(input.command)) return { deny: "no" };
        \\});
        \\oi.on("before_model", async ({ messages }) => ({ messages: messages.slice(-1) }));
    ;
    try testing.expect(p.loadSource("hooks", "<test>", src) == null);

    const Got = struct {
        done: bool = false,
        text: [4096]u8 = undefined,
        len: usize = 0,
        fn f(g: *@This(), _: *Kernel, r: Result) void {
            g.len = @min(r.text.len, g.text.len);
            @memcpy(g.text[0..g.len], r.text[0..g.len]);
            g.done = true;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var got: Got = .{};
    const input = try json.parse(a, "{\"command\":\"rm -rf /\"}");
    try testing.expect(k.ext.?.vtable.before_tool(k.ext.?.ptr, .{ .scope = k.base }, "bash", input, .init(&got, Got.f)));
    try testing.expect(k.pumpUntil(&got.done));
    const v = try json.parse(a, got.text[0..got.len]);
    try testing.expectEqualStrings("no", json.str(v, "deny"));

    const msgs = try json.parse(a, "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]");
    got = .{};
    try testing.expect(k.ext.?.vtable.transform_messages(k.ext.?.ptr, "", msgs, .init(&got, Got.f)));
    try testing.expect(k.pumpUntil(&got.done));
    const out = json.get(try json.parse(a, got.text[0..got.len]), "messages").?;
    try testing.expectEqual(@as(usize, 1), json.items(out).len);
    try testing.expectEqualStrings("b", json.str(json.items(out)[0], "content"));
}

test "a throwing hook fails closed" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    try testing.expect(p.loadSource("thrower", "<test>", "oi.on(\"before_tool\", () => { throw new Error(\"policy bug\") })") == null);
    const Got = struct {
        done: bool = false,
        ok: bool = true,
        fn f(g: *@This(), _: *Kernel, r: Result) void {
            g.ok = r.ok;
            g.done = true;
        }
    };
    var got: Got = .{};
    try testing.expect(k.ext.?.vtable.before_tool(k.ext.?.ptr, .{ .scope = k.base }, "read", json.emptyObject(), .init(&got, Got.f)));
    try testing.expect(k.pumpUntil(&got.done));
    try testing.expect(!got.ok);
}

test "codemode memory cap" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const inst = try Isolate.create(t.k, .codemode, "cm", 4, null); // 4 MiB
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = inst.evalScript(a, "const a = []; for (;;) a.push(\"x\".repeat(1 << 16));", "<t>").?;
    try testing.expect(std.mem.find(u8, e, "out of memory") != null);
    try testing.expect(inst.heap.peak <= 4 * 1024 * 1024);
    // the isolate is still usable after a caught OOM
    try testing.expect(inst.evalScript(a, "1 + 1", "<t>") == null);
    try testing.expectEqual(@as(usize, 0), inst.destroy());
}

test "codemode runs tools through dispatch" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    const io = t.threaded.io();
    try t.tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "alpha\nbeta\n" });
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var got: TestGot = .{};
    const input = try json.parse(a, "{\"code\":\"const t = await tools.read({path: 'notes.txt'}); console.log('hi'); return t.split('\\\\n').length\"}");
    dispatch.start(k, .{ .scope = k.base }, "codemode", input, .init(&got, TestGot.f));
    try testing.expect(k.pumpUntil(&got.done));
    const content = json.str(try json.parse(a, got.text()), "content");
    try testing.expect(std.mem.find(u8, content, "hi\n\n→ 3") != null);
    try testing.expect(std.mem.find(u8, content, "[codemode: 1 tool call,") != null);
    try testing.expectEqual(@as(usize, 0), of(k).?.last_leak);
}

test "codemode deadlines: CPU loop interrupted, wall clock enforced" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    k.cfg.codemode_ms = 200;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { code: []const u8, want: []const u8 }{
        .{ .code = "{\"code\":\"while (true) {}\"}", .want = "interrupted: deadline exceeded" },
        .{ .code = "{\"code\":\"await new Promise(() => {}); return 1\"}", .want = "timed out after 200 ms" },
    };
    for (cases) |c| {
        var got: TestGot = .{};
        dispatch.start(k, .{ .scope = k.base }, "codemode", try json.parse(a, c.code), .init(&got, TestGot.f));
        try testing.expect(k.pumpUntil(&got.done));
        try testing.expect(std.mem.find(u8, got.text(), c.want) != null);
        try testing.expectEqual(@as(usize, 0), of(k).?.last_leak);
    }
    try testing.expectEqual(@as(usize, 0), of(k).?.codemodes.items.len);
}

/// Captures one Result (text copied).
const TestGot = struct {
    done: bool = false,
    ok: bool = false,
    buf: [2048]u8 = undefined,
    len: usize = 0,

    fn f(g: *TestGot, _: *Kernel, r: Result) void {
        g.ok = r.ok;
        g.len = @min(r.text.len, g.buf.len);
        @memcpy(g.buf[0..g.len], r.text[0..g.len]);
        g.done = true;
    }

    fn text(g: *const TestGot) []const u8 {
        return g.buf[0..g.len];
    }
};

test "unloading a plugin mid-call fails the call instead of hanging" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    try testing.expect(p.loadSource("stuck", "<test>", "globalThis.keep = []; oi.registerTool({name: \"wait\"}, () => new Promise((r) => keep.push(r)))") == null);
    var got: TestGot = .{};
    dispatch.start(k, .{ .scope = k.base }, "wait", json.emptyObject(), .init(&got, TestGot.f));
    // let the call reach the plugin, then pull the plugin out from under it
    k.pumpOnce();
    try testing.expect(!got.done);
    p.unload(p.infos.items[0].handle);
    try testing.expectEqual(@as(usize, 0), p.last_leak);
    try testing.expect(k.pumpUntil(&got.done));
    try testing.expect(std.mem.find(u8, got.text(), "can never finish") != null);
}

test "tool_search activates deferred tools on the path; tool order is stable" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    const k = t.k;
    var diag: Kernel.Diagnostic = .{};
    try start(k, &diag);
    const p = of(k).?;
    const src =
        \\oi.registerTool({name: "zeta", description: "always on"}, () => "z");
        \\oi.registerTool({name: "alpha", description: "always on too"}, () => "a");
        \\oi.registerTool({name: "word_count", description: "Count words in text", deferred: true}, ({ text }) => `${text.split(" ").length} words`);
    ;
    try testing.expect(p.loadSource("tools", "<test>", src) == null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sid = try k.newSession(a);
    const scope = try @import("../Scope.zig").create(k, .{ .sid = sid });
    defer scope.release();

    var tools0 = json.emptyArray(a);
    k.ext.?.vtable.extra_tools(k.ext.?.ptr, a, try k.store.headPath(a, sid), &tools0);
    var names: std.ArrayList(u8) = .empty;
    for (json.items(tools0)) |x| try names.print(a, "{s},", .{json.str(x, "name")});
    try testing.expectEqualStrings("tool_search,codemode,alpha,zeta,", names.items);

    var got: TestGot = .{};
    dispatch.start(k, .{ .scope = scope }, "tool_search", try json.parse(a, "{\"query\":\"count words\"}"), .init(&got, TestGot.f));
    try testing.expect(k.pumpUntil(&got.done));
    try testing.expect(std.mem.find(u8, got.text(), "word_count") != null);

    var tools1 = json.emptyArray(a);
    k.ext.?.vtable.extra_tools(k.ext.?.ptr, a, try k.store.headPath(a, sid), &tools1);
    const last = json.items(tools1)[json.items(tools1).len - 1];
    try testing.expectEqualStrings("word_count", json.str(last, "name"));
    try testing.expect(json.boolean(last, "_deferred"));

    got = .{};
    dispatch.start(k, .{ .scope = scope }, "word_count", try json.parse(a, "{\"text\":\"a b c\"}"), .init(&got, TestGot.f));
    try testing.expect(k.pumpUntil(&got.done));
    try testing.expect(std.mem.find(u8, got.text(), "3 words") != null);
}

test "an isolate without a heap budget is refused" {
    var t: TestKernel = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectError(error.RuntimeFailed, Isolate.create(t.k, .codemode, "cm", 0, null));
}
