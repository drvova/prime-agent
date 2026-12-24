package daemon

import "pa:json"
import "pa:session"
import "pa:wire"

UPDATE_RESTART_PREPARING :: "Daemon is preparing an update restart"
KERNEL_NOT_RUNNING :: "Kernel is not running"

// A client that can read `message_update` events as deltas says so with this.
MESSAGE_DELTA_CAPABILITY :: "message_update_delta"

// The place of an event among those one daemon process sent of a session.
Event_Cursor :: struct {
	// Which process.
	generation: string,
	sequence:   u64,
}

// The last event a client that comes back has seen.
Resume_Cursor :: struct {
	active_session_id: Maybe(string),
	generation:        Maybe(string),
	sequence:          Maybe(u64),
	event_sequence:    Maybe(u64),
}

// What of the events since a client left it was sent again.
Replay :: struct {
	status:        enum {
		Complete,
		Partial,
		// None: the client reads the session anew.
		Unavailable,
	},
	from_sequence: Maybe(u64),
	to_sequence:   u64,
	from_cursor:   Maybe(Event_Cursor),
	to_cursor:     Maybe(Event_Cursor),
	reason:        Maybe(string),
}

// What to tell a client that comes back at `resume`. The daemon keeps no events,
// so only one that missed none has them all.
replay_since :: proc(
	resume: Maybe(Resume_Cursor),
	last_sequence: u64,
	generation: string,
) -> (
	replay: Replay,
) {
	replay.to_sequence = last_sequence
	replay.to_cursor = Event_Cursor{generation, last_sequence}
	cursor, is_back := resume.?
	if !is_back {
		return replay
	}
	sequence := cursor.sequence.? or_else (cursor.event_sequence.? or_else 0)
	replay.from_sequence = sequence
	left, has_generation := cursor.generation.?
	if has_generation {
		replay.from_cursor = Event_Cursor{left, sequence}
	}
	switch {
	case has_generation && left != generation:
		replay.reason = "event_generation_changed"
	case sequence > last_sequence:
		replay.reason = "resume_cursor_ahead_of_session"
	case sequence < last_sequence:
		replay.reason = "event_replay_not_available"
	case:
		return replay
	}
	replay.status = .Unavailable
	return replay
}

Event_Meta :: struct {
	id:                string,
	protocol:          Protocol,
	active_session_id: Maybe(string),
	sequence:          Maybe(u64),
	cursor:            Maybe(Event_Cursor),
	emitted_at:        string,
	replayed:          Maybe(bool),
}

Event_Envelope :: struct {
	id:                string,
	protocol:          Protocol,
	active_session_id: Maybe(string),
	sequence:          Maybe(u64),
	cursor:            Maybe(Event_Cursor),
	emitted_at:        string,
	event:             Outbound,
}

Response :: struct {
	_:          struct {} `wire:"type,const=response"`,
	id:         Maybe(string),
	command:    string,
	success:    bool,
	data:       json.Value `wire:",omit"`,
	error:      Maybe(string),
	error_info: Maybe(Error_Info),
}

// Why a command was refused, for a client that does something about it.
Error_Info :: union {
	Missing_Session_Cwd,
	Import_File_Not_Found,
	Session_Already_Active,
	Session_Recovering,
	Update_Restarting,
	Command_Result_Uncertain,
	Update_Prepare_Refused,
	Provider_Unauthenticated,
	Worker_Overloaded,
	Unknown_Error,
}

Missing_Session_Cwd :: struct {
	_:     struct {} `wire:"code,const=missing_session_cwd"`,
	issue: json.Value,
}

Import_File_Not_Found :: struct {
	_:         struct {} `wire:"code,const=session_import_file_not_found"`,
	file_path: string,
}

Session_Already_Active :: struct {
	_:                 struct {} `wire:"code,const=session_already_active"`,
	session_path:      string,
	active_session_id: Maybe(string),
}

Session_Recovering :: struct {
	_:                 struct {} `wire:"code,const=session_recovering"`,
	active_session_id: string,
}

Update_Restarting :: struct {
	_: struct {} `wire:"code,const=update_restarting"`,
}

// The command may have run: its worker ended before it answered.
Command_Result_Uncertain :: struct {
	_:          struct {} `wire:"code,const=command_result_uncertain"`,
	client_id:  string,
	command_id: string,
}

Update_Prepare_Refused :: struct {
	_:                struct {} `wire:"code,const=update_prepare_refused"`,
	active_update_id: string,
}

Provider_Unauthenticated :: struct {
	_:        struct {} `wire:"code,const=model_provider_unauthenticated"`,
	provider: string,
}

Worker_Overloaded :: struct {
	_: struct {} `wire:"code,const=worker_overloaded"`,
}

// A newer release's.
Unknown_Error :: struct {
	code: string,
	rest: json.Value `wire:",flatten"`,
}

