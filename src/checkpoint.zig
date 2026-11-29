//! Portable checkpoints: the whole session tree as one self-describing JSON
//! document. Credentials never enter the event log (tool output is redacted
//! at the gate), and export re-applies redaction to be safe, so a session
//! paused on a laptop can be resumed on a remote sandbox with its own
//! keychain. Also: the `oi log` tree view.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");
const secrets = @import("secrets.zig");
const dispatch = @import("dispatch.zig");
const Store = @import("Store.zig");
const Kernel = @import("Kernel.zig");
const Event = Store.Event;

pub const format = "oi-checkpoint";

pub const Error = error{ NoSession, NotACheckpoint, NoSessionId, SessionExists, Sqlite, OutOfMemory, NotFound };

/// The session tree as a checkpoint document (allocated in `a`).
pub fn exportSession(k: *Kernel, a: Allocator, sid: []const u8) Error![]const u8 {
    const info = (try k.store.getSession(a, sid)) orelse return error.NoSession;
    const events = try k.store.allEvents(a, info.id);
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.print("{{\"format\":\"{s}\",\"version\":1,\"session\":{{\"id\":{f},\"cwd\":{f},\"head\":{f},\"title\":{f},\"created_ns\":{d}}},\"events\":[", .{
        format, json.fmtString(info.id), json.fmtString(info.cwd), json.fmtString(info.head), json.fmtString(info.title), info.created_ns,
    }) catch return error.OutOfMemory;
    for (events, 0..) |ev, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        var payload = try secrets.redact(&k.secrets, a, k.io, ev.payload);
        if (json.parseOrNull(a, payload) == null) payload = "{}";
        w.print("\n{{\"id\":{f},\"parent_id\":{f},\"ts_ns\":{d},\"kind\":{f},\"plugin_id\":{f},\"tokens_in\":{d},\"tokens_out\":{d},\"tainted\":{},\"payload\":{s}}}", .{
            json.fmtString(ev.id), json.fmtString(ev.parent_id), ev.ts_ns,   json.fmtString(ev.kind), json.fmtString(ev.plugin_id),
            ev.tokens_in,          ev.tokens_out,                ev.tainted, payload,
        }) catch return error.OutOfMemory;
    }
    w.writeAll("\n]}\n") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Imports a checkpoint; returns the session id. The session keeps its id
/// so that exporting again from the new host round-trips.
pub fn importSession(k: *Kernel, a: Allocator, data: []const u8, cwd_override: []const u8) Error![]const u8 {
    const v = json.parseOrNull(a, data) orelse return error.NotACheckpoint;
    if (!std.mem.eql(u8, json.str(v, "format"), format)) return error.NotACheckpoint;
    const s = json.get(v, "session") orelse return error.NoSessionId;
    const sid = json.str(s, "id");
    if (sid.len == 0) return error.NoSessionId;
    if (try k.store.getSession(a, sid)) |existing| {
        if (std.mem.eql(u8, existing.id, sid)) return error.SessionExists;
    }
    const cwd = if (cwd_override.len > 0) cwd_override else json.str(s, "cwd");
    _ = try k.store.createSession(a, cwd, sid);
    for (json.arr(v, "events")) |e| {
        try k.store.insertRaw(.{
            .id = json.str(e, "id"),
            .parent_id = json.str(e, "parent_id"),
            .session_id = sid,
            .ts_ns = json.int(e, "ts_ns"),
            .kind = json.str(e, "kind"),
            .plugin_id = json.str(e, "plugin_id"),
            .tokens_in = json.int(e, "tokens_in"),
            .tokens_out = json.int(e, "tokens_out"),
            .tainted = json.boolean(e, "tainted"),
            .payload = try json.stringify(a, json.get(e, "payload") orelse .null),
        });
    }
    k.store.setHead(sid, json.str(s, "head")) catch {};
    k.store.setTitle(sid, json.str(s, "title"));
    return sid;
}

// ---- tree rendering ---------------------------------------------------------------

