package store

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "pa:events"
import "pa:sqlite"
import "pa:wire"

@(private = "file")
raw :: proc(t: ^testing.T, path: string, sql: cstring) {
	db, problem := sqlite.open(path, .Read_Write, time.Second)
	testing.expect_value(t, problem, nil)
	testing.expect_value(t, sqlite.script(db, sql), nil)
	sqlite.close(db)
}

@(test)
a_database_of_an_older_schema_keeps_its_rows :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	for migration in MIGRATIONS[:3] {
		raw(t, path, migration)
	}
	raw(
		t,
		path,
		`INSERT INTO events (id, ts, topic, source, trust, payload)
			VALUES ('evt-1', 7, 'agent/a/done', 'test', 'owner', '{}');
		INSERT INTO partitions (scope, held_since) VALUES ('harness:/h', 1);
		INSERT INTO kv (scope, key, value, updated) VALUES ('harness:/h', 'document', 'kept', 1);
		PRAGMA user_version = 3`,
	)
	store, problem := open(path)
	testing.expect_value(t, problem, nil)
	defer close(store)

	task := events.Task {
		id      = "first",
		session = "a",
		trigger = "evt-1",
	}
	testing.expect_value(t, save_task(store, task), nil)
	context.allocator = context.temp_allocator
	tasks, _ := unfinished_tasks(store, "a")
	testing.expect_value(t, len(tasks), 1)
	found, _ := events_since(store, 0, 10)
	testing.expect_value(t, len(found), 1)
	testing.expect_value(t, found[0].id, "evt-1")
	text, _, _ := value(store, "harness:/h", "document")
	testing.expect_value(t, text, "kept")

	// The database's own id, which every opening of it reads.
	other, _ := open(path)
	defer close(other)
	id, unread := store_id(store)
	testing.expect(t, unread == nil && id != 0)
	again, _ := store_id(other)
	testing.expect_value(t, again, id)
}

@(test)
a_database_of_a_newer_schema_is_refused :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	raw(t, path, "PRAGMA user_version = 99")
	_, problem := open(path)
	testing.expect_value(
		t,
		problem.? or_else "",
		fmt.tprintf(
			"migrate %s: the database is at schema version 99, newer than this build's 4: it was written by a newer Prime Agent",
			path,
		),
	)
}

// The database holds every transcript.
@(test)
the_database_is_its_users_alone :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		directory := make_directory(t)
		defer os.remove_all(directory)
		// Its directory is made too.
		path := strings.concatenate({directory, "/a/b/agent.db"}, context.temp_allocator)
		store, problem := open(path)
		testing.expect_value(t, problem, nil)
		defer close(store)
		testing.expect_value(t, set_meta(store, "probe", "1"), nil)
		for suffix in ([?]string{"", "-wal", "-shm"}) {
			name := strings.concatenate({path, suffix}, context.temp_allocator)
			info, err := os.stat(name, context.temp_allocator)
			testing.expect_value(t, err, nil)
			testing.expect_value(t, info.mode, os.Permissions{.Read_User, .Write_User})
		}
	}
}

@(test)
what_cannot_be_opened_says_why :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	testing.expect_value(t, os.write_entire_file(path, "no database, but long enough"), nil)
	_, problem := open(path)
	testing.expect_value(
		t,
		problem.? or_else "",
		fmt.tprintf("set WAL on %s: file is not a database", path),
	)
	below := strings.concatenate({path, "/agent.db"}, context.temp_allocator)
	_, problem = open(below)
	testing.expect(
		t,
		strings.has_prefix(problem.? or_else "", fmt.tprintf("create %s: ", path)),
		problem.? or_else "opened",
	)
}

// A daemon and the command that reads its database may both make it.
@(test)
two_that_open_a_new_database_at_once_both_do :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	Opening :: struct {
		path:     string,
		together: ^sync.Barrier,
		failed:   bool,
	}
	for attempt in 0 ..< 20 {
		path := fmt.tprintf("%s/%d.db", directory, attempt)
		together: sync.Barrier
		sync.barrier_init(&together, 2)
		openings := [2]Opening{{path, &together, false}, {path, &together, false}}
		threads: [2]^thread.Thread
		for &opening, i in openings {
			threads[i] = thread.create_and_start_with_poly_data(
				&opening,
				proc(opening: ^Opening) {
					defer free_all(context.temp_allocator)
					sync.barrier_wait(opening.together)
					store, problem := open(opening.path)
					opening.failed = problem != nil
					if store != nil {
						close(store)
					}
				},
				context,
			)
		}
		for opener in threads {
			thread.destroy(opener)
		}
		testing.expect(t, !openings[0].failed && !openings[1].failed)
	}
}

