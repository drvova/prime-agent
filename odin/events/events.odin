/*
The event log's vocabulary: everything that happens is an event on a topic, and
a task is a turn that a session's lane runs for one.

An event's trust says where it came from, which bounds what a task it starts may
do.
*/
package events

import "pa:json"

// An event's id, unique in the log.
Event_Id :: distinct string

// `Untrusted` is anything that carries content from outside (a webhook's body, a
// fetched page) and everything such an event causes.
Trust :: enum {
	Owner,
	Untrusted,
}

// The event that caused another, as the caused event records it.
Cause :: struct {
	id:    Event_Id,
	trust: Trust,
	// The cause's own place in its chain: 0 for an event nothing caused.
	hops:  u64,
}

// An event before the log has given it an id, a sequence number and a time.
New_Event :: struct {
	topic:   Topic,
	// What published it: a source's name, a session's id, `runtime`.
	source:  string,
	session: Maybe(string),
	payload: json.Value,
	trust:   Trust,
	cause:   Maybe(Cause),
	// Where an answer to it is published, when one is expected.
	reply:   Maybe(Topic),
}

// An event in the log.
Event :: struct {
	id:          Event_Id,
	// The log's order, from 1.
	seq:         u64,
	// Unix milliseconds.
	ts:          u64,
	using event: New_Event,
}

// A task's place in its session's lane: the first runs first.
Priority :: enum {
	// Steers the running turn at its next step; runs as a prompt when idle.
	Steer,
	// The user's own input.
	Prompt,
	// After the running turn.
	Follow_Up,
	// A subscription's event.
	Event,
	// Scheduled or housekeeping work.
	Background,
}

Task_State :: enum {
	Queued,
	Running,
	Done,
	Failed,
	Cancelled,
}

// One unit of a session's lane: a turn to run for an event.
Task :: struct {
	id:       string,
	session:  string,
	priority: Priority,
	state:    Task_State,
	// The event that queued it.
	trigger:  Event_Id,
	prompt:   string,
	trust:    Trust,
	attempts: u64,
	error:    Maybe(string),
}