/// A one-line description of an event for `oi log`.
pub fn eventSummary(a: Allocator, ev: Event, max: usize) []const u8 {
    const v = json.parseOrNull(a, ev.payload) orelse return util.firstLine(ev.payload, max);
    const eql = std.mem.eql;
    const k = ev.kind;
    if (eql(u8, k, "user") or eql(u8, k, "steer")) return util.firstLine(json.str(v, "text"), max);
    if (eql(u8, k, "assistant")) {
        var b: std.ArrayList(u8) = .empty;
        for (json.arr(v, "content")) |blk| {
            const t = json.str(blk, "type");
            if (eql(u8, t, "text")) {
                const text = util.trimSpace(json.str(blk, "text"));
                if (text.len > 0 and b.items.len == 0) b.appendSlice(a, util.firstLine(text, max)) catch {};
            } else if (eql(u8, t, "tool_use")) {
                const name = json.str(blk, "name");
                const prev = dispatch.preview(a, name, json.get(blk, "input") orelse .null);
                b.print(a, " [{s} {s}]", .{ name, util.firstLine(prev, 40) }) catch {};
            }
        }
        return util.firstLine(b.items, max);
    }
    if (eql(u8, k, "tool_result")) {
        return std.fmt.allocPrint(a, "{s}{s} → {s}", .{
            json.str(v, "name"), if (json.boolean(v, "is_error")) " (error)" else "", util.firstLine(gate.stripTaint(json.str(v, "content")), max -| 20),
        }) catch "";
    }
    if (eql(u8, k, "compaction")) return std.fmt.allocPrint(a, "summary of {d} tokens", .{json.int(v, "replaced_tokens")}) catch "";
    if (eql(u8, k, "inner_tool_call")) return std.fmt.allocPrint(a, "{s} via {s}", .{ json.str(v, "name"), json.str(v, "origin") }) catch "";
    if (eql(u8, k, "plugin_load") or eql(u8, k, "plugin_unload")) return json.str(v, "name");
    return util.firstLine(ev.payload, max);
}

/// The random suffix of an event id: unique enough to type, accepted by `oi rewind`.
pub fn shortId(id: []const u8) []const u8 {
    return id[id.len -| 8..];
}

/// Writes the session's event tree: ● on the head path, ◉ the head, ○ elsewhere.
pub fn renderTree(k: *Kernel, a: Allocator, sid: []const u8, w: *Io.Writer) (Error || Io.Writer.Error)!void {
    return renderStoreTree(&k.store, a, sid, w);
}

/// `renderTree` on any store connection (the HTTP daemon reads on its own).
pub fn renderStoreTree(store: *Store, a: Allocator, sid: []const u8, w: *Io.Writer) (Error || Io.Writer.Error)!void {
    const info = (try store.getSession(a, sid)) orelse return error.NoSession;
    const events = try store.allEvents(a, info.id);
    var children: std.array_hash_map.String(std.ArrayList(usize)) = .empty;
    var roots: std.ArrayList(usize) = .empty;
    for (events, 0..) |ev, i| {
        if (ev.parent_id.len == 0) {
            try roots.append(a, i);
        } else {
            const gop = try children.getOrPut(a, ev.parent_id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, i);
        }
    }
    var on_head: std.array_hash_map.String(void) = .empty;
    for (try store.path(a, info.head)) |ev| try on_head.put(a, ev.id, {});

    try w.print("session {s}  {s}\n", .{ info.id, info.title });
    const Walker = struct {
        a: Allocator,
        w: *Io.Writer,
        events: []const Event,
        children: *const std.array_hash_map.String(std.ArrayList(usize)),
        on_head: *const std.array_hash_map.String(void),
        head: []const u8,

        fn walk(self: @This(), idx: usize, depth: usize) Io.Writer.Error!void {
            var cur = idx;
            while (true) {
                const ev = self.events[cur];
                const marker = if (std.mem.eql(u8, ev.id, self.head)) "◉" else if (self.on_head.contains(ev.id)) "●" else "○";
                try self.w.splatBytesAll("  ", depth);
                try self.w.print("{s} {s} {s: <11} {s}\n", .{ marker, shortId(ev.id), ev.kind, eventSummary(self.a, ev, 90) });
                const kids = self.children.get(ev.id) orelse return;
                if (kids.items.len == 1) {
                    cur = kids.items[0];
                    continue;
                }
                for (kids.items) |kid| try self.walk(kid, depth + 1);
                return;
            }
        }
    };
    const walker: Walker = .{ .a = a, .w = w, .events = events, .children = &children, .on_head = &on_head, .head = info.head };
    for (roots.items) |r| try walker.walk(r, 0);
}
