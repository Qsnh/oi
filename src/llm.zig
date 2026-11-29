//! LLM supervisor: provider-neutral request/response types, credential
//! resolution, retry policy, and static dispatch to the wire adapter of the
//! resolved model (wire/*.zig). A scripted mock provider is used by tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const sse = @import("sse.zig");
const Kernel = @import("Kernel.zig");
const catalog = @import("catalog.zig");
const secrets = @import("secrets.zig");
const transport = @import("transport.zig");
const replay = @import("replay.zig");

pub const anthropic = @import("wire/anthropic.zig");
pub const responses = @import("wire/responses.zig");
pub const completions = @import("wire/completions.zig");
pub const gemini = @import("wire/gemini.zig");

pub const Purpose = enum { turn, compaction };

/// Canonical request. `messages` are Anthropic-shaped canonical messages
/// (agent.buildMessages); assistant messages carry "_src" provenance so each
/// adapter can decide which opaque reasoning artifacts it may replay.
pub const Request = struct {
    purpose: Purpose = .turn,
    system: []const u8,
    /// JSON array of canonical messages.
    messages: json.Value,
    /// JSON array of {name, description, input_schema} (+ private `_deferred`).
    tools: json.Value,
    max_tokens: u32 = 0,
};

/// Streaming callbacks. They run on the main thread.
pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_text: ?*const fn (ctx: ?*anyopaque, s: []const u8) void = null,
    on_thinking: ?*const fn (ctx: ?*anyopaque, s: []const u8) void = null,
};

pub const StopReason = []const u8;

pub const Result = struct {
    /// JSON array of canonical content blocks.
    content: json.Value = .null,
    /// Canonical: end_turn | tool_use | max_tokens | refusal | pause_turn.
    stop_reason: []const u8 = "",
    model: []const u8 = "",
    id: []const u8 = "",
    /// Input incl. cache reads and writes.
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    cost_usd: f64 = 0,
    /// tool_use id -> raw partial JSON that failed to parse.
    invalid_inputs: std.array_hash_map.String([]const u8) = .empty,
    err: []const u8 = "",
    request_bytes: usize = 0,

    pub fn contentItems(r: Result) []json.Value {
        return json.items(r.content);
    }
};

pub const Credential = struct {
    value: []const u8,
    /// Authorization: Bearer (vs. the API's native key header).
    bearer: bool = false,
    /// For `oi doctor`: env var name, "keychain", ...
    source: []const u8 = "",
};

pub const WireRequest = struct {
    url: []const u8,
    headers: std.ArrayList(transport.Header) = .empty,
    body: []const u8,

    pub fn header(w: *WireRequest, a: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        try w.headers.append(a, .{ .name = name, .value = value });
    }
};

/// State shared by every adapter while one response streams in. Adapters
/// run on the stream worker: they build `res` in `a` and report deltas
/// through `text` / `thinking`, which forward to the main thread.
pub const Call = struct {
    k: *Kernel,
    a: Allocator,
    model: catalog.Model,
    res: *Result,
    cb: Callbacks = .{},
    /// Deltas are delivered on the main thread (false: call cb directly).
    forward: bool = true,
    got_output: bool = false,
    done: bool = false,
    retryable_err: bool = false,

    pub fn text(c: *Call, s: []const u8) void {
        c.got_output = true;
        if (s.len == 0 or c.cb.on_text == null) return;
        c.deliver(s, .text);
    }

    pub fn thinking(c: *Call, s: []const u8) void {
        c.got_output = true;
        if (s.len == 0 or c.cb.on_thinking == null) return;
        c.deliver(s, .thinking);
    }

    pub fn toolStart(c: *Call) void {
        c.got_output = true;
    }

    fn deliver(c: *Call, s: []const u8, comptime which: enum { text, thinking }) void {
        const f = switch (which) {
            .text => c.cb.on_text.?,
            .thinking => c.cb.on_thinking.?,
        };
        if (!c.forward) return f(c.cb.ctx, s);
        c.k.complete(.init(c, struct {
            fn run(call: *Call, _: *Kernel, r: Kernel.Result) void {
                const g = switch (which) {
                    .text => call.cb.on_text.?,
                    .thinking => call.cb.on_thinking.?,
                };
                g(call.cb.ctx, r.text);
            }
        }.run), .success(s));
    }

    /// Tool arguments arrive as streamed JSON text and are not validated by
    /// any server: unparsable or truncated input becomes an INVALID_JSON
    /// tool error, and the block gets an empty object.
    pub fn parseToolInput(c: *Call, id: []const u8, raw: []const u8) json.Value {
        if (util.trimSpace(raw).len == 0) return json.emptyObject();
        if (json.parseOrNull(c.a, raw)) |v| if (v == .object) return v;
        c.res.invalid_inputs.put(c.a, c.a.dupe(u8, id) catch id, c.a.dupe(u8, raw) catch raw) catch {};
        return json.emptyObject();
    }

    pub fn fail(c: *Call, comptime fmt: []const u8, args: anytype) void {
        c.res.err = std.fmt.allocPrint(c.a, fmt, args) catch "out of memory";
    }
};

