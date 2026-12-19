package main

// Read-only access to another program's SQLite database (Rust prime-agent's agent.db).
//   (native/sqlite-read path sql & params) -> array of rows, each an array of column values
//     (integers and reals as numbers, text and blobs as strings, NULL as nil). params are
//     strings (bound as text) or integers.
// The file is opened SQLITE_OPEN_READONLY: nothing is written to it or its WAL, whatever the
// statement says (and a statement that would write is refused before it runs). A database
// in WAL mode is read at its last commit while another process writes it; a lock held
// against readers is waited on for at most 5 s, then reported.
// The file's contents are not trusted (an agent.db may come from anywhere): its schema's
// views and triggers may not call functions with side effects (trusted_schema off,
// defensive mode), a statement stops after SQLITE_DEADLINE_MS (a progress handler), and
// its result is capped at SQLITE_MAX_ROWS rows and SQLITE_MAX_BYTES bytes of values.
// PRIME_SQLITE_TEST_LIMITS="ms,rows,bytes" lowers those (tests).
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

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
@(private = "file")
SQLITE_DEADLINE_MS :: 30_000
@(private = "file")
SQLITE_MAX_ROWS :: 1_000_000
@(private = "file")
SQLITE_MAX_BYTES :: 256 * 1024 * 1024
@(private = "file")
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private = "file")
SQLITE_DBCONFIG_TRUSTED_SCHEMA :: 1017
@(private = "file")
PROGRESS_STEPS :: 1000

@(private = "file", default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^^Sqlite3, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: ^Sqlite3) -> c.int ---
	sqlite3_busy_timeout :: proc(db: ^Sqlite3, ms: c.int) -> c.int ---
	sqlite3_db_config :: proc(db: ^Sqlite3, op: c.int, #c_vararg args: ..any) -> c.int ---
	sqlite3_progress_handler :: proc(db: ^Sqlite3, steps: c.int, handler: proc "c" (arg: rawptr) -> c.int, arg: rawptr) ---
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

@(private = "file")
Limits :: struct {
	deadline_ms, rows, bytes: int,
}

@(private = "file")
limits :: proc() -> Limits {
	l := Limits{SQLITE_DEADLINE_MS, SQLITE_MAX_ROWS, SQLITE_MAX_BYTES}
	given := os.get_env("PRIME_SQLITE_TEST_LIMITS", context.temp_allocator)
	parts := strings.split(given, ",", context.temp_allocator)
	if len(parts) == 3 {
		for p, i in parts {
			v, ok := strconv.parse_int(strings.trim_space(p), 10)
			if !ok || v <= 0 do continue
			switch i {
			case 0: l.deadline_ms = min(v, l.deadline_ms)
			case 1: l.rows = min(v, l.rows)
			case 2: l.bytes = min(v, l.bytes)
			}
		}
	}
	return l
}

@(private = "file")
Progress :: struct {
	until:   time.Time,
	expired: bool,
}

@(private = "file")
progress :: proc "c" (arg: rawptr) -> c.int {
	p := (^Progress)(arg)
	if interrupted() || time.diff(time.now(), p.until) <= 0 {
		p.expired = true
		return 1
	}
	return 0
}

// Runs one statement; the rows, or why not.
@(private = "file")
sqlite_read :: proc(path, sql: string, params: []Janet) -> (rows: Janet, failed: string) {
	db: ^Sqlite3
	defer sqlite3_close_v2(db) // closing nil is a no-op
	if sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db, SQLITE_OPEN_READONLY, nil) != 0 {
		return {}, errmsg(db)
	}
	if sqlite3_db_config(db, SQLITE_DBCONFIG_TRUSTED_SCHEMA, c.int(0), rawptr(nil)) != 0 do return {}, "cannot distrust the schema"
	if sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, c.int(1), rawptr(nil)) != 0 do return {}, "cannot enter defensive mode"
	limit := limits()
	watch := Progress{until = time.time_add(time.now(), time.Duration(limit.deadline_ms) * time.Millisecond)}
	sqlite3_progress_handler(db, PROGRESS_STEPS, progress, &watch)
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
	count, bytes := 0, 0
	for {
		status := sqlite3_step(stmt)
		if status == SQLITE_DONE do break
		if watch.expired do return {}, fmt.tprintf("the query ran longer than %d ms", limit.deadline_ms)
		if status != SQLITE_ROW do return {}, errmsg(db)
		count += 1
		if count > limit.rows do return {}, fmt.tprintf("the result exceeds %d rows", limit.rows)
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
				bytes += int(n)
				if bytes > limit.bytes do return {}, fmt.tprintf("the result exceeds %d bytes", limit.bytes)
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
