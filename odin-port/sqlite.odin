package main

// Read-only access to another program's SQLite database (Rust prime-agent's agent.db).
//   (native/sqlite-read path sql & params) -> array of rows, each an array of column values
//     (integers and reals as numbers, text and blobs as strings, NULL as nil). params are
//     strings (bound as text) or integers.
// The file is opened SQLITE_OPEN_READONLY: nothing is written to it or its WAL, whatever the
// statement says (and a statement that would write is refused before it runs). A database
// in WAL mode is read at its last commit while another process writes it; a lock held
// against readers is waited on for at most 5 s, then reported.
import "base:runtime"
import "core:c"
import "core:strings"

foreign import sqlite "system:sqlite3"

@(private = "file")
Sqlite3 :: struct {}
@(private = "file")
Sqlite3_Stmt :: struct {}

@(private = "file")
SQLITE_ROW :: 100
@(private = "file")
SQLITE_DONE :: 101
@(private = "file")
SQLITE_OPEN_READONLY :: 0x1
@(private = "file")
SQLITE_INTEGER :: 1
@(private = "file")
SQLITE_FLOAT :: 2
@(private = "file")
SQLITE_NULL :: 5
@(private = "file")
BUSY_TIMEOUT_MS :: 5000

@(private = "file", default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^^Sqlite3, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: ^Sqlite3) -> c.int ---
	sqlite3_busy_timeout :: proc(db: ^Sqlite3, ms: c.int) -> c.int ---
	sqlite3_errmsg :: proc(db: ^Sqlite3) -> cstring ---
	sqlite3_prepare_v2 :: proc(db: ^Sqlite3, sql: [^]u8, n: c.int, stmt: ^^Sqlite3_Stmt, tail: ^[^]u8) -> c.int ---
	sqlite3_stmt_readonly :: proc(stmt: ^Sqlite3_Stmt) -> c.int ---
	sqlite3_bind_parameter_count :: proc(stmt: ^Sqlite3_Stmt) -> c.int ---
	sqlite3_bind_text64 :: proc(stmt: ^Sqlite3_Stmt, index: c.int, text: [^]u8, n: u64, destructor: uintptr, encoding: u8) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: ^Sqlite3_Stmt, index: c.int, value: i64) -> c.int ---
	sqlite3_step :: proc(stmt: ^Sqlite3_Stmt) -> c.int ---
	sqlite3_column_count :: proc(stmt: ^Sqlite3_Stmt) -> c.int ---
	sqlite3_column_type :: proc(stmt: ^Sqlite3_Stmt, column: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: ^Sqlite3_Stmt, column: c.int) -> i64 ---
	sqlite3_column_double :: proc(stmt: ^Sqlite3_Stmt, column: c.int) -> f64 ---
	sqlite3_column_blob :: proc(stmt: ^Sqlite3_Stmt, column: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: ^Sqlite3_Stmt, column: c.int) -> c.int ---
	sqlite3_finalize :: proc(stmt: ^Sqlite3_Stmt) -> c.int ---
}

@(private = "file")
SQLITE_TRANSIENT :: ~uintptr(0) // sqlite copies the bound bytes
@(private = "file")
SQLITE_UTF8 :: 1

// The connection's last error, copied: the connection is closed before it is reported.
@(private = "file")
errmsg :: proc(db: ^Sqlite3) -> string {
	return strings.clone_from_cstring(sqlite3_errmsg(db), context.temp_allocator)
}

// Runs one statement; the rows, or why not.
@(private = "file")
sqlite_read :: proc(path, sql: string, params: []Janet) -> (rows: Janet, failed: string) {
	db: ^Sqlite3
	defer sqlite3_close_v2(db) // closing nil is a no-op
	if sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db, SQLITE_OPEN_READONLY, nil) != 0 {
		return {}, errmsg(db)
	}
	sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS)
	stmt: ^Sqlite3_Stmt
	tail: [^]u8
	if sqlite3_prepare_v2(db, raw_data(sql), c.int(len(sql)), &stmt, &tail) != 0 do return {}, errmsg(db)
	defer sqlite3_finalize(stmt)
	if stmt == nil do return {}, "no statement"
	if strings.trim_space(sql[int(uintptr(tail) - uintptr(raw_data(sql))):]) != "" do return {}, "one statement only"
	if sqlite3_stmt_readonly(stmt) == 0 do return {}, "the statement would write"
	if int(sqlite3_bind_parameter_count(stmt)) != len(params) do return {}, "wrong number of parameters"
	for p, i in params {
		index := c.int(i + 1)
		if text, ok := jbytes(p); ok {
			sqlite3_bind_text64(stmt, index, raw_data(text), u64(len(text)), SQLITE_TRANSIENT, SQLITE_UTF8)
		} else if jis(p, .Number) && janet_unwrap_number(p) == f64(i64(janet_unwrap_number(p))) {
			sqlite3_bind_int64(stmt, index, i64(janet_unwrap_number(p)))
		} else {
			return {}, "parameters are strings or integers"
		}
	}
	out := janet_array(0)
	columns := sqlite3_column_count(stmt)
	for {
		status := sqlite3_step(stmt)
		if status == SQLITE_DONE do break
		if status != SQLITE_ROW do return {}, errmsg(db)
		row := janet_array(i32(columns))
		for col in 0 ..< columns {
			value: Janet
			switch sqlite3_column_type(stmt, col) {
			case SQLITE_NULL:
				value = janet_wrap_nil()
			case SQLITE_INTEGER:
				value = janet_wrap_number(f64(sqlite3_column_int64(stmt, col)))
			case SQLITE_FLOAT:
				value = janet_wrap_number(sqlite3_column_double(stmt, col))
			case:
				// Text and blobs alike, as bytes (blob first: no conversion).
				data := sqlite3_column_blob(stmt, col)
				n := sqlite3_column_bytes(stmt, col)
				value = janet_wrap_string(janet_string(data, i32(n)))
			}
			janet_array_push(row, value)
		}
		janet_array_push(out, janet_wrap_array(row))
	}
	return janet_wrap_array(out), ""
}

native_sqlite_read :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 2, -1)
	path, path_ok := jbytes(argv[0])
	sql, sql_ok := jbytes(argv[1])
	if !path_ok || !sql_ok do janet_panic("native/sqlite-read: expected (path sql & params)")
	rows, failed := sqlite_read(path, sql, argv[2:argc])
	if failed != "" {
		message := jstring(strings.concatenate({"native/sqlite-read: ", path, ": ", failed}, context.temp_allocator))
		free_all(context.temp_allocator)
		janet_panicv(message)
	}
	free_all(context.temp_allocator)
	return rows
}
