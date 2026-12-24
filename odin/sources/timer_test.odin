package sources

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "pa:json"

// 2026-11-25T09:30:00Z, a Wednesday.
@(private = "file")
NOW :: u64(1_795_599_000_000)

@(private = "file")
manual_clock :: proc(now: ^u64) -> Clock {
	return {data = now, now_ms = proc(now: rawptr) -> u64 {
			return sync.atomic_load((^u64)(now))
		}}
}

@(private = "file")
set_clock :: proc(source: ^Source, now: ^u64, to: u64) {
	sync.atomic_store(now, to)
	source.work.wake(source.work.data)
}

@(private = "file")
fire :: proc(scheduled_for, fired_at: u64) -> string {
	return fmt.tprintf(
		`{{"topic":"timer/tick","source":"tick","payload":{{"scheduledFor":%d,"firedAt":%d}},"trust":"owner"}}`,
		scheduled_for,
		fired_at,
	)
}

@(test)
an_interval_fires_as_the_clock_moves :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	now := NOW
	clock := manual_clock(&now)
	timer, problem := start_timer("tick", Every{MINUTE_MS}, inbox_publisher(inbox), nil, clock)
	testing.expect_value(t, problem, "")
	set_clock(timer, &now, NOW + MINUTE_MS - 1)
	set_clock(timer, &now, NOW + MINUTE_MS)
	testing.expect_value(t, arrival(inbox, 0), fire(NOW + MINUTE_MS, NOW + MINUTE_MS))
	set_clock(timer, &now, NOW + 2 * MINUTE_MS + 5)
	testing.expect_value(t, arrival(inbox, 1), fire(NOW + 2 * MINUTE_MS, NOW + 2 * MINUTE_MS + 5))
	testing.expect_value(t, stop(timer), "")
	testing.expect_value(t, arrived(inbox), 2)
}

@(test)
missed_fires_are_made_up_for_by_one :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	now := NOW
	timer, _ := start_timer(
		"tick",
		Every{MINUTE_MS},
		inbox_publisher(inbox),
		NOW - 10 * MINUTE_MS - MINUTE_MS / 2,
		manual_clock(&now),
	)
	testing.expect_value(t, arrival(inbox, 0), fire(NOW - MINUTE_MS / 2, NOW))
	// The next is counted from the fire, not from the time it made up for.
	set_clock(timer, &now, NOW + MINUTE_MS / 2)
	set_clock(timer, &now, NOW + MINUTE_MS)
	testing.expect_value(t, arrival(inbox, 1), fire(NOW + MINUTE_MS, NOW + MINUTE_MS))
	testing.expect_value(t, stop(timer), "")
	testing.expect_value(t, arrived(inbox), 2)
}

@(test)
a_one_shot_that_is_past_fires_once_ever :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	now := NOW
	once := At{NOW - 30 * MINUTE_MS}
	timer, _ := start_timer("tick", once, inbox_publisher(inbox), nil, manual_clock(&now))
	testing.expect_value(t, arrival(inbox, 0), fire(once.unix_ms, NOW))
	testing.expect_value(t, stop(timer), "")

	timer, _ = start_timer("tick", once, inbox_publisher(inbox), once.unix_ms, manual_clock(&now))
	testing.expect_value(t, stop(timer), "")
	testing.expect_value(t, arrived(inbox), 1)
}

@(test)
a_timer_keeps_real_time_and_ends_with_its_publisher :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	before := time.tick_now()
	timer, _ := start(.Timer, "tick", json.Object{{"every", "1s"}}, inbox_publisher(inbox))
	testing.expect(t, arrival(inbox, 0) != "")
	// The time of day it goes by is in whole milliseconds, and may be corrected.
	testing.expect(t, time.tick_since(before) >= 900 * time.Millisecond)
	{
		sync.guard(&inbox.mutex)
		inbox.closed = true
	}
	// It has ended by itself, for the reason it is stopped with.
	for !thread.is_done(timer.worker) {
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, stop(timer), CLOSED)
}

@(test)
a_waiting_timer_stops_at_once :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	timer, _ := start(.Timer, "tick", json.Object{{"cron", "@yearly"}}, inbox_publisher(inbox))
	before := time.tick_now()
	testing.expect_value(t, stop(timer), "")
	testing.expect(t, time.tick_since(before) < 5 * time.Second)
}
