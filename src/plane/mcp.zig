//! MCP supervisor: a lazy pool of stdio MCP servers.
//!
//!  * Config lives in ~/.config/oi/mcp.json and <cwd>/.oi/mcp.json.
//!    Plaintext credentials are rejected: env values must be {"env": "VAR"}
//!    or {"keychain": "name"} refs unless the name and value are obviously
//!    not secret.
//!  * Servers are spawned only when tool_search needs a catalog that is not
//!    cached in SQLite, or when one of their tools is actually called; they
//!    run under the same OS sandbox as bash.
//!  * All protocol I/O happens on worker jobs, one mutex per server. The
//!    catalog cache and the secret set are only touched in continuations,
//!    on the main thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../json.zig");
const util = @import("../util.zig");
const secrets = @import("../secrets.zig");
const sandbox = @import("../sandbox.zig");
const platform = @import("../platform.zig");
const Store = @import("../Store.zig");
const Kernel = @import("../Kernel.zig");
const Cont = Kernel.Cont;
const Result = Kernel.Result;

pub const protocol_version = "2025-06-18";
const oi_version = @import("build_options").version;

const init_timeout_ms = 30_000;
const list_timeout_ms = 30_000;
const call_timeout_ms = 120_000;

/// One env entry of a server: a literal or a reference to a credential.
pub const EnvRef = struct {
    name: []const u8,
    literal: []const u8 = "",
    /// {"env": VAR}: read from oi's own environment.
    env: []const u8 = "",
    /// {"keychain": name}: read from the OS keychain.
    keychain: []const u8 = "",
};

pub const Server = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8,
    env: []const EnvRef,
    description: []const u8,

    /// Held by the worker job talking to the server.
    mu: Io.Mutex = .init,
    child: ?std.process.Child = null,
    /// Bytes read past the last line (gpa).
    buf: std.ArrayList(u8) = .empty,
    next_id: i64 = 0,
    /// The sandbox-wrapped argv, computed on the main thread (kernel arena).
    argv: []const []const u8 = &.{},

    /// Credentials resolved on a worker, drained into k.secrets on the main
    /// thread (gpa-owned).
    secrets_mu: Io.Mutex = .init,
    new_secrets: std.ArrayList(secrets.Secret) = .empty,
};