/// The four wire adapters share this shape; `complete` dispatches on the
/// model's API at compile time.
fn Adapter(comptime api: catalog.WireApi) type {
    return switch (api) {
        .anthropic_messages => anthropic,
        .openai_responses => responses,
        .openai_completions => completions,
        .google_generative => gemini,
        .unsupported => unreachable,
    };
}

/// Builds the wire request for `m` (used by the mock and replay providers to
/// record request bodies in a real wire format).
pub fn buildRequest(a: Allocator, k: *Kernel, m: catalog.Model, cred: Credential, req: Request) Allocator.Error!WireRequest {
    return switch (m.api) {
        .unsupported => anthropic.build(a, k, m, cred, req),
        inline else => |api| Adapter(api).build(a, k, m, cred, req),
    };
}

// ---- credentials ------------------------------------------------------------------
// Order: provider `api_key` ref from config -> provider env vars (models.dev
// list, e.g. GEMINI_API_KEY) -> OS keychain item named after the provider.
// Keyless local servers (ollama, lmstudio, loopback URLs) need none.

pub const CredentialError = error{ NoCredentials, OutOfMemory };

/// Resolves the credential for `m`; strings in `a`. On failure `msg` is set.
pub fn credential(k: *Kernel, a: Allocator, m: catalog.Model, msg: *[]const u8) CredentialError!Credential {
    const p = k.catalog.get(m.provider);
    var c: Credential = .{ .value = "" };
    if (p) |pp| {
        if (pp.api_key.env.len > 0) {
            c = .{ .value = util.getenv(k.env, pp.api_key.env), .source = pp.api_key.env };
        } else if (pp.api_key.keychain.len > 0) {
            c = .{ .value = secrets.keychainGet(a, k.io, pp.api_key.keychain) orelse "", .source = "keychain" };
        }
    }
    if (c.value.len == 0 and std.mem.eql(u8, m.provider, "anthropic")) {
        const tok = util.getenv(k.env, "ANTHROPIC_AUTH_TOKEN");
        if (tok.len > 0 and util.getenv(k.env, "ANTHROPIC_API_KEY").len == 0) c = .{ .value = tok, .bearer = true, .source = "ANTHROPIC_AUTH_TOKEN" };
    }
    if (c.value.len == 0) if (p) |pp| for (pp.env) |e| {
        const v = util.getenv(k.env, e);
        if (v.len > 0) {
            c = .{ .value = v, .source = e };
            break;
        }
    };
    if (c.value.len == 0) {
        if (secrets.keychainGet(a, k.io, m.provider)) |v| c = .{ .value = v, .source = "keychain" };
    }
    if (c.value.len == 0) {
        // OpenCode Zen serves its free models without an account
        if (std.mem.eql(u8, m.provider, "opencode") and m.cost.input == 0 and m.cost.output == 0) {
            return .{ .value = "public", .bearer = m.api != .anthropic_messages, .source = "none (free tier)" };
        }
        if (!std.mem.eql(u8, m.provider, "opencode") and isLocalUrl(m.base_url)) return .{ .value = "local", .bearer = true, .source = "none (local)" };
        const envs = if (p) |pp| try std.mem.join(a, " or ", pp.env) else "";
        msg.* = try std.fmt.allocPrint(a, "no credentials for {s}: set {s}, or run `oi secret set {s}`", .{ m.provider, if (envs.len > 0) envs else "an API key", m.provider });
        return error.NoCredentials;
    }
    if (m.api != .anthropic_messages and m.api != .google_generative) c.bearer = true;
    var up_buf: [64]u8 = undefined;
    const label = if (!std.mem.eql(u8, c.source, "keychain")) c.source else std.ascii.upperString(up_buf[0..@min(64, m.provider.len)], m.provider[0..@min(64, m.provider.len)]);
    k.secrets.add(k.arena.allocator(), k.io, label, c.value);
    return c;
}

