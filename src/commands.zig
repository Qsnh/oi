//! Custom slash commands: Markdown prompt templates the user invokes as
//! `/name args`. They come from, a later one replacing an earlier one of
//! the same name:
//!
//!   ~/.config/oi/commands, <cwd>/.oi/commands, then plugins
//!   (`oi.registerCommand`).
//!
//! A file `review.md` is `/review`; `git/commit.md` is `/git:commit`.
//! Frontmatter keys: `description`, `argument-hint`, `model` (the turn runs
//! on that model). The body is the prompt; `$ARGUMENTS` is the whole
//! argument string and `$1`..`$9` its whitespace-separated words (quotes
//! group words). A body without placeholders gets the arguments appended.
//!
//! Expansion happens in the kernel (`expand.zig`), so every client gets the
//! same commands.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("util.zig");
const frontmatter = @import("frontmatter.zig");
const Kernel = @import("Kernel.zig");

pub const Command = struct {
    name: []const u8,
    description: []const u8 = "",
    argument_hint: []const u8 = "",
    /// "provider/model" this command's turn runs on ("" = the session's).
    model: []const u8 = "",
    template: []const u8,
    /// A file path, or "plugin:<name>".
    source: []const u8 = "",
    /// Plugin handle that registered it (0 = a file).
    owner: u32 = 0,
};

/// Names the kernel handles itself; files cannot shadow them.
pub const builtin = [_]struct { name: []const u8, args: []const u8, description: []const u8 }{
    .{ .name = "compact", .args = "[instructions]", .description = "Summarize the conversation now to free context (optional focus instructions)" },
};

pub fn isBuiltin(name: []const u8) bool {
    for (builtin) |b| if (std.mem.eql(u8, b.name, name)) return true;
    return false;
}