pub const Supervisor = struct {
    servers: std.ArrayList(*Server) = .empty,

    /// Loads both mcp.json files (kernel arena). A bad file is a hard error:
    /// running with a half-understood credential policy is worse than not
    /// running.
    pub fn loadConfig(sup: *Supervisor, k: *Kernel, diag: *Kernel.Diagnostic) error{ InvalidConfig, OutOfMemory }!void {
        const a = k.arena.allocator();
        const files = [_][]const u8{
            try util.join(a, &.{ try util.configHome(a, k.env), "mcp.json" }),
            try util.join(a, &.{ k.cfg.cwd, ".oi", "mcp.json" }),
        };
        for (files) |path| {
            const data = util.readFile(a, k.io, path, 4 << 20) orelse continue;
            const v = json.parseOrNull(a, data) orelse return diag.set("{s}: invalid JSON", .{path});
            const servers = json.get(v, "servers") orelse json.get(v, "mcpServers") orelse continue;
            if (servers != .object) continue;
            var it = servers.object.iterator();
            while (it.next()) |e| {
                if (try sup.addServer(a, e.key_ptr.*, e.value_ptr.*)) |msg| {
                    return diag.set("{s}: server \"{s}\": {s}", .{ path, e.key_ptr.*, msg });
                }
            }
        }
    }

    /// Validates and adds one server definition (strings borrowed from `sv`,
    /// which must live as long as `a`). Returns why it was rejected.
    pub fn addServer(sup: *Supervisor, a: Allocator, name: []const u8, sv: json.Value) Allocator.Error!?[]const u8 {
        for (name) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-')) return "server names may only use [A-Za-z0-9-]";
        }
        if (json.str(sv, "url").len > 0 and json.str(sv, "command").len == 0) {
            return "only stdio servers (command/args) are supported in this build";
        }
        const command = json.str(sv, "command");
        if (command.len == 0) return "command is required";
        var args: std.ArrayList([]const u8) = .empty;
        for (json.arr(sv, "args")) |x| if (json.asStr(x)) |s| try args.append(a, s);
        var env: std.ArrayList(EnvRef) = .empty;
        if (json.get(sv, "env")) |ev| if (ev == .object) {
            var it = ev.object.iterator();
            while (it.next()) |e| {
                const key = e.key_ptr.*;
                var ref: EnvRef = .{ .name = key };
                switch (e.value_ptr.*) {
                    .string => |s| {
                        if (secrets.isSecretName(key) or secrets.looksLikeSecretValue(s)) {
                            return try std.fmt.allocPrint(a, "env {s} holds a plaintext credential; use {{\"keychain\": \"<name>\"}} (stored with oi secret set) or {{\"env\": \"<VAR>\"}}", .{key});
                        }
                        ref.literal = s;
                    },
                    .object => {
                        ref.env = json.str(e.value_ptr.*, "env");
                        ref.keychain = json.str(e.value_ptr.*, "keychain");
                        if (ref.env.len == 0 and ref.keychain.len == 0) {
                            return try std.fmt.allocPrint(a, "env {s}: expected {{\"env\": ...}} or {{\"keychain\": ...}}", .{key});
                        }
                    },
                    else => return try std.fmt.allocPrint(a, "env {s}: unsupported value", .{key}),
                }
                try env.append(a, ref);
            }
        };
        const s = try a.create(Server);
        s.* = .{
            .name = name,
            .command = command,
            .args = args.items,
            .env = env.items,
            .description = json.str(sv, "description"),
        };
        try sup.servers.append(a, s);
        return null;
    }

    pub fn server(sup: *const Supervisor, name: []const u8) ?*Server {
        for (sup.servers.items) |s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    /// Every cached catalog row (main thread).
    pub fn allRows(sup: *const Supervisor, k: *Kernel, a: Allocator) []const Store.CatalogRow {
        var out: std.ArrayList(Store.CatalogRow) = .empty;
        for (sup.servers.items) |s| {
            const rows = k.store.catalogGet(a, s.name) catch continue;
            out.appendSlice(a, rows) catch break;
        }
        return out.items;
    }

    /// The cached catalog row for "mcp__server__tool" (main thread).
    pub fn lookup(sup: *const Supervisor, k: *Kernel, a: Allocator, full: []const u8) ?Store.CatalogRow {
        const n = splitName(full) orelse return null;
        if (sup.server(n.server) == null) return null;
        const rows = k.store.catalogGet(a, n.server) catch return null;
        for (rows) |r| if (std.mem.eql(u8, r.name, n.tool)) return r;
        return null;
    }

    pub fn shutdown(sup: *Supervisor, k: *Kernel) void {
        for (sup.servers.items) |s| {
            s.mu.lockUncancelable(k.io);
            stop(s, k);
            s.mu.unlock(k.io);
            s.buf.deinit(k.gpa);
            drainSecrets(s, k);
            s.new_secrets.deinit(k.gpa);
        }
    }

    /// Connects (in parallel) to every configured server whose catalog is
    /// not cached yet, stores the catalogs, then settles `cont` (`ok` with
    /// "" or a note naming the servers that failed).
    pub fn ensureCatalogs(sup: *Supervisor, k: *Kernel, cont: Cont) void {
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const batch = k.gpa.create(Batch) catch return k.complete(cont, .failure("out of memory"));
        batch.* = .{ .cont = cont };
        for (sup.servers.items) |s| {
            const rows = k.store.catalogGet(scratch.allocator(), s.name) catch &.{};
            if (rows.len > 0) continue;
            prepare(s, k) catch continue;
            const job = k.gpa.create(CatalogJob) catch continue;
            job.* = .{ .server = s, .batch = batch };
            batch.remaining += 1;
            k.spawn(.init(job, CatalogJob.done), CatalogJob.run, Worker{ .k = k, .server = s });
        }
        if (batch.remaining == 0) {
            k.gpa.destroy(batch);
            k.complete(cont, .success(""));
        }
    }

    /// Calls a tool; `cont` receives Result{ok = !isError, text = content}.
    pub fn call(sup: *Supervisor, k: *Kernel, server_name: []const u8, tool: []const u8, input: json.Value, cont: Cont) void {
        const s = sup.server(server_name) orelse {
            var buf: [256]u8 = undefined;
            return k.complete(cont, .failure(std.fmt.bufPrint(&buf, "unknown MCP server \"{s}\"", .{server_name}) catch "unknown MCP server"));
        };
        prepare(s, k) catch return k.complete(cont, .failure("out of memory"));
        const mc = k.gpa.create(Call) catch return k.complete(cont, .failure("out of memory"));
        mc.* = .{ .server = s, .cont = cont, .arena = .init(k.gpa) };
        const a = mc.arena.allocator();
        const tool_owned = a.dupe(u8, tool) catch "";
        const args = json.stringify(a, input) catch "{}";
        k.spawn(.init(mc, Call.done), Call.run, CallJob{ .w = .{ .k = k, .server = s }, .tool = tool_owned, .args = args });
    }
};