// SQLite refuses the switch to WAL at once while another connection writes, however
// patient this one is. The hold only has to outlast the first try.
@(test)
opening_waits_for_who_writes_the_new_database :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	other, problem := sqlite.open(path, .Read_Write, 0)
	testing.expect_value(t, problem, nil)
	defer sqlite.close(other)
	testing.expect_value(t, sqlite.script(other, "BEGIN IMMEDIATE"), nil)
	release := thread.create_and_start_with_poly_data(other, proc(other: ^sqlite.Db) {
			time.sleep(50 * time.Millisecond)
			sqlite.script(other, "ROLLBACK")
			free_all(context.temp_allocator)
		}, context)
	store: ^Store
	store, problem = open(path)
	testing.expect_value(t, problem, nil)
	thread.destroy(release)
	if store != nil {
		close(store)
	}
}

// Many threads' changes are committed together; one that fails undoes itself alone.
@(test)
a_change_that_fails_undoes_only_itself :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	store, problem := open(database_in(directory))
	testing.expect_value(t, problem, nil)
	defer close(store)

	WRITERS :: 8
	EACH :: 25
	Work :: struct {
		store:  ^Store,
		writer: int,
		seqs:   [EACH]u64,
		wrong:  int,
	}
	works: [WRITERS]Work
	threads: [WRITERS]^thread.Thread
	for &work, i in works {
		work = {
			store  = store,
			writer = i,
		}
		threads[i] = thread.create_and_start_with_poly_data(&work, proc(work: ^Work) {
				defer free_all(context.temp_allocator)
				for &seq, i in work.seqs {
					stored, refused := append_event(
						work.store,
						{topic = "agent/a/done", source = "test"},
					)
					seq = stored.seq
					delete(string(stored.id))
					// Its second row is refused, after its partition and its first.
					scope := fmt.tprintf("%d/%d", work.writer, i)
					twice := []Source_Row{{id = "x"}, {id = "x"}}
					_, problem := replace_sources(work.store, scope, {sources = twice})
					// Read beside the other writers.
					found, unread := events_since(work.store, seq - 1, 1)
					defer wire.destroy(&found)
					if refused != nil || problem == nil || unread != nil || len(found) != 1 {
						work.wrong += 1
					}
				}
			}, context)
	}
	for writer in threads {
		thread.destroy(writer)
	}
	seqs: [dynamic]u64
	defer delete(seqs)
	for &work in works {
		testing.expect_value(t, work.wrong, 0)
		testing.expect(t, slice.is_sorted(work.seqs[:]))
		append(&seqs, ..work.seqs[:])
	}
	slice.sort(seqs[:])
	for seq, i in seqs {
		testing.expect_value(t, seq, u64(i + 1))
	}
	context.allocator = context.temp_allocator
	held, _ := partitions(store, "")
	testing.expect_value(t, len(held), 0)
	found, _ := events_since(store, 0, 1000)
	testing.expect_value(t, len(found), WRITERS * EACH)
}

@(private = "file")
script_job :: proc(db: ^sqlite.Db, sql: ^cstring) -> Problem {
	return sqlite.script(db, sql^)
}

// SQLite may refuse the commit itself, and leaves its transaction open then.
@(test)
a_commit_that_fails_leaves_the_store_usable :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	store, problem := open(database_in(directory))
	testing.expect_value(t, problem, nil)
	defer close(store)
	orphan: cstring = `PRAGMA defer_foreign_keys = ON;
		INSERT INTO transcript_lines (transcript, seq, start, kind, bytes) VALUES (9, 0, 0, '', x'')`
	testing.expect_value(
		t,
		write(store, &orphan, script_job).? or_else "",
		"the transaction did not commit: FOREIGN KEY constraint failed",
	)
	testing.expect_value(t, set_meta(store, "a", "1"), nil)
	context.allocator = context.temp_allocator
	lines, _ := read_all(store, i64, "SELECT seq FROM transcript_lines")
	testing.expect_value(t, len(lines), 0)
}

