//! Images in the conversation: format sniffing, size limits, and the
//! canonical (Anthropic-shaped) image block every wire adapter converts:
//!
//!     {"type":"image","source":{"type":"base64","media_type":"image/png","data":"..."}}
//!
//! User messages carry image blocks directly; tool results carry them in an
//! `images` array next to their text content ({media_type, data} pairs).
//! Models that do not accept images get a text placeholder instead
//! (`withoutImages`), so a session can switch models freely.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");

/// The largest image accepted (decoded bytes): the strictest provider limit.
pub const max_bytes = 5 * 1024 * 1024;
/// The largest side in pixels accepted by every provider.
pub const max_side = 8000;

pub const Format = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mediaType(f: Format) []const u8 {
        return switch (f) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }

    pub fn fromMediaType(mt: []const u8) ?Format {
        inline for (.{ .{ "image/png", Format.png }, .{ "image/jpeg", Format.jpeg }, .{ "image/jpg", Format.jpeg }, .{ "image/gif", Format.gif }, .{ "image/webp", Format.webp } }) |p| {
            if (std.ascii.eqlIgnoreCase(mt, p[0])) return p[1];
        }
        return null;
    }
};

/// The image format by magic bytes, or null when `data` is not a
/// supported image.
pub fn sniff(data: []const u8) ?Format {
    const s = std.mem.startsWith;
    if (s(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
    if (s(u8, data, "\xff\xd8\xff")) return .jpeg;
    if (s(u8, data, "GIF87a") or s(u8, data, "GIF89a")) return .gif;
    if (data.len >= 12 and s(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
    return null;
}

/// True for file names that look like images (by extension).
pub fn hasImageExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

pub const Size = struct { width: u32, height: u32 };

/// Pixel dimensions from the image header, when they can be read.
pub fn dimensions(f: Format, d: []const u8) ?Size {
    const be16 = struct {
        fn read(b: []const u8) u32 {
            return @as(u32, b[0]) << 8 | b[1];
        }
    }.read;
    const be32 = std.mem.readInt;
    switch (f) {
        .png => {
            if (d.len < 24) return null;
            return .{ .width = be32(u32, d[16..20], .big), .height = be32(u32, d[20..24], .big) };
        },
        .gif => {
            if (d.len < 10) return null;
            return .{ .width = std.mem.readInt(u16, d[6..8], .little), .height = std.mem.readInt(u16, d[8..10], .little) };
        },
        .jpeg => {
            // walk the marker segments to the first start-of-frame
            var i: usize = 2;
            while (i + 4 <= d.len) {
                if (d[i] != 0xff) return null;
                const marker = d[i + 1];
                if (marker == 0xff) {
                    i += 1;
                    continue;
                }
                if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
                    i += 2;
                    continue;
                }
                const len = be16(d[i + 2 .. i + 4]);
                const sof = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
                if (sof) {
                    if (i + 9 > d.len) return null;
                    return .{ .height = be16(d[i + 5 .. i + 7]), .width = be16(d[i + 7 .. i + 9]) };
                }
                if (len < 2) return null;
                i += 2 + len;
            }
            return null;
        },
        .webp => {
            if (d.len < 30) return null;
            const chunk = d[12..16];
            if (std.mem.eql(u8, chunk, "VP8X")) {
                const w = 1 + (@as(u32, d[24]) | @as(u32, d[25]) << 8 | @as(u32, d[26]) << 16);
                const h = 1 + (@as(u32, d[27]) | @as(u32, d[28]) << 8 | @as(u32, d[29]) << 16);
                return .{ .width = w, .height = h };
            }
            if (std.mem.eql(u8, chunk, "VP8 ")) {
                return .{ .width = std.mem.readInt(u16, d[26..28], .little) & 0x3fff, .height = std.mem.readInt(u16, d[28..30], .little) & 0x3fff };
            }
            if (std.mem.eql(u8, chunk, "VP8L")) {
                const b = d[21..25];
                const w = 1 + (@as(u32, b[0]) | (@as(u32, b[1] & 0x3f) << 8));
                const h = 1 + ((@as(u32, b[1]) >> 6) | (@as(u32, b[2]) << 2) | (@as(u32, b[3] & 0x0f) << 10));
                return .{ .width = w, .height = h };
            }
            return null;
        },
    }
}

pub const Image = struct {
    media_type: []const u8,
    /// Base64.
    data: []const u8,
};

pub const LoadError = error{ OutOfMemory, NotAnImage, TooLarge, TooManyPixels };

/// Validates raw image bytes and encodes them (in `a`).
pub fn fromBytes(a: Allocator, bytes: []const u8) LoadError!Image {
    const f = sniff(bytes) orelse return error.NotAnImage;
    if (bytes.len > max_bytes) return error.TooLarge;
    if (dimensions(f, bytes)) |sz| {
        if (sz.width > max_side or sz.height > max_side) return error.TooManyPixels;
    }
    return .{ .media_type = f.mediaType(), .data = try encodeBase64(a, bytes) };
}

/// A message for `fromBytes` errors.
pub fn describeError(e: LoadError) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.NotAnImage => "not a PNG, JPEG, GIF or WebP image",
        error.TooLarge => "image is larger than 5 MB",
        error.TooManyPixels => "image is larger than 8000x8000 pixels",
    };
}

pub fn encodeBase64(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(out, bytes);
}

/// Decoded size of a base64 payload (for size checks without decoding).
pub fn decodedLen(b64: []const u8) usize {
    var n = b64.len / 4 * 3;
    if (std.mem.endsWith(u8, b64, "==")) n -|= 2 else if (std.mem.endsWith(u8, b64, "=")) n -|= 1;
    return n;
}

/// Validates an image given as base64 by a client (ACP, HTTP, plugins).
pub fn fromBase64(a: Allocator, media_type: []const u8, b64_in: []const u8) LoadError!Image {
    const b64 = std.mem.trim(u8, b64_in, " \t\r\n");
    if (decodedLen(b64) > max_bytes) return error.TooLarge;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b64) catch return error.NotAnImage;
    const raw = try a.alloc(u8, n);
    dec.decode(raw, b64) catch return error.NotAnImage;
    const f = sniff(raw) orelse return error.NotAnImage;
    if (Format.fromMediaType(media_type)) |declared| {
        if (declared != f) return error.NotAnImage;
    }
    if (dimensions(f, raw)) |sz| {
        if (sz.width > max_side or sz.height > max_side) return error.TooManyPixels;
    }
    return .{ .media_type = f.mediaType(), .data = b64 };
}

