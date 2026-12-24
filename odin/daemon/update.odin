package daemon

import "core:path/filepath"
import "core:reflect"
import "core:slice"
import "core:strings"

import "pa:events"
import "pa:json"
import "pa:session"
import "pa:text"
import "pa:wire"

/*
The update of a running daemon, as it is recorded beside the agent's files:
`update-restarts/<hash of the socket>/` holds the intent of the process that runs
the update and its status, and under `prepared/<update>/` the sessions to bring
back and the marker that they were written whole.
*/

// The variable that tells a new daemon which sessions to bring back.
UPDATE_ROSTER_ENV :: "PRIME_AGENT_UPDATE_ROSTER"
UPDATE_STATUS_FORMAT_VERSION :: 1
UPDATE_ROSTER_FORMAT_VERSION :: 1

Update_State :: enum {
	Acquire,
	// Another process runs the update; this one waits for it.
	Join,
	Planning,
	Downloading,
	Staged,
	Preparing,
	Prepared,
	Stopping,
	Stopped,
	Activating,
	Booting,
	Restoring,
	Rollback,
	Complete,
	Skipped,
	Aborted,
	Failed,
}

// What an update goes on to from each state; from those with none, nothing.
@(rodata)
UPDATE_SUCCESSORS := [Update_State]bit_set[Update_State] {
	.Acquire     = {.Join, .Planning},
	.Join        = {},
	.Planning    = {.Downloading, .Skipped, .Rollback},
	.Downloading = {.Staged, .Aborted},
	.Staged      = {.Preparing, .Aborted},
	.Preparing   = {.Prepared, .Aborted},
	.Prepared    = {.Stopping, .Aborted},
	.Stopping    = {.Stopped, .Aborted},
	.Stopped     = {.Activating, .Rollback},
	.Activating  = {.Booting, .Rollback},
	.Booting     = {.Restoring, .Rollback},
	.Restoring   = {.Complete},
	.Rollback    = {.Booting, .Failed},
	.Complete    = {},
	.Skipped     = {},
	.Aborted     = {},
	.Failed      = {},
}

Process_Identity :: struct {
	pid:                    u64,
	// Tells the process from a later one with its number.
	process_start_id:       Maybe(string),
	supervisor_generation:  Maybe(string),
	supervisor_owner_token: Maybe(string) `fmt:"-"`,
	rest:                   json.Value `wire:",flatten"`,
}

Update_Intent :: struct {
	_:                struct {} `wire:",snake"`,
	update_id:        string,
	pid:              u64,
	process_start_id: Maybe(string),
	heartbeat_at:     string,
	rest:             json.Value `wire:",flatten"`,
}

// How many of the sessions are back.
Update_Counts :: struct {
	total:    u64,
	restored: u64,
	// Of those, the ones whose turn went on.
	resumed:  u64,
	failed:   u64,
}

Update_Failure :: struct {
	session_file: string,
	message:      string,
}

// What a new daemon says of the sessions it brings back.
Update_Resume :: struct {
	update_id: Maybe(string),
	complete:  bool,
}

Update_Status :: struct {
	version:      u64,
	update_id:    string,
	socket_path:  string,
	state:        Update_State,
	epoch:        u64 `wire:",optional"`,
	coordinator:  Maybe(Process_Identity),
	predecessor:  Maybe(Process_Identity),
	successor:    Maybe(Process_Identity),
	counts:       Update_Counts,
	failures:     []Update_Failure `wire:",omit"`,
	message:      Maybe(string),
	started_at:   string,
	updated_at:   string,
	heartbeat_at: Maybe(string),
	rest:         json.Value `wire:",flatten"`,
}

Supervisor_Identity :: struct {
	_:                struct {} `wire:",snake"`,
	pid:              u64,
	process_start_id: Maybe(string),
	generation:       string,
}

Prepared_Marker :: struct {
	_:          struct {} `wire:",snake"`,
	update_id:  string,
	expires_at: string,
	supervisor: Supervisor_Identity,
	rest:       json.Value `wire:",flatten"`,
}

