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

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try a.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try a.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    const success = out.status >= 200 and out.status < 300;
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