/// "mcp__server__tool" -> (server, tool)
pub fn splitName(full: []const u8) ?struct { server: []const u8, tool: []const u8 } {
    const prefix = "mcp__";
    if (!std.mem.startsWith(u8, full, prefix)) return null;
    const rest = full[prefix.len..];
    const i = std.mem.find(u8, rest, "__") orelse return null;
    if (i == 0 or i + 2 >= rest.len) return null;
    return .{ .server = rest[0..i], .tool = rest[i + 2 ..] };
}

/// Computes the sandbox-wrapped argv once (main thread: it reads config).
fn prepare(s: *Server, k: *Kernel) Allocator.Error!void {
    if (s.argv.len > 0) return;
    const a = k.arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, s.command);
    try argv.appendSlice(a, s.args);
    s.argv = try sandbox.wrap(k, a, k.base, argv.items);
}

/// Moves credentials resolved by a worker into the kernel's redaction set.
fn drainSecrets(s: *Server, k: *Kernel) void {
    s.secrets_mu.lockUncancelable(k.io);
    defer s.secrets_mu.unlock(k.io);
    for (s.new_secrets.items) |sec| {
        k.secrets.add(k.arena.allocator(), k.io, sec.name, sec.value);
        k.gpa.free(sec.name);
        k.gpa.free(sec.value);
    }
    s.new_secrets.clearRetainingCapacity();
}

// ---- jobs ----------------------------------------------------------------------

/// What a worker job may use: kernel fields that are read-only after open
/// (io, gpa, env, child_env, cfg) and the server, under its mutex.
const Worker = struct {
    k: *Kernel,
    server: *Server,
};

const Batch = struct {
    remaining: usize = 0,
    errors: std.ArrayList(u8) = .empty,
    cont: Cont,
};

