package store

import "core:bytes"
import "core:fmt"

import "pa:json"
import "pa:sqlite"
import "pa:wire"

/*
A transcript: the exact bytes of a JSONL session file, stored as its lines, each
with its newline and where it starts. Whatever the bytes hold, a torn last write or
text that is not UTF-8, comes back unchanged, and a read at any position goes
straight to the line that holds it.

It is found by its locator, the path the rest of the system names the session by,
which the caller passes canonical. Its id is its identity: an append keeps it, a
replacement has a new one, and none is used twice. So an id and a length name the
bytes exactly.
*/
Transcript :: struct {
	id:          i64,
	locator:     string,
	// The directory that lists it.
	dir:         string,
	// The id its first line names, when that is a session's header.
	session:     Maybe(string),
	// In bytes.
	len:         u64,
	// An unterminated last one counts.
	lines:       u64,
	// How often it has changed since it was stored.
	version:     u64,
	// Unix nanoseconds, as the time of its last change is.
	created_ns:  i64,
	modified_ns: i64,
	// The file it was imported from, if it was.
	source:      Maybe(string),
}

// A transcript to store whole.
New_Transcript :: struct {
	locator:     string,
	dir:         string,
	bytes:       []byte,
	created_ns:  i64,
	modified_ns: i64,
	source:      Maybe(string),
}

// What `put_transcript` does with one that is there already.
Put_Mode :: enum {
	Replace,
	// Keeps it and stores nothing: an import that another got to first.
	If_Absent,
}

// How an append treats a last line that has no newline.
Append_Mode :: enum {
	// Ends it first, so that a torn write never runs into the next line.
	New_Line,
	// Goes on with it.
	As_Is,
}

Move_Outcome :: enum {
	Moved,
	// Nothing is stored where it should come from.
	Missing,
	// One is stored where it should go; nothing moved.
	Occupied,
}

@(private = "file")
COLUMNS :: "id, locator, dir, session, len, lines, version, created_ns, modified_ns, source"

@(private = "file")
BY_LOCATOR :: "SELECT " + COLUMNS + " FROM transcripts WHERE locator = :locator"

@(private = "file")
Locator :: struct {
	locator: string,
}

// The members of a line that are stored beside it.
@(private = "file")
Index :: struct {
	kind:      Maybe(string),
	entry_id:  Maybe(string),
	parent_id: Maybe(string),
}

// What a line names, in `context.temp_allocator`; nothing when it is unterminated,
// is no JSON object, or gives one of the three as something else than text.
@(private = "file")
index_of :: proc(line: []byte) -> (index: Index) {
	if len(line) == 0 || line[len(line) - 1] != '\n' {
		return {}
	}
	context.allocator = context.temp_allocator
	members := [?]json.Text_Member{{key = "type"}, {key = "id"}, {key = "parentId"}}
	if !json.read_texts(string(line[:len(line) - 1]), members[:]) {
		return {}
	}
	return {members[0].text, members[1].text, members[2].text}
}

// The session a transcript's first line names, when it is a header.
@(private = "file")
session_of :: proc(line: []byte) -> Maybe(string) {
	index := index_of(line)
	return index.kind == "session" ? index.entry_id : nil
}

// Takes the first line, with its newline if it has one, off `rest`.
@(private = "file")
take_line :: proc(rest: ^[]byte) -> (line: []byte) {
	end := bytes.index_byte(rest^, '\n')
	size := end < 0 ? len(rest) : end + 1
	line, rest^ = rest[:size], rest[size:]
	return line
}

// How many lines `take_line` finds in `text`.
@(private = "file")
count_lines :: proc(text: []byte) -> int {
	unterminated := len(text) > 0 && text[len(text) - 1] != '\n'
	return bytes.count(text, {'\n'}) + int(unterminated)
}

