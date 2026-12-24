package store

import "pa:sqlite"
import "pa:wire"

/*
The agent's state that is neither an event nor a transcript: sources and
subscriptions, values by key, and crash records, each in a partition.

A partition is named by a scope that the caller chooses, one for each file it
replaces. The store holds it from its first write on, and then its rows are the
truth. An import, a write that names the file it comes from, is stored only while
the partition is not held, so that a second one, or one that races a write,
changes nothing. Each write is whole: a partition is never half written.
*/
Partition :: struct {
	scope:         string,
	// The file it was imported from, if it was, and the SHA-256 of its bytes in
	// hexadecimal.
	imported_from: Maybe(string),
	source_sha256: Maybe(string),
	// Unix milliseconds of its first write.
	held_since:    u64,
}

// The file an import comes from, and the SHA-256 of its bytes in hexadecimal.
Import :: struct {
	from:   string,
	sha256: string,
}

// Stored as its name, in a column that takes any. A build that does not know a kind
// refuses only the partition that holds it.
Source_Kind :: enum {
	// A schedule or a heartbeat.
	Timer,
	// A named source that sessions publish to.
	Bus,
	Watch,
	Webhook,
}

Source_Row :: struct {
	// Unique in the partition, as a subscription's is.
	id:    string,
	kind:  Source_Kind,
	// What the source is, as the caller writes it.
	spec:  string,
	// Its work in flight, if it has some: a timer's claimed run.
	claim: Maybe(string),
}

Subscription_Row :: struct {
	id:     string,
	// The source it listens to: an id of the partition, or a name the caller
	// resolves.
	source: string,
	spec:   string,
}

// A partition's sources and subscriptions, each in its stored order.
Source_Set :: struct {
	sources:       []Source_Row,
	subscriptions: []Subscription_Row,
}

Crash_Row :: struct {
	// Increases with every record, across partitions.
	seq:       i64,
	// Unix milliseconds.
	stored_at: u64,
	record:    string,
}

@(private = "file")
PARTITION :: "SELECT scope, imported_from, source_sha256, held_since FROM partitions "

@(private = "file")
Key :: struct {
	scope: string,
	key:   string,
}

// The partition `scope`, if the store holds it.
partition :: proc(store: ^Store, scope: string) -> (row: Partition, held: bool, problem: Problem) {
	return read_first(store, Partition, PARTITION + "WHERE scope = :scope", Key{scope = scope})
}

// Every held partition whose scope starts with `prefix`, by scope.
partitions :: proc(store: ^Store, prefix: string) -> (rows: []Partition, problem: Problem) {
	return read_all(
		store,
		Partition,
		PARTITION + "WHERE substr(scope, 1, length(:prefix)) = :prefix ORDER BY scope",
		struct {
			prefix: string,
		}{prefix},
	)
}

// What a write brings to its partition, and whether it was stored.
@(private = "file")
Change :: struct($T: typeid) {
	scope:  string,
	origin: Maybe(Import),
	now:    u64,
	stored: bool,
	what:   T,
}

// Records the change's partition as held; `stored` is whether the change goes on.
@(private = "file")
hold :: proc(db: ^sqlite.Db, change: ^Change($T)) -> (problem: Problem) {
	change.now = now_ms()
	origin, imported := change.origin.?
	inserted := sqlite.run(
		db,
		`INSERT INTO partitions (scope, imported_from, source_sha256, held_since)
		VALUES (:scope, :from, :sha256, :now) ON CONFLICT (scope) DO NOTHING`,
		struct {
			scope:  string,
			from:   Maybe(string),
			sha256: Maybe(string),
			now:    u64,
		} {
			change.scope,
			imported ? origin.from : nil,
			imported ? origin.sha256 : nil,
			change.now,
		},
	) or_return
	change.stored = !imported || inserted == 1
	return nil
}

// The sources and subscriptions of a partition, none when it is not held.
sources :: proc(store: ^Store, scope: string) -> (set: Source_Set, problem: Problem) {
	db := borrow(store) or_return
	defer give_back(store, db)
	// Both are read as they were at one moment.
	sqlite.script(db, "BEGIN") or_return
	defer sqlite.script(db, "COMMIT")
	key := Key {
		scope = scope,
	}
	set.sources = sqlite.all(
		db,
		Source_Row,
		"SELECT id, kind, spec, claim FROM sources WHERE scope = :scope ORDER BY position",
		key,
	) or_return
	set.subscriptions, problem = sqlite.all(
		db,
		Subscription_Row,
		"SELECT id, source, spec FROM subscriptions WHERE scope = :scope ORDER BY position",
		key,
	)
	if problem != nil {
		wire.destroy(&set)
	}
	return set, problem
}