const CatalogJob = struct {
    server: *Server,
    batch: *Batch,

    fn run(a: Allocator, w: Worker) Result {
        const s = w.server;
        const io = w.k.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (ensureStarted(s, w.k, a)) |e| return .failure(e);
        var out: std.ArrayList(u8) = .empty;
        out.append(a, '[') catch return .failure("out of memory");
        var cursor: []const u8 = "";
        var n: usize = 0;
        var page: usize = 0;
        while (page < 20) : (page += 1) {
            const params = if (cursor.len == 0) "{}" else std.fmt.allocPrint(a, "{{\"cursor\":{f}}}", .{json.fmtString(cursor)}) catch return .failure("out of memory");
            const res = switch (request(s, w.k, a, "tools/list", params, list_timeout_ms)) {
                .ok => |v| v,
                .err => |e| return .failure(e),
            };
            for (json.arr(res, "tools")) |t| {
                if (n > 0) out.append(a, ',') catch return .failure("out of memory");
                out.print(a, "{{\"name\":{f},\"description\":{f},\"schema\":{f}}}", .{
                    json.fmtString(json.str(t, "name")), json.fmtString(json.str(t, "description")), json.fmtValue(json.get(t, "inputSchema") orelse .null),
                }) catch return .failure("out of memory");
                n += 1;
            }
            cursor = json.str(res, "nextCursor");
            if (cursor.len == 0) break;
        }
        out.append(a, ']') catch return .failure("out of memory");
        return .success(out.items);
    }

    fn done(job: *CatalogJob, k: *Kernel, r: Result) void {
        const s = job.server;
        const batch = job.batch;
        k.gpa.destroy(job);
        drainSecrets(s, k);
        var scratch: std.heap.ArenaAllocator = .init(k.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (r.ok) {
            const v = json.parseOrNull(a, r.text) orelse json.emptyArray(a);
            var rows: std.ArrayList(Store.CatalogRow) = .empty;
            for (json.items(v)) |t| {
                const schema = json.stringify(a, json.get(t, "schema") orelse .null) catch "null";
                rows.append(a, .{ .server = s.name, .name = json.str(t, "name"), .description = json.str(t, "description"), .schema = schema }) catch break;
            }
            k.store.catalogPut(s.name, rows.items) catch {};
        } else {
            if (batch.errors.items.len > 0) batch.errors.appendSlice(k.gpa, "; ") catch {};
            batch.errors.print(k.gpa, "{s}: {s}", .{ s.name, util.firstLine(r.text, 200) }) catch {};
        }
        batch.remaining -= 1;
        if (batch.remaining > 0) return;
        const cont = batch.cont;
        defer {
            batch.errors.deinit(k.gpa);
            k.gpa.destroy(batch);
        }
        if (batch.errors.items.len > 0) {
            const msg = std.fmt.allocPrint(a, "some MCP servers are unavailable ({s})", .{batch.errors.items}) catch "some MCP servers are unavailable";
            cont.run(k, .failure(msg));
        } else {
            cont.run(k, .success(""));
        }
    }
};

const CallJob = struct {
    w: Worker,
    tool: []const u8,
    args: []const u8,
};

const Call = struct {
    server: *Server,
    cont: Cont,
    /// The tool name and arguments, alive until the job reports.
    arena: std.heap.ArenaAllocator,

    fn run(a: Allocator, job: CallJob) Result {
        const s = job.w.server;
        const io = job.w.k.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (ensureStarted(s, job.w.k, a)) |e| return .failure(e);
        const params = std.fmt.allocPrint(a, "{{\"name\":{f},\"arguments\":{s}}}", .{ json.fmtString(job.tool), job.args }) catch return .failure("out of memory");
        const res = switch (request(s, job.w.k, a, "tools/call", params, call_timeout_ms)) {
            .ok => |v| v,
            .err => |e| return .failure(e),
        };
        return .{ .ok = !json.boolean(res, "isError"), .text = renderContent(a, res) catch return .failure("out of memory") };
    }

    fn done(mc: *Call, k: *Kernel, r: Result) void {
        drainSecrets(mc.server, k);
        const cont = mc.cont;
        mc.arena.deinit();
        k.gpa.destroy(mc);
        cont.run(k, r);
    }
};

/// Flattens a tools/call result's content blocks to text.
fn renderContent(a: Allocator, res: json.Value) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (json.arr(res, "content")) |blk| {
        if (b.items.len > 0) try b.append(a, '\n');
        const t = json.str(blk, "type");
        const eql = std.mem.eql;
        if (eql(u8, t, "text")) {
            try b.appendSlice(a, json.str(blk, "text"));
        } else if (eql(u8, t, "image") or eql(u8, t, "audio")) {
            try b.print(a, "[{s}: {s}]", .{ t, json.str(blk, "mimeType") });
        } else if (eql(u8, t, "resource")) {
            const r = json.get(blk, "resource") orelse .null;
            const text = json.str(r, "text");
            try b.appendSlice(a, if (text.len > 0) text else json.str(r, "uri"));
        } else if (eql(u8, t, "resource_link")) {
            try b.appendSlice(a, json.str(blk, "uri"));
        } else {
            try b.appendSlice(a, try json.stringify(a, blk));
        }
    }
    if (b.items.len == 0) {
        if (json.get(res, "structuredContent")) |sc| try b.appendSlice(a, try json.stringify(a, sc));
    }
    return b.items;
}