// Stores `text` as the lines of a transcript from line `seq` and byte `start` on.
@(private = "file")
insert_lines :: proc(
	db: ^sqlite.Db,
	id: i64,
	seq, start: int,
	text: []byte,
) -> (
	problem: Problem,
) {
	seq, start, rest := seq, start, text
	for len(rest) > 0 {
		line := take_line(&rest)
		sqlite.run(
			db,
			`INSERT INTO transcript_lines (transcript, seq, start, kind, entry_id, parent_id, bytes)
			VALUES (:id, :seq, :start, :kind, :entry_id, :parent_id, :bytes)`,
			struct {
				id:          i64,
				seq, start:  int,
				bytes:       []byte,
				using index: Index,
			}{id, seq, start, line, index_of(line)},
		) or_return
		seq += 1
		start += len(line)
	}
	return nil
}

// The store's own identity: a random number made with the database, so that ids
// from two databases are never taken for the same.
store_id :: proc(store: ^Store) -> (id: u64, problem: Problem) {
	id, _, problem = read_first(store, u64, "SELECT value FROM store_meta WHERE key = 'store_id'")
	return id, problem
}

// A fact the store keeps about itself, such as that an import is done.
meta :: proc(store: ^Store, key: string) -> (text: string, found: bool, problem: Problem) {
	return read_first(
		store,
		string,
		"SELECT CAST(value AS TEXT) FROM store_meta WHERE key = :key",
		struct {
			key: string,
		}{key},
	)
}

set_meta :: proc(store: ^Store, key, value: string) -> (problem: Problem) {
	Fact :: struct {
		key:   string,
		value: string,
	}
	fact := Fact{key, value}
	return write(store, &fact, proc(db: ^sqlite.Db, fact: ^Fact) -> (problem: Problem) {
		_, problem = sqlite.run(
			db,
			`INSERT INTO store_meta (key, value) VALUES (:key, :value)
			ON CONFLICT (key) DO UPDATE SET value = excluded.value`,
			fact^,
		)
		return problem
	})
}

// The transcript at `locator`.
transcript :: proc(
	store: ^Store,
	locator: string,
) -> (
	row: Transcript,
	found: bool,
	problem: Problem,
) {
	return read_first(store, Transcript, BY_LOCATOR, Locator{locator})
}

// The transcript with identity `id`, while it has it.
transcript_by_id :: proc(
	store: ^Store,
	id: i64,
) -> (
	row: Transcript,
	found: bool,
	problem: Problem,
) {
	return read_first(
		store,
		Transcript,
		"SELECT " + COLUMNS + " FROM transcripts WHERE id = :id",
		struct {
			id: i64,
		}{id},
	)
}

// The transcripts that `dir` lists, by locator.
transcripts_in :: proc(store: ^Store, dir: string) -> (rows: []Transcript, problem: Problem) {
	return read_all(
		store,
		Transcript,
		"SELECT " + COLUMNS + " FROM transcripts WHERE dir = :dir ORDER BY locator",
		struct {
			dir: string,
		}{dir},
	)
}

// Every transcript, by locator.
all_transcripts :: proc(store: ^Store) -> (rows: []Transcript, problem: Problem) {
	return read_all(store, Transcript, "SELECT " + COLUMNS + " FROM transcripts ORDER BY locator")
}