pub fn isLocalUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://127.0.0.1") or std.mem.startsWith(u8, url, "http://localhost") or std.mem.startsWith(u8, url, "http://[::1]");
}

/// Respects the model's output limit and the configured max.
pub fn maxTokens(k: *const Kernel, m: catalog.Model, req: Request) u32 {
    var n = if (req.max_tokens > 0) req.max_tokens else k.cfg.max_tokens;
    if (m.max_output > 0) n = @min(n, m.max_output);
    return n;
}

// ---- dispatch -----------------------------------------------------------------

/// Runs one model call. Allocations (the result included) go to `a`, which
/// the stream worker uses while this thread pumps: continuations that run
/// meanwhile must not allocate from it.
pub fn complete(k: *Kernel, a: Allocator, req: Request, cb: Callbacks) Result {
    if (k.replay != null) return replay.complete(k, a, req);
    if (k.mock) |m| return m.complete(k, a, req, cb);

    const m = k.model;
    if (m.api == .unsupported) {
        return .{ .err = std.fmt.allocPrint(a, "{s}/{s} has no supported wire API", .{ m.provider, m.id }) catch "unsupported model" };
    }
    const ref = m.ref(a) catch return .{ .err = "out of memory" };
    if (k.cred == null or !std.mem.eql(u8, k.cred_for, ref)) {
        const ka = k.arena.allocator();
        var msg: []const u8 = "";
        const cred = credential(k, ka, m, &msg) catch |e| return .{ .err = if (e == error.NoCredentials) (a.dupe(u8, msg) catch msg) else "out of memory" };
        k.cred = cred;
        k.cred_for = ka.dupe(u8, ref) catch ref;
    }
    return switch (m.api) {
        .unsupported => unreachable,
        inline else => |api| completeWith(Adapter(api), k, a, m, req, cb),
    };
}

fn completeWith(comptime A: type, k: *Kernel, a: Allocator, m: catalog.Model, req: Request, cb: Callbacks) Result {
    var wreq = A.build(a, k, m, k.cred.?, req) catch return .{ .err = "out of memory" };
    if (k.catalog.get(m.provider)) |p| {
        var it = p.headers.iterator();
        while (it.next()) |h| wreq.header(a, h.key_ptr.*, h.value_ptr.*) catch {};
    }

    const backoff_s = [_]i64{ 0, 2, 6, 15 };
    var res: Result = .{};
    for (backoff_s, 0..) |wait, attempt| {
        if (wait > 0) {
            k.notice("", "retrying model request in {d}s (attempt {d})", .{ wait, attempt + 1 });
            if (!sleepPumping(k, wait * 1000)) {
                res.err = "cancelled";
                break;
            }
        }
        res = .{};
        var call: Call = .{ .k = k, .a = a, .model = m, .res = &res, .cb = cb };
        var state = A.State.init(&call);
        const s = streamPumping(k, a, &wreq, sse.Handler.init(&state, A.State.onEvent));
        res.request_bytes = wreq.body.len;
        var retry = false;
        if (s.cancelled) {
            res.err = "cancelled";
        } else if (!s.ok()) {
            res.err = s.errorMessage(a) catch "request failed";
            retry = s.retryable() and !call.got_output;
        } else if (res.err.len > 0) {
            retry = call.retryable_err and !call.got_output;
        } else if (!call.done) {
            res.err = "stream ended before the response completed";
            retry = !call.got_output;
        } else {
            state.finish();
        }
        if (!retry or k.cancelled()) break;
    }
    if (res.err.len == 0 and res.cost_usd == 0) {
        const uncached = res.tokens_in - res.cache_read - res.cache_write;
        res.cost_usd = m.costUsd(@max(uncached, 0), res.cache_read, res.cache_write, res.tokens_out);
    }
    if (res.err.len == 0 and res.model.len == 0) res.model = m.id;
    if (res.content == .null) res.content = json.emptyArray(a);
    return res;
}

