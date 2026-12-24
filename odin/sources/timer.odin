package sources

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"

import "pa:events"
import "pa:json"
import "pa:wire"

/*
Fires `timer/<name>` on a schedule, trusted as the owner's, with the payload
`{"scheduledFor": <unix ms>, "firedAt": <unix ms>}`.

A timer resumes from when it last fired. Fires missed while it was stopped, or
while the machine slept, are made up for by one, at once, `scheduledFor` the
latest of them; the next is counted from when that one fired. A timer that has
never fired waits a whole interval, or for its next cron match; a one-shot whose
time has passed fires at once. A one-shot never fires again.
*/
Timer_Options :: struct {
	// Exactly one of these three.
	every: Maybe(string),
	cron:  Maybe(string),
	at:    Maybe(string),
	// Only `UTC`.
	tz:    Maybe(string),
}

// What a timer reads the time from: Unix milliseconds.
Clock :: struct {
	now_ms: proc(data: rawptr) -> u64,
	data:   rawptr,
}

SYSTEM_CLOCK :: Clock {
	now_ms = proc(_: rawptr) -> u64 {
		return u64(max(0, time.to_unix_nanoseconds(time.now()) / 1_000_000))
	},
}

@(private = "file")
SHORTEST_INTERVAL :: time.Second

// The longest a timer sleeps before it reads the clock again, so that a clock
// that was set, or a machine that slept, is noticed.
@(private = "file")
LONGEST_SLEEP_MS :: 60_000

@(private)
timer_schedule :: proc(options: Timer_Options) -> (schedule: Schedule, problem: string) {
	if zone, given := options.tz.?; given && zone != "UTC" {
		return {}, fmt.tprintf(
			"a timer's `tz` is only \"UTC\" (time zones are not supported), got %s",
			events.quoted(zone),
		)
	}
	every, is_every := options.every.?
	cron, is_cron := options.cron.?
	at, is_at := options.at.?
	if int(is_every) + int(is_cron) + int(is_at) != 1 {
		return {}, "a timer has exactly one of `every`, `cron` and `at`"
	}
	switch {
	case is_every:
		schedule, problem = parse_every(every, SHORTEST_INTERVAL)
	case is_cron:
		schedule, problem = parse_cron(cron)
	case is_at:
		schedule, problem = parse_at(at)
	}
	return schedule, problem
}

@(private = "file")
Timer :: struct {
	name:      string,
	topic:     events.Topic,
	schedule:  Schedule,
	publisher: Publisher,
	clock:     Clock,
	next:      Maybe(u64),
	// Signalled when the clock should be read again, or the timer stops.
	mutex:     sync.Mutex,
	changed:   sync.Cond,
}

start_timer :: proc(
	name: string,
	schedule: Schedule,
	publisher: Publisher,
	last_fired_ms: Maybe(u64) = nil,
	clock := SYSTEM_CLOCK,
) -> (
	source: ^Source,
	problem: string,
) {
	topic: events.Topic
	if topic, problem = source_topic("timer", name); problem != "" {
		return nil, problem
	}
	timer := new(Timer)
	defer if source == nil {
		release_timer(timer, context.allocator)
	}
	timer.name = strings.clone(name)
	timer.topic = topic
	timer.schedule = wire.clone(schedule)
	timer.publisher = publisher
	timer.clock = clock
	if last, fired := last_fired_ms.?; fired {
		timer.next = next_after(schedule, last)
	} else if once, is_once := schedule.(At); is_once {
		timer.next = once.unix_ms
	} else {
		timer.next = next_after(schedule, clock.now_ms(clock.data))
	}
	return launch({timer, run_timer, wake_timer, release_timer})
}

@(private = "file")
run_timer :: proc(data: rawptr, source: ^Source) -> (problem: string) {
	timer := (^Timer)(data)
	for {
		due, is_due := timer.next.?
		if !is_due {
			return ""
		}
		fired_at, stopped := sleep_until(timer, source, due)
		if stopped {
			return ""
		}
		payload := json.Object {
			{"scheduledFor", json.from_u64(latest_due(timer.schedule, due, fired_at))},
			{"firedAt", json.from_u64(fired_at)},
		}
		event := events.New_Event {
			topic   = timer.topic,
			source  = timer.name,
			payload = payload,
			trust   = .Owner,
		}
		if !timer.publisher.publish(timer.publisher.data, event) {
			return CLOSED
		}
		timer.next = next_after(timer.schedule, fired_at)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
sleep_until :: proc(timer: ^Timer, source: ^Source, due: u64) -> (now: u64, stopped: bool) {
	sync.guard(&timer.mutex)
	for !is_stopping(source) {
		now = timer.clock.now_ms(timer.clock.data)
		if now >= due {
			return now, false
		}
		sleep := time.Duration(min(due - now, LONGEST_SLEEP_MS)) * time.Millisecond
		sync.cond_wait_with_timeout(&timer.changed, &timer.mutex, sleep)
	}
	return 0, true
}

@(private = "file")
wake_timer :: proc(data: rawptr) {
	timer := (^Timer)(data)
	sync.guard(&timer.mutex)
	sync.cond_signal(&timer.changed)
}

@(private = "file")
release_timer :: proc(data: rawptr, allocator: mem.Allocator) {
	timer := (^Timer)(data)
	delete(timer.name, allocator)
	delete(string(timer.topic), allocator)
	wire.destroy(&timer.schedule, allocator)
	free(timer, allocator)
}