// A transcript's bytes from position `from` on, to the end of the line that
// brings them to `at_least`, or of the transcript: none at or past its end.
// `found` is false once nothing has identity `id`.
transcript_bytes :: proc(
	store: ^Store,
	id: i64,
	from: u64,
	at_least: int,
) -> (
	text: []byte,
	found: bool,
	problem: Problem,
) {
	db := borrow(store) or_return
	defer give_back(store, db)
	Position :: struct {
		id:   i64,
		from: u64,
	}
	position := Position{id, min(from, u64(max(i64)))}
	rows := sqlite.query(
		db,
		`SELECT start, bytes FROM transcript_lines WHERE transcript = :id AND start >= COALESCE(
			(SELECT MAX(start) FROM transcript_lines WHERE transcript = :id AND start <= :from), 0)
		ORDER BY start`,
		position,
	)
	read: [dynamic]byte
	line: struct {
		start: u64,
		bytes: []byte,
	}
	for sqlite.next(&rows, &line) {
		if line.start + u64(len(line.bytes)) <= from {
			// The last line, which ends where the reading starts or before.
			continue
		}
		skipped := from - min(from, line.start)
		append(&read, ..line.bytes[skipped:])
		if len(read) >= at_least {
			break
		}
	}
	sqlite.finish(&rows)
	if rows.problem != nil {
		delete(read)
		return nil, false, rows.problem
	}
	if len(read) > 0 {
		return read[:], true, nil
	}
	// Asked after the lines were read: a transcript replaced in between is gone,
	// not at its end.
	_, found = sqlite.first(
		db,
		i64,
		"SELECT id FROM transcripts WHERE id = :id",
		position,
	) or_return
	return nil, found, nil
}

// Stores a whole transcript at its locator. `stored` is false when one was there
// and `mode` kept it.
put_transcript :: proc(
	store: ^Store,
	transcript: New_Transcript,
	mode: Put_Mode,
) -> (
	row: Transcript,
	stored: bool,
	problem: Problem,
) {
	Put :: struct {
		using transcript: New_Transcript,
		mode:             Put_Mode,
		session:          Maybe(string),
		len:              int,
		lines:            int,
		row:              Transcript,
		stored:           bool,
	}
	rest := transcript.bytes
	put := Put {
		transcript = transcript,
		mode       = mode,
		session    = session_of(take_line(&rest)),
		len        = len(transcript.bytes),
		lines      = count_lines(transcript.bytes),
	}
	problem = write(store, &put, proc(db: ^sqlite.Db, put: ^Put) -> (problem: Problem) {
			switch put.mode {
			case .Replace:
				sqlite.run(db, "DELETE FROM transcripts WHERE locator = :locator", put^) or_return
			case .If_Absent:
				_, held := sqlite.first(
					db,
					i64,
					"SELECT id FROM transcripts WHERE locator = :locator",
					put^,
				) or_return
				if held {
					return nil
				}
			}
			put.row, put.stored = sqlite.first(
				db,
				Transcript,
				`INSERT INTO transcripts (locator, dir, session, len, lines, version, created_ns, modified_ns, source)
				VALUES (:locator, :dir, :session, :len, :lines, 0, :created_ns, :modified_ns, :source)
				RETURNING ` +
				COLUMNS,
				put^,
			) or_return
			return insert_lines(db, put.row.id, 0, 0, put.bytes)
		})
	if problem != nil {
		wire.destroy(&put.row)
		return {}, false, fmt.tprintf("store transcript %s: %s", transcript.locator, problem)
	}
	return put.row, put.stored, nil
}

// Adds bytes to the transcript at `locator`; its row afterwards. Adding none changes
// nothing.
append_transcript :: proc(
	store: ^Store,
	locator: string,
	text: []byte,
	mode: Append_Mode,
	modified_ns: i64,
) -> (
	row: Transcript,
	found: bool,
	problem: Problem,
) {
	Append :: struct {
		locator:     string,
		text:        []byte,
		mode:        Append_Mode,
		modified_ns: i64,
		row:         Transcript,
		found:       bool,
	}
	added := Append {
		locator     = locator,
		text        = text,
		mode        = mode,
		modified_ns = modified_ns,
	}
	problem = write(store, &added, proc(db: ^sqlite.Db, added: ^Append) -> (problem: Problem) {
			row: Transcript
			row, added.found = sqlite.first(
				db,
				Transcript,
				BY_LOCATOR,
				added^,
				context.temp_allocator,
			) or_return
			if added.found && len(added.text) > 0 {
				append_lines(db, &row, added.text, added.mode) or_return
				row.version += 1
				row.modified_ns = added.modified_ns
				sqlite.run(
					db,
					`UPDATE transcripts SET session = :session, len = :len, lines = :lines,
						version = :version, modified_ns = :modified_ns WHERE id = :id`,
					row,
				) or_return
			}
			added.row = wire.clone(row)
			return nil
		})
	if problem != nil {
		wire.destroy(&added.row)
		return {}, false, problem
	}
	return added.row, added.found, nil
}

