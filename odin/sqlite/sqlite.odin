/*
SQLite, its statements' parameters and rows read and written by declaration.

A statement names its parameters (`:id`), and a struct's fields fill them: the
field `id` is the parameter `:id`. A row is read the same way, each column into
the field of its name. One recursive lookup (`field_named`) serves both, so no
statement has code of its own to bind it or to read it:

	a boolean, an integer, a string   the column's value
	[]byte                            a blob
	Maybe(T)                          a column that may be NULL
	an enum                           its name in lower case (`follow_up`)
	`json.Value`, any other struct    the text of its JSON
	a `using` field                   its fields are columns of their own

A row type that is no struct is a row of one column. A parameter without a
field, or a column without one, is a mistake in this program and ends it; what a
database holds is not, and is answered with a problem.

*/
package sqlite

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"

import "pa:wire"

// What went wrong, in `context.temp_allocator`; nil when nothing did.
Problem :: Maybe(string)

// A connection, used by one thread at a time. It keeps each statement it has
// prepared, so its SQL is constant text.
Db :: struct {
	handle:     ^Handle,
	statements: map[string]^Statement,
	allocator:  mem.Allocator,
}

Access :: enum {
	// Creates the database when there is none.
	Read_Write,
	Read_Only,
}

// `patience` is how long a statement waits for a lock that another connection
// holds before it fails.
open :: proc(
	path: string,
	access: Access,
	patience: time.Duration,
	allocator := context.allocator,
) -> (
	db: ^Db,
	problem: Problem,
) {
	flags: c.int = OPEN_NOMUTEX
	switch access {
	case .Read_Write:
		flags |= OPEN_READWRITE | OPEN_CREATE
	case .Read_Only:
		flags |= OPEN_READONLY
	}
	db = new(Db, allocator)
	db.allocator = allocator
	db.statements.allocator = allocator
	if open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db.handle, flags, nil) !=
	   OK {
		problem = last_problem(db)
		close(db)
		return nil, problem
	}
	busy_timeout(db.handle, c.int(time.duration_milliseconds(patience)))
	return db, nil
}

close :: proc(db: ^Db) {
	for _, statement in db.statements {
		finalize(statement)
	}
	delete(db.statements)
	close_v2(db.handle)
	free(db, db.allocator)
}

// Runs every statement of `sql`, which takes no parameters.
script :: proc(db: ^Db, sql: cstring) -> (problem: Problem) {
	if exec(db.handle, sql, nil, nil, nil) != OK {
		return last_problem(db)
	}
	return nil
}

// Whether the last failure was a lock that another connection held.
was_busy :: proc(db: ^Db) -> bool {
	return errcode(db.handle) & 0xff == BUSY
}

// SQLite ends a transaction by itself on some failures (a full disk).
in_transaction :: proc(db: ^Db) -> bool {
	return get_autocommit(db.handle) == 0
}

// Runs one statement; `changed` is how many rows it wrote.
run :: proc(db: ^Db, sql: string, parameters: any = nil) -> (changed: int, problem: Problem) {
	rows := query(db, sql, parameters)
	for step_row(&rows) {
	}
	return rows.problem == nil ? int(changes64(db.handle)) : 0, rows.problem
}

// The first row, if there is one, owned by `allocator` (`wire.destroy` frees it).
first :: proc(
	db: ^Db,
	$T: typeid,
	sql: string,
	parameters: any = nil,
	allocator := context.allocator,
) -> (
	row: T,
	found: bool,
	problem: Problem,
) {
	context.allocator = context.temp_allocator
	rows := query(db, sql, parameters)
	view: T
	if next(&rows, &view) {
		row = wire.clone(view, allocator)
		found = true
	}
	finish(&rows)
	return row, found, rows.problem
}

// Every row, owned by `allocator`.
all :: proc(
	db: ^Db,
	$T: typeid,
	sql: string,
	parameters: any = nil,
	allocator := context.allocator,
) -> (
	found: []T,
	problem: Problem,
) {
	context.allocator = context.temp_allocator
	rows := query(db, sql, parameters)
	owned := make([dynamic]T, allocator)
	for view: T; next(&rows, &view); {
		append(&owned, wire.clone(view, allocator))
	}
	found = owned[:]
	if rows.problem != nil {
		wire.destroy(&found, allocator)
	}
	return found, rows.problem
}

