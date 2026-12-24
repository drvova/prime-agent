/*
The things outside a session that publish events: a timer (`timer/<name>`), a
folder watch (`source/<name>/changed`) and a webhook (`source/<name>/received`).

A source knows nothing of a bus or a log. It hands each event to a `Publisher`
and is otherwise its own: one thread, and whatever it listens with. A kind of
source is a value, a `Work`; all that is the same for every kind, how one is
started, stopped and joined, is written once here, over that value.

`schedule.odin` is the one schedule grammar, the timers' and the scheduled jobs'.
*/
package sources

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"

import "pa:events"
import "pa:json"
import "pa:wire"

// Takes a source's events. `publish` is called on the source's thread and must
// not block: it queues the event and returns. The event is the source's and is
// gone after the call, so what is kept is a copy (`wire.clone`). It answers
// false only once it will never take another; the source then ends, or, a
// webhook, answers 503 until it is stopped.
Publisher :: struct {
	publish: proc(data: rawptr, event: events.New_Event) -> bool,
	data:    rawptr,
}

@(private)
CLOSED :: "the runtime no longer accepts events from this source"

Kind :: enum {
	Timer,
	Watch,
	Webhook,
}

// The JSON Schema (draft 2020-12) of each kind's options.
OPTIONS_SCHEMAS := [Kind]string {
	.Timer   = #load("schemas/timer.json", string),
	.Watch   = #load("schemas/watch.json", string),
	.Webhook = #load("schemas/webhook.json", string),
}

// A running source, until `stop`.
Source :: struct {
	// Where a webhook listens, with the port it was given.
	endpoint:  Maybe(net.Endpoint),
	allocator: mem.Allocator,
	work:      Work,
	worker:    ^thread.Thread,
	stopping:  bool,
	// Why the work ended by itself. The worker's until it is joined.
	problem:   string,
}

// What a source does, on `data`.
@(private)
Work :: struct {
	data:    rawptr,
	// Runs on the source's own thread until `is_stopping`, and says why it ended
	// if it was for another reason. It empties `context.temp_allocator` as it
	// goes.
	run:     proc(data: rawptr, source: ^Source) -> (problem: string),
	// Ends any wait of `run`, now or its next, so that it sees it is stopping.
	wake:    proc(data: rawptr),
	// Frees `data` and what it listens with, once `run` has returned.
	release: proc(data: rawptr, allocator: mem.Allocator),
}

/*
Starts a source from its options as a configuration spells them. It listens
before this returns, so that nothing that happens afterwards is missed.
`last_fired_ms` is when a timer of this name last fired, if it has.

A source that cannot start is nil, and `problem`, in `context.temp_allocator`,
says why; it never holds a secret's value. `allocator` must be safe to use from
any thread; what `publisher` points to must outlive the source.
*/
start :: proc(
	kind: Kind,
	name: string,
	options: json.Value,
	publisher: Publisher,
	last_fired_ms: Maybe(u64) = nil,
	allocator := context.allocator,
) -> (
	source: ^Source,
	problem: string,
) {
	context.allocator = allocator
	invalid :: proc(kind: Kind, name, problem: string) -> string {
		return fmt.tprintf("invalid options for %v source %s: %s", kind, events.quoted(name), problem)
	}
	switch kind {
	case .Timer:
		fields: Timer_Options
		schedule: Schedule
		if problem = wire.decode_options(options, &fields); problem == "" {
			schedule, problem = timer_schedule(fields)
		}
		if problem != "" {
			return nil, invalid(kind, name, problem)
		}
		return start_timer(name, schedule, publisher, last_fired_ms)
	case .Watch:
		fields := DEFAULT_WATCH_OPTIONS
		if problem = wire.decode_options(options, &fields); problem != "" {
			return nil, invalid(kind, name, problem)
		}
		return start_watch(name, fields, publisher)
	case .Webhook:
		fields := DEFAULT_WEBHOOK_OPTIONS
		if problem = wire.decode_options(options, &fields); problem != "" {
			return nil, invalid(kind, name, problem)
		}
		return start_webhook(name, fields, publisher)
	}
	unreachable()
}

// Ends a source and frees it, once its thread has ended. `problem`, in
// `context.temp_allocator`, says why it had already ended by itself; a one-shot
// timer that fired has none. It waits for a `publish` under way, so it is never
// called from one.
stop :: proc(source: ^Source) -> (problem: string) {
	sync.atomic_store(&source.stopping, true)
	source.work.wake(source.work.data)
	thread.destroy(source.worker)
	source.work.release(source.work.data, source.allocator)
	problem = strings.clone(source.problem, context.temp_allocator)
	delete(source.problem, source.allocator)
	free(source, source.allocator)
	return problem
}

// Runs `work` on a thread of its own. Without one, the work stays the caller's.
@(private)
launch :: proc(
	work: Work,
	endpoint: Maybe(net.Endpoint) = nil,
) -> (
	source: ^Source,
	problem: string,
) {
	source = new(Source)
	source.allocator = context.allocator
	source.work = work
	source.endpoint = endpoint
	source.worker = thread.create_and_start_with_poly_data(source, proc(source: ^Source) {
			problem := source.work.run(source.work.data, source)
			source.problem = strings.clone(problem, source.allocator)
			runtime.default_temp_allocator_destroy(
				(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
			)
		}, context)
	if source.worker == nil {
		free(source)
		return nil, "no thread could be started for the source"
	}
	return source, ""
}

@(private)
is_stopping :: proc(source: ^Source) -> bool {
	return sync.atomic_load(&source.stopping)
}

// The topic `<root>/<name>` or `<root>/<name>/<leaf>`, in `context.allocator`:
// a source's name is one of its levels.
@(private)
source_topic :: proc(root, name: string, leaf := "") -> (topic: events.Topic, problem: string) {
	if strings.contains(name, "/") {
		return "", fmt.tprintf("a source name is one topic level, without `/`: %s", events.quoted(name))
	}
	text := strings.join(leaf == "" ? {root, name} : {root, name, leaf}, "/")
	if problem = events.topic_problem(text); problem != "" {
		delete(text)
		return "", fmt.tprintf("source name %s: %s", events.quoted(name), problem)
	}
	return events.Topic(text), ""
}