/// Runs the HTTP stream on a worker while this (main) thread pumps
/// completions, so text deltas reach clients and the UI stays live. A
/// cancel request interrupts the worker's blocking read.
fn streamPumping(k: *Kernel, a: Allocator, wreq: *const WireRequest, handler: sse.Handler) transport.Stream {
    const Ctx = struct {
        k: *Kernel,
        a: Allocator,
        wreq: *const WireRequest,
        handler: sse.Handler,
        out: transport.Stream = .{},
        done: bool = false,

        fn work(ctx: *@This()) void {
            ctx.out = transport.post(ctx.k, ctx.a, ctx.wreq.url, ctx.wreq.headers.items, ctx.wreq.body, ctx.handler);
            ctx.k.finishJob(.init(ctx, finished), .success(""));
        }
        fn finished(ctx: *@This(), _: *Kernel, _: Kernel.Result) void {
            ctx.done = true;
        }
    };
    var ctx: Ctx = .{ .k = k, .a = a, .wreq = wreq, .handler = handler };
    k.beginJob();
    var future = k.io.concurrent(Ctx.work, .{&ctx}) catch {
        Ctx.work(&ctx);
        _ = k.pumpUntil(&ctx.done);
        return ctx.out;
    };
    while (!k.pumpUntilOrCancel(&ctx.done)) {
        if (k.cancelled()) {
            future.cancel(k.io);
            // the worker still posts its completion; reap it
            _ = k.pumpUntil(&ctx.done);
            ctx.out.cancelled = true;
            return ctx.out;
        }
        break;
    }
    future.await(k.io);
    return ctx.out;
}

/// Sleeps while pumping (so the UI stays live). False when cancelled.
fn sleepPumping(k: *Kernel, ms: i64) bool {
    const deadline = util.monoMs(k.io) + ms;
    while (util.monoMs(k.io) < deadline) {
        if (k.cancelled()) return false;
        k.pumpOnce();
        if (k.tick_hook == null) {
            k.io.sleep(.fromMilliseconds(50), .awake) catch return false;
        } else k.io.sleep(.fromMilliseconds(20), .awake) catch return false;
    }
    return !k.cancelled();
}

// ---- helpers shared by adapters ---------------------------------------------------

/// Canonical assistant messages carry "_src": "<api>|<provider>/<model>".
pub fn fromModel(msg: json.Value, src: []const u8) bool {
    return std.mem.eql(u8, json.str(msg, "_src"), src);
}

pub fn textBlock(a: Allocator, s: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "text", .text = s });
}

// ---- mock provider ---------------------------------------------------------------
// OI_MOCK_SCRIPT is a JSONL file; each line is the next assistant turn:
//   {"text": "..."}                         plain answer (stop_reason end_turn)
//   {"tool": "bash", "input": {...}}        single tool call (stop_reason tool_use)
//   {"tools": [{"name":..,"input":..},..]}  parallel tool calls
//   {"content": [...], "stop_reason": ".."} verbatim content blocks
// OI_MOCK_RECORD, when set, receives every request body as one JSON line.

