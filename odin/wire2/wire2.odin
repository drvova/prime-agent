/*
The runtime daemon's wire: a client follows topics of the event log, publishes on
them, asks for what the daemon knows and calls what it does, all in frames of
`pa:frames` whose header is the document.
*/
package wire2

import "pa:events"
import "pa:frames"
import "pa:json"
import "pa:wire"

VERSION :: 1

FRAME_LIMITS :: frames.Limits {
	header_bytes  = 256 << 20,
	payload_bytes = 256 << 20,
}

Client_Frame :: union {
	Hello,
	Subscribe,
	Unsubscribe,
	Publish,
	Query,
	Call,
}

Hello :: struct {
	_:       struct {} `wire:"type,const=hello"`,
	version: u32,
	// Who asks, for the daemon's log and for what a client owns.
	client:  string,
}

Subscribe :: struct {
	_:      struct {} `wire:"type,const=subscribe"`,
	sub_id: string,
	filter: events.Topic_Filter,
	since:  Since,
}

// Which stored events a subscription is sent first.
Since :: union {
	Now,
	After,
	Tail,
}

Now :: struct {
	_: struct {} `wire:"from,const=now"`,
}

After :: struct {
	_:   struct {} `wire:"from,const=after"`,
	seq: u64,
}

// The last `count`.
Tail :: struct {
	_:     struct {} `wire:"from,const=tail"`,
	count: u32,
}

Unsubscribe :: struct {
	_:      struct {} `wire:"type,const=unsubscribe"`,
	sub_id: string,
}

Publish :: struct {
	_:       struct {} `wire:"type,const=publish"`,
	id:      string,
	topic:   events.Topic,
	payload: json.Value,
}

Query :: struct {
	_:    struct {} `wire:"type,const=query"`,
	id:   string,
	name: string,
	args: json.Value `wire:",optional"`,
}

Call :: struct {
	_:      struct {} `wire:"type,const=call"`,
	id:     string,
	method: string,
	args:   json.Value `wire:",optional"`,
}

Server_Frame :: union {
	Welcome,
	Event,
	Backfilled,
	Reply,
	Closing,
}

Welcome :: struct {
	_:               struct {} `wire:"type,const=welcome"`,
	version:         u32,
	runtime_version: string,
	last_seq:        u64,
}

Event :: struct {
	_:      struct {} `wire:"type,const=event"`,
	sub_id: string,
	event:  events.Event,
}

// What a subscription was to be sent of the stored events is sent, up to this one.
Backfilled :: struct {
	_:           struct {} `wire:"type,const=backfilled"`,
	sub_id:      string,
	through_seq: u64,
}

// To a publish, a query or a call, by its id.
Reply :: struct {
	_:       struct {} `wire:"type,const=reply"`,
	id:      string,
	outcome: Outcome `wire:",flatten"`,
}

Outcome :: union {
	Ok,
	Failed,
}

Ok :: struct {
	_:      struct {} `wire:"status,const=ok"`,
	result: json.Value,
}

Failed :: struct {
	_:       struct {} `wire:"status,const=error"`,
	message: string,
	// For a client that does something about it.
	info:    json.Value `wire:",omit"`,
}

Closing :: struct {
	_:      struct {} `wire:"type,const=closing"`,
	reason: string,
}

// The arguments of `session.create`. `launch_env` and `options` may hold secrets:
// only their names are ever printed.
Session_Create :: struct {
	_:           struct {} `wire:",optional"`,
	// The new session's id, or that of the one to open.
	session:     Maybe(string),
	// The transcript to open.
	path:        Maybe(string),
	cwd:         Maybe(string),
	// It is kept nowhere and ends with its client.
	ephemeral:   bool `wire:",omit"`,
	session_dir: Maybe(string),
	name:        Maybe(string),
	launch_env:  Maybe(wire.Texts),
	options:     json.Value `wire:",omit"`,
}

Session_Parent :: struct {
	path:      string,
	rlm_depth: u32,
}