Saved_Session :: struct {
	path:                string,
	id:                  string,
	cwd:                 string,
	name:                Maybe(string),
	state:               json.Value `wire:",omit"`,
	parent_session_path: Maybe(string),
	rlm_depth:           Maybe(u64),
	created:             string,
	modified:            string,
	message_count:       u64,
	first_message:       string,
	usage:               json.Value `wire:",omit"`,
	model:               json.Value `wire:",omit"`,
	rest:                json.Value `wire:",flatten"`,
}

Snapshot :: struct {
	active_session_id:   string,
	summary:             json.Value,
	state:               json.Value,
	messages:            []session.Agent_Message,
	session_context:     json.Value `wire:",omit"`,
	session_tree:        json.Value `wire:",omit"`,
	last_event_sequence: u64,
	last_event_cursor:   Maybe(Event_Cursor),
	parent:              json.Value `wire:",omit"`,
	children:            json.Value `wire:",omit"`,
	rest:                json.Value `wire:",flatten"`,
}

Runtime_Identity :: struct {
	build_id:        string,
	executable_path: string,
	entrypoint_path: Maybe(string),
	launcher_path:   Maybe(string),
}

Closing_Reason :: enum {
	Shutdown,
	Update,
}

Closed_Reason :: enum {
	Killed,
	Shutdown,
	Completed,
	Replaced,
	Update,
}

Snapshot_Purpose :: enum {
	Attach,
	Replacement,
	// The client missed events.
	Resync,
}

Import_Phase :: enum {
	Started,
	Finished,
}

// The daemon's death, as the process that starts it again records it.
Death :: struct {
	at:            string,
	pid:           u32,
	exit_code:     Maybe(i32),
	signal:        Maybe(i32),
	error:         Maybe(string),
	uptime_ms:     u64,
	live_sessions: Maybe(u64),
	busy_sessions: Maybe(u64),
	// How many in a row, this one included.
	consecutive:   u32,
	outcome:       Death_Outcome,
}

Death_Outcome :: enum {
	Restarted,
	Gave_Up,
}

// The custom row a session's crashes are kept in.
SESSION_FAULT_CUSTOM_TYPE :: "session_fault"

// How a session's thread crashed.
Crash :: struct {
	_:        struct {} `wire:",optional"`,
	kind:     string,
	message:  string,
	location: string,
	thread:   string,
	at:       string,
	state:    Maybe(enum {
		Rebuilding,
		Recovered,
		Failed,
	}) `wire:",nullable"`,
}

// What a client is told of a crash. A session event of another type is not one.
Fault :: union {
	Session_Crashed,
	Session_Recovered,
	Session_Failed,
}

Session_Crashed :: struct {
	_:           struct {} `wire:"type,const=session_crashed"`,
	using crash: Crash,
}

Session_Recovered :: struct {
	_:                      struct {} `wire:"type,const=session_recovered"`,
	failures:               u32 `wire:",optional"`,
	// What was queued waits for the user.
	queued_input_suspended: bool `wire:",optional"`,
}

// It is not tried again.
Session_Failed :: struct {
	_:        struct {} `wire:"type,const=session_failed"`,
	failures: u32 `wire:",optional"`,
}

@(init, private)
declare_outbound_rules :: proc "contextless" () {
	wire.declare(Death_Outcome, {spelling = .Snake})
}

// What the daemon sends.
Outbound :: union {
	Response,
	Session_List_Progress,
	Session_List_Item,
	Hello,
	Closing,
	Heartbeats_Changed,
	Model_Catalog_Changed,
	History_Import,
	Agent_Traffic,
	Roster_Update,
	Session_Event,
	Side_Question_Event,
	Session_Replaced,
	Session_Resynced,
	Session_Attached,
	Session_Snapshot_Begin,
	Session_Snapshot_Chunk,
	Session_Snapshot_End,
	Session_Snapshot_Failed,
	Session_Detached,
	Session_Binding,
	Session_Closed,
}

Session_List_Progress :: struct {
	_:                 struct {} `wire:"type,const=session_list_progress"`,
	id:                Maybe(string),
	command:           string,
	active_session_id: Maybe(string),
	loaded:            u64,
	total:             u64,
	rest:              json.Value `wire:",flatten"`,
}

Session_List_Item :: struct {
	_:                 struct {} `wire:"type,const=session_list_item"`,
	id:                Maybe(string),
	command:           string,
	active_session_id: Maybe(string),
	session:           Saved_Session,
	rest:              json.Value `wire:",flatten"`,
}

Hello :: struct {
	_:                           struct {} `wire:"type,const=daemon_hello"`,
	socket_path:                 string,
	protocol:                    Protocol,
	schema_id:                   Maybe(string),
	schema_revision:             Maybe(u64),
	app_version:                 Maybe(string),
	runtime:                     Maybe(Runtime_Identity),
	supervisor_generation:       Maybe(string),
	supervisor_pid:              Maybe(u64),
	supervisor_owner_token:      Maybe(string) `fmt:"-"`,
	supervisor_process_start_id: Maybe(string),
	supervisor_socket_path:      Maybe(string),
	update_resume:               Maybe(Update_Resume),
	daemon_death:                Maybe(Death),
	keeper_pid:                  Maybe(u64),
	transcript_store_fallback:   Maybe(string),
	client_id:                   string,
	server_capabilities:         []string,
	rest:                        json.Value `wire:",flatten"`,
}