// SQLite may also end a transaction by itself. What was to be committed with it is
// refused as well, and none of it stored.
@(test)
changes_whose_transaction_is_gone_are_all_refused :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	store, problem := open(database_in(directory))
	testing.expect_value(t, problem, nil)
	defer close(store)

	Change :: struct {
		store:   ^Store,
		sql:     cstring,
		refused: bool,
	}
	changes := [?]Change {
		{sql = "INSERT INTO store_meta VALUES ('before', '1')"},
		{sql = "ROLLBACK"},
		{sql = "INSERT INTO store_meta VALUES ('after', '1')"},
	}
	threads: [len(changes)]^thread.Thread
	// Holds the writer until the three wait, so that they are one batch.
	Gate :: struct {
		entered, opened: sync.Sema,
		store:           ^Store,
	}
	gate := Gate {
		store = store,
	}
	holder := thread.create_and_start_with_poly_data(&gate, proc(gate: ^Gate) {
			write(gate.store, gate, proc(db: ^sqlite.Db, gate: ^Gate) -> Problem {
					sync.sema_post(&gate.entered)
					sync.sema_wait(&gate.opened)
					return nil
				})
		}, context)
	sync.sema_wait(&gate.entered)
	for &change, i in changes {
		change.store = store
		threads[i] = thread.create_and_start_with_poly_data(&change, proc(change: ^Change) {
				defer free_all(context.temp_allocator)
				change.refused = write(change.store, &change.sql, script_job) != nil
			}, context)
		for {
			sync.guard(&store.writer.mutex)
			if len(store.writer.waiting) == i + 1 {
				break
			}
			thread.yield()
		}
	}
	sync.sema_post(&gate.opened)
	thread.destroy(holder)
	for changer in threads {
		thread.destroy(changer)
	}
	for change in changes {
		testing.expect(t, change.refused, string(change.sql))
	}
	context.allocator = context.temp_allocator
	keys, _ := read_all(store, string, "SELECT key FROM store_meta WHERE key != 'store_id'")
	testing.expect_value(t, len(keys), 0)
	testing.expect_value(t, set_meta(store, "a", "1"), nil)
}

// A reader takes an end without bytes for the end of the transcript, so one that was
// replaced while it was read must be gone instead.
@(test)
a_replaced_transcript_is_never_at_its_end :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	store, problem := open(database_in(directory))
	testing.expect_value(t, problem, nil)
	defer close(store)
	Replacing :: struct {
		store: ^Store,
		text:  []byte,
	}
	new := New_Transcript {
		locator = "/s/a.jsonl",
		bytes   = transmute([]byte)string("{}\n{}\n{}\n"),
	}
	replacing := Replacing{store, new.bytes}
	replacer := thread.create_and_start_with_poly_data(&replacing, proc(r: ^Replacing) {
			defer free_all(context.temp_allocator)
			for _ in 0 ..< 300 {
				row, _, _ := put_transcript(
					r.store,
					{locator = "/s/a.jsonl", bytes = r.text},
					.Replace,
				)
				wire.destroy(&row)
			}
		}, context)
	for !thread.is_done(replacer) {
		row, found, _ := transcript(store, new.locator)
		defer wire.destroy(&row)
		if !found {
			continue
		}
		text, there, refused := transcript_bytes(store, row.id, 0, 100)
		defer delete(text)
		testing.expect_value(t, refused, nil)
		testing.expect_value(t, len(text), there ? len(new.bytes) : 0)
	}
	thread.destroy(replacer)

	// The largest position is past the end like any other.
	row, _, _ := transcript(store, new.locator)
	defer wire.destroy(&row)
	text, there, refused := transcript_bytes(store, row.id, max(u64), 1)
	testing.expect(t, len(text) == 0 && there && refused == nil)
}

