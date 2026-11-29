// Minimal foreign bindings for SQLite, statically linked from build/libsqlite3.a.
package sqlite

import "core:c"
import "core:strings"

when ODIN_OS == .Windows {
	foreign import lib "../../build/sqlite3.lib"
} else {
	foreign import lib {"../../build/libsqlite3.a", "system:m", "system:pthread"}
}

Conn :: struct {}
Stmt :: struct {}

OK   :: 0
ROW  :: 100
DONE :: 101

INTEGER :: 1
FLOAT   :: 2
TEXT    :: 3
BLOB    :: 4
NULL    :: 5

OPEN_READWRITE :: 0x00000002
OPEN_CREATE    :: 0x00000004
OPEN_URI       :: 0x00000040
OPEN_NOMUTEX   :: 0x00008000

// SQLITE_TRANSIENT: sqlite copies the buffer before returning.
TRANSIENT :: rawptr(~uintptr(0))

@(default_calling_convention = "c")
foreign lib {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^^Conn, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: ^Conn) -> c.int ---
	sqlite3_errmsg :: proc(db: ^Conn) -> cstring ---
	sqlite3_exec :: proc(db: ^Conn, sql: cstring, cb: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_free :: proc(p: rawptr) ---
	sqlite3_busy_timeout :: proc(db: ^Conn, ms: c.int) -> c.int ---
	sqlite3_changes :: proc(db: ^Conn) -> c.int ---

	sqlite3_prepare_v2 :: proc(db: ^Conn, sql: [^]u8, nbyte: c.int, stmt: ^^Stmt, tail: ^[^]u8) -> c.int ---
	sqlite3_finalize :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_reset :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_step :: proc(stmt: ^Stmt) -> c.int ---

	sqlite3_bind_text :: proc(stmt: ^Stmt, idx: c.int, text: [^]u8, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_blob :: proc(stmt: ^Stmt, idx: c.int, data: rawptr, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: ^Stmt, idx: c.int, v: i64) -> c.int ---
	sqlite3_bind_null :: proc(stmt: ^Stmt, idx: c.int) -> c.int ---

	sqlite3_column_count :: proc(stmt: ^Stmt) -> c.int ---
	sqlite3_column_type :: proc(stmt: ^Stmt, col: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: ^Stmt, col: c.int) -> i64 ---
	sqlite3_column_text :: proc(stmt: ^Stmt, col: c.int) -> [^]u8 ---
	sqlite3_column_blob :: proc(stmt: ^Stmt, col: c.int) -> rawptr ---
	sqlite3_column_bytes :: proc(stmt: ^Stmt, col: c.int) -> c.int ---

	sqlite3_libversion :: proc() -> cstring ---
}

// ---- thin Odin conveniences ------------------------------------------------

Error :: struct {
	code: int,
	msg:  string,
}

open :: proc(path: string) -> (db: ^Conn, err: Maybe(Error)) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	rc := sqlite3_open_v2(cpath, &db, OPEN_READWRITE | OPEN_CREATE | OPEN_URI | OPEN_NOMUTEX, nil)
	if rc != OK {
		e := Error{int(rc), strings.clone_from_cstring(sqlite3_errmsg(db))}
		sqlite3_close_v2(db)
		return nil, e
	}
	sqlite3_busy_timeout(db, 5000)
	return db, nil
}

close :: proc(db: ^Conn) {
	sqlite3_close_v2(db)
}

exec :: proc(db: ^Conn, sql: string) -> Maybe(Error) {
	errmsg: cstring
	rc := sqlite3_exec(db, strings.clone_to_cstring(sql, context.temp_allocator), nil, nil, &errmsg)
	if rc != OK {
		e := Error{int(rc), strings.clone_from_cstring(errmsg)}
		sqlite3_free(rawptr(errmsg))
		return e
	}
	return nil
}

Arg :: union {
	string,
	i64,
	int,
	[]u8,
}

prepare :: proc(db: ^Conn, sql: string, args: ..Arg) -> (stmt: ^Stmt, err: Maybe(Error)) {
	rc := sqlite3_prepare_v2(db, raw_data(sql), c.int(len(sql)), &stmt, nil)
	if rc != OK {
		return nil, Error{int(rc), strings.clone_from_cstring(sqlite3_errmsg(db))}
	}
	for a, i in args {
		idx := c.int(i + 1)
		switch v in a {
		case string:
			sqlite3_bind_text(stmt, idx, raw_data(v), c.int(len(v)), TRANSIENT)
		case i64:
			sqlite3_bind_int64(stmt, idx, v)
		case int:
			sqlite3_bind_int64(stmt, idx, i64(v))
		case []u8:
			sqlite3_bind_blob(stmt, idx, raw_data(v), c.int(len(v)), TRANSIENT)
		case nil:
			sqlite3_bind_null(stmt, idx)
		}
	}
	return stmt, nil
}

// Runs a statement that returns no rows.
run :: proc(db: ^Conn, sql: string, args: ..Arg) -> Maybe(Error) {
	stmt := prepare(db, sql, ..args) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != DONE && rc != ROW {
		return Error{int(rc), strings.clone_from_cstring(sqlite3_errmsg(db))}
	}
	return nil
}

col_text :: proc(stmt: ^Stmt, col: int, allocator := context.allocator) -> string {
	if sqlite3_column_type(stmt, c.int(col)) == NULL {
		return ""
	}
	p := sqlite3_column_text(stmt, c.int(col))
	n := int(sqlite3_column_bytes(stmt, c.int(col)))
	return strings.clone(string(p[:n]), allocator)
}

col_blob_string :: proc(stmt: ^Stmt, col: int, allocator := context.allocator) -> string {
	p := ([^]u8)(sqlite3_column_blob(stmt, c.int(col)))
	n := int(sqlite3_column_bytes(stmt, c.int(col)))
	if p == nil || n == 0 {
		return ""
	}
	return strings.clone(string(p[:n]), allocator)
}

col_i64 :: proc(stmt: ^Stmt, col: int) -> i64 {
	return sqlite3_column_int64(stmt, c.int(col))
}

col_is_null :: proc(stmt: ^Stmt, col: int) -> bool {
	return sqlite3_column_type(stmt, c.int(col)) == NULL
}
