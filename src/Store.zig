//! Event-sourced session tree in SQLite.
//!
//! Every model call, tool result, plugin reload and human message is an
//! immutable row; a session's `head` names the leaf the next append hangs
//! off. Rewinding moves the head, so the next append starts a new branch and
//! nothing is ever deleted.
//!
//! A Store is one SQLite connection and must be used from one thread. Read
//! paths that run beside the kernel (the HTTP daemon) open their own.

const Store = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("sqlite.zig");
const util = @import("util.zig");

db: sqlite.Db,
io: Io,

pub const Error = error{ Sqlite, OutOfMemory, NotFound };

const schema =
    \\PRAGMA journal_mode = WAL;
    \\PRAGMA foreign_keys = ON;
    \\CREATE TABLE IF NOT EXISTS sessions (
    \\  id          TEXT PRIMARY KEY,
    \\  created_ns  INTEGER NOT NULL,
    \\  head        TEXT,
    \\  cwd         TEXT NOT NULL,
    \\  title       TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE IF NOT EXISTS events (
    \\  id          TEXT PRIMARY KEY,
    \\  parent_id   TEXT REFERENCES events(id),
    \\  session_id  TEXT NOT NULL,
    \\  ts_ns       INTEGER NOT NULL,
    \\  kind        TEXT NOT NULL,
    \\  plugin_id   TEXT,
    \\  tokens_in   INTEGER DEFAULT 0,
    \\  tokens_out  INTEGER DEFAULT 0,
    \\  tainted     INTEGER DEFAULT 0,
    \\  payload     BLOB NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_session_parent ON events(session_id, parent_id);
    \\CREATE TABLE IF NOT EXISTS mcp_catalog (
    \\  server      TEXT NOT NULL,
    \\  name        TEXT NOT NULL,
    \\  description TEXT NOT NULL,
    \\  schema      TEXT NOT NULL,
    \\  fetched_ns  INTEGER NOT NULL,
    \\  PRIMARY KEY (server, name)
    \\);
;

pub const Event = struct {
    id: []const u8,
    parent_id: []const u8 = "",
    session_id: []const u8,
    ts_ns: i64 = 0,
    kind: []const u8,
    plugin_id: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    tainted: bool = false,
    /// JSON document.
    payload: []const u8,
};

pub const SessionInfo = struct {
    id: []const u8,
    created_ns: i64,
    head: []const u8,
    cwd: []const u8,
    title: []const u8,
    n_events: i64,
};

pub const AppendOptions = struct {
    plugin_id: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    tainted: bool = false,
};

/// Opens (creating) the store. `msg` receives SQLite's message on failure.
pub fn open(io: Io, db_path: []const u8, msg: *[256]u8) error{Sqlite}!Store {
    const db = sqlite.Db.open(db_path) catch {
        _ = std.fmt.bufPrint(msg, "cannot open {s}", .{db_path}) catch {};
        return error.Sqlite;
    };
    db.exec(schema) catch {
        _ = std.fmt.bufPrint(msg, "schema: {s}", .{db.errmsg()}) catch {};
        db.close();
        return error.Sqlite;
    };
    return .{ .db = db, .io = io };
}

pub fn close(s: *Store) void {
    s.db.close();
}

pub fn errmsg(s: *const Store) []const u8 {
    return s.db.errmsg();
}

// ---- sessions ---------------------------------------------------------------

/// Creates a session; `id` keeps an imported session's identity.
pub fn createSession(s: *Store, a: Allocator, cwd: []const u8, id: ?[]const u8) Error![]const u8 {
    const sid = if (id) |x| try a.dupe(u8, x) else try util.newId(a, s.io, "s_");
    try s.db.run("INSERT INTO sessions(id, created_ns, head, cwd) VALUES (?, ?, NULL, ?)", .{ sid, util.nowNs(s.io), cwd });
    return sid;
}

const session_cols =
    \\SELECT id, created_ns, head, cwd, title,
    \\  (SELECT COUNT(*) FROM events WHERE session_id = sessions.id) FROM sessions
;

fn readSession(a: Allocator, st: *sqlite.Stmt) Allocator.Error!SessionInfo {
    return .{
        .id = try a.dupe(u8, st.text(0)),
        .created_ns = st.int(1),
        .head = try a.dupe(u8, st.text(2)),
        .cwd = try a.dupe(u8, st.text(3)),
        .title = try a.dupe(u8, st.text(4)),
        .n_events = st.int(5),
    };
}

/// Looks a session up by id or id prefix (newest match wins).
pub fn getSession(s: *Store, a: Allocator, id: []const u8) Error!?SessionInfo {
    if (id.len == 0) return null;
    var like_buf: [128]u8 = undefined;
    const like = std.fmt.bufPrint(&like_buf, "{s}%", .{id}) catch return null;
    var st = try s.db.prepare(session_cols ++ " WHERE id = ? OR id LIKE ? ORDER BY id DESC LIMIT 1", .{ id, like });
    defer st.deinit();
    if (!try st.step()) return null;
    return try readSession(a, &st);
}

/// Most recent sessions first.
pub fn listSessions(s: *Store, a: Allocator, limit: usize) Error![]SessionInfo {
    var out: std.ArrayList(SessionInfo) = .empty;
    var st = try s.db.prepare(session_cols ++ " ORDER BY id DESC LIMIT ?", .{limit});
    defer st.deinit();
    while (try st.step()) try out.append(a, try readSession(a, &st));
    return out.toOwnedSlice(a);
}

/// Sets the title once (the first prompt names the session).
pub fn setTitle(s: *Store, sid: []const u8, title: []const u8) void {
    s.db.run("UPDATE sessions SET title = ? WHERE id = ? AND title = ''", .{ title, sid }) catch {};
}

pub const SetHeadError = Error || error{NotInSession};

/// Moves the head; "" clears it (the next append starts a new root).
pub fn setHead(s: *Store, sid: []const u8, head: []const u8) SetHeadError!void {
    if (head.len > 0) {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const ev = (s.getEvent(fba.allocator(), head) catch |e| switch (e) {
            error.OutOfMemory => null,
            else => |x| return x,
        }) orelse return error.NotInSession;
        if (!std.mem.eql(u8, ev.session_id, sid)) return error.NotInSession;
    }
    try s.db.run("UPDATE sessions SET head = ? WHERE id = ?", .{ if (head.len > 0) head else null, sid });
}

// ---- events -----------------------------------------------------------------

/// Appends an event as a child of the session head and advances the head,
/// atomically. Returns the new event (strings in `a`).
pub fn append(s: *Store, a: Allocator, sid: []const u8, kind: []const u8, payload: []const u8, opts: AppendOptions) Error!Event {
    const info = (try s.getSession(a, sid)) orelse return error.NotFound;
    const ev: Event = .{
        .id = try util.newId(a, s.io, "e_"),
        .parent_id = info.head,
        .session_id = info.id,
        .ts_ns = util.nowNs(s.io),
        .kind = kind,
        .plugin_id = opts.plugin_id,
        .tokens_in = opts.tokens_in,
        .tokens_out = opts.tokens_out,
        .tainted = opts.tainted,
        .payload = payload,
    };
    try s.db.exec("BEGIN IMMEDIATE");
    errdefer s.db.exec("ROLLBACK") catch {};
    try s.insertEvent(ev, .plain);
    try s.db.run("UPDATE sessions SET head = ? WHERE id = ?", .{ ev.id, ev.session_id });
    try s.db.exec("COMMIT");
    return ev;
}

/// Inserts an event verbatim (checkpoint import); does not touch the head.
pub fn insertRaw(s: *Store, ev: Event) Error!void {
    try s.insertEvent(ev, .or_ignore);
}

fn insertEvent(s: *Store, ev: Event, comptime mode: enum { plain, or_ignore }) Error!void {
    const verb = if (mode == .or_ignore) "INSERT OR IGNORE" else "INSERT";
    try s.db.run(verb ++
        \\ INTO events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)
        \\ VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    , .{
        ev.id,                  nonEmpty(ev.parent_id), ev.session_id, ev.ts_ns,   ev.kind,
        nonEmpty(ev.plugin_id), ev.tokens_in,           ev.tokens_out, ev.tainted, sqlite.Blob{ .bytes = ev.payload },
    });
}

fn nonEmpty(x: []const u8) ?[]const u8 {
    return if (x.len > 0) x else null;
}

const event_cols = "id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload";

fn readEvent(a: Allocator, st: *sqlite.Stmt) Allocator.Error!Event {
    return .{
        .id = try a.dupe(u8, st.text(0)),
        .parent_id = try a.dupe(u8, st.text(1)),
        .session_id = try a.dupe(u8, st.text(2)),
        .ts_ns = st.int(3),
        .kind = try a.dupe(u8, st.text(4)),
        .plugin_id = try a.dupe(u8, st.text(5)),
        .tokens_in = st.int(6),
        .tokens_out = st.int(7),
        .tainted = st.int(8) != 0,
        .payload = try a.dupe(u8, st.blob(9)),
    };
}

/// Accepts a full id, an id prefix, or the short (random suffix) form shown by `oi log`.
pub fn getEvent(s: *Store, a: Allocator, id: []const u8) Error!?Event {
    if (id.len < 4) return null;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const prefix = std.fmt.bufPrint(&b1, "{s}%", .{id}) catch return null;
    const suffix = std.fmt.bufPrint(&b2, "%{s}", .{id}) catch return null;
    var st = try s.db.prepare("SELECT " ++ event_cols ++ " FROM events WHERE id = ? OR id LIKE ? OR id LIKE ? ORDER BY id DESC LIMIT 1", .{ id, prefix, suffix });
    defer st.deinit();
    if (!try st.step()) return null;
    return try readEvent(a, &st);
}

/// Root-to-leaf path ending at `leaf`: the conversation as the model sees it.
pub fn path(s: *Store, a: Allocator, leaf: []const u8) Error![]Event {
    if (leaf.len == 0) return &.{};
    var st = try s.db.prepare(
        \\WITH RECURSIVE path(id, depth) AS (
        \\  SELECT id, 0 FROM events WHERE id = ?
        \\  UNION ALL
        \\  SELECT e.parent_id, p.depth + 1 FROM events e JOIN path p ON e.id = p.id WHERE e.parent_id IS NOT NULL
        \\) SELECT
    ++ " " ++ event_cols ++ " FROM events JOIN path USING(id) ORDER BY path.depth DESC", .{leaf});
    defer st.deinit();
    var out: std.ArrayList(Event) = .empty;
    while (try st.step()) try out.append(a, try readEvent(a, &st));
    return out.toOwnedSlice(a);
}

/// The path to a session's head.
pub fn headPath(s: *Store, a: Allocator, sid: []const u8) Error![]Event {
    const info = (try s.getSession(a, sid)) orelse return &.{};
    return s.path(a, info.head);
}

/// Every event of a session (the whole tree), in creation order.
pub fn allEvents(s: *Store, a: Allocator, sid: []const u8) Error![]Event {
    var st = try s.db.prepare("SELECT " ++ event_cols ++ " FROM events WHERE session_id = ? ORDER BY id", .{sid});
    defer st.deinit();
    var out: std.ArrayList(Event) = .empty;
    while (try st.step()) try out.append(a, try readEvent(a, &st));
    return out.toOwnedSlice(a);
}

// ---- MCP catalog cache --------------------------------------------------------

pub const CatalogRow = struct {
    server: []const u8,
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

pub fn catalogGet(s: *Store, a: Allocator, server: []const u8) Error![]CatalogRow {
    var st = try s.db.prepare("SELECT server, name, description, schema FROM mcp_catalog WHERE server = ? ORDER BY name", .{server});
    defer st.deinit();
    var out: std.ArrayList(CatalogRow) = .empty;
    while (try st.step()) try out.append(a, .{
        .server = try a.dupe(u8, st.text(0)),
        .name = try a.dupe(u8, st.text(1)),
        .description = try a.dupe(u8, st.text(2)),
        .schema = try a.dupe(u8, st.text(3)),
    });
    return out.toOwnedSlice(a);
}

pub fn catalogPut(s: *Store, server: []const u8, rows: []const CatalogRow) Error!void {
    try s.db.exec("BEGIN");
    errdefer s.db.exec("ROLLBACK") catch {};
    try s.db.run("DELETE FROM mcp_catalog WHERE server = ?", .{server});
    const ts = util.nowNs(s.io);
    for (rows) |r| {
        try s.db.run("INSERT OR REPLACE INTO mcp_catalog(server, name, description, schema, fetched_ns) VALUES (?, ?, ?, ?, ?)", .{ server, r.name, r.description, r.schema, ts });
    }
    try s.db.exec("COMMIT");
}

test "append, path, rewind" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: [256]u8 = undefined;
    var s = try Store.open(io, ":memory:", &msg);
    defer s.close();
    const sid = try s.createSession(a, "/w", null);
    const e1 = try s.append(a, sid, "user", "{\"text\":\"a\"}", .{});
    _ = try s.append(a, sid, "assistant", "{}", .{});
    try std.testing.expectEqual(@as(usize, 2), (try s.headPath(a, sid)).len);
    try s.setHead(sid, e1.id);
    _ = try s.append(a, sid, "user", "{\"text\":\"b\"}", .{});
    const p = try s.headPath(a, sid);
    try std.testing.expectEqual(@as(usize, 2), p.len);
    try std.testing.expectEqualStrings("{\"text\":\"b\"}", p[1].payload);
    try std.testing.expectEqual(@as(usize, 3), (try s.allEvents(a, sid)).len);
    try std.testing.expectError(error.NotInSession, s.setHead("other", e1.id));
}
