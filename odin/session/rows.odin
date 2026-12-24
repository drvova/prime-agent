/*
What a session is made of: the rows of its transcript, and what it keeps and
shows beside them (its goal, its list of things to do, a question it asked, what
it spent and how full its context is).

A transcript is JSON lines: a header, then one row a line, each naming the row
before it on its branch. A row's timestamp is ISO 8601, a message's Unix
milliseconds.
*/
package session

import "pa:ai"
import "pa:json"
import "pa:wire"

Git_Context :: struct {
	repo_url: Maybe(string),
	commit:   Maybe(string),
	branch:   Maybe(string),
}

// The one name of a session's files, so never a path.
Session_Id :: distinct string

Header :: struct {
	_:              struct {} `wire:"type,const=session"`,
	version:        Maybe(u32),
	id:             Session_Id,
	timestamp:      string,
	cwd:            string,
	parent_session: Maybe(string),
	// How many sessions deep it was spawned: 0 for one a user started.
	rlm_depth:      Maybe(u64),
	git:            Maybe(Git_Context),
	// The settings profile the session runs under.
	profile:        json.Value `wire:",omit"`,
	// A `Credential_Pin`.
	credential:     json.Value `wire:",omit"`,
	rest:           json.Value `wire:",flatten"`,
}

// The account a session's requests are made with.
Credential_Pin :: struct {
	provider: string,
	id:       string,
	label:    string,
}

// None when the header has none or one that cannot be read.
credential_pin :: proc(header: Header) -> (pin: Credential_Pin, ok: bool) {
	ok = wire.decode(header.credential, &pin)
	return pin, ok
}

// A command the user ran, with `!`.
Bash_Execution_Message :: struct {
	_:                    struct {} `wire:"role,const=bashExecution"`,
	command:              string,
	output:               string,
	exit_code:            Maybe(i64),
	cancelled:            bool,
	truncated:            bool,
	full_output_path:     Maybe(string),
	timestamp:            u64,
	exclude_from_context: Maybe(bool),
}

Custom_Message :: struct {
	_:           struct {} `wire:"role,const=custom"`,
	custom_type: string,
	content:     ai.User_Content,
	display:     bool,
	details:     json.Value `wire:",omit"`,
	timestamp:   u64 `wire:",clock"`,
	rest:        json.Value `wire:",flatten"`,
}

// What stands for a branch that was left.
Branch_Summary_Message :: struct {
	_:         struct {} `wire:"role,const=branchSummary"`,
	summary:   string,
	from_id:   string,
	timestamp: u64,
}

// What stands for the messages before a compaction.
Compaction_Summary_Message :: struct {
	_:                         struct {} `wire:"role,const=compactionSummary"`,
	summary:                   string,
	tokens_before:             u64,
	retained_message_count:    Maybe(u64),
	custom_instructions:       Maybe(string),
	harness_digest:            Maybe(string),
	harness_state_fingerprint: Maybe(string),
	native:                    Maybe(ai.Native_Compaction),
	timestamp:                 u64,
}

Agent_Message :: union {
	ai.User_Message,
	ai.Assistant_Message,
	ai.Tool_Result_Message,
	Bash_Execution_Message,
	Custom_Message,
	Branch_Summary_Message,
	Compaction_Summary_Message,
}

// What every row but the header has.
Row_Base :: struct {
	id:        Maybe(string) `wire:",nullable"`,
	parent_id: Maybe(string) `wire:",nullable"`,
	timestamp: Maybe(string) `wire:",nullable"`,
	rest:      json.Value `wire:",flatten"`,
}

Row :: union {
	Header,
	Message_Row,
	Tool_Started_Row,
	Tool_Progress_Row,
	Thinking_Level_Row,
	Service_Tier_Row,
	Model_Row,
	Compaction_Row,
	Branch_Summary_Row,
	Custom_Row,
	Child_Usage_Row,
	Label_Row,
	Session_Info_Row,
	Session_State_Row,
	Git_State_Row,
	Custom_Message_Row,
	Unknown_Row,
}

Message_Row :: struct {
	_:          struct {} `wire:"type,const=message"`,
	message:    Agent_Message,
	using base: Row_Base,
}

Tool_Started_Row :: struct {
	_:            struct {} `wire:"type,const=tool_started"`,
	tool_call_id: string,
	tool_name:    string,
	args:         json.Value,
	using base:   Row_Base,
}

Tool_Progress_Row :: struct {
	_:            struct {} `wire:"type,const=tool_progress"`,
	tool_call_id: string,
	tool_name:    string,
	elapsed_ms:   u64,
	using base:   Row_Base,
}

Thinking_Level_Row :: struct {
	_:              struct {} `wire:"type,const=thinking_level_change"`,
	thinking_level: string,
	using base:     Row_Base,
}

