package harness

// Event-sourced session tree. Every model call, tool result, plugin reload
// and human message is an immutable row; a session's "head" names the leaf
// the next append hangs off. Rewinding moves the head, so the next append
// starts a new branch and nothing is ever deleted.

import "core:fmt"
import "core:strings"
import sq "../sqlite"

SCHEMA :: `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS sessions (
  id          TEXT PRIMARY KEY,
  created_ns  INTEGER NOT NULL,
  head        TEXT,
  cwd         TEXT NOT NULL,
  title       TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS events (
  id          TEXT PRIMARY KEY,
  parent_id   TEXT REFERENCES events(id),
  session_id  TEXT NOT NULL,
  ts_ns       INTEGER NOT NULL,
  kind        TEXT NOT NULL,
  plugin_id   TEXT,
  tokens_in   INTEGER DEFAULT 0,
  tokens_out  INTEGER DEFAULT 0,
  tainted     INTEGER DEFAULT 0,
  payload     BLOB NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_session_parent ON events(session_id, parent_id);
CREATE TABLE IF NOT EXISTS mcp_catalog (
  server      TEXT NOT NULL,
  name        TEXT NOT NULL,
  description TEXT NOT NULL,
  schema      TEXT NOT NULL,
  fetched_ns  INTEGER NOT NULL,
  PRIMARY KEY (server, name)
);
`

Store :: struct {
	db: ^sq.Conn,
}

Event :: struct {
	id:         string,
	parent_id:  string,
	session_id: string,
	ts_ns:      i64,
	kind:       string,
	plugin_id:  string,
	tokens_in:  i64,
	tokens_out: i64,
	tainted:    bool,
	payload:    string, // JSON
}

Session_Info :: struct {
	id:         string,
	created_ns: i64,
	head:       string,
	cwd:        string,
	title:      string,
	n_events:   i64,
}

store_open :: proc(path: string) -> (s: Store, err: string) {
	db, e := sq.open(path)
	if e != nil {
		return {}, fmt.aprintf("open %s: %s", path, e.?.msg)
	}
	if e2 := sq.exec(db, SCHEMA); e2 != nil {
		sq.close(db)
		return {}, fmt.aprintf("schema: %s", e2.?.msg)
	}
	return Store{db}, ""
}

store_close :: proc(s: ^Store) {
	if s.db != nil {
		sq.close(s.db)
		s.db = nil
	}
}

session_create :: proc(s: ^Store, cwd: string, id := "") -> (string, string) {
	sid := id if id != "" else new_id("s_")
	if e := sq.run(s.db, "INSERT INTO sessions(id, created_ns, head, cwd) VALUES (?, ?, NULL, ?)", sid, now_ns(), cwd); e != nil {
		return "", e.?.msg
	}
	return sid, ""
}

session_get :: proc(s: ^Store, id: string) -> (info: Session_Info, ok: bool) {
	stmt, e := sq.prepare(s.db, `SELECT id, created_ns, head, cwd, title,
		(SELECT COUNT(*) FROM events WHERE session_id = sessions.id) FROM sessions WHERE id = ? OR id LIKE ? ORDER BY id DESC LIMIT 1`,
		id, strings.concatenate({id, "%"}, context.temp_allocator))
	if e != nil {
		return {}, false
	}
	defer sq.sqlite3_finalize(stmt)
	if sq.sqlite3_step(stmt) != sq.ROW {
		return {}, false
	}
	return read_session_row(stmt), true
}

@(private)
read_session_row :: proc(stmt: ^sq.Stmt) -> Session_Info {
	return Session_Info{
		id         = sq.col_text(stmt, 0),
		created_ns = sq.col_i64(stmt, 1),
		head       = sq.col_text(stmt, 2),
		cwd        = sq.col_text(stmt, 3),
		title      = sq.col_text(stmt, 4),
		n_events   = sq.col_i64(stmt, 5),
	}
}

session_list :: proc(s: ^Store, limit := 20) -> [dynamic]Session_Info {
	out: [dynamic]Session_Info
	stmt, e := sq.prepare(s.db, `SELECT id, created_ns, head, cwd, title,
		(SELECT COUNT(*) FROM events WHERE session_id = sessions.id) FROM sessions ORDER BY id DESC LIMIT ?`, limit)
	if e != nil {
		return out
	}
	defer sq.sqlite3_finalize(stmt)
	for sq.sqlite3_step(stmt) == sq.ROW {
		append(&out, read_session_row(stmt))
	}
	return out
}

session_set_title :: proc(s: ^Store, sid, title: string) {
	sq.run(s.db, "UPDATE sessions SET title = ? WHERE id = ? AND title = ''", title, sid)
}

session_set_head :: proc(s: ^Store, sid, head: string) -> string {
	if head != "" {
		ev, ok := event_get(s, head)
		if !ok || ev.session_id != sid {
			return fmt.aprintf("event %s is not in session %s", head, sid)
		}
	}
	if e := sq.run(s.db, "UPDATE sessions SET head = ? WHERE id = ?", head if head != "" else nil, sid); e != nil {
		return e.?.msg
	}
	return ""
}

