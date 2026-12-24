package store

import "core:encoding/uuid"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:testing"
import "core:time"

import "pa:events"
import "pa:json"
import "pa:sqlite"
import "pa:wire"

// One call of the store and its arguments, as `testdata/scenarios.json` has them.
Step :: struct {
	call:          Call,
	sql:           string `wire:",optional"`,
	event:         events.New_Event `wire:",optional"`,
	seq:           u64 `wire:",optional"`,
	limit:         i64 `wire:",optional"`,
	in_ms:         u64 `wire:",optional"`,
	locator:       string `wire:",optional"`,
	dir:           string `wire:",optional"`,
	to:            string `wire:",optional"`,
	// A character a byte.
	bytes:         string `wire:",optional"`,
	created_ns:    i64 `wire:",optional"`,
	modified_ns:   i64 `wire:",optional"`,
	source:        Maybe(string),
	if_absent:     bool `wire:",optional"`,
	as_is:         bool `wire:",optional"`,
	id:            json.Value `wire:",optional"`,
	start:         u64 `wire:",optional"`,
	at_least:      i64 `wire:",optional"`,
	key:           string `wire:",optional"`,
	value:         string `wire:",optional"`,
	scope:         string `wire:",optional"`,
	sources:       []Source_Row `wire:",optional"`,
	subscriptions: []Subscription_Row `wire:",optional"`,
	from:          Maybe(string),
	sha256:        string `wire:",optional"`,
	records:       []string `wire:",optional"`,
	task:          Worded_Task `wire:",optional"`,
	session:       string `wire:",optional"`,
}

Call :: enum {
	Query,
	Exec,
	Append_Event,
	Events_Since,
	Events_Before,
	Prune_Events,
	Put_Transcript,
	Append_Transcript,
	Transcript_Bytes,
	Move_Transcript,
	Remove_Transcript,
	Transcript,
	Transcript_By_Id,
	Transcripts_In,
	All_Transcripts,
	Meta,
	Set_Meta,
	Partition,
	Partitions,
	Replace_Sources,
	Sources,
	Put_Value,
	Value,
	Append_Crashes,
	Crashes,
	Save_Task,
	Unfinished_Tasks,
	Task_Saved_At,
}

// A task as the recording has it: its enums as the Rust release's words.
Worded_Task :: struct {
	id:       string,
	session:  string,
	priority: string,
	state:    string,
	trigger:  string,
	prompt:   string,
	trust:    string,
	attempts: u32,
	error:    Maybe(string),
}

word_of :: proc(value: any) -> string {
	return strings.to_lower(reflect.enum_name_from_value_any(value) or_else "")
}

enum_of :: proc($E: typeid, word: string) -> E {
	for value in E {
		if word_of(value) == word {
			return value
		}
	}
	panic("the recording has another word")
}

// The retention the recording was made with.
RECORDED_RETENTION :: time.Minute

// 0 for a reading of the clock made in the last minute, as it was recorded.
clock :: proc(ms: u64) -> u64 {
	now := now_ms()
	return ms <= now && ms + 60_000 >= now ? 0 : ms
}

to_bytes :: proc(text: string) -> []byte {
	out: [dynamic]byte
	for c in text {
		append(&out, byte(c))
	}
	return out[:]
}

from_bytes :: proc(bytes: []byte) -> string {
	b := strings.builder_make()
	for c in bytes {
		strings.write_rune(&b, rune(c))
	}
	return strings.to_string(b)
}

event_answer :: proc(event: events.Event) -> json.Value {
	id := string(event.id)
	parsed, err := uuid.read(strings.trim_prefix(id, "evt-"))
	if err == nil && uuid.version(parsed) == 7 {
		id = "evt"
	}
	head := json.Object {
		{"id", id},
		{"seq", json.from_u64(event.seq)},
		{"ts", json.from_u64(clock(event.ts))},
	}
	members := wire.encode(event.event).(json.Object)
	return json.Object(joined(head, members))
}

joined :: proc(a, b: json.Object) -> []json.Member {
	out: [dynamic]json.Member
	append(&out, ..([]json.Member)(a))
	append(&out, ..([]json.Member)(b))
	return out[:]
}

