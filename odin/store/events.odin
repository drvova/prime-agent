package store

import "core:crypto"
import "core:encoding/uuid"
import "core:fmt"
import "core:strings"
import "core:time"

import "pa:events"
import "pa:sqlite"

// Stores an event, giving it its id, sequence number and time. The stored event
// has `event`'s own memory, and an id in `context.allocator`.
append_event :: proc(
	store: ^Store,
	event: events.New_Event,
) -> (
	stored: events.Event,
	problem: Problem,
) {
	reply := event.reply.? or_else event.topic
	for topic in ([2]events.Topic{event.topic, reply}) {
		if refused := events.topic_problem(string(topic)); refused != "" {
			return {}, fmt.tprintf("store the event: %s", refused)
		}
	}
	Row :: struct {
		using stored: events.Event,
		expires_at:   Maybe(u64),
	}
	row := Row {
		stored = {event = event},
	}
	if keep, expires := store.retention.?; expires {
		row.expires_at = u64(time.duration_milliseconds(keep))
	}
	context.random_generator = crypto.random_generator()
	text := uuid.to_string(uuid.generate_v7(), context.temp_allocator)
	row.id = events.Event_Id(strings.concatenate({"evt-", text}, context.temp_allocator))
	problem = write(store, &row, proc(db: ^sqlite.Db, row: ^Row) -> (problem: Problem) {
			row.ts = now_ms()
			if keep, expires := row.expires_at.?; expires {
				row.expires_at = row.ts + keep
			}
			row.seq, _, problem = sqlite.first(
				db,
				u64,
				`INSERT INTO events (id, ts, topic, source, session, trust, cause, reply, payload, expires_at)
				VALUES (:id, :ts, :topic, :source, :session, :trust, :cause, :reply, :payload, :expires_at)
				RETURNING seq`,
				row^,
			)
			return problem
		})
	if problem != nil {
		return {}, fmt.tprintf("store the event: %s", problem)
	}
	row.id = events.Event_Id(strings.clone(string(row.id)))
	return row.stored, nil
}

@(private = "file")
EVENT :: "SELECT id, seq, ts, topic, source, session, payload, trust, cause, reply FROM events "

// At most `limit` stored events after `seq`, oldest first.
events_since :: proc(
	store: ^Store,
	seq: u64,
	limit: int,
) -> (
	found: []events.Event,
	problem: Problem,
) {
	return read_events(store, EVENT + "WHERE seq > :seq ORDER BY seq LIMIT :limit", seq, limit)
}

// At most `limit` stored events before `seq`, newest first: from `max(u64)`, the
// last ones.
events_before :: proc(
	store: ^Store,
	seq: u64,
	limit: int,
) -> (
	found: []events.Event,
	problem: Problem,
) {
	return read_events(store, EVENT + "WHERE seq < :seq ORDER BY seq DESC LIMIT :limit", seq, limit)
}

@(private = "file")
read_events :: proc(
	store: ^Store,
	sql: string,
	seq: u64,
	limit: int,
) -> (
	found: []events.Event,
	problem: Problem,
) {
	// A number past SQLite's is past every stored one. A negative limit would be
	// none.
	from := struct {
		seq:   u64,
		limit: int,
	}{min(seq, u64(max(i64))), max(limit, 0)}
	return read_all(store, events.Event, sql, from)
}

// Deletes the events whose retention ended by `now_ms`; how many there were.
prune_events :: proc(store: ^Store, now_ms: u64) -> (pruned: int, problem: Problem) {
	Prune :: struct {
		now:    u64,
		pruned: int,
	}
	prune := Prune {
		now = now_ms,
	}
	problem = write(store, &prune, proc(db: ^sqlite.Db, prune: ^Prune) -> (problem: Problem) {
			prune.pruned, problem = sqlite.run(
				db,
				"DELETE FROM events WHERE expires_at <= :now",
				prune^,
			)
			return problem
		})
	return prune.pruned, problem
}
