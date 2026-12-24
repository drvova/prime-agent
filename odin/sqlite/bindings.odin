#+private
package sqlite

import "core:c"

// Built from `vendor/sqlite` by the Makefile.
when ODIN_OS == .Windows {
	foreign import library "../../target/odin/sqlite3.lib"
} else {
	foreign import library "../../target/odin/sqlite3.a"
}

Handle :: struct {}
Statement :: struct {}

OK :: 0
BUSY :: 5
ROW :: 100
DONE :: 101

OPEN_READONLY :: 0x1
OPEN_READWRITE :: 0x2
OPEN_CREATE :: 0x4
// A connection is used by one thread at a time, so it needs no lock of its own.
OPEN_NOMUTEX :: 0x8000

PREPARE_PERSISTENT :: 0x1

UTF8 :: 1

Column_Type :: enum c.int {
	Integer = 1,
	Float   = 2,
	Text    = 3,
	Blob    = 4,
	Null    = 5,
}

@(default_calling_convention = "c", link_prefix = "sqlite3_")
foreign library {
	open_v2 :: proc(path: cstring, db: ^^Handle, flags: c.int, vfs: cstring) -> c.int ---
	close_v2 :: proc(db: ^Handle) -> c.int ---
	errmsg :: proc(db: ^Handle) -> cstring ---
	errcode :: proc(db: ^Handle) -> c.int ---
	busy_timeout :: proc(db: ^Handle, ms: c.int) -> c.int ---
	exec :: proc(db: ^Handle, sql: cstring, callback, data: rawptr, problem: ^cstring) -> c.int ---
	get_autocommit :: proc(db: ^Handle) -> c.int ---
	changes64 :: proc(db: ^Handle) -> i64 ---

	prepare_v3 :: proc(db: ^Handle, sql: [^]byte, size: c.int, flags: c.uint, statement: ^^Statement, tail: ^[^]byte) -> c.int ---
	step :: proc(statement: ^Statement) -> c.int ---
	reset :: proc(statement: ^Statement) -> c.int ---
	clear_bindings :: proc(statement: ^Statement) -> c.int ---
	finalize :: proc(statement: ^Statement) -> c.int ---
	stmt_busy :: proc(statement: ^Statement) -> c.int ---

	bind_parameter_count :: proc(statement: ^Statement) -> c.int ---
	bind_parameter_name :: proc(statement: ^Statement, index: c.int) -> cstring ---
	bind_null :: proc(statement: ^Statement, index: c.int) -> c.int ---
	bind_int64 :: proc(statement: ^Statement, index: c.int, value: i64) -> c.int ---
	// A nil `destructor` leaves the bytes the caller's, which keeps them until
	// the statement is reset.
	bind_text64 :: proc(statement: ^Statement, index: c.int, text: [^]byte, size: u64, destructor: rawptr, encoding: c.uchar) -> c.int ---
	bind_blob64 :: proc(statement: ^Statement, index: c.int, bytes: [^]byte, size: u64, destructor: rawptr) -> c.int ---

	column_count :: proc(statement: ^Statement) -> c.int ---
	column_name :: proc(statement: ^Statement, index: c.int) -> cstring ---
	column_type :: proc(statement: ^Statement, index: c.int) -> Column_Type ---
	column_int64 :: proc(statement: ^Statement, index: c.int) -> i64 ---
	column_text :: proc(statement: ^Statement, index: c.int) -> [^]byte ---
	column_blob :: proc(statement: ^Statement, index: c.int) -> [^]byte ---
	column_bytes :: proc(statement: ^Statement, index: c.int) -> c.int ---
}
