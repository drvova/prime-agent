package main

// SQLite through the system library (libsqlite3; build with its directory in OMP_LDFLAGS
// where it is not on the default search path). The one native owner of SQLite access:
// OMP's agent.db (credentials: read by omp_data.odin, logins and refreshes written by
// oauth.odin) today, history.db and others later. A
// database is opened per use; values are copied out before the statement is finalized.
import "core:c"
import "core:strings"

foreign import sqlite3_lib "system:sqlite3"

Sqlite :: struct {}
Sqlite_Stmt :: struct {}

@(private = "file")
SQLITE_OK :: 0
@(private = "file")
SQLITE_ROW :: 100
@(private = "file")
SQLITE_DONE :: 101
@(private = "file")
SQLITE_OPEN_READONLY :: 0x01
@(private = "file")
SQLITE_OPEN_READWRITE :: 0x02
@(private = "file")
SQLITE_OPEN_CREATE :: 0x04
@(private = "file")
SQLITE_OPEN_URI :: 0x40
@(private = "file")
SQLITE_OPEN_NOMUTEX :: 0x8000
@(private = "file")
SQLITE_INTEGER :: 1
@(private = "file")
SQLITE_FLOAT :: 2
@(private = "file")
SQLITE_TEXT :: 3
@(private = "file")
SQLITE_BLOB :: 4
// SQLITE_TRANSIENT: SQLite copies bound values before the call returns.
@(private = "file")
SQLITE_TRANSIENT :: rawptr(~uintptr(0))

@(default_calling_convention = "c")
foreign sqlite3_lib {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^^Sqlite, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: ^Sqlite) -> c.int ---
	sqlite3_errmsg :: proc(db: ^Sqlite) -> cstring ---
	sqlite3_busy_timeout :: proc(db: ^Sqlite, ms: c.int) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: ^Sqlite, sql: [^]u8, n: c.int, stmt: ^^Sqlite_Stmt, tail: ^[^]u8) -> c.int ---
	sqlite3_step :: proc(stmt: ^Sqlite_Stmt) -> c.int ---
	sqlite3_finalize :: proc(stmt: ^Sqlite_Stmt) -> c.int ---
	sqlite3_column_count :: proc(stmt: ^Sqlite_Stmt) -> c.int ---
	sqlite3_column_name :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> cstring ---
	sqlite3_column_type :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> i64 ---
	sqlite3_column_double :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> f64 ---
	sqlite3_column_blob :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> [^]u8 ---
	sqlite3_column_text :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> c.int ---
	sqlite3_bind_text :: proc(stmt: ^Sqlite_Stmt, i: c.int, text: [^]u8, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_blob :: proc(stmt: ^Sqlite_Stmt, i: c.int, data: [^]u8, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: ^Sqlite_Stmt, i: c.int, value: i64) -> c.int ---
	sqlite3_bind_double :: proc(stmt: ^Sqlite_Stmt, i: c.int, value: f64) -> c.int ---
	sqlite3_bind_null :: proc(stmt: ^Sqlite_Stmt, i: c.int) -> c.int ---
}

// A column or parameter value; nil is SQL NULL. Blob is distinct from text.
Sql_Blob :: distinct []u8
Sql_Value :: union {
	i64,
	f64,
	string,
	Sql_Blob,
}

Sql_Result :: struct {
	columns: []string,
	rows:    [][]Sql_Value,
}

// Opens path; read-only opens never create or write the file (mode=ro), so another
// process's database (OMP's, possibly in WAL mode) is left as it is.
sqlite_open :: proc(path: string, writable := false) -> (db: ^Sqlite, err: string) {
	uri := strings.concatenate({"file:", path, "?mode=ro" if !writable else ""}, context.temp_allocator)
	flags: c.int = SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
	flags |= SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE if writable else SQLITE_OPEN_READONLY
	if sqlite3_open_v2(strings.clone_to_cstring(uri, context.temp_allocator), &db, flags, nil) != SQLITE_OK {
		err = strings.clone(string(sqlite3_errmsg(db)), context.temp_allocator) if db != nil else "out of memory"
		sqlite3_close_v2(db)
		return nil, err
	}
	sqlite3_busy_timeout(db, 2000)
	return db, ""
}

sqlite_close :: proc(db: ^Sqlite) {
	if db != nil do sqlite3_close_v2(db)
}

// Runs one statement with positional parameters (?1, ?2, ...) and returns every row,
// copied into allocator. err is SQLite's message when preparing, binding or stepping fails.
sqlite_query :: proc(db: ^Sqlite, sql: string, params: []Sql_Value = nil, allocator := context.allocator) -> (result: Sql_Result, err: string) {
	stmt: ^Sqlite_Stmt
	if sqlite3_prepare_v2(db, raw_data(sql), c.int(len(sql)), &stmt, nil) != SQLITE_OK {
		return result, strings.clone(string(sqlite3_errmsg(db)), context.temp_allocator)
	}
	defer sqlite3_finalize(stmt)
	for param, i in params {
		n := c.int(i + 1)
		rc: c.int
		switch v in param {
		case i64:
			rc = sqlite3_bind_int64(stmt, n, v)
		case f64:
			rc = sqlite3_bind_double(stmt, n, v)
		case string:
			rc = sqlite3_bind_text(stmt, n, raw_data(v), c.int(len(v)), SQLITE_TRANSIENT)
		case Sql_Blob:
			rc = sqlite3_bind_blob(stmt, n, raw_data(v), c.int(len(v)), SQLITE_TRANSIENT)
		case:
			rc = sqlite3_bind_null(stmt, n)
		}
		if rc != SQLITE_OK do return result, strings.clone(string(sqlite3_errmsg(db)), context.temp_allocator)
	}
	count := int(sqlite3_column_count(stmt))
	columns := make([]string, count, allocator)
	for i in 0 ..< count do columns[i] = strings.clone(string(sqlite3_column_name(stmt, c.int(i))), allocator)
	rows := make([dynamic][]Sql_Value, allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return result, strings.clone(string(sqlite3_errmsg(db)), context.temp_allocator)
		row := make([]Sql_Value, count, allocator)
		for i in 0 ..< count {
			col := c.int(i)
			switch sqlite3_column_type(stmt, col) {
			case SQLITE_INTEGER:
				row[i] = sqlite3_column_int64(stmt, col)
			case SQLITE_FLOAT:
				row[i] = sqlite3_column_double(stmt, col)
			case SQLITE_TEXT:
				text := sqlite3_column_text(stmt, col)
				row[i] = strings.clone(string(text[:sqlite3_column_bytes(stmt, col)]), allocator)
			case SQLITE_BLOB:
				data := sqlite3_column_blob(stmt, col)
				n := int(sqlite3_column_bytes(stmt, col))
				blob := make([]u8, n, allocator)
				if n > 0 do copy(blob, data[:n])
				row[i] = Sql_Blob(blob)
			}
		}
		append(&rows, row)
	}
	return Sql_Result{columns = columns, rows = rows[:]}, ""
}