// A statement being read. What it was given must stay until it is finished.
Rows :: struct {
	db:        ^Db,
	statement: ^Statement,
	problem:   Problem,
}

query :: proc(db: ^Db, sql: string, parameters: any = nil) -> (rows: Rows) {
	rows.db = db
	statement, prepared := db.statements[sql]
	if !prepared {
		if prepare_v3(
			   db.handle,
			   raw_data(sql),
			   c.int(len(sql)),
			   PREPARE_PERSISTENT,
			   &statement,
			   nil,
		   ) !=
		   OK {
			rows.problem = last_problem(db)
			return rows
		}
		db.statements[sql] = statement
	}
	assert(stmt_busy(statement) == 0, "sqlite: a statement is run while its rows are read")
	rows.statement = statement
	if problem := bind(db, statement, parameters); problem != nil {
		rows.problem = problem
		finish(&rows)
	}
	return rows
}

// Reads the next row into `row`, whose strings and bytes are SQLite's until the
// next call; a JSON value is built in `context.allocator`. After the last row,
// or at a problem, it is false and the statement is finished.
next :: proc(rows: ^Rows, row: ^$T) -> bool {
	step_row(rows) or_return
	if problem := read_row(rows.statement, any{row, typeid_of(T)}); problem != nil {
		rows.problem = problem
		finish(rows)
		return false
	}
	return true
}

// Ends a statement whose rows are not all read. One that is finished stays so.
finish :: proc(rows: ^Rows) {
	if rows.statement != nil {
		reset(rows.statement)
		clear_bindings(rows.statement)
		rows.statement = nil
	}
}

@(private = "file")
step_row :: proc(rows: ^Rows) -> bool {
	if rows.statement == nil {
		return false
	}
	switch step(rows.statement) {
	case ROW:
		return true
	case DONE:
	case:
		rows.problem = last_problem(rows.db)
	}
	finish(rows)
	return false
}

@(private = "file")
last_problem :: proc(db: ^Db) -> string {
	return strings.clone_from_cstring(errmsg(db.handle), context.temp_allocator)
}

@(private = "file")
bind :: proc(db: ^Db, statement: ^Statement, parameters: any) -> (problem: Problem) {
	for index in 1 ..= bind_parameter_count(statement) {
		// Named as in the SQL, with its colon.
		name := string(bind_parameter_name(statement, index))
		field, found := field_named(parameters, name[1:])
		fmt.assertf(found, "sqlite: %v has no field for %s", parameters.id, name)
		status: c.int
		status, problem = bind_value(statement, index, field)
		if status != OK {
			problem = last_problem(db)
		}
		if problem != nil {
			return fmt.tprintf("%s: %s", name[1:], problem)
		}
	}
	return nil
}

@(private = "file")
read_row :: proc(statement: ^Statement, row: any) -> (problem: Problem) {
	count := column_count(statement)
	is_one := !is_record(row.id)
	assert(!is_one || count == 1, "sqlite: a row of several columns is read into a struct")
	for index in 0 ..< count {
		name := string(column_name(statement, index))
		field, found := row, is_one
		if !is_one {
			field, found = field_named(row, name)
		}
		fmt.assertf(found, "sqlite: %v has no field for the column %s", row.id, name)
		if problem = read_value(statement, index, field); problem != nil {
			return fmt.tprintf("column %s holds %s", name, problem)
		}
	}
	return nil
}

// The field `name` of a struct, or of one of its `using` fields.
@(private = "file")
field_named :: proc(record: any, name: string) -> (field: any, found: bool) {
	if record == nil {
		return nil, false
	}
	type := runtime.type_info_base(type_info_of(record.id)).variant.(^runtime.Type_Info_Struct)
	for i in 0 ..< type.field_count {
		member := any{rawptr(uintptr(record.data) + type.offsets[i]), type.types[i].id}
		if .Using in type.field_flags[i] {
			if field, found = field_named(member, name); found {
				return field, true
			}
		} else if type.names[i] == name {
			return member, true
		}
	}
	return nil, false
}