pub const Registry = struct {
    /// Owns file-loaded commands (reset by `load`).
    arena: ?std.heap.ArenaAllocator = null,
    /// Owns plugin-registered commands.
    plugin_arena: ?std.heap.ArenaAllocator = null,
    list: std.ArrayList(Command) = .empty,

    pub fn load(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.arena = .init(k.gpa);
        const a = r.arena.?.allocator();
        var keep: std.ArrayList(Command) = .empty;
        defer keep.deinit(k.gpa);
        for (r.list.items) |c| if (c.owner != 0) keep.append(k.gpa, c) catch {};
        r.list.clearRetainingCapacity();
        const dirs = [_][]const u8{
            util.join(a, &.{ util.configHome(a, k.env) catch "", "commands" }) catch "",
            util.join(a, &.{ k.cfg.cwd, ".oi", "commands" }) catch "",
        };
        for (dirs) |dir| if (dir.len > 0) r.loadDir(k, a, dir, "", 0);
        for (keep.items) |c| r.put(k, c);
    }

    fn loadDir(r: *Registry, k: *Kernel, a: Allocator, dir: []const u8, prefix: []const u8, depth: u8) void {
        if (depth > 4) return;
        var d = Io.Dir.cwd().openDir(k.io, dir, .{ .iterate = true }) catch return;
        defer d.close(k.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(k.io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            if (e.kind == .directory) {
                names.append(a, std.fmt.allocPrint(a, "{s}/", .{e.name}) catch continue) catch {};
            } else if (std.mem.endsWith(u8, e.name, ".md")) {
                names.append(a, a.dupe(u8, e.name) catch continue) catch {};
            }
        }
        std.mem.sort([]const u8, names.items, {}, util.lessThan);
        for (names.items) |n| {
            if (std.mem.endsWith(u8, n, "/")) {
                const sub = n[0 .. n.len - 1];
                const p = std.fmt.allocPrint(a, "{s}{s}:", .{ prefix, sub }) catch continue;
                r.loadDir(k, a, util.join(a, &.{ dir, sub }) catch continue, p, depth + 1);
                continue;
            }
            const path = util.join(a, &.{ dir, n }) catch continue;
            const name = std.fmt.allocPrint(a, "{s}{s}", .{ prefix, n[0 .. n.len - 3] }) catch continue;
            const text = util.readFile(a, k.io, path, 1 << 20) orelse continue;
            if (!validName(name) or isBuiltin(name)) {
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(a, "command {s}: invalid or reserved name \"{s}\" (use [a-z0-9_-], subfolders give dir:name)", .{ path, name }) catch "invalid command name", .is_error = true });
                continue;
            }
            const doc = frontmatter.parse(a, text) catch {
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(a, "command {s}: unterminated frontmatter", .{path}) catch "invalid command", .is_error = true });
                continue;
            };
            r.put(k, .{
                .name = name,
                .description = doc.getOr("description", util.firstLine(doc.body, 80)),
                .argument_hint = doc.getOr("argument-hint", ""),
                .model = doc.getOr("model", ""),
                .template = doc.body,
                .source = path,
            });
        }
    }

    fn put(r: *Registry, k: *Kernel, c: Command) void {
        for (r.list.items) |*x| if (std.mem.eql(u8, x.name, c.name)) {
            x.* = c;
            return;
        };
        r.list.append(k.gpa, c) catch {};
        std.mem.sort(Command, r.list.items, {}, struct {
            fn lt(_: void, x: Command, y: Command) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Command {
        for (r.list.items) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// `oi.registerCommand({name, description, argument_hint, model, prompt})`.
    /// Returns why it was rejected.
    pub fn addPlugin(r: *Registry, k: *Kernel, owner: u32, plugin: []const u8, name: []const u8, description: []const u8, hint: []const u8, model: []const u8, template: []const u8) ?[]const u8 {
        if (!validName(name)) return "invalid command name (use [a-z0-9_:-])";
        if (isBuiltin(name)) return "that command name is reserved";
        if (template.len == 0) return "prompt (the command's template) is required";
        if (r.plugin_arena == null) r.plugin_arena = .init(k.gpa);
        const a = r.plugin_arena.?.allocator();
        r.put(k, .{
            .name = a.dupe(u8, name) catch return "out of memory",
            .description = a.dupe(u8, description) catch return "out of memory",
            .argument_hint = a.dupe(u8, hint) catch return "out of memory",
            .model = a.dupe(u8, model) catch return "out of memory",
            .template = a.dupe(u8, template) catch return "out of memory",
            .source = std.fmt.allocPrint(a, "plugin:{s}", .{plugin}) catch "plugin",
            .owner = owner,
        });
        return null;
    }

    /// Drops a plugin's commands (unload); file commands stay.
    pub fn removeOwned(r: *Registry, owner: u32) void {
        var i = r.list.items.len;
        while (i > 0) {
            i -= 1;
            if (r.list.items[i].owner == owner) _ = r.list.orderedRemove(i);
        }
    }

    pub fn deinit(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        if (r.plugin_arena) |*ar| ar.deinit();
        r.list.deinit(k.gpa);
    }
};

pub fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 64) return false;
    for (n) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-' or c == ':')) return false;
    return n[0] != ':' and n[n.len - 1] != ':';
}

/// Splits `/name rest` (leading slash optional) into the name and the
/// argument string.
pub fn split(text: []const u8) struct { name: []const u8, args: []const u8 } {
    var t = util.trimSpace(text);
    if (t.len > 0 and t[0] == '/') t = t[1..];
    const end = std.mem.findAny(u8, t, " \t\r\n") orelse t.len;
    return .{ .name = t[0..end], .args = util.trimSpace(t[end..]) };
}

/// The template with `$ARGUMENTS` and `$1`..`$9` filled in.
pub fn render(a: Allocator, template: []const u8, args: []const u8) Allocator.Error![]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    try splitWords(a, args, &words);
    var out: std.ArrayList(u8) = .empty;
    var used = false;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '$') {
            if (std.mem.startsWith(u8, template[i..], "$ARGUMENTS")) {
                try out.appendSlice(a, args);
                i += "$ARGUMENTS".len;
                used = true;
                continue;
            }
            if (i + 1 < template.len and template[i + 1] >= '1' and template[i + 1] <= '9') {
                const n = template[i + 1] - '1';
                if (n < words.items.len) try out.appendSlice(a, words.items[n]);
                i += 2;
                used = true;
                continue;
            }
        }
        try out.append(a, template[i]);
        i += 1;
    }
    if (!used and args.len > 0) {
        try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, args);
    }
    return out.items;
}

/// Shell-like words: whitespace separates, "double" or 'single' quotes group.
pub fn splitWords(a: Allocator, s: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i >= s.len) break;
        if (s[i] == '"' or s[i] == '\'') {
            const q = s[i];
            const end = std.mem.findScalarPos(u8, s, i + 1, q) orelse s.len;
            try out.append(a, s[i + 1 .. end]);
            i = @min(end + 1, s.len);
            continue;
        }
        const start = i;
        while (i < s.len and !std.ascii.isWhitespace(s[i])) i += 1;
        try out.append(a, s[start..i]);
    }
}

test render {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Fix issue 12 in api", try render(a, "Fix issue $1 in $2", "12 api"));
    try std.testing.expectEqualStrings("Review: a \"b c\"", try render(a, "Review: $ARGUMENTS", "a \"b c\""));
    try std.testing.expectEqualStrings("x b c", try render(a, "x $2", "a \"b c\""));
    try std.testing.expectEqualStrings("Do it\n\nnow", try render(a, "Do it", "now"));
    try std.testing.expectEqualStrings("Do it", try render(a, "Do it", ""));
    const sp = split("/git:commit  -m wip ");
    try std.testing.expectEqualStrings("git:commit", sp.name);
    try std.testing.expectEqualStrings("-m wip", sp.args);
    try std.testing.expect(validName("git:commit"));
    try std.testing.expect(!validName("Bad"));
}
