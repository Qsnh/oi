//! HTTP for the model APIs, over `std.http.Client` (TLS included, no libcurl).
//!
//! `post` sends one request and feeds a 2xx response through the SSE parser.
//! It blocks, so callers run it as a job off the main thread; cancelling the
//! job's future interrupts the read (`error.Canceled`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const json = @import("json.zig");
const util = @import("util.zig");
const sse = @import("sse.zig");
const Kernel = @import("Kernel.zig");
const Cancel = @import("Scope.zig").Cancel;
const version = @import("build_options").version;

pub const Header = http.Header;

/// The outcome of one streamed request.
pub const Stream = struct {
    status: u16 = 0,
    /// Body of a non-2xx response.
    err_body: []const u8 = "",
    /// Transport failure (DNS, TLS, reset, ...).
    net_err: []const u8 = "",
    cancelled: bool = false,
    /// How long a non-2xx response asked the client to wait before trying
    /// again (Retry-After / retry-after-ms), 0 when it did not say.
    retry_after_ms: i64 = 0,

    /// Retry policy shared by all wire APIs (only before any output streamed).
    pub fn retryable(s: Stream) bool {
        if (s.cancelled) return false;
        if (s.net_err.len > 0) return true;
        return switch (s.status) {
            408, 409, 425, 429, 500, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    pub fn ok(s: Stream) bool {
        return !s.cancelled and s.net_err.len == 0 and s.status >= 200 and s.status < 300;
    }

    /// Best-effort human message from a provider error body:
    /// {"error":{"message"}} (Anthropic/OpenAI), [{"error":{...}}] (Gemini), {"message"}.
    pub fn errorMessage(s: Stream, a: Allocator) Allocator.Error![]const u8 {
        if (s.cancelled) return "cancelled";
        if (s.net_err.len > 0) return s.net_err;
        const raw = s.err_body;
        var msg = raw;
        if (json.parseOrNull(a, raw)) |parsed| {
            var v = parsed;
            if (v == .array and v.array.items.len > 0) v = v.array.items[0];
            if (json.get(v, "error")) |e| {
                msg = if (json.asStr(e)) |es| es else json.strOr(e, "message", raw);
            } else if (json.str(v, "message").len > 0) {
                msg = json.str(v, "message");
            }
        }
        return std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ s.status, util.firstLine(util.trimSpace(msg), 400) });
    }
};

/// A wait in milliseconds from a `retry-after-ms` header (OpenAI) or a
/// `retry-after` header in seconds; 0 for anything else (including the
/// HTTP-date form, which no model API sends).
pub fn retryAfterMs(name: []const u8, value: []const u8) i64 {
    const v = util.trimSpace(value);
    if (std.ascii.eqlIgnoreCase(name, "retry-after-ms")) {
        const f = std.fmt.parseFloat(f64, v) catch return 0;
        return if (f > 0 and f < 1e9) @intFromFloat(@ceil(f)) else 0;
    }
    if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
        const f = std.fmt.parseFloat(f64, v) catch return 0;
        return if (f > 0 and f < 1e6) @intFromFloat(@ceil(f * 1000)) else 0;
    }
    return 0;
}

test retryAfterMs {
    try std.testing.expectEqual(@as(i64, 3000), retryAfterMs("Retry-After", " 3 "));
    try std.testing.expectEqual(@as(i64, 250), retryAfterMs("retry-after-ms", "250"));
    try std.testing.expectEqual(@as(i64, 0), retryAfterMs("retry-after", "Wed, 21 Oct 2015 07:28:00 GMT"));
    try std.testing.expectEqual(@as(i64, 0), retryAfterMs("x-other", "3"));
}

/// The kernel's shared HTTP client (created on first use; thread-safe for
/// one request per thread).
pub fn client(k: *Kernel) *http.Client {
    return &k.http;
}

/// POSTs `body` and parses a 2xx response as Server-Sent Events, calling
/// `handler` for each event (on this thread). Allocations go to `a`.
pub fn post(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: *const Cancel) Stream {
    var out: Stream = .{};
    postInner(k, a, url, headers, body, handler, &out, cancel) catch |e| switch (e) {
        error.Canceled => out.cancelled = true,
        else => if (cancel.requested()) {
            out.cancelled = true;
        } else if (out.net_err.len == 0) {
            out.net_err = std.fmt.allocPrint(a, "network error: {s}", .{@errorName(e)}) catch "network error";
        },
    };
    return out;
}