/// The canonical image content block.
pub fn block(a: Allocator, img: Image) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "image", .source = .{ .type = "base64", .media_type = img.media_type, .data = img.data } });
}

/// {media_type, data} as stored in a tool result's `images`.
pub fn toJson(a: Allocator, img: Image) Allocator.Error!json.Value {
    return json.object(a, .{ .media_type = img.media_type, .data = img.data });
}

pub fn fromJson(v: json.Value) ?Image {
    const mt = json.str(v, "media_type");
    const data = json.str(v, "data");
    if (mt.len == 0 or data.len == 0) return null;
    return .{ .media_type = mt, .data = data };
}

/// The image of a canonical image block.
pub fn ofBlock(blk: json.Value) ?Image {
    const src = json.get(blk, "source") orelse return null;
    return .{ .media_type = json.str(src, "media_type"), .data = json.str(src, "data") };
}

/// `data:` URL for APIs that take images as URLs.
pub fn dataUrl(a: Allocator, img: Image) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ img.media_type, img.data });
}

pub const placeholder = "[image omitted: the current model does not accept images]";

/// True when any message carries an image (user block or tool-result image).
pub fn hasImages(msgs: json.Value) bool {
    for (json.items(msgs)) |m| for (json.arr(m, "content")) |b| {
        const t = json.str(b, "type");
        if (std.mem.eql(u8, t, "image")) return true;
        if (std.mem.eql(u8, t, "tool_result") and json.arr(b, "images").len > 0) return true;
    };
    return false;
}

/// A copy of canonical messages with every image replaced by a text
/// placeholder (models without image input). Returns `msgs` itself when
/// there is nothing to replace, so the request stays byte-identical.
pub fn withoutImages(a: Allocator, msgs: json.Value) Allocator.Error!json.Value {
    if (!hasImages(msgs)) return msgs;
    var out = json.emptyArray(a);
    for (json.items(msgs)) |m| {
        var blocks = json.emptyArray(a);
        for (json.arr(m, "content")) |b| {
            const t = json.str(b, "type");
            if (std.mem.eql(u8, t, "image")) {
                try json.push(&blocks, try json.object(a, .{ .type = "text", .text = placeholder }));
            } else if (std.mem.eql(u8, t, "tool_result") and json.arr(b, "images").len > 0) {
                var copy = try json.shallowCopy(a, b);
                _ = copy.object.orderedRemove("images");
                const n = json.arr(b, "images").len;
                const text = try std.fmt.allocPrint(a, "{s}\n[{d} image{s} omitted: the current model does not accept images]", .{ json.str(b, "content"), n, if (n == 1) "" else "s" });
                try copy.object.put(a, "content", .{ .string = text });
                try json.push(&blocks, copy);
            } else try json.push(&blocks, b);
        }
        var mm = try json.shallowCopy(a, m);
        try mm.object.put(a, "content", blocks);
        try json.push(&out, mm);
    }
    return out;
}

const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x02\x00\x00\x00\x03\x08\x06\x00\x00\x00";

test sniff {
    try std.testing.expectEqual(Format.png, sniff(tiny_png).?);
    try std.testing.expectEqual(Size{ .width = 2, .height = 3 }, dimensions(.png, tiny_png).?);
    try std.testing.expect(sniff("hello") == null);
    try std.testing.expectEqual(Format.gif, sniff("GIF89a\x05\x00\x07\x00").?);
    try std.testing.expectEqual(Size{ .width = 5, .height = 7 }, dimensions(.gif, "GIF89a\x05\x00\x07\x00").?);
    // JPEG: SOI, APP0 (len 4), SOF0 with height 0x10, width 0x20
    const jpg = "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x10\x00\x20\x03";
    try std.testing.expectEqual(Format.jpeg, sniff(jpg).?);
    try std.testing.expectEqual(Size{ .width = 32, .height = 16 }, dimensions(.jpeg, jpg).?);
    try std.testing.expect(hasImageExtension("a/b.PNG"));
    try std.testing.expect(!hasImageExtension("a/b.txt"));
}

test withoutImages {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = try fromBytes(a, tiny_png);
    try std.testing.expectEqualStrings("image/png", img.media_type);
    const again = try fromBase64(a, "image/png", img.data);
    try std.testing.expectEqualStrings(img.data, again.data);
    try std.testing.expectError(error.NotAnImage, fromBase64(a, "image/jpeg", img.data));
    var content = json.emptyArray(a);
    try json.push(&content, try json.object(a, .{ .type = "text", .text = "look" }));
    try json.push(&content, try block(a, img));
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = content }));
    try std.testing.expect(hasImages(msgs));
    const out = try withoutImages(a, msgs);
    try std.testing.expect(!hasImages(out));
    try std.testing.expectEqualStrings(placeholder, json.str(json.arr(json.items(out)[0], "content")[1], "text"));
}
