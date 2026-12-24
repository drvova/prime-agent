/*
Prime Agent's store, one SQLite database: the event log, the transcripts, the
runtime's task lanes and the agent's other state.

One thread, the writer, owns the connection that writes. It commits together
whatever changes are waiting, each inside a savepoint of its own, so that a burst
costs one commit and a change that fails undoes only itself. A call that changes
the store returns once its change is committed: it blocks its thread as a file
write does, and is never made where the user waits for a frame.

Reads take a read-only connection from a pool. The database runs in WAL mode, so a
read never waits for the writer. With `synchronous=NORMAL` a power loss can drop
the last commits but never leaves the file inconsistent.

What a procedure returns is in `context.allocator` and freed with `wire.destroy`,
besides its `problem`, which is in `context.temp_allocator`.
*/
package store

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "pa:sqlite"

Problem :: sqlite.Problem

// How long a connection waits on a lock another process holds before failing.
@(private)
LOCK_PATIENCE :: 5 * time.Second

// How long an event is kept by default.
DEFAULT_EVENT_RETENTION :: 30 * 24 * time.Hour

// Used by any number of threads at once.
Store :: struct {
	path:      string,
	retention: Maybe(time.Duration),
	allocator: mem.Allocator,
	writer:    Writer,
	readers:   struct {
		mutex: sync.Mutex,
		idle:  [dynamic]^sqlite.Db,
	},
}

// The thread that owns the connection that writes, and what waits for it.
@(private)
Writer :: struct {
	db:      ^sqlite.Db,
	thread:  ^thread.Thread,
	mutex:   sync.Mutex,
	// Signalled when a job arrives and when the store closes.
	wanted:  sync.Cond,
	waiting: [dynamic]^Job,
	closing: bool,
}

// A change to the store, on the stack of the thread that waits for it.
@(private)
Job :: struct {
	change:  proc(db: ^sqlite.Db, data: rawptr) -> (problem: Problem),
	data:    rawptr,
	// The waiting thread's: it runs nothing meanwhile, so what the change
	// allocates is allocated as if there.
	ctx:     runtime.Context,
	problem: Problem,
	done:    sync.Sema,
}

/*
Opens the database at `path`, creating it and its directory when there is none,
and brings it to the current schema. An event is deleted by `prune_events` once it
is `retention` old; nil keeps it. `allocator` must be safe to use from any thread.
*/
open :: proc(
	path: string,
	retention: Maybe(time.Duration) = DEFAULT_EVENT_RETENTION,
	allocator := context.allocator,
) -> (
	store: ^Store,
	problem: Problem,
) {
	context.allocator = allocator
	directory := os.dir(path)
	if err := os.make_directory_all(directory); err != nil && !os.is_dir(directory) {
		return nil, fmt.tprintf("create %s: %s", directory, os.error_string(err))
	}
	db: ^sqlite.Db
	db, problem = sqlite.open(path, .Read_Write, LOCK_PATIENCE)
	if problem != nil {
		return nil, fmt.tprintf("open %s: %s", path, problem)
	}
	if problem = prepare_database(db, path); problem != nil {
		sqlite.close(db)
		return nil, problem
	}
	store = new(Store)
	store.path = strings.clone(path)
	store.retention = retention
	store.allocator = allocator
	store.readers.idle = make([dynamic]^sqlite.Db)
	store.writer.db = db
	store.writer.waiting = make([dynamic]^Job)
	store.writer.thread = thread.create_and_start_with_poly_data(&store.writer, write_waiting, context)
	if store.writer.thread == nil {
		close(store)
		return nil, "no thread could be started for the database's writer"
	}
	return store, nil
}

// Ends the store. No other call of it may be running or follow.
close :: proc(store: ^Store) {
	context.allocator = store.allocator
	if store.writer.thread != nil {
		{
			sync.guard(&store.writer.mutex)
			store.writer.closing = true
			sync.cond_signal(&store.writer.wanted)
		}
		thread.destroy(store.writer.thread)
	}
	for reader in store.readers.idle {
		sqlite.close(reader)
	}
	delete(store.readers.idle)
	// The last connection to close folds the WAL into the database.
	sqlite.close(store.writer.db)
	delete(store.writer.waiting)
	delete(store.path)
	free(store)
}

@(private = "file")
prepare_database :: proc(db: ^sqlite.Db, path: string) -> (problem: Problem) {
	// The transcripts are the user's own: the database is private, and SQLite
	// gives its WAL and shared-memory files the same mode.
	when ODIN_OS != .Windows {
		if err := os.chmod(path, {.Read_User, .Write_User}); err != nil {
			return fmt.tprintf("make %s private: %s", path, os.error_string(err))
		}
	}
	// While another process creates the same file, this is refused at once
	// whatever the patience for locks: it is tried again until that is over.
	since := time.tick_now()
	for {
		problem = sqlite.script(db, "PRAGMA journal_mode = WAL")
		if problem == nil {
			break
		}
		if !sqlite.was_busy(db) || time.tick_since(since) >= LOCK_PATIENCE {
			return fmt.tprintf("set WAL on %s: %s", path, problem)
		}
		time.sleep(10 * time.Millisecond)
	}
	problem = sqlite.script(db, "PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON")
	if problem == nil {
		problem = migrate(db)
	}
	return problem == nil ? nil : fmt.tprintf("migrate %s: %s", path, problem)
}