Closing :: struct {
	_:      struct {} `wire:"type,const=daemon_closing"`,
	reason: Closing_Reason,
	rest:   json.Value `wire:",flatten"`,
}

Heartbeats_Changed :: struct {
	_:    struct {} `wire:"type,const=heartbeats_changed"`,
	rest: json.Value `wire:",flatten"`,
}

Model_Catalog_Changed :: struct {
	_:    struct {} `wire:"type,const=model_catalog_changed"`,
	rest: json.Value `wire:",flatten"`,
}

History_Import :: struct {
	_:        struct {} `wire:"type,const=history_import"`,
	phase:    Import_Phase,
	sessions: u64,
	kept:     Maybe(u64),
	config:   []string `wire:",omit"`,
	error:    Maybe(string),
	rest:     json.Value `wire:",flatten"`,
}

Agent_Traffic :: struct {
	_:     struct {} `wire:"type,const=agent_traffic"`,
	entry: session.Traffic_Entry,
	rest:  json.Value `wire:",flatten"`,
}

Roster_Update :: struct {
	_:       struct {} `wire:"type,const=roster_update"`,
	changed: json.Value,
	removed: Maybe([]string),
	resync:  Maybe(bool),
	rest:    json.Value `wire:",flatten"`,
}

Session_Event :: struct {
	_:                 struct {} `wire:"type,const=session_event"`,
	active_session_id: string,
	event:             json.Value,
	meta:              Maybe(Event_Meta),
	rest:              json.Value `wire:",flatten"`,
}

Side_Question_Event :: struct {
	_:                 struct {} `wire:"type,const=side_question_event"`,
	active_session_id: string,
	event:             json.Value,
	rest:              json.Value `wire:",flatten"`,
}

Session_Replaced :: struct {
	_:                 struct {} `wire:"type,const=session_replaced"`,
	active_session_id: string,
	state:             json.Value,
	messages:          []session.Agent_Message,
	snapshot_follows:  Maybe(bool),
	meta:              Maybe(Event_Meta),
	rest:              json.Value `wire:",flatten"`,
}

Session_Resynced :: struct {
	_:                 struct {} `wire:"type,const=session_resynced"`,
	active_session_id: string,
	snapshot:          Snapshot,
	meta:              Maybe(Event_Meta),
	rest:              json.Value `wire:",flatten"`,
}

Session_Attached :: struct {
	_:                   struct {} `wire:"type,const=session_attached"`,
	active_session_id:   string,
	state:               json.Value,
	messages:            []session.Agent_Message,
	snapshot:            Maybe(Snapshot),
	replay:              Maybe(Replay),
	last_event_sequence: Maybe(u64),
	rest:                json.Value `wire:",flatten"`,
}

// A snapshot too large for one frame: its members but the messages, which follow in
// chunks.
Session_Snapshot_Begin :: struct {
	_:                  struct {} `wire:"type,const=session_snapshot_begin"`,
	active_session_id:  string,
	snapshot_id:        string,
	message_count:      u64,
	target_chunk_bytes: u64,
	purpose:            Maybe(Snapshot_Purpose),
	rest:               json.Value `wire:",flatten"`,
}

Session_Snapshot_Chunk :: struct {
	_:                 struct {} `wire:"type,const=session_snapshot_chunk"`,
	active_session_id: string,
	snapshot_id:       string,
	index:             u64,
	messages:          []session.Agent_Message,
	rest:              json.Value `wire:",flatten"`,
}

Session_Snapshot_End :: struct {
	_:                   struct {} `wire:"type,const=session_snapshot_end"`,
	active_session_id:   string,
	snapshot_id:         string,
	chunk_count:         u64,
	last_event_sequence: u64,
	last_event_cursor:   Maybe(Event_Cursor),
	rest:                json.Value `wire:",flatten"`,
}

Session_Snapshot_Failed :: struct {
	_:                 struct {} `wire:"type,const=session_snapshot_failed"`,
	active_session_id: string,
	snapshot_id:       string,
	error:             string,
	rest:              json.Value `wire:",flatten"`,
}

Session_Detached :: struct {
	_:                 struct {} `wire:"type,const=session_detached"`,
	active_session_id: string,
	rest:              json.Value `wire:",flatten"`,
}

Session_Binding :: struct {
	_:                          struct {} `wire:"type,const=session_binding"`,
	previous_active_session_id: string,
	active_session_id:          string,
	session_id:                 Maybe(string),
	session_file:               Maybe(string),
	rest:                       json.Value `wire:",flatten"`,
}

Session_Closed :: struct {
	_:                 struct {} `wire:"type,const=session_closed"`,
	active_session_id: string,
	reason:            Closed_Reason,
	meta:              Maybe(Event_Meta),
	rest:              json.Value `wire:",flatten"`,
}