// A partition's two lists are read as one replacement left them.
@(test)
sources_and_subscriptions_are_read_together :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	store, problem := open(database_in(directory))
	testing.expect_value(t, problem, nil)
	defer close(store)
	replacer := thread.create_and_start_with_poly_data(store, proc(store: ^Store) {
			defer free_all(context.temp_allocator)
			sources := [?]Source_Row{{id = "x"}}
			subscriptions := [?]Subscription_Row{{id = "x"}}
			for i in 0 ..< 1000 {
				size := i % 2
				replace_sources(store, "bus", {sources[:size], subscriptions[:size]})
			}
		}, context)
	for !thread.is_done(replacer) {
		set, refused := sources(store, "bus")
		defer wire.destroy(&set)
		testing.expect_value(t, refused, nil)
		testing.expect_value(t, len(set.sources), len(set.subscriptions))
	}
	thread.destroy(replacer)
}

// Another process may hold the write lock for long: a change is then refused, and
// a later one is not.
@(test)
a_lock_held_elsewhere_refuses_a_change_in_time :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	store, problem := open(path)
	testing.expect_value(t, problem, nil)
	defer close(store)
	// The writer is idle, so its connection may be told to wait for less.
	testing.expect_value(t, sqlite.script(store.writer.db, "PRAGMA busy_timeout = 50"), nil)
	other: ^sqlite.Db
	other, problem = sqlite.open(path, .Read_Write, 0)
	testing.expect_value(t, problem, nil)
	defer sqlite.close(other)
	testing.expect_value(t, sqlite.script(other, "BEGIN IMMEDIATE"), nil)
	testing.expect_value(
		t,
		set_meta(store, "a", "1").? or_else "",
		"the transaction did not commit: database is locked",
	)
	// A read waits for no writer.
	_, found, refused := meta(store, "a")
	testing.expect(t, !found && refused == nil)
	testing.expect_value(t, sqlite.script(other, "ROLLBACK"), nil)
	testing.expect_value(t, set_meta(store, "a", "2"), nil)
}

@(test)
what_the_database_should_not_hold_is_named :: proc(t: ^testing.T) {
	directory := make_directory(t)
	defer os.remove_all(directory)
	path := database_in(directory)
	store, problem := open(path)
	testing.expect_value(t, problem, nil)
	defer close(store)
	raw(
		t,
		path,
		`INSERT INTO partitions (scope, held_since) VALUES ('new', 1), ('good', -1);
		INSERT INTO sources (scope, id, kind, position, spec) VALUES
			('new', 'known', 'timer', 0, ''), ('new', 'x', 'telepathy', 1, '');
		INSERT INTO events (id, ts, topic, source, trust, payload) VALUES ('evt-1', 1, 'a', 'b', 'owner', '{');
		INSERT INTO store_meta (key, value) VALUES ('bytes', x'ff')`,
	)
	context.allocator = context.temp_allocator
	_, problem = sources(store, "new")
	testing.expect_value(
		t,
		problem.? or_else "",
		`column kind holds "telepathy", which is no Source_Kind`,
	)
	_, _, problem = partition(store, "good")
	testing.expect_value(t, problem.? or_else "", "column held_since holds -1, which is below 0")
	_, problem = events_since(store, 0, 10)
	testing.expect_value(
		t,
		problem.? or_else "",
		"column payload holds text that is not JSON (EOF)",
	)
	_, _, problem = meta(store, "bytes")
	testing.expect_value(
		t,
		problem.? or_else "",
		"column CAST(value AS TEXT) holds text that is not UTF-8",
	)
	// What the store itself would not read again is not written.
	testing.expect_value(
		t,
		set_meta(store, "bytes", "\xff").? or_else "",
		"value: the text is not UTF-8",
	)
	_, problem = append_event(store, {topic = "a/+"})
	testing.expect_value(
		t,
		problem.? or_else "",
		"store the event: `+` and `#` are filter wildcards, not topic levels: \"a/+\"",
	)
	testing.expect_value(
		t,
		save_task(store, {id = "x", trigger = "evt-1", attempts = max(u64)}).? or_else "",
		"store the task: attempts: the number is past the largest a database holds",
	)
	_, problem = append_event(store, {topic = "a", reply = events.Topic("")})
	testing.expect(t, problem != nil)
}
