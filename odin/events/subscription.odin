package events

import "pa:ai"
import "pa:json"

// What a subscription belongs to, and ends with.
Scope :: union {
	Local_Scope,
	Agent_Scope,
	Global_Scope,
}

// One lifetime of a session.
Local_Scope :: struct {
	_:       struct {} `wire:"kind,const=local"`,
	session: string,
}

// A session, over its restarts.
Agent_Scope :: struct {
	_:       struct {} `wire:"kind,const=agent"`,
	session: string,
}

Global_Scope :: struct {
	_: struct {} `wire:"kind,const=global"`,
}

// A test of an event's payload. A `pointer` is a JSON Pointer into it.
Predicate :: union {
	Eq,
	Exists,
	In,
	All,
	Any,
	Not,
}

Eq :: struct {
	_:       struct {} `wire:"op,const=eq"`,
	pointer: string,
	value:   json.Value,
}

Exists :: struct {
	_:       struct {} `wire:"op,const=exists"`,
	pointer: string,
}

In :: struct {
	_:       struct {} `wire:"op,const=in"`,
	pointer: string,
	values:  []json.Value,
}

All :: struct {
	_:   struct {} `wire:"op,const=all"`,
	all: []Predicate,
}

Any :: struct {
	_:   struct {} `wire:"op,const=any"`,
	any: []Predicate,
}

Not :: struct {
	_:   struct {} `wire:"op,const=not"`,
	not: []Predicate `wire:",single"`,
}

holds :: proc(predicate: Predicate, payload: json.Value) -> bool {
	switch p in predicate {
	case Eq:
		found, is_there := json.pointer(payload, p.pointer)
		return is_there && json.equal(found, p.value)
	case Exists:
		_, is_there := json.pointer(payload, p.pointer)
		return is_there
	case In:
		found, is_there := json.pointer(payload, p.pointer)
		for value in p.values {
			if is_there && json.equal(found, value) {
				return true
			}
		}
		return false
	case All:
		for part in p.all {
			if !holds(part, payload) {
				return false
			}
		}
		return true
	case Any:
		for part in p.any {
			if holds(part, payload) {
				return true
			}
		}
		return false
	case Not:
		return !holds(p.not[0], payload)
	}
	return true
}

// Whose lane an event's task goes to.
Agent_Target :: union {
	Session_Target,
	Origin_Target,
	Spawn_Target,
}

Session_Target :: struct {
	_:       struct {} `wire:"kind,const=session"`,
	session: string,
}

// The session the event came from.
Origin_Target :: struct {
	_: struct {} `wire:"kind,const=origin"`,
}

// A new session.
Spawn_Target :: struct {
	_:    struct {} `wire:"kind,const=spawn"`,
	name: Maybe(string),
	cwd:  Maybe(string),
}

// What is done with an event a subscription takes.
Route :: union {
	Set_Route,
	Publish_Route,
	Call_Route,
	Agent_Route,
}

// Keeps the payload under `key`.
Set_Route :: struct {
	_:   struct {} `wire:"kind,const=set"`,
	key: string,
}

Publish_Route :: struct {
	_:     struct {} `wire:"kind,const=publish"`,
	topic: Topic,
}

// Asks a model once.
Call_Route :: struct {
	_:      struct {} `wire:"kind,const=call"`,
	prompt: string,
	model:  Maybe(string),
}

Agent_Route :: struct {
	_:        struct {} `wire:"kind,const=agent"`,
	target:   Agent_Target,
	prompt:   string,
	priority: Priority,
}

Subscription :: struct {
	id:          string,
	scope:       Scope,
	filter:      Topic_Filter,
	// None takes every event.
	when_:       Predicate `wire:"when,omit"`,
	throttle_ms: u64 `wire:",optional"`,
	debounce_ms: u64 `wire:",optional"`,
	route:       Route,
	// The most its tasks are trusted.
	trust:       Trust,
}

// The payload of `agent/<session>/input`.
Agent_Input :: struct {
	text:     string,
	images:   []ai.Image_Content `wire:",omit"`,
	priority: Maybe(Priority),
}

// The payload of `agent/<session>/accepted`: which task an input became.
Agent_Accepted :: struct {
	task:      string,
	priority:  Priority,
	admission: enum {
		Queued,
		// Taken by the running turn.
		Steered,
		// Queued in a lane that waits to be resumed.
		Parked,
	},
}

// The payload of `agent/<session>/done`.
Agent_Done :: struct {
	task:    string,
	outcome: Task_State,
	error:   Maybe(string),
	// What failed.
	failure: Maybe(Task_Failure),
}

Task_Failure :: enum {
	// The model's answer was an error.
	Reply,
	// The session command the task was.
	Command,
	// The turn itself.
	Turn,
}
