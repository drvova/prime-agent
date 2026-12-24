package events

import "pa:json"

// How an event reaches a session that is running a turn.
Delivery_Mode :: enum {
	Follow_Up,
	Steer,
}

// Never to be put in a message. A field that holds one is tagged `fmt:"-"`, so that
// what has the field prints without it.
Secret :: distinct string

// What a session's kernel asks of the bus.
Bus_Request :: union {
	Define_Source,
	Remove_Source,
	Publish,
	Subscribe,
	Unsubscribe,
	List,
}

Define_Source :: struct {
	_:           struct {} `wire:"op,const=define_source"`,
	name:        string,
	description: string `wire:",optional"`,
	// Of its payloads.
	schema:      json.Value,
	timer:       Maybe(Timer_Spec),
	watch:       Maybe(Watch_Spec),
	webhook:     Maybe(Webhook_Spec),
}

Remove_Source :: struct {
	_:    struct {} `wire:"op,const=remove_source"`,
	name: string,
}

Publish :: struct {
	_:       struct {} `wire:"op,const=publish"`,
	source:  string,
	payload: json.Value,
}

Subscribe :: struct {
	_:             struct {} `wire:"op,const=subscribe"`,
	source:        string,
	// Members the payload must have, with these values.
	filter:        json.Object `wire:",optional"`,
	prompt:        string,
	delivery_mode: Delivery_Mode `wire:",optional"`,
	label:         Maybe(string),
	// The brief of a worker that takes the event instead of the session.
	worker:        Maybe(string),
	notify:        bool `wire:",omit"`,
	reach:         Maybe(Worker_Reach),
	domains:       []string `wire:",omit"`,
}

Unsubscribe :: struct {
	_:               struct {} `wire:"op,const=unsubscribe"`,
	subscription_id: string,
}

List :: struct {
	_: struct {} `wire:"op,const=list"`,
}

Source_Record :: struct {
	name:             string,
	description:      string,
	schema:           json.Value,
	owner_session_id: string,
	owner_name:       string,
	defined_at:       u64,
	published_count:  u64,
	timer:            Maybe(Timer_Spec),
	watch:            Maybe(Watch_Spec),
	webhook:          Maybe(Webhook_Record),
}

Source_Kind :: enum {
	// Only what is published on it.
	Bus,
	Timer,
	Watch,
	Webhook,
}

source_kind :: proc(source: Source_Record) -> Source_Kind {
	switch {
	case source.timer != nil:
		return .Timer
	case source.watch != nil:
		return .Watch
	case source.webhook != nil:
		return .Webhook
	}
	return .Bus
}

Timer_Spec :: struct {
	_:     struct {} `wire:",closed"`,
	every: Maybe(string),
	cron:  Maybe(string),
	at:    Maybe(string),
}

Watch_Spec :: struct {
	_:           struct {} `wire:",kebab,closed"`,
	path:        string,
	glob:        Maybe(string),
	recursive:   Maybe(bool),
	debounce_ms: Maybe(u64),
}

Webhook_Spec :: struct {
	_:              struct {} `wire:",kebab,closed"`,
	path:           Maybe(string),
	port:           Maybe(u16),
	token:          Maybe(Secret) `fmt:"-"`,
	hmac_secret:    Maybe(Secret) `fmt:"-"`,
	max_body_bytes: Maybe(u64),
}

// A webhook as it is listed, without its secrets.
Webhook_Record :: struct {
	_:              struct {} `wire:",kebab,closed"`,
	path:           string,
	port:           u16,
	url:            string,
	// Which credentials a request needs.
	auth:           []string,
	max_body_bytes: u64,
}

Subscription_Record :: struct {
	id:              string,
	source:          string,
	filter:          json.Object,
	prompt:          string,
	delivery_mode:   Delivery_Mode,
	label:           Maybe(string),
	session_id:      string,
	cwd:             string,
	created_at:      u64,
	delivered_count: u64,
	worker:          Maybe(Worker),
}

// A session started for each event, that reads what the event brought so that
// the one that subscribed need not.
Worker :: struct {
	brief:         string,
	notify:        bool `wire:",optional"`,
	reach:         Worker_Reach `wire:",optional"`,
	domains:       []string `wire:",omit"`,
	// Events nobody was free to take.
	dropped_count: u64 `wire:",optional"`,
}

// What a worker can reach: never both the user's files and a way out.
Worker_Reach :: enum {
	Local,
	Web,
	Worktree,
}