Service_Tier_Row :: struct {
	_:            struct {} `wire:"type,const=service_tier_change"`,
	service_tier: Maybe(ai.Service_Tier) `wire:",nullable"`,
	using base:   Row_Base,
}

Model_Row :: struct {
	_:          struct {} `wire:"type,const=model_change"`,
	provider:   string,
	model_id:   string,
	using base: Row_Base,
}

Compaction_Row :: struct {
	_:                         struct {} `wire:"type,const=compaction"`,
	summary:                   string,
	first_kept_entry_id:       string,
	tokens_before:             u64,
	details:                   json.Value `wire:",omit"`,
	from_hook:                 Maybe(bool),
	custom_instructions:       Maybe(string),
	usage:                     Maybe(ai.Usage),
	harness_digest:            Maybe(string),
	harness_state_fingerprint: Maybe(string),
	native:                    Maybe(ai.Native_Compaction),
	using base:                Row_Base,
}

Branch_Summary_Row :: struct {
	_:          struct {} `wire:"type,const=branch_summary"`,
	from_id:    string,
	summary:    string,
	details:    json.Value `wire:",omit"`,
	from_hook:  Maybe(bool),
	usage:      Maybe(ai.Usage),
	provider:   Maybe(string),
	model_id:   Maybe(string),
	using base: Row_Base,
}

// Something kept in the transcript that no model reads.
Custom_Row :: struct {
	_:           struct {} `wire:"type,const=custom"`,
	custom_type: string,
	data:        json.Value `wire:",omit"`,
	using base:  Row_Base,
}

// What a spawned session spent, on the row that spawned it.
Child_Usage_Row :: struct {
	_:               struct {} `wire:"type,const=child_usage_attributed"`,
	target_id:       string,
	child_usage:     ai.Usage,
	aggregate_usage: ai.Usage,
	origin:          Maybe(Child_Usage_Origin),
	using base:      Row_Base,
}

Child_Usage_Origin :: enum {
	Spawn_Task,
	Agent_Message,
	Direct_User,
}

Label_Row :: struct {
	_:          struct {} `wire:"type,const=label"`,
	target_id:  string,
	label:      Maybe(string),
	using base: Row_Base,
}

Session_Info_Row :: struct {
	_:          struct {} `wire:"type,const=session_info"`,
	name:       Maybe(string),
	using base: Row_Base,
}

Session_State_Row :: struct {
	_:          struct {} `wire:"type,const=session_state"`,
	state:      struct {
		status: enum {
			Active,
			Archived,
			Crash,
		},
	},
	using base: Row_Base,
}

Git_State_Row :: struct {
	_:          struct {} `wire:"type,const=git_state"`,
	git:        Git_Context,
	using base: Row_Base,
}

// A row that is also a message.
Custom_Message_Row :: struct {
	_:           struct {} `wire:"type,const=custom_message"`,
	custom_type: string,
	content:     ai.User_Content,
	details:     json.Value `wire:",omit"`,
	display:     bool,
	using base:  Row_Base,
}

// Any other object, and one of a kind above that does not hold what that kind
// does: a transcript loads whatever else it holds, and is written back unchanged.
Unknown_Row :: struct {
	_:       struct {} `wire:",fallback"`,
	members: json.Value `wire:",flatten"`,
}

// The row's own id, its parent's, and its time; "" for what it does not say.
row_place :: proc(row: Row) -> (id, parent_id, timestamp: string) {
	base: Row_Base
	switch r in row {
	case Header:
		return string(r.id), "", r.timestamp
	case Unknown_Row:
		id, _ = json.get(r.members, "id").(string)
		parent_id, _ = json.get(r.members, "parentId").(string)
		timestamp, _ = json.get(r.members, "timestamp").(string)
		return
	case Message_Row:
		base = r.base
	case Tool_Started_Row:
		base = r.base
	case Tool_Progress_Row:
		base = r.base
	case Thinking_Level_Row:
		base = r.base
	case Service_Tier_Row:
		base = r.base
	case Model_Row:
		base = r.base
	case Compaction_Row:
		base = r.base
	case Branch_Summary_Row:
		base = r.base
	case Custom_Row:
		base = r.base
	case Child_Usage_Row:
		base = r.base
	case Label_Row:
		base = r.base
	case Session_Info_Row:
		base = r.base
	case Session_State_Row:
		base = r.base
	case Git_State_Row:
		base = r.base
	case Custom_Message_Row:
		base = r.base
	}
	return base.id.? or_else "", base.parent_id.? or_else "", base.timestamp.? or_else ""
}

is_session_id :: proc(text: string) -> bool {
	switch text {
	case "", ".", "..":
		return false
	}
	for c in transmute([]byte)text {
		if c == '/' || c == '\\' || c == ':' {
			return false
		}
	}
	return true
}

@(init, private)
declare_row_rules :: proc "contextless" () {
	wire.declare(Session_Id, {check = is_session_id})
	wire.declare(Child_Usage_Origin, {spelling = .Snake})
}