// Changes the store by `change`, called with `data` on the writer's thread, and
// waits until that is committed. At a problem nothing of it is stored.
@(private)
write :: proc(
	store: ^Store,
	data: ^$T,
	change: proc(db: ^sqlite.Db, data: ^T) -> (problem: Problem),
) -> (
	problem: Problem,
) {
	job := Job {
		change = auto_cast change,
		data   = data,
		ctx    = context,
	}
	{
		sync.guard(&store.writer.mutex)
		append(&store.writer.waiting, &job)
		sync.cond_signal(&store.writer.wanted)
	}
	sync.sema_wait(&job.done)
	return job.problem
}

// The writer's thread: commits what is waiting until the store closes.
@(private = "file")
write_waiting :: proc(writer: ^Writer) {
	batch := make([dynamic]^Job)
	defer delete(batch)
	for {
		{
			sync.guard(&writer.mutex)
			for len(writer.waiting) == 0 && !writer.closing {
				sync.cond_wait(&writer.wanted, &writer.mutex)
			}
			if len(writer.waiting) == 0 {
				break
			}
			batch, writer.waiting = writer.waiting, batch
		}
		commit(writer.db, batch[:])
		clear(&batch)
	}
	runtime.default_temp_allocator_destroy(
		(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
	)
}

// Commits `batch` as one transaction and answers each of its jobs.
@(private = "file")
commit :: proc(db: ^sqlite.Db, batch: []^Job) {
	defer free_all(context.temp_allocator)
	failure := sqlite.script(db, "BEGIN IMMEDIATE")
	if failure == nil {
		for job in batch {
			context = job.ctx
			job.problem = change_apart(db, job)
			if !sqlite.in_transaction(db) {
				// The failure took the changes before it along.
				break
			}
		}
		// Refused too when no transaction is left.
		failure = sqlite.script(db, "COMMIT")
		if failure != nil && sqlite.in_transaction(db) {
			sqlite.script(db, "ROLLBACK")
		}
	}
	for job in batch {
		if failure != nil {
			context = job.ctx
			job.problem = fmt.tprintf(
				"the transaction did not commit: %s",
				job.problem != nil ? job.problem : failure,
			)
		}
		// The job is gone once its thread wakes.
		sync.sema_post(&job.done)
	}
}

// Runs one job's change in a savepoint of its own.
@(private = "file")
change_apart :: proc(db: ^sqlite.Db, job: ^Job) -> (problem: Problem) {
	sqlite.script(db, "SAVEPOINT job") or_return
	problem = job.change(db, job.data)
	if problem == nil {
		return sqlite.script(db, "RELEASE job")
	}
	if sqlite.in_transaction(db) {
		sqlite.script(db, "ROLLBACK TO job; RELEASE job")
	}
	return problem
}

// A connection that reads, the caller's until `give_back`.
@(private)
borrow :: proc(store: ^Store) -> (db: ^sqlite.Db, problem: Problem) {
	{
		sync.guard(&store.readers.mutex)
		if reader, idle := pop_safe(&store.readers.idle); idle {
			return reader, nil
		}
	}
	db, problem = sqlite.open(store.path, .Read_Only, LOCK_PATIENCE, store.allocator)
	if problem != nil {
		return nil, fmt.tprintf("open %s to read: %s", store.path, problem)
	}
	return db, nil
}

@(private)
give_back :: proc(store: ^Store, db: ^sqlite.Db) {
	sync.guard(&store.readers.mutex)
	append(&store.readers.idle, db)
}

// The one row that `sql` finds, if it finds one.
@(private)
read_first :: proc(
	store: ^Store,
	$T: typeid,
	sql: string,
	parameters: any = nil,
) -> (
	row: T,
	found: bool,
	problem: Problem,
) {
	db := borrow(store) or_return
	defer give_back(store, db)
	return sqlite.first(db, T, sql, parameters)
}

// Every row that `sql` finds.
@(private)
read_all :: proc(
	store: ^Store,
	$T: typeid,
	sql: string,
	parameters: any = nil,
) -> (
	rows: []T,
	problem: Problem,
) {
	db := borrow(store) or_return
	defer give_back(store, db)
	return sqlite.all(db, T, sql, parameters)
}

@(private)
now_ms :: proc() -> u64 {
	return u64(max(time.to_unix_nanoseconds(time.now()) / 1_000_000, 0))
}