// Puts `set` in place of a partition's sources and subscriptions. `stored` is
// whether it was: an import of a held partition is not.
replace_sources :: proc(
	store: ^Store,
	scope: string,
	set: Source_Set,
	origin: Maybe(Import) = nil,
) -> (
	stored: bool,
	problem: Problem,
) {
	change := Change(Source_Set) {
		scope  = scope,
		origin = origin,
		what   = set,
	}
	problem = write(
		store,
		&change,
		proc(db: ^sqlite.Db, change: ^Change(Source_Set)) -> (problem: Problem) {
			hold(db, change) or_return
			if !change.stored {
				return nil
			}
			sqlite.run(db, "DELETE FROM sources WHERE scope = :scope", change^) or_return
			sqlite.run(db, "DELETE FROM subscriptions WHERE scope = :scope", change^) or_return
			for source, position in change.what.sources {
				sqlite.run(
					db,
					`INSERT INTO sources (scope, id, kind, position, spec, claim)
					VALUES (:scope, :id, :kind, :position, :spec, :claim)`,
					struct {
						scope:     string,
						position:  int,
						using row: Source_Row,
					}{change.scope, position, source},
				) or_return
			}
			for subscription, position in change.what.subscriptions {
				sqlite.run(
					db,
					`INSERT INTO subscriptions (scope, id, source, position, spec)
					VALUES (:scope, :id, :source, :position, :spec)`,
					struct {
						scope:     string,
						position:  int,
						using row: Subscription_Row,
					}{change.scope, position, subscription},
				) or_return
			}
			return nil
		},
	)
	return change.stored && problem == nil, problem
}

// The value at `key` in a partition.
value :: proc(store: ^Store, scope, key: string) -> (text: string, found: bool, problem: Problem) {
	return read_first(
		store,
		string,
		"SELECT value FROM kv WHERE scope = :scope AND key = :key",
		Key{scope, key},
	)
}

// Sets the value at `key` in a partition. `stored` is as for `replace_sources`.
put_value :: proc(
	store: ^Store,
	scope, key, text: string,
	origin: Maybe(Import) = nil,
) -> (
	stored: bool,
	problem: Problem,
) {
	Entry :: struct {
		key:   string,
		value: string,
	}
	change := Change(Entry) {
		scope  = scope,
		origin = origin,
		what   = {key, text},
	}
	problem = write(store, &change, proc(db: ^sqlite.Db, change: ^Change(Entry)) -> (problem: Problem) {
			hold(db, change) or_return
			if !change.stored {
				return nil
			}
			_, problem = sqlite.run(
				db,
				`INSERT INTO kv (scope, key, value, updated) VALUES (:scope, :key, :value, :now)
				ON CONFLICT (scope, key) DO UPDATE SET value = excluded.value, updated = excluded.updated`,
				struct {
					scope:       string,
					now:         u64,
					using entry: Entry,
				}{change.scope, change.now, change.what},
			)
			return problem
		})
	return change.stored && problem == nil, problem
}

// A partition's crash records, oldest first.
crashes :: proc(store: ^Store, scope: string) -> (rows: []Crash_Row, problem: Problem) {
	return read_all(
		store,
		Crash_Row,
		"SELECT seq, stored_at, record FROM crashes WHERE scope = :scope ORDER BY seq",
		Key{scope = scope},
	)
}

// Adds records to a partition's, in order. `stored` is as for `replace_sources`.
append_crashes :: proc(
	store: ^Store,
	scope: string,
	records: []string,
	origin: Maybe(Import) = nil,
) -> (
	stored: bool,
	problem: Problem,
) {
	change := Change([]string) {
		scope  = scope,
		origin = origin,
		what   = records,
	}
	problem = write(
		store,
		&change,
		proc(db: ^sqlite.Db, change: ^Change([]string)) -> (problem: Problem) {
			hold(db, change) or_return
			if !change.stored {
				return nil
			}
			for record in change.what {
				sqlite.run(
					db,
					"INSERT INTO crashes (scope, stored_at, record) VALUES (:scope, :now, :record)",
					struct {
						scope:  string,
						now:    u64,
						record: string,
					}{change.scope, change.now, record},
				) or_return
			}
			return nil
		},
	)
	return change.stored && problem == nil, problem
}