pub const Mock = struct {
    lines: []const []const u8,
    next: usize = 0,
    record: []const u8 = "",
    mu: Io.Mutex = .init,

    pub fn load(a: Allocator, io: Io, env: *const std.process.Environ.Map, path: []const u8) !*Mock {
        const data = util.readFile(a, io, path, 64 << 20) orelse return error.FileNotFound;
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            const l = util.trimSpace(line);
            if (l.len == 0 or std.mem.startsWith(u8, l, "//")) continue;
            try lines.append(a, l);
        }
        const m = try a.create(Mock);
        m.* = .{ .lines = lines.items, .record = util.getenv(env, "OI_MOCK_RECORD") };
        return m;
    }

    pub fn complete(m: *Mock, k: *Kernel, a: Allocator, req: Request, cb: Callbacks) Result {
        m.mu.lockUncancelable(k.io);
        defer m.mu.unlock(k.io);
        var res: Result = .{ .model = "mock", .content = json.emptyArray(a) };
        // recorded in Anthropic wire format so tests can assert on request shape
        const body = (anthropic.build(a, k, k.model, .{ .value = "mock" }, req) catch return .{ .err = "out of memory" }).body;
        res.request_bytes = body.len;
        if (m.record.len > 0) appendLine(k.io, m.record, body);
        res.tokens_in = util.approxTokens(body.len);
        if (m.next >= m.lines.len) {
            res.err = "mock script exhausted";
            return res;
        }
        const line = m.lines[m.next];
        m.next += 1;
        mockTurn(a, m.next, line, &res) catch {
            res.err = std.fmt.allocPrint(a, "mock script line {d} is not valid", .{m.next}) catch "invalid mock line";
            return res;
        };
        // stream it like the real thing
        for (res.contentItems()) |blk| {
            if (!std.mem.eql(u8, json.str(blk, "type"), "text")) continue;
            var s = json.str(blk, "text");
            while (s.len > 0) {
                var n = @min(s.len, 12);
                while (n < s.len and util.isContinuation(s[n])) n += 1;
                if (cb.on_text) |f| f(cb.ctx, s[0..n]);
                s = s[n..];
            }
        }
        res.tokens_out = util.approxTokens(line.len);
        return res;
    }

    fn mockTurn(a: Allocator, n: usize, line: []const u8, res: *Result) !void {
        const v = try json.parse(a, line);
        if (v != .object) return error.NotAnObject;
        res.id = try std.fmt.allocPrint(a, "msg_mock_{d}", .{n});
        if (json.str(v, "text").len > 0) try json.push(&res.content, try textBlock(a, json.str(v, "text")));
        if (json.str(v, "tool").len > 0) {
            try json.push(&res.content, try mockTool(a, n, 0, json.str(v, "tool"), json.get(v, "input")));
        }
        for (json.arr(v, "tools"), 0..) |t, i| {
            try json.push(&res.content, try mockTool(a, n, i, json.str(t, "name"), json.get(t, "input")));
        }
        for (json.arr(v, "content")) |blk| try json.push(&res.content, blk);
        res.stop_reason = json.str(v, "stop_reason");
        if (res.stop_reason.len == 0) {
            res.stop_reason = "end_turn";
            for (res.contentItems()) |blk| {
                if (std.mem.eql(u8, json.str(blk, "type"), "tool_use")) res.stop_reason = "tool_use";
            }
        }
        const raw = json.str(v, "invalid_input");
        if (raw.len > 0) for (res.contentItems()) |blk| {
            if (std.mem.eql(u8, json.str(blk, "type"), "tool_use")) try res.invalid_inputs.put(a, json.str(blk, "id"), raw);
        };
    }

    fn mockTool(a: Allocator, n: usize, i: usize, name: []const u8, input: ?json.Value) !json.Value {
        return json.object(a, .{
            .type = "tool_use",
            .id = try std.fmt.allocPrint(a, "toolu_mock_{d}_{d}", .{ n, i }),
            .name = name,
            .input = if (input) |x| (if (x == .null) json.emptyObject() else x) else json.emptyObject(),
        });
    }
};

/// Appends `line` and a newline to a file (best effort).
pub fn appendLine(io: Io, path: []const u8, line: []const u8) void {
    const f = Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch
        Io.Dir.cwd().createFile(io, path, .{}) catch return;
    defer f.close(io);
    const end = f.length(io) catch 0;
    var buf: [4096]u8 = undefined;
    var w = f.writer(io, &buf);
    w.seekTo(end) catch return;
    w.interface.writeAll(line) catch return;
    w.interface.writeByte('\n') catch return;
    w.interface.flush() catch {};
}
