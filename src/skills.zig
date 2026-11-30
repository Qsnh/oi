//! Skills: folders of task instructions (`<dir>/SKILL.md` plus any files it
//! refers to) that the model loads on demand. Only each skill's name,
//! description and SKILL.md path sit in the system prompt; the model reads
//! the file with `read` when a task needs it, so skills add no tool and the
//! tool list stays the same whether or not any are installed. The user can
//! also invoke a skill directly as `/<name> [args]`.
//!
//! Search order, a later skill replacing an earlier one of the same name:
//!
//!   ~/.agents/skills, ~/.config/oi/skills, <cwd>/.agents/skills, <cwd>/.oi/skills
//!
//! (`.agents/skills` is the folder layout several harnesses share.)
//!
//! Skills load at kernel open and on /reload, so the system prompt (the
//! front of the cached prefix) does not change mid-session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("util.zig");
const frontmatter = @import("frontmatter.zig");
const commands = @import("commands.zig");
const Kernel = @import("Kernel.zig");

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// The skill's folder (absolute).
    dir: []const u8,
    /// Its SKILL.md.
    path: []const u8,
};

pub const Registry = struct {
    arena: ?std.heap.ArenaAllocator = null,
    list: std.ArrayList(Skill) = .empty,

    pub fn load(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.arena = .init(k.gpa);
        r.list.clearRetainingCapacity();
        const a = r.arena.?.allocator();
        const home = util.homeDir(k.env);
        const roots = [_][]const u8{
            util.join(a, &.{ home, ".agents", "skills" }) catch "",
            util.join(a, &.{ util.configHome(a, k.env) catch "", "skills" }) catch "",
            util.join(a, &.{ k.cfg.cwd, ".agents", "skills" }) catch "",
            util.join(a, &.{ k.cfg.cwd, ".oi", "skills" }) catch "",
        };
        for (roots) |root| if (root.len > 0) r.loadRoot(k, a, root);
        std.mem.sort(Skill, r.list.items, {}, struct {
            fn lt(_: void, x: Skill, y: Skill) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    fn loadRoot(r: *Registry, k: *Kernel, a: Allocator, root: []const u8) void {
        var d = Io.Dir.cwd().openDir(k.io, root, .{ .iterate = true }) catch return;
        defer d.close(k.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(k.io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            if (e.kind != .directory and e.kind != .sym_link) continue;
            names.append(a, a.dupe(u8, e.name) catch continue) catch {};
        }
        std.mem.sort([]const u8, names.items, {}, util.lessThan);
        for (names.items) |n| {
            const dir = util.join(a, &.{ root, n }) catch continue;
            const path = util.join(a, &.{ dir, "SKILL.md" }) catch continue;
            const text = util.readFile(a, k.io, path, 1 << 20) orelse continue;
            const doc = frontmatter.parse(a, text) catch {
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(a, "skill {s}: unterminated frontmatter", .{path}) catch "invalid skill", .is_error = true });
                continue;
            };
            const name = doc.getOr("name", n);
            const desc = doc.getOr("description", "");
            if (!commands.validName(name) or commands.isBuiltin(name) or desc.len == 0) {
                k.emit(.{ .kind = .@"error", .text = std.fmt.allocPrint(a, "skill {s}: needs a name of [a-z0-9_-] and a description", .{path}) catch "invalid skill", .is_error = true });
                continue;
            }
            r.put(k, .{ .name = name, .description = util.firstLine(desc, 1024), .dir = dir, .path = path });
        }
    }

    fn put(r: *Registry, k: *Kernel, s: Skill) void {
        for (r.list.items) |*x| if (std.mem.eql(u8, x.name, s.name)) {
            x.* = s;
            return;
        };
        r.list.append(k.gpa, s) catch {};
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Skill {
        for (r.list.items) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    pub fn deinit(r: *Registry, k: *Kernel) void {
        if (r.arena) |*ar| ar.deinit();
        r.list.deinit(k.gpa);
    }
};

/// The system-prompt section listing the skills ("" when there are none).
/// Each SKILL.md path is relative to `cwd` when under it, `~/`-prefixed when
/// under `home` (`read` expands both), else absolute.
pub fn promptSection(a: Allocator, r: *const Registry, cwd: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (r.list.items.len == 0) return "";
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "\n\n<skills>\nSkills are folders of instructions for specific kinds of tasks. When the task matches a skill's description, read its SKILL.md before you start and follow it. Paths in a skill are relative to its folder.\n");
    for (r.list.items) |s| try b.print(a, "- {s}: {s} ({s})\n", .{ s.name, s.description, try shortPath(a, s.path, cwd, home) });
    try b.appendSlice(a, "</skills>");
    return b.items;
}

fn shortPath(a: Allocator, p: []const u8, cwd: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (under(p, cwd)) return p[cwd.len + 1 ..];
    if (under(p, home)) return std.fmt.allocPrint(a, "~/{s}", .{p[home.len + 1 ..]});
    return p;
}

fn under(p: []const u8, dir: []const u8) bool {
    return dir.len > 0 and p.len > dir.len + 1 and std.mem.startsWith(u8, p, dir) and std.fs.path.isSep(p[dir.len]);
}

/// The skill's instructions and folder listing, for `/<name>`.
pub fn render(a: Allocator, io: Io, s: Skill) error{ OutOfMemory, Unreadable }![]const u8 {
    const text = util.readFile(a, io, s.path, 1 << 20) orelse return error.Unreadable;
    const doc = frontmatter.parse(a, text) catch frontmatter.Doc{ .body = text };
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "<skill name=\"{s}\" dir=\"{s}\">\n{s}\n</skill>", .{ s.name, s.dir, doc.body });
    // the files the instructions may refer to (paths relative to the folder)
    var files: std.ArrayList([]const u8) = .empty;
    listFiles(a, io, s.dir, "", &files, 0) catch {};
    std.mem.sort([]const u8, files.items, {}, util.lessThan);
    if (files.items.len > 1) {
        try b.appendSlice(a, "\nFiles in this skill's folder (read them with paths under the dir above when the instructions call for it):\n");
        for (files.items, 0..) |f, i| {
            if (i >= 200) {
                try b.print(a, "… {d} more\n", .{files.items.len - i});
                break;
            }
            try b.print(a, "- {s}\n", .{f});
        }
    }
    return b.items;
}

fn listFiles(a: Allocator, io: Io, dir: []const u8, rel: []const u8, out: *std.ArrayList([]const u8), depth: u8) !void {
    if (depth > 6 or out.items.len > 1000) return;
    var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const r = if (rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name });
        if (e.kind == .directory) {
            try listFiles(a, io, try util.join(a, &.{ dir, e.name }), r, out, depth + 1);
        } else try out.append(a, r);
    }
}