Marker_Expiry :: enum {
	Active,
	Expired,
	// One of the times cannot be read, or does not name a second and its zone.
	Malformed,
}

marker_expiry :: proc(expires_at, now: string) -> Marker_Expiry {
	end_ms, has_end := text.parse_time(expires_at)
	now_ms, has_now := text.parse_time(now)
	if !has_end || !has_now || !is_moment(expires_at) || !is_moment(now) {
		return .Malformed
	}
	return .Active if now_ms < end_ms else .Expired

	is_moment :: proc(time: string) -> bool {
		SECONDS :: len("2026-09-10T20:23:24")
		return(
			len(time) > SECONDS &&
			time[10] == 'T' &&
			time[16] == ':' &&
			strings.contains_any(time[SECONDS:], "Z+-")
		)
	}
}

// The sessions an update brings back, and what they were doing.
Roster :: struct {
	_:              struct {} `wire:",snake"`,
	format_version: u64,
	update_id:      string,
	socket_path:    string,
	created_at:     string,
	supervisor:     Supervisor_Identity,
	binary:         Roster_Binary,
	sessions:       []Roster_Session `wire:",omit"`,
	workers:        []Roster_Worker `wire:",omit"`,
	subagents:      []Roster_Subagent `wire:",omit"`,
	heartbeats:     []Roster_Heartbeat `wire:",omit"`,
	rest:           json.Value `wire:",flatten"`,
}

Roster_Binary :: struct {
	_:            struct {} `wire:",snake"`,
	from_version: string,
	to_version:   string,
}

Roster_Session :: struct {
	_:                 struct {} `wire:",snake"`,
	session_id:        string,
	active_session_id: string,
	session_file:      string,
	name:              Maybe(string),
	kind:              Roster_Session_Kind,
	parent_session_id: Maybe(string),
	rlm_depth:         u32,
	cwd:               string,
	runtime_config:    json.Value,
	queue:             Roster_Queue,
	in_flight:         Roster_In_Flight,
	should_resume:     bool,
	rest:              json.Value `wire:",flatten"`,
}

Roster_Session_Kind :: enum {
	Top_Level,
	Subagent,
}

Roster_Queue :: struct {
	_:         struct {} `wire:",snake"`,
	next_turn: []session.Custom_Message `wire:",optional"`,
	actions:   json.Value,
}

Roster_In_Flight :: struct {
	_:                struct {} `wire:",snake"`,
	streaming:        bool,
	compacting:       bool,
	bash_running:     bool,
	rlm_children:     bool,
	retrying:         bool,
	prompt_in_flight: bool,
}

Roster_Worker :: struct {
	_:                  struct {} `wire:",snake"`,
	worker_id:          string,
	worker_instance_id: Maybe(string),
	sessions:           []string,
	launch_env:         wire.Texts `fmt:"-"`,
	rest:               json.Value `wire:",flatten"`,
}

Roster_Subagent :: struct {
	_:                 struct {} `wire:",snake"`,
	child_id:          string,
	session_id:        string,
	parent_session_id: string,
	name:              string,
	status:            enum {
		Running,
		Completed,
	},
	depth:             u32,
	session_file:      string,
	display_file:      string,
	rest:              json.Value `wire:",flatten"`,
}

Roster_Heartbeat :: struct {
	_:             struct {} `wire:",snake"`,
	job_id:        string,
	session_id:    string,
	label:         Maybe(string),
	schedule:      string,
	delivery_mode: events.Delivery_Mode,
	status:        enum {
		Active,
		Paused,
	},
	next_run_at:   Maybe(string),
	rest:          json.Value `wire:",flatten"`,
}

update_restarts_dir :: proc(agent_dir: string, allocator := context.allocator) -> string {
	return joined({agent_dir, "update-restarts"}, allocator)
}

socket_update_dir :: proc(
	agent_dir, socket_hash: string,
	allocator := context.allocator,
) -> string {
	return joined({agent_dir, "update-restarts", socket_hash}, allocator)
}

