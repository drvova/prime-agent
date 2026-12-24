package store

import "core:fmt"

import "pa:sqlite"

// The schema as migrations, applied in order: the first brings a database from
// version 0 to 1. A new table or column is a new one at the end, never an edit of
// one that has been applied.
@(private)
MIGRATIONS := [?]cstring {
	#load("schema/1_events.sql", cstring),
	#load("schema/2_transcripts.sql", cstring),
	#load("schema/3_partitions.sql", cstring),
	#load("schema/4_tasks.sql", cstring),
}

// Brings the database to the current schema, or refuses one that a newer build
// has brought further, whose shape this one does not know.
@(private)
migrate :: proc(db: ^sqlite.Db) -> (problem: Problem) {
	for done := false; !done; {
		// The version is read under the write lock, so of two processes that open
		// a new database only one applies a migration.
		sqlite.script(db, "BEGIN IMMEDIATE") or_return
		done, problem = migrate_once(db)
		if problem != nil {
			if sqlite.in_transaction(db) {
				sqlite.script(db, "ROLLBACK")
			}
			return problem
		}
		sqlite.script(db, "COMMIT") or_return
	}
	return nil
}

// Applies the next migration, if one is left.
@(private = "file")
migrate_once :: proc(db: ^sqlite.Db) -> (done: bool, problem: Problem) {
	version, _ := sqlite.first(db, i64, "PRAGMA user_version") or_return
	if version < 0 || version > len(MIGRATIONS) {
		return false, fmt.tprintf(
			"the database is at schema version %d, newer than this build's %d: it was written by a newer Prime Agent",
			version,
			len(MIGRATIONS),
		)
	}
	if version == len(MIGRATIONS) {
		return true, nil
	}
	if problem = sqlite.script(db, MIGRATIONS[version]); problem != nil {
		return false, fmt.tprintf("apply schema migration %d: %s", version + 1, problem)
	}
	return false, sqlite.script(db, fmt.ctprintf("PRAGMA user_version = %d", version + 1))
}