partition_answer :: proc(row: Partition) -> json.Value {
	row := row
	row.held_since = clock(row.held_since)
	return wire.encode(row)
}

each :: proc(rows: []$T, answer: proc(row: T) -> json.Value) -> json.Value {
	answers := make([]json.Value, len(rows))
	for row, i in rows {
		answers[i] = answer(row)
	}
	return json.Array(answers)
}

// What the store answers to a step. Everything is in `context.allocator`.
take_step :: proc(store: ^Store, step: Step) -> (answer: json.Value, problem: Problem) {
	origin: Maybe(Import)
	if from, imported := step.from.?; imported {
		origin = Import{from, step.sha256}
	}
	switch step.call {
	case .Query:
		db := borrow(store) or_return
		defer give_back(store, db)
		rows := sqlite.all(db, json.Value, step.sql) or_return
		return json.Array(rows), nil
	case .Exec:
		db := sqlite.open(store.path, .Read_Write, LOCK_PATIENCE) or_return
		defer sqlite.close(db)
		return nil, sqlite.script(db, strings.clone_to_cstring(step.sql))
	case .Append_Event:
		stored := append_event(store, step.event) or_return
		return event_answer(stored), nil
	case .Events_Since:
		found := events_since(store, step.seq, int(step.limit)) or_return
		return each(found, event_answer), nil
	case .Events_Before:
		found := events_before(store, step.seq, int(step.limit)) or_return
		return each(found, event_answer), nil
	case .Prune_Events:
		pruned := prune_events(store, now_ms() + step.in_ms) or_return
		return i64(pruned), nil
	case .Put_Transcript:
		new := New_Transcript {
			step.locator,
			step.dir,
			to_bytes(step.bytes),
			step.created_ns,
			step.modified_ns,
			step.source,
		}
		mode: Put_Mode = step.if_absent ? .If_Absent : .Replace
		row, stored := put_transcript(store, new, mode) or_return
		return stored ? wire.encode(row) : nil, nil
	case .Append_Transcript:
		mode: Append_Mode = step.as_is ? .As_Is : .New_Line
		row, found := append_transcript(
			store,
			step.locator,
			to_bytes(step.bytes),
			mode,
			step.modified_ns,
		) or_return
		return found ? wire.encode(row) : nil, nil
	case .Transcript_Bytes:
		text, found := transcript_bytes(
			store,
			step.id.(i64),
			step.start,
			int(step.at_least),
		) or_return
		return found ? from_bytes(text) : nil, nil
	case .Move_Transcript:
		row, outcome := move_transcript(store, step.locator, step.to, step.dir) or_return
		return outcome == .Moved ? wire.encode(row) : wire.encode(outcome), nil
	case .Remove_Transcript:
		return remove_transcript(store, step.locator)
	case .Transcript:
		row, found := transcript(store, step.locator) or_return
		return found ? wire.encode(row) : nil, nil
	case .Transcript_By_Id:
		row, found := transcript_by_id(store, step.id.(i64)) or_return
		return found ? wire.encode(row) : nil, nil
	case .Transcripts_In:
		rows := transcripts_in(store, step.dir) or_return
		return wire.encode(rows), nil
	case .All_Transcripts:
		rows := all_transcripts(store) or_return
		return wire.encode(rows), nil
	case .Meta:
		text, found := meta(store, step.key) or_return
		return found ? text : nil, nil
	case .Set_Meta:
		return nil, set_meta(store, step.key, step.value)
	case .Partition:
		row, held := partition(store, step.scope) or_return
		return held ? partition_answer(row) : nil, nil
	case .Partitions:
		rows := partitions(store, step.scope) or_return
		return each(rows, partition_answer), nil
	case .Replace_Sources:
		set := Source_Set{step.sources, step.subscriptions}
		return replace_sources(store, step.scope, set, origin)
	case .Sources:
		set := sources(store, step.scope) or_return
		return wire.encode(set), nil
	case .Put_Value:
		return put_value(store, step.scope, step.key, step.value, origin)
	case .Value:
		text, found := value(store, step.scope, step.key) or_return
		return found ? text : nil, nil
	case .Append_Crashes:
		return append_crashes(store, step.scope, step.records, origin)
	case .Crashes:
		rows := crashes(store, step.scope) or_return
		return each(rows, proc(row: Crash_Row) -> json.Value {
				row := row
				row.stored_at = clock(row.stored_at)
				return wire.encode(row)
			}), nil
	case .Save_Task:
		return nil, save_task(
			store,
			{
				id = step.task.id,
				session = step.task.session,
				priority = enum_of(events.Priority, step.task.priority),
				state = enum_of(events.Task_State, step.task.state),
				trigger = events.Event_Id(step.task.trigger),
				prompt = step.task.prompt,
				trust = enum_of(events.Trust, step.task.trust),
				attempts = step.task.attempts,
				error = step.task.error,
			},
		)
	case .Unfinished_Tasks:
		tasks := unfinished_tasks(store, step.session) or_return
		return each(tasks, proc(task: events.Task) -> json.Value {
				return wire.encode(
					Worded_Task {
						task.id,
						task.session,
						word_of(task.priority),
						word_of(task.state),
						string(task.trigger),
						task.prompt,
						word_of(task.trust),
						task.attempts,
						task.error,
					},
				)
			}), nil
	case .Task_Saved_At:
		ms, found := task_saved_at(store, step.id.(string)) or_return
		return found ? json.from_u64(clock(ms)) : nil, nil
	}
	unreachable()
}