update_intent_path :: proc(socket_dir: string, allocator := context.allocator) -> string {
	return joined({socket_dir, "intent.json"}, allocator)
}

update_status_path :: proc(socket_dir: string, allocator := context.allocator) -> string {
	return joined({socket_dir, "status.json"}, allocator)
}

update_prepared_dir :: proc(
	socket_dir, update_id: string,
	allocator := context.allocator,
) -> string {
	return joined({socket_dir, "prepared", update_id}, allocator)
}

update_roster_path :: proc(prepared_dir: string, allocator := context.allocator) -> string {
	return joined({prepared_dir, "roster.json"}, allocator)
}

update_marker_path :: proc(prepared_dir: string, allocator := context.allocator) -> string {
	return joined({prepared_dir, "marker.json"}, allocator)
}

// Where releases before the socket directories kept theirs.
legacy_update_restarts_dir :: proc(agent_dir: string, allocator := context.allocator) -> string {
	return joined({agent_dir, "daemon-update-restarts"}, allocator)
}

legacy_update_status_path :: proc(agent_dir: string, allocator := context.allocator) -> string {
	return joined({agent_dir, "daemon-update-restart.json"}, allocator)
}

@(private = "file")
joined :: proc(parts: []string, allocator := context.allocator) -> string {
	path, _ := filepath.join(parts, allocator)
	return path
}

// How long each step of an update may take. The variable
// `PRIME_AGENT_UPDATE_<FIELD>` sets one.
Update_Budget :: struct {
	download_ms:              u64,
	download_attempts:        u32,
	prepare_rpc_ms:           u64,
	prepare_ms:               u64,
	// How long the sessions stay prepared for the daemon to be stopped.
	prepared_expiry_ms:       u64,
	worker_stop_ms:           u64,
	worker_stop_extension_ms: u64,
	predecessor_exit_ms:      u64,
	activate_ms:              u64,
	boot_ms:                  u64,
	restore_per_session_ms:   u64,
	restore_overall_ms:       u64,
}

UPDATE_ENV_PREFIX :: "PRIME_AGENT_UPDATE_"

DEFAULT_UPDATE_BUDGET :: Update_Budget {
	download_ms              = 300_000,
	download_attempts        = 3,
	prepare_rpc_ms           = 10_000,
	prepare_ms               = 90_000,
	prepared_expiry_ms       = 45_000,
	worker_stop_ms           = 30_000,
	worker_stop_extension_ms = 30_000,
	predecessor_exit_ms      = 30_000,
	activate_ms              = 20_000,
	boot_ms                  = 45_000,
	restore_per_session_ms   = 60_000,
	restore_overall_ms       = 300_000,
}

// The default budget with what `variables` set. One that is no whole number
// changes nothing.
update_budget :: proc(variables: wire.Texts) -> Update_Budget {
	budget := DEFAULT_UPDATE_BUDGET
	for field in reflect.struct_fields_zipped(Update_Budget) {
		name := strings.concatenate(
			{UPDATE_ENV_PREFIX, strings.to_upper(field.name, context.temp_allocator)},
			context.temp_allocator,
		)
		value := wire.text_of(variables, name) or_continue
		number := text.whole_number(strings.trim_prefix(value, "+")) or_continue
		switch &slot in reflect.struct_field_value(budget, field) {
		case u64:
			slot = number
		case u32:
			if number <= u64(max(u32)) {
				slot = u32(number)
			}
		}
	}
	return budget
}

// The variables a new session is given: the client's own, without those that are
// between the product's processes.
launch_env :: proc(variables: wire.Texts, allocator := context.allocator) -> wire.Texts {
	return wire.Texts(slice.filter(([]wire.Text)(variables), proc(variable: wire.Text) -> bool {
			return !strings.has_prefix(variable.name, "PRIME_AGENT_INTERNAL_")
		}, allocator))
}

@(init, private)
declare_update_rules :: proc "contextless" () {
	wire.declare(Roster_Session_Kind, {spelling = .Kebab})
}