// ---- process + JSON-RPC (worker thread, server mutex held) ----------------------

/// Starts the server and runs the initialize handshake. Returns an error
/// message (in `a`) or null.
fn ensureStarted(s: *Server, k: *Kernel, a: Allocator) ?[]const u8 {
    if (s.child != null) return null;
    const io = k.io;
    var env = k.child_env.clone(a) catch return "out of memory";
    for (s.env) |e| {
        var value = e.literal;
        if (e.env.len > 0) {
            value = util.getenv(k.env, e.env);
            if (value.len == 0) return std.fmt.allocPrint(a, "MCP server {s}: environment variable {s} is not set", .{ s.name, e.env }) catch "environment variable not set";
        } else if (e.keychain.len > 0) {
            value = secrets.keychainGet(a, io, e.keychain) orelse
                return std.fmt.allocPrint(a, "MCP server {s}: keychain item \"{s}\" not found (oi secret set {s})", .{ s.name, e.keychain, e.keychain }) catch "keychain item not found";
        }
        if (e.literal.len == 0) {
            // injected credentials are redacted from every tool output
            const name = k.gpa.dupe(u8, if (e.env.len > 0) e.env else e.name) catch return "out of memory";
            const val = k.gpa.dupe(u8, value) catch return "out of memory";
            s.secrets_mu.lockUncancelable(io);
            s.new_secrets.append(k.gpa, .{ .name = name, .value = val }) catch {};
            s.secrets_mu.unlock(io);
        }
        env.put(e.name, value) catch return "out of memory";
    }
    const child = std.process.spawn(io, .{
        .argv = s.argv,
        .cwd = .{ .path = k.cfg.cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |e| return std.fmt.allocPrint(a, "cannot start MCP server {s} ({s}): {s}", .{ s.name, s.command, @errorName(e) }) catch "cannot start MCP server";
    s.child = child;
    s.buf.clearRetainingCapacity();

    const init = std.fmt.allocPrint(a, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"oi\",\"version\":{f}}}}}", .{ protocol_version, json.fmtString(oi_version) }) catch return "out of memory";
    switch (request(s, k, a, "initialize", init, init_timeout_ms)) {
        .ok => {},
        .err => |e| {
            stop(s, k);
            return std.fmt.allocPrint(a, "MCP server {s} failed to initialize: {s}", .{ s.name, e }) catch "MCP server failed to initialize";
        },
    }
    _ = send(s, io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    return null;
}

fn stop(s: *Server, k: *Kernel) void {
    var child = s.child orelse return;
    s.child = null;
    const io = k.io;
    if (child.stdin) |f| f.close(io);
    child.stdin = null;
    if (child.stdout) |f| f.close(io);
    child.stdout = null;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    platform.killTree(scratch.allocator(), io, &child);
    _ = child.wait(io) catch {};
    s.buf.clearRetainingCapacity();
}

fn send(s: *Server, io: Io, line: []const u8) bool {
    const f = (s.child orelse return false).stdin orelse return false;
    f.writeStreamingAll(io, line) catch return false;
    f.writeStreamingAll(io, "\n") catch return false;
    return true;
}

const Response = union(enum) {
    ok: json.Value,
    err: []const u8,
};

fn request(s: *Server, k: *Kernel, a: Allocator, method: []const u8, params: []const u8, timeout_ms: i64) Response {
    const io = k.io;
    s.next_id += 1;
    const id = s.next_id;
    const line = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params }) catch return .{ .err = "out of memory" };
    if (!send(s, io, line)) {
        stop(s, k);
        return .{ .err = "MCP server closed its stdin" };
    }
    const stdout = s.child.?.stdout orelse return .{ .err = "MCP server has no stdout" };
    // One reader per request: a pending read never outlives the job (and
    // its thread); bytes past a line wait in s.buf.
    var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(k.gpa, io, mr_buf.toStreams(), &.{stdout});
    defer mr.deinit();
    const deadline = util.monoMs(io) + timeout_ms;
    while (true) {
        const text = readLine(s, k, a, &mr, deadline) orelse {
            stop(s, k);
            return .{ .err = std.fmt.allocPrint(a, "no response to {s} (server exited or timed out)", .{method}) catch "no response" };
        };
        const v = json.parseOrNull(a, text) orelse continue; // log noise on stdout
        const m = json.str(v, "method");
        if (m.len > 0) {
            if (json.get(v, "id")) |rid| {
                // server->client request: we implement ping only
                const reply = if (std.mem.eql(u8, m, "ping"))
                    std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{}}}}", .{json.fmtValue(rid)})
                else
                    std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":-32601,\"message\":\"not supported by oi\"}}}}", .{json.fmtValue(rid)});
                _ = send(s, io, reply catch continue);
            }
            continue;
        }
        if (json.intOr(v, "id", -1) != id) continue;
        if (json.get(v, "error")) |e| {
            return .{ .err = std.fmt.allocPrint(a, "{s} error {d}: {s}", .{ method, json.int(e, "code"), json.str(e, "message") }) catch "error" };
        }
        return .{ .ok = json.get(v, "result") orelse .null };
    }
}