// Appends an event as a child of the session head and advances the head,
// atomically.
event_append :: proc(s: ^Store, sid, kind, payload: string, plugin_id := "", tokens_in: i64 = 0, tokens_out: i64 = 0, tainted := false) -> (ev: Event, err: string) {
	info, ok := session_get(s, sid)
	if !ok {
		return {}, fmt.aprintf("no session %s", sid)
	}
	ev = Event{
		id         = new_id("e_"),
		parent_id  = info.head,
		session_id = info.id,
		ts_ns      = now_ns(),
		kind       = kind,
		plugin_id  = plugin_id,
		tokens_in  = tokens_in,
		tokens_out = tokens_out,
		tainted    = tainted,
		payload    = payload,
	}
	sq.exec(s.db, "BEGIN IMMEDIATE")
	e := sq.run(s.db, `INSERT INTO events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		ev.id, ev.parent_id if ev.parent_id != "" else nil, ev.session_id, ev.ts_ns, ev.kind,
		plugin_id if plugin_id != "" else nil, tokens_in, tokens_out, 1 if tainted else 0, transmute([]u8)payload)
	if e == nil {
		e = sq.run(s.db, "UPDATE sessions SET head = ? WHERE id = ?", ev.id, ev.session_id)
	}
	if e != nil {
		sq.exec(s.db, "ROLLBACK")
		return {}, e.?.msg
	}
	sq.exec(s.db, "COMMIT")
	return ev, ""
}

// Inserts an event verbatim (checkpoint import); does not touch the head.
event_insert_raw :: proc(s: ^Store, ev: Event) -> string {
	e := sq.run(s.db, `INSERT OR IGNORE INTO events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		ev.id, ev.parent_id if ev.parent_id != "" else nil, ev.session_id, ev.ts_ns, ev.kind,
		ev.plugin_id if ev.plugin_id != "" else nil, ev.tokens_in, ev.tokens_out, 1 if ev.tainted else 0, transmute([]u8)ev.payload)
	return e.?.msg if e != nil else ""
}

EVENT_COLS :: "id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload"

@(private)
read_event_row :: proc(stmt: ^sq.Stmt) -> Event {
	return Event{
		id         = sq.col_text(stmt, 0),
		parent_id  = sq.col_text(stmt, 1),
		session_id = sq.col_text(stmt, 2),
		ts_ns      = sq.col_i64(stmt, 3),
		kind       = sq.col_text(stmt, 4),
		plugin_id  = sq.col_text(stmt, 5),
		tokens_in  = sq.col_i64(stmt, 6),
		tokens_out = sq.col_i64(stmt, 7),
		tainted    = sq.col_i64(stmt, 8) != 0,
		payload    = sq.col_blob_string(stmt, 9),
	}
}

event_get :: proc(s: ^Store, id: string) -> (ev: Event, ok: bool) {
	// Accepts a full id, an id prefix, or the short (random suffix) form shown by `oi log`.
	if len(id) < 4 do return {}, false
	stmt, e := sq.prepare(s.db, "SELECT " + EVENT_COLS + " FROM events WHERE id = ? OR id LIKE ? OR id LIKE ? ORDER BY id DESC LIMIT 1",
		id, strings.concatenate({id, "%"}, context.temp_allocator), strings.concatenate({"%", id}, context.temp_allocator))
	if e != nil {
		return {}, false
	}
	defer sq.sqlite3_finalize(stmt)
	if sq.sqlite3_step(stmt) != sq.ROW {
		return {}, false
	}
	return read_event_row(stmt), true
}

// Root-to-leaf path ending at `leaf` (the conversation as the model sees it).
event_path :: proc(s: ^Store, leaf: string, allocator := context.allocator) -> [dynamic]Event {
	context.allocator = allocator
	out: [dynamic]Event
	if leaf == "" {
		return out
	}
	stmt, e := sq.prepare(s.db, `WITH RECURSIVE path(id, depth) AS (
		  SELECT id, 0 FROM events WHERE id = ?
		  UNION ALL
		  SELECT e.parent_id, p.depth + 1 FROM events e JOIN path p ON e.id = p.id WHERE e.parent_id IS NOT NULL
		) SELECT ` + EVENT_COLS + ` FROM events JOIN path USING(id) ORDER BY path.depth DESC`, leaf)
	if e != nil {
		return out
	}
	defer sq.sqlite3_finalize(stmt)
	for sq.sqlite3_step(stmt) == sq.ROW {
		append(&out, read_event_row(stmt))
	}
	return out
}

// Every event of a session (the whole tree), in creation order.
event_all :: proc(s: ^Store, sid: string, allocator := context.allocator) -> [dynamic]Event {
	context.allocator = allocator
	out: [dynamic]Event
	stmt, e := sq.prepare(s.db, "SELECT " + EVENT_COLS + " FROM events WHERE session_id = ? ORDER BY id", sid)
	if e != nil {
		return out
	}
	defer sq.sqlite3_finalize(stmt)
	for sq.sqlite3_step(stmt) == sq.ROW {
		append(&out, read_event_row(stmt))
	}
	return out
}

// ---- MCP catalog cache --------------------------------------------------------

Catalog_Row :: struct {
	server, name, description, schema: string,
}

catalog_get :: proc(s: ^Store, server: string) -> (rows: [dynamic]Catalog_Row, found: bool) {
	stmt, e := sq.prepare(s.db, "SELECT server, name, description, schema FROM mcp_catalog WHERE server = ?", server)
	if e != nil {
		return
	}
	defer sq.sqlite3_finalize(stmt)
	for sq.sqlite3_step(stmt) == sq.ROW {
		append(&rows, Catalog_Row{sq.col_text(stmt, 0), sq.col_text(stmt, 1), sq.col_text(stmt, 2), sq.col_text(stmt, 3)})
	}
	return rows, len(rows) > 0
}

catalog_put :: proc(s: ^Store, server: string, rows: []Catalog_Row) {
	sq.exec(s.db, "BEGIN")
	sq.run(s.db, "DELETE FROM mcp_catalog WHERE server = ?", server)
	ts := now_ns()
	for r in rows {
		sq.run(s.db, "INSERT OR REPLACE INTO mcp_catalog(server, name, description, schema, fetched_ns) VALUES (?, ?, ?, ?, ?)", server, r.name, r.description, r.schema, ts)
	}
	sq.exec(s.db, "COMMIT")
}