// `value` without the members that are null, which the wire may leave out.
without_nulls :: proc(value: json.Value) -> json.Value {
	#partial switch v in value {
	case json.Array:
		items := make([]json.Value, len(v))
		for item, i in v {
			items[i] = without_nulls(item)
		}
		return json.Array(items)
	case json.Object:
		members: [dynamic]json.Member
		for member in v {
			if member.value != nil {
				append(&members, json.Member{member.key, without_nulls(member.value)})
			}
		}
		return json.Object(members[:])
	}
	return value
}

// A directory of its own for a test's database.
make_directory :: proc(t: ^testing.T) -> string {
	directory, err := os.make_directory_temp("", "pa-store-*", context.temp_allocator)
	testing.expect_value(t, err, nil)
	return directory
}

database_in :: proc(directory: string) -> string {
	return strings.concatenate({directory, "/agent.db"}, context.temp_allocator)
}

// The Rust release's answers, recorded by running it (`odin/README.md`).
@(test)
the_store_answers_as_recorded :: proc(t: ^testing.T) {
	scenarios, golden: json.Value
	{
		context.allocator = context.temp_allocator
		err: json.Error
		scenarios, err = json.parse(#load("testdata/scenarios.json", string))
		testing.expect_value(t, err, nil)
		golden, err = json.parse(#load("testdata/golden.json", string))
		testing.expect_value(t, err, nil)
	}
	for scenario in scenarios.(json.Object) {
		directory := make_directory(t)
		defer os.remove_all(directory)
		store, problem := open(database_in(directory), RECORDED_RETENTION)
		if !testing.expect_value(t, problem, nil) {
			return
		}
		defer close(store)
		context.allocator = context.temp_allocator
		answers := json.get(golden, scenario.key).(json.Array)
		steps := scenario.value.(json.Array)
		testing.expect_value(t, len(answers), len(steps))
		for document, i in steps {
			step: Step
			testing.expectf(t, wire.decode(document, &step), "%s: step %d", scenario.key, i)
			answer, refused := take_step(store, step)
			if text, is_refused := refused.?; is_refused {
				answer = json.Object{{"error", text}}
			}
			expected := answers[i]
			if text, is_refused := json.get(expected, "error").(string); is_refused {
				// rusqlite says the same twice, the second time as a code.
				before, _, _ := strings.partition(text, ": Error code")
				expected = json.Object{{"error", before}}
			}
			testing.expectf(
				t,
				json.equal(without_nulls(answer), without_nulls(expected)),
				"%s: step %d, %v: %s, not %s",
				scenario.key,
				i,
				step.call,
				json.to_string(answer),
				json.to_string(expected),
			)
		}
	}
}
