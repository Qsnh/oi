//! Reading an image from the system clipboard (Ctrl+V in the terminal UI)
//! with the platform's own tools: wl-paste (Wayland), xclip (X11),
//! osascript (macOS) or PowerShell (Windows). Returns raw image bytes.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oi = @import("oi");
const util = oi.util;
const media = oi.media;

fn run(a: Allocator, io: Io, argv: []const []const u8) ?[]const u8 {
    const r = std.process.run(a, io, .{ .argv = argv, .environ_map = oi.platform.inherited_env, .stdout_limit = .limited(64 << 20), .stderr_limit = .limited(64 << 10) }) catch return null;
    switch (r.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    return r.stdout;
}

const preferred = [_][]const u8{ "image/png", "image/jpeg", "image/webp", "image/gif" };

/// The clipboard's image, or null (no image, or no clipboard tool).
pub fn readImage(a: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {
            // «data PNGf89504E47...»
            const out = run(a, io, &.{ "osascript", "-e", "the clipboard as «class PNGf»" }) orelse return null;
            const start = std.mem.find(u8, out, "PNGf") orelse return null;
            const end = std.mem.findScalarPos(u8, out, start, 0xc2) orelse std.mem.findScalarLast(u8, out, '»') orelse out.len;
            const hex = util.trimSpace(out[start + 4 .. end]);
            const bytes = a.alloc(u8, hex.len / 2) catch return null;
            _ = std.fmt.hexToBytes(bytes, hex[0 .. bytes.len * 2]) catch return null;
            return if (media.sniff(bytes) != null) bytes else null;
        },
        .windows => {
            const script =
                \\Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing;
                \\$i = [System.Windows.Forms.Clipboard]::GetImage();
                \\if ($i) { $m = New-Object System.IO.MemoryStream; $i.Save($m, [System.Drawing.Imaging.ImageFormat]::Png); [Convert]::ToBase64String($m.ToArray()) }
            ;
            const out = run(a, io, &.{ "powershell", "-NoProfile", "-STA", "-Command", script }) orelse return null;
            const b64 = util.trimSpace(out);
            if (b64.len == 0) return null;
            const d = std.base64.standard.Decoder;
            const n = d.calcSizeForSlice(b64) catch return null;
            const bytes = a.alloc(u8, n) catch return null;
            d.decode(bytes, b64) catch return null;
            return if (media.sniff(bytes) != null) bytes else null;
        },
        else => {
            if (util.getenv(env, "WAYLAND_DISPLAY").len > 0) {
                if (run(a, io, &.{ "wl-paste", "--list-types" })) |types| {
                    for (preferred) |t| {
                        if (std.mem.find(u8, types, t) == null) continue;
                        if (run(a, io, &.{ "wl-paste", "--no-newline", "--type", t })) |bytes| {
                            if (media.sniff(bytes) != null) return bytes;
                        }
                    }
                }
            }
            if (util.getenv(env, "DISPLAY").len > 0) {
                if (run(a, io, &.{ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" })) |types| {
                    for (preferred) |t| {
                        if (std.mem.find(u8, types, t) == null) continue;
                        if (run(a, io, &.{ "xclip", "-selection", "clipboard", "-t", t, "-o" })) |bytes| {
                            if (media.sniff(bytes) != null) return bytes;
                        }
                    }
                }
            }
            return null;
        },
    }
}

/// When pasted text is the path of an image file (as terminals paste a
/// dragged file: maybe quoted, `file://`, or with `\ ` escapes), its path.
pub fn imagePath(a: Allocator, io: Io, pasted: []const u8) ?[]const u8 {
    var p = util.trimSpace(pasted);
    if (p.len == 0 or std.mem.findScalar(u8, p, '\n') != null) return null;
    if (p.len >= 2 and ((p[0] == '\'' and p[p.len - 1] == '\'') or (p[0] == '"' and p[p.len - 1] == '"'))) p = p[1 .. p.len - 1];
    if (std.mem.startsWith(u8, p, "file://")) p = p["file://".len..];
    if (!media.hasImageExtension(p)) return null;
    const unescaped = util.replaceAll(a, util.replaceAll(a, p, "\\ ", " ") catch p, "%20", " ") catch p;
    if (!util.exists(io, unescaped)) return null;
    return unescaped;
}