fn readLine(s: *Server, k: *Kernel, a: Allocator, mr: *Io.File.MultiReader, deadline: i64) ?[]const u8 {
    const io = k.io;
    const r = mr.reader(0);
    while (true) {
        if (std.mem.findScalar(u8, s.buf.items, '\n')) |i| {
            const line = a.dupe(u8, s.buf.items[0..i]) catch return null;
            const rest = s.buf.items.len - (i + 1);
            std.mem.copyForwards(u8, s.buf.items[0..rest], s.buf.items[i + 1 ..]);
            s.buf.shrinkRetainingCapacity(rest);
            return line;
        }
        const left = deadline - util.monoMs(io);
        if (left <= 0) return null;
        mr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 1000)), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => continue,
            else => return null,
        };
        const got = r.buffered();
        if (got.len == 0 and mr.streams.contexts()[0].err != null) return null;
        s.buf.appendSlice(k.gpa, got) catch return null;
        r.tossBuffered();
    }
}

test "plaintext credentials are rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sup: Supervisor = .{};
    const bad = try json.parse(a, "{\"command\":\"x\",\"env\":{\"API_KEY\":\"abc123secret\"}}");
    const msg = (try sup.addServer(a, "s1", bad)).?;
    try std.testing.expect(std.mem.find(u8, msg, "plaintext credential") != null);
    const sneaky = try json.parse(a, "{\"command\":\"x\",\"env\":{\"CONFIG\":\"ghp_0123456789abcdefghijklmn\"}}");
    try std.testing.expect((try sup.addServer(a, "s2", sneaky)) != null);
    const good = try json.parse(a, "{\"command\":\"x\",\"env\":{\"API_KEY\":{\"keychain\":\"svc\"},\"TOKEN\":{\"env\":\"MY_TOKEN\"},\"MODE\":\"fast\"}}");
    try std.testing.expect((try sup.addServer(a, "s3", good)) == null);
    try std.testing.expect((try sup.addServer(a, "bad_name", good)) != null);
    try std.testing.expectEqual(@as(usize, 1), sup.servers.items.len);
    try std.testing.expectEqual(@as(usize, 3), sup.servers.items[0].env.len);

    const n = splitName("mcp__s3__do_thing").?;
    try std.testing.expectEqualStrings("s3", n.server);
    try std.testing.expectEqualStrings("do_thing", n.tool);
    try std.testing.expect(splitName("bash") == null);
    try std.testing.expect(splitName("mcp____x") == null);
}