fn postInner(k: *Kernel, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, out: *Stream, cancel: *const Cancel) !void {
    const uri = std.Uri.parse(url) catch {
        out.net_err = try std.fmt.allocPrint(a, "invalid URL {s}", .{url});
        return;
    };
    var extra: std.ArrayList(Header) = .empty;
    var content_type: []const u8 = "application/json";
    var authorization: http.Client.Request.Headers.Value = .default;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            content_type = h.value;
        } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else try extra.append(a, h);
    }
    const ua = try std.fmt.allocPrint(a, "oi/{s}", .{version});
    var req = try client(k).request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = content_type },
            .authorization = authorization,
            .user_agent = .{ .override = ua },
        },
        .extra_headers = extra.items,
    });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&.{});
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();

    var response = try req.receiveHead(&.{});
    out.status = @backingInt(response.head.status);
    const success = out.status >= 200 and out.status < 300;
    // head strings die once the body is read
    if (!success) {
        var hit = response.head.iterateHeaders();
        while (hit.next()) |h| {
            const ms = retryAfterMs(h.name, h.value);
            // retry-after-ms is the more precise of the two
            if (ms > 0 and (out.retry_after_ms == 0 or std.ascii.eqlIgnoreCase(h.name, "retry-after-ms"))) out.retry_after_ms = ms;
        }
    }

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try a.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try a.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var parser: sse.Parser = .init(a, handler);
    var raw: std.ArrayList(u8) = .empty;
    while (true) {
        r.fillMore() catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        };
        const chunk = r.buffered();
        if (success) try parser.feed(chunk) else if (raw.items.len < 1 << 20) try raw.appendSlice(a, chunk);
        r.tossBuffered();
        if (cancel.requested()) return error.Canceled;
    }
    if (success) try parser.finish() else out.err_body = raw.items;
}

/// Plain GET into memory (model registry, release manifests).
pub fn get(k: *Kernel, a: Allocator, url: []const u8, timeout_s: u32) ![]u8 {
    _ = timeout_s;
    var aw: Io.Writer.Allocating = .init(a);
    const ua = try std.fmt.allocPrint(a, "oi/{s}", .{version});
    const res = try client(k).fetch(.{
        .location = .{ .url = url },
        .response_writer = &aw.writer,
        .headers = .{ .user_agent = .{ .override = ua } },
    });
    if (res.status != .ok) return error.HttpStatus;
    return aw.toOwnedSlice();
}

pub const FetchOptions = struct {
    method: http.Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    /// Request body (POST); `content_type` describes it.
    body: ?[]const u8 = null,
    content_type: []const u8 = "application/json",
    /// Bodies larger than this are cut off (`Fetched.truncated`).
    max_bytes: usize = 10 << 20,
    cancel: ?*const Cancel = null,
};

pub const Fetched = struct {
    status: u16,
    /// Lower-cased media type without parameters ("text/html").
    content_type: []const u8 = "",
    /// The full Content-Type header (charset included).
    content_type_raw: []const u8 = "",
    /// Location of a 3xx response (unresolved).
    location: []const u8 = "",
    /// The ETag validator, for a later If-None-Match.
    etag: []const u8 = "",
    body: []const u8 = "",
    truncated: bool = false,
};

/// One HTTP request into memory, without following redirects (callers
/// check each hop). Blocking: run it on a job.
pub fn fetch(k: *Kernel, a: Allocator, opts: FetchOptions) !Fetched {
    const uri = std.Uri.parse(opts.url) catch return error.InvalidUrl;
    var extra: std.ArrayList(Header) = .empty;
    var authorization: http.Client.Request.Headers.Value = .default;
    var ua_v: []const u8 = try std.fmt.allocPrint(a, "oi/{s}", .{version});
    for (opts.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
            ua_v = h.value;
        } else try extra.append(a, h);
    }
    var req = try client(k).request(opts.method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = if (opts.body != null) .{ .override = opts.content_type } else .default,
            .authorization = authorization,
            .user_agent = .{ .override = ua_v },
            .accept_encoding = .{ .override = "gzip, deflate, zstd" },
        },
        .extra_headers = extra.items,
    });
    defer req.deinit();
    // the header above offers zstd (Cloudflare prefers it); the client
    // rejects any encoding not enabled here
    req.accept_encoding[@backingInt(http.ContentEncoding.zstd)] = true;
    if (opts.body) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    var response = try req.receiveHead(&.{});
    var out: Fetched = .{ .status = @backingInt(response.head.status) };
    if (response.head.content_type) |ct| {
        out.content_type_raw = try a.dupe(u8, ct);
        const semi = std.mem.findScalar(u8, ct, ';') orelse ct.len;
        out.content_type = try std.ascii.allocLowerString(a, util.trimSpace(ct[0..semi]));
    }
    if (response.head.location) |loc| out.location = try a.dupe(u8, loc);
    // head strings die once the body is read
    var hit = response.head.iterateHeaders();
    while (hit.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "etag")) {
        out.etag = try a.dupe(u8, util.trimSpace(h.value));
    };
    if (out.status >= 300 and out.status < 400) return out;

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try a.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try a.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        r.fillMore() catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        };
        const chunk = r.buffered();
        const room = opts.max_bytes -| body.items.len;
        try body.appendSlice(a, chunk[0..@min(chunk.len, room)]);
        r.tossBuffered();
        if (chunk.len > room) {
            out.truncated = true;
            break;
        }
        if (opts.cancel) |c| if (c.requested()) return error.Canceled;
    }
    out.body = body.items;
    return out;
}