// Stores `text` after the lines of `row`, and brings its `len`, `lines` and
// `session` up to date.
@(private = "file")
append_lines :: proc(
	db: ^sqlite.Db,
	row: ^Transcript,
	text: []byte,
	mode: Append_Mode,
) -> (
	problem: Problem,
) {
	rest := text
	torn, is_torn := sqlite.first(
		db,
		[]byte,
		`SELECT bytes FROM transcript_lines
		WHERE transcript = :id AND seq = :lines - 1 AND substr(bytes, -1) != x'0A'`,
		row^,
		context.temp_allocator,
	) or_return
	if is_torn {
		ending := mode == .New_Line ? []byte{'\n'} : take_line(&rest)
		line := bytes.concatenate({torn, ending}, context.temp_allocator)
		sqlite.run(
			db,
			`UPDATE transcript_lines SET bytes = :bytes, kind = :kind, entry_id = :entry_id,
				parent_id = :parent_id WHERE transcript = :id AND seq = :lines - 1`,
			struct {
				id:          i64,
				lines:       u64,
				bytes:       []byte,
				using index: Index,
			}{row.id, row.lines, line, index_of(line)},
		) or_return
		row.len += u64(len(ending))
		if row.lines == 1 {
			row.session = session_of(line)
		}
	}
	if row.lines == 0 {
		first := rest
		row.session = session_of(take_line(&first))
	}
	insert_lines(db, row.id, int(row.lines), int(row.len), rest) or_return
	row.len += u64(len(rest))
	row.lines += u64(count_lines(rest))
	return nil
}

// Moves the transcript at `from` to `to`, which `to_dir` lists. It keeps its bytes,
// its times and its id. `row` is it afterwards, when it moved.
move_transcript :: proc(
	store: ^Store,
	from, to, to_dir: string,
) -> (
	row: Transcript,
	outcome: Move_Outcome,
	problem: Problem,
) {
	Move :: struct {
		from, to, to_dir: string,
		row:              Transcript,
		outcome:          Move_Outcome,
	}
	move := Move {
		from   = from,
		to     = to,
		to_dir = to_dir,
	}
	problem = write(store, &move, proc(db: ^sqlite.Db, move: ^Move) -> (problem: Problem) {
			_, occupied := sqlite.first(
				db,
				i64,
				"SELECT id FROM transcripts WHERE locator = :to",
				move^,
			) or_return
			if occupied {
				move.outcome = .Occupied
				return nil
			}
			moved: bool
			move.row, moved = sqlite.first(
				db,
				Transcript,
				`UPDATE transcripts SET locator = :to, dir = :to_dir, version = version + 1
				WHERE locator = :from RETURNING ` +
				COLUMNS,
				move^,
			) or_return
			move.outcome = moved ? .Moved : .Missing
			return nil
		})
	if problem != nil {
		wire.destroy(&move.row)
	}
	return move.row, move.outcome, problem
}

// Deletes the transcript at `locator`; whether there was one.
remove_transcript :: proc(store: ^Store, locator: string) -> (removed: bool, problem: Problem) {
	Remove :: struct {
		locator: string,
		count:   int,
	}
	remove := Remove {
		locator = locator,
	}
	problem = write(store, &remove, proc(db: ^sqlite.Db, remove: ^Remove) -> (problem: Problem) {
			remove.count, problem = sqlite.run(
				db,
				"DELETE FROM transcripts WHERE locator = :locator",
				remove^,
			)
			return problem
		})
	return remove.count > 0 && problem == nil, problem
}
