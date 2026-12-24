/*
The old daemon's wire: JSON frames between a client and the daemon an earlier
release left running, with the records the update of a running daemon keeps on
disk. What the runtime daemon speaks is `pa:wire2`.

Unions name their frames by a constant, `type` unless they say otherwise, and
every frame keeps the members it does not know (`rest`).
*/
package daemon

import "core:slice"

import "pa:ai"
import "pa:json"
import "pa:session"
import "pa:wire"

PROTOCOL_NAME :: "prime-agent.daemon"
PROTOCOL_VERSION :: 7
SCHEMA_REVISION :: 30
SCHEMA_ID :: "protocol-7-schema-30-8e4b17c2a9f5"

Protocol :: struct {
	name:    string,
	version: u64,
}

// What a client sends: a command, or one in an envelope.
Client_Frame :: union {
	Command,
	Command_Envelope,
}

Command_Envelope :: struct {
	type:      Envelope_Type,
	id:        string,
	protocol:  Protocol,
	client_id: Maybe(string),
	command:   Command,
}

// Always written: an envelope is no variant that a member tells from a command.
Envelope_Type :: enum {
	Command,
}

// What every command has.
Request :: struct {
	id:   Maybe(string),
	rest: json.Value `wire:",flatten"`,
}

// What a command to one session has.
On_Session :: struct {
	using request:     Request,
	active_session_id: string,
}

// How a message is given to a session.
Prompt_Input :: struct {
	content:                 json.Value `wire:",omit"`,
	images:                  json.Value `wire:",omit"`,
	// For a session that is running a turn; without it the message is refused.
	streaming_behavior:      Maybe(Streaming_Behavior),
	queue_if_busy:           Maybe(bool),
	expand_prompt_templates: Maybe(bool),
	source:                  json.Value `wire:",omit"`,
	agent_message_id:        Maybe(string),
	custom_message:          json.Value `wire:",omit"`,
	queue_key:               Maybe(string),
	prefix_messages:         json.Value `wire:",omit"`,
	admission_id:            Maybe(string),
	rlm_notice_nonce:        Maybe(string),
}

// What a prompt does while a turn runs.
Streaming_Behavior :: enum {
	Steer,
	Follow_Up,
}

// The part of a transcript to read.
Transcript_Page :: union {
	From_End,
	From_Start,
}

From_End :: struct {
	_:      struct {} `wire:"from,const=end"`,
	before: Maybe(string),
	limit:  uint,
}

From_Start :: struct {
	_:     struct {} `wire:"from,const=start"`,
	after: Maybe(string),
	until: Maybe(string),
	limit: uint,
}

// Whether a page may hold more than the end of the transcript.
reads_history :: proc(page: Transcript_Page) -> bool {
	from_end, is_from_end := page.(From_End)
	return !is_from_end || from_end.before != nil
}

Lifecycle :: enum {
	Resident,
	// Ends with the client that made it.
	Client_Owned,
}

Cycle_Direction :: enum {
	Forward,
	Backward,
}

Fork_Position :: enum {
	Before,
	At,
}

// Whether a command may change something. One this release does not know may.
is_mutating :: proc(command: string) -> bool {
	return !slice.contains(READ_ONLY_COMMANDS[:], command)
}

// Whether a command is still taken while an update waits for running turns to end:
// those that end one.
ends_a_run :: proc(command: string) -> bool {
	switch command {
	case "abort",
	     "abort_bash",
	     "kill_kernel_bash",
	     "abort_branch_summary",
	     "abort_compaction",
	     "abort_retry":
		return true
	}
	return false
}

@(private = "file", rodata)
READ_ONLY_COMMANDS := [?]string {
	"ack_result",
	"list",
	"list_saved_sessions",
	"list_agent_peers",
	"provider_admission_acquire",
	"provider_admission_release",
	"get_direct_worker_transport",
	"attach",
	"reattach",
	"roster_subscribe",
	"roster_unsubscribe",
	"agent_traffic_subscribe",
	"agent_traffic_unsubscribe",
	"worker_agent_traffic",
	"agent_messages_status",
	"wait_for_idle",
	"list_kernel_bash",
	"tail_kernel_bash",
	"list_persistent_shells",
	"tail_persistent_shell",
	"get_session_header",
	"get_state",
	"get_connection_state",
	"get_messages",
	"get_session_messages",
	"get_rlm_children",
	"get_session_stats",
	"get_context_tree",
	"get_context_breakdown",
	"get_commands",
	"get_resource_snapshot",
	"get_mcp_connections",
	"get_model_catalog",
	"get_available_models",
	"get_queue",
	"get_usage",
	"cron_list",
	"heartbeats_list",
	"update_restore_status",
	"heartbeat_get",
	"get_session_context",
	"get_session_tree",
	"get_user_messages_for_forking",
	"get_last_assistant_text",
	"get_system_prompt",
	"get_rlm_max_depth_status",
	"get_tool_definition",
}

@(init, private)
declare_command_rules :: proc "contextless" () {
	wire.declare(Lifecycle, {spelling = .Snake})
}

Command :: union {
	List,
	List_Saved_Sessions,
	Roster_Subscribe,
	Roster_Unsubscribe,
	Agent_Traffic_Subscribe,
	Agent_Traffic_Unsubscribe,
	Create,
	Attach,
	Reattach,
	Detach,
	Complete_Owned_Session,
	Promote_Owned_Session,
	Kill,
	Rename,
	Prompt,
	Cancel_Prompt_Admission,
	Prompt_And_Wait,
	Steer,
	Follow_Up,
	Restore_Next_Turn,
	Restore_Actions,
	Append_Custom_Message,
	Resume_Queue,
	Send_Message,
	Agent_Messages_Status,
	Agent_Messages_Pause,
	Agent_Messages_Resume,
	Agent_Messages_Clear,
	Abort,
	Abort_And_Send_Queued,
	Start_Side_Question,
	Abort_Side_Question,
	Record_Better_Outcome,
	Answer_Question,
	Execute_Bash,
	Abort_Bash,
	List_Kernel_Bash,
	Tail_Kernel_Bash,
	Kill_Kernel_Bash,
	List_Persistent_Shells,
	Tail_Persistent_Shell,
	Kill_Persistent_Shell,
	Cancel_Rlm_Child,
	Delete_Rlm_Subagent,
	Wait_For_Idle,
	Wait_For_Headless_Completion,
	Get_Session_Header,
	Get_State,
	Get_Connection_State,
	Get_Messages,
	Get_Session_Messages,
	Get_Rlm_Children,
	Get_Session_Stats,
	Get_Context_Tree,
	Get_Context_Breakdown,
	Get_Commands,
	Get_Resource_Snapshot,
	Get_Mcp_Connections,
	Set_Mcp_Static_Token,
	Remove_Mcp_Connection,
	Replace_Acp_Mcp_Servers,
	Get_Model_Catalog,
	Get_Available_Models,
	Get_Queue,
	Mutate_Queued_Message,
	Clear_Queue,
	Abort_And_Clear_Queue,
	Acquire_Session_Input_Pause,
	Release_Session_Input_Pause,
	Get_Usage,
	Cron_List,
	Heartbeats_List,
	Heartbeat_Manage,
	Cron_Add,
	Cron_Cancel,
	Heartbeat_Get,
	Heartbeat_Set,
	Heartbeat_Update,
	Set_Model,
	Cycle_Model,
	Set_Scoped_Models,
	Set_Thinking_Level,
	Set_Service_Tier,
	Cycle_Thinking_Level,
	Set_Transport,
	Set_Steering_Mode,
	Set_Follow_Up_Mode,
	Set_Auto_Compaction,
	Set_Auto_Retry,
	Compact,
	Refine,
	Abort_Compaction,
	Abort_Branch_Summary,
	Abort_Retry,
	Execute_Bash_And_Wait,
	Reload,
	New_Session,
	Switch_Session,
	Fork,
	Navigate_Tree,
	Import_Jsonl,
	Export_Html,
	Export_Jsonl,
	Set_Session_Name,
	Get_Rlm_Max_Depth_Status,
	Set_Rlm_Max_Depth,
	Rename_Saved_Session,
	Delete_Saved_Session,
	Get_Session_Context,
	Get_Session_Tree,
	Get_User_Messages_For_Forking,
	Get_Last_Assistant_Text,
	Get_System_Prompt,
	Get_Tool_Definition,
	Set_Session_Entry_Label,
	Mark_Anthropic_Warning_Shown,
	Prepare_Update_Restart,
	Commit_Update_Restart,
	Update_Restore_Status,
	Restart,
	Shutdown,
}

List :: struct {
	_:                    struct {} `wire:"type,const=list"`,
	using request:        Request,
	all:                  Maybe(bool),
	cwd:                  Maybe(string),
	session_dir:          Maybe(string),
	include_client_owned: Maybe(bool),
}

List_Saved_Sessions :: struct {
	_:                 struct {} `wire:"type,const=list_saved_sessions"`,
	using request:     Request,
	active_session_id: Maybe(string),
	cwd:               Maybe(string),
	session_dir:       Maybe(string),
	scope:             json.Value `wire:",optional"`,
	limit:             Maybe(u64),
	cursor:            Maybe(string),
}

Roster_Subscribe :: struct {
	_:             struct {} `wire:"type,const=roster_subscribe"`,
	using request: Request,
}

Roster_Unsubscribe :: struct {
	_:             struct {} `wire:"type,const=roster_unsubscribe"`,
	using request: Request,
}

Agent_Traffic_Subscribe :: struct {
	_:             struct {} `wire:"type,const=agent_traffic_subscribe"`,
	using request: Request,
}

Agent_Traffic_Unsubscribe :: struct {
	_:             struct {} `wire:"type,const=agent_traffic_unsubscribe"`,
	using request: Request,
}

Create :: struct {
	_:                  struct {} `wire:"type,const=create"`,
	using request:      Request,
	session_path:       Maybe(string),
	continue_recent:    Maybe(bool),
	no_session:         Maybe(bool),
	name:               Maybe(string),
	config:             json.Value `wire:",omit"`,
	telemetry_disabled: Maybe(bool),
	runtime_metadata:   json.Value `wire:",omit"`,
	lifecycle:          Maybe(Lifecycle),
	env:                Maybe(wire.Texts) `fmt:"-"`,
	launch_env:         Maybe(wire.Texts) `fmt:"-"`,
}

Attach :: struct {
	_:                  struct {} `wire:"type,const=attach"`,
	using on:           On_Session,
	client_id:          Maybe(string),
	capabilities:       Maybe([]string),
	resume_cursor:      Maybe(Resume_Cursor),
	telemetry_disabled: Maybe(bool),
	recovery_config:    json.Value `wire:",omit"`,
	env:                Maybe(wire.Texts) `fmt:"-"`,
	launch_env:         Maybe(wire.Texts) `fmt:"-"`,
}

Reattach :: struct {
	_:                        struct {} `wire:"type,const=reattach"`,
	using on:                 On_Session,
	target_active_session_id: string,
	client_id:                Maybe(string),
	capabilities:             Maybe([]string),
	resume_cursor:            Maybe(Resume_Cursor),
	telemetry_disabled:       Maybe(bool),
	recovery_config:          json.Value `wire:",omit"`,
	env:                      Maybe(wire.Texts) `fmt:"-"`,
	launch_env:               Maybe(wire.Texts) `fmt:"-"`,
}

Detach :: struct {
	_:                 struct {} `wire:"type,const=detach"`,
	using request:     Request,
	active_session_id: Maybe(string),
}

Complete_Owned_Session :: struct {
	_:        struct {} `wire:"type,const=complete_owned_session"`,
	using on: On_Session,
}

Promote_Owned_Session :: struct {
	_:        struct {} `wire:"type,const=promote_owned_session"`,
	using on: On_Session,
}

Kill :: struct {
	_:        struct {} `wire:"type,const=kill"`,
	using on: On_Session,
}

Rename :: struct {
	_:          struct {} `wire:"type,const=rename"`,
	using on:   On_Session,
	name:       string,
	renamed_by: Maybe(string),
}

Prompt :: struct {
	_:           struct {} `wire:"type,const=prompt"`,
	using on:    On_Session,
	message:     string,
	using input: Prompt_Input,
}

Cancel_Prompt_Admission :: struct {
	_:            struct {} `wire:"type,const=cancel_prompt_admission"`,
	using on:     On_Session,
	admission_id: string,
	cancel_owned: Maybe(bool),
}

Prompt_And_Wait :: struct {
	_:           struct {} `wire:"type,const=prompt_and_wait"`,
	using on:    On_Session,
	message:     string,
	using input: Prompt_Input,
}

Steer :: struct {
	_:           struct {} `wire:"type,const=steer"`,
	using on:    On_Session,
	message:     string,
	using input: Prompt_Input,
}

Follow_Up :: struct {
	_:           struct {} `wire:"type,const=follow_up"`,
	using on:    On_Session,
	message:     string,
	using input: Prompt_Input,
}

Restore_Next_Turn :: struct {
	_:        struct {} `wire:"type,const=restore_next_turn"`,
	using on: On_Session,
	messages: []session.Agent_Message,
}

Restore_Actions :: struct {
	_:        struct {} `wire:"type,const=restore_actions"`,
	using on: On_Session,
	snapshot: json.Value,
}

Append_Custom_Message :: struct {
	_:        struct {} `wire:"type,const=append_custom_message"`,
	using on: On_Session,
	message:  json.Value,
}

Resume_Queue :: struct {
	_:        struct {} `wire:"type,const=resume_queue"`,
	using on: On_Session,
}

Send_Message :: struct {
	_:                        struct {} `wire:"type,const=send_message"`,
	using request:            Request,
	target_active_session_id: string,
	message:                  string,
	from_active_session_id:   Maybe(string),
	agent_origin:             Maybe(bool),
	delivery_mode:            json.Value `wire:",omit"`,
}

Agent_Messages_Status :: struct {
	_:                 struct {} `wire:"type,const=agent_messages_status"`,
	using request:     Request,
	active_session_id: Maybe(string),
}

Agent_Messages_Pause :: struct {
	_:                 struct {} `wire:"type,const=agent_messages_pause"`,
	using request:     Request,
	active_session_id: Maybe(string),
}

Agent_Messages_Resume :: struct {
	_:                 struct {} `wire:"type,const=agent_messages_resume"`,
	using request:     Request,
	active_session_id: Maybe(string),
}

Agent_Messages_Clear :: struct {
	_:        struct {} `wire:"type,const=agent_messages_clear"`,
	using on: On_Session,
}

Abort :: struct {
	_:        struct {} `wire:"type,const=abort"`,
	using on: On_Session,
}

Abort_And_Send_Queued :: struct {
	_:        struct {} `wire:"type,const=abort_and_send_queued"`,
	using on: On_Session,
}

Start_Side_Question :: struct {
	_:                struct {} `wire:"type,const=start_side_question"`,
	using on:         On_Session,
	side_question_id: string `wire:",optional"`,
	question:         string `wire:",optional"`,
	previous_turns:   json.Value `wire:",omit"`,
	kind:             Maybe(session.Side_Run_Kind),
}

Abort_Side_Question :: struct {
	_:                struct {} `wire:"type,const=abort_side_question"`,
	using on:         On_Session,
	side_question_id: string `wire:",optional"`,
}

Record_Better_Outcome :: struct {
	_:        struct {} `wire:"type,const=record_better_outcome"`,
	using on: On_Session,
	outcome:  session.Composer_Outcome,
}

Answer_Question :: struct {
	_:           struct {} `wire:"type,const=answer_question"`,
	using on:    On_Session,
	question_id: string,
	reply:       session.Question_Reply,
}

Execute_Bash :: struct {
	_:                    struct {} `wire:"type,const=execute_bash"`,
	using on:             On_Session,
	command:              string,
	exclude_from_context: Maybe(bool),
	transient:            Maybe(bool),
	run_id:               Maybe(string),
}

Abort_Bash :: struct {
	_:        struct {} `wire:"type,const=abort_bash"`,
	using on: On_Session,
}

List_Kernel_Bash :: struct {
	_:        struct {} `wire:"type,const=list_kernel_bash"`,
	using on: On_Session,
}

Tail_Kernel_Bash :: struct {
	_:           struct {} `wire:"type,const=tail_kernel_bash"`,
	using on:    On_Session,
	activity_id: string,
	lines:       Maybe(u32),
}

Kill_Kernel_Bash :: struct {
	_:           struct {} `wire:"type,const=kill_kernel_bash"`,
	using on:    On_Session,
	activity_id: string,
}

List_Persistent_Shells :: struct {
	_:             struct {} `wire:"type,const=list_persistent_shells"`,
	using request: Request,
}

Tail_Persistent_Shell :: struct {
	_:             struct {} `wire:"type,const=tail_persistent_shell"`,
	using request: Request,
	shell_id:      string,
	lines:         u32,
}

Kill_Persistent_Shell :: struct {
	_:             struct {} `wire:"type,const=kill_persistent_shell"`,
	using request: Request,
	shell_id:      string,
}

Cancel_Rlm_Child :: struct {
	_:        struct {} `wire:"type,const=cancel_rlm_child"`,
	using on: On_Session,
	child_id: string,
}

Delete_Rlm_Subagent :: struct {
	_:        struct {} `wire:"type,const=delete_rlm_subagent"`,
	using on: On_Session,
	child_id: string,
}

Wait_For_Idle :: struct {
	_:                       struct {} `wire:"type,const=wait_for_idle"`,
	using on:                On_Session,
	wait_for_rlm_quiescence: Maybe(bool),
	timeout_ms:              Maybe(u64),
}

Wait_For_Headless_Completion :: struct {
	_:                       struct {} `wire:"type,const=wait_for_headless_completion"`,
	using on:                On_Session,
	wait_for_rlm_quiescence: Maybe(bool),
}

Get_Session_Header :: struct {
	_:        struct {} `wire:"type,const=get_session_header"`,
	using on: On_Session,
}

Get_State :: struct {
	_:        struct {} `wire:"type,const=get_state"`,
	using on: On_Session,
}

Get_Connection_State :: struct {
	_:        struct {} `wire:"type,const=get_connection_state"`,
	using on: On_Session,
}

Get_Messages :: struct {
	_:            struct {} `wire:"type,const=get_messages"`,
	using on:     On_Session,
	page:         Maybe(Transcript_Page),
	capabilities: Maybe([]string),
}

Get_Session_Messages :: struct {
	_:            struct {} `wire:"type,const=get_session_messages"`,
	using on:     On_Session,
	start:        i64,
	limit:        u64,
	roles:        []string,
	session_file: Maybe(string),
}

Get_Rlm_Children :: struct {
	_:        struct {} `wire:"type,const=get_rlm_children"`,
	using on: On_Session,
}

Get_Session_Stats :: struct {
	_:        struct {} `wire:"type,const=get_session_stats"`,
	using on: On_Session,
}

Get_Context_Tree :: struct {
	_:        struct {} `wire:"type,const=get_context_tree"`,
	using on: On_Session,
}

Get_Context_Breakdown :: struct {
	_:        struct {} `wire:"type,const=get_context_breakdown"`,
	using on: On_Session,
}

Get_Commands :: struct {
	_:        struct {} `wire:"type,const=get_commands"`,
	using on: On_Session,
}

Get_Resource_Snapshot :: struct {
	_:        struct {} `wire:"type,const=get_resource_snapshot"`,
	using on: On_Session,
}

Get_Mcp_Connections :: struct {
	_:        struct {} `wire:"type,const=get_mcp_connections"`,
	using on: On_Session,
}

Set_Mcp_Static_Token :: struct {
	_:        struct {} `wire:"type,const=set_mcp_static_token"`,
	using on: On_Session,
	server:   string,
	token:    string `fmt:"-"`,
}

Remove_Mcp_Connection :: struct {
	_:        struct {} `wire:"type,const=remove_mcp_connection"`,
	using on: On_Session,
	server:   string,
}

Replace_Acp_Mcp_Servers :: struct {
	_:        struct {} `wire:"type,const=replace_acp_mcp_servers"`,
	using on: On_Session,
	owner_id: string,
	servers:  json.Value,
}

Get_Model_Catalog :: struct {
	_:        struct {} `wire:"type,const=get_model_catalog"`,
	using on: On_Session,
}

Get_Available_Models :: struct {
	_:        struct {} `wire:"type,const=get_available_models"`,
	using on: On_Session,
}

Get_Queue :: struct {
	_:        struct {} `wire:"type,const=get_queue"`,
	using on: On_Session,
}

Mutate_Queued_Message :: struct {
	_:             struct {} `wire:"type,const=mutate_queued_message"`,
	using on:      On_Session,
	lane:          json.Value,
	index:         u64,
	expected_text: string,
	mutation:      json.Value,
}

Clear_Queue :: struct {
	_:        struct {} `wire:"type,const=clear_queue"`,
	using on: On_Session,
}

Abort_And_Clear_Queue :: struct {
	_:        struct {} `wire:"type,const=abort_and_clear_queue"`,
	using on: On_Session,
}

Acquire_Session_Input_Pause :: struct {
	_:         struct {} `wire:"type,const=acquire_session_input_pause"`,
	using on:  On_Session,
	lease_key: string,
}

Release_Session_Input_Pause :: struct {
	_:        struct {} `wire:"type,const=release_session_input_pause"`,
	using on: On_Session,
	pause_id: string,
}

Get_Usage :: struct {
	_:             struct {} `wire:"type,const=get_usage"`,
	using request: Request,
	section:       session.Usage_Section,
	force_refresh: Maybe(bool),
}

Cron_List :: struct {
	_:                 struct {} `wire:"type,const=cron_list"`,
	using request:     Request,
	active_session_id: Maybe(string),
	include_inactive:  Maybe(bool),
}

Heartbeats_List :: struct {
	_:                 struct {} `wire:"type,const=heartbeats_list"`,
	using request:     Request,
	active_session_id: Maybe(string),
}

Heartbeat_Manage :: struct {
	_:        struct {} `wire:"type,const=heartbeat_manage"`,
	using on: On_Session,
	job_id:   string,
	action:   json.Value,
}

Cron_Add :: struct {
	_:                     struct {} `wire:"type,const=cron_add"`,
	using on:              On_Session,
	schedule:              string,
	prompt:                string,
	promote_owned_session: Maybe(bool),
}

Cron_Cancel :: struct {
	_:                 struct {} `wire:"type,const=cron_cancel"`,
	using request:     Request,
	active_session_id: Maybe(string),
	job_id:            string,
}

Heartbeat_Get :: struct {
	_:        struct {} `wire:"type,const=heartbeat_get"`,
	using on: On_Session,
}

Heartbeat_Set :: struct {
	_:                     struct {} `wire:"type,const=heartbeat_set"`,
	using on:              On_Session,
	schedule:              string,
	prompt:                string,
	delivery_mode:         json.Value `wire:",omit"`,
	promote_owned_session: Maybe(bool),
}

Heartbeat_Update :: struct {
	_:        struct {} `wire:"type,const=heartbeat_update"`,
	using on: On_Session,
	action:   json.Value,
}

Set_Model :: struct {
	_:        struct {} `wire:"type,const=set_model"`,
	using on: On_Session,
	provider: string,
	model_id: string,
}

Cycle_Model :: struct {
	_:         struct {} `wire:"type,const=cycle_model"`,
	using on:  On_Session,
	direction: Maybe(Cycle_Direction),
}

Set_Scoped_Models :: struct {
	_:             struct {} `wire:"type,const=set_scoped_models"`,
	using on:      On_Session,
	scoped_models: json.Value,
}

Set_Thinking_Level :: struct {
	_:        struct {} `wire:"type,const=set_thinking_level"`,
	using on: On_Session,
	level:    string `wire:",optional"`,
}

Set_Service_Tier :: struct {
	_:            struct {} `wire:"type,const=set_service_tier"`,
	using on:     On_Session,
	service_tier: Maybe(ai.Service_Tier) `wire:",nullable"`,
}

Cycle_Thinking_Level :: struct {
	_:        struct {} `wire:"type,const=cycle_thinking_level"`,
	using on: On_Session,
}

Set_Transport :: struct {
	_:         struct {} `wire:"type,const=set_transport"`,
	using on:  On_Session,
	transport: ai.Transport,
}

Set_Steering_Mode :: struct {
	_:        struct {} `wire:"type,const=set_steering_mode"`,
	using on: On_Session,
	mode:     json.Value,
}

Set_Follow_Up_Mode :: struct {
	_:        struct {} `wire:"type,const=set_follow_up_mode"`,
	using on: On_Session,
	mode:     json.Value,
}

Set_Auto_Compaction :: struct {
	_:        struct {} `wire:"type,const=set_auto_compaction"`,
	using on: On_Session,
	enabled:  bool,
}

Set_Auto_Retry :: struct {
	_:        struct {} `wire:"type,const=set_auto_retry"`,
	using on: On_Session,
	enabled:  bool,
}

Compact :: struct {
	_:                   struct {} `wire:"type,const=compact"`,
	using on:            On_Session,
	custom_instructions: Maybe(string),
}

Refine :: struct {
	_:            struct {} `wire:"type,const=refine"`,
	using on:     On_Session,
	instructions: Maybe(string),
	rollback_id:  Maybe(string),
	global:       Maybe(bool),
}

Abort_Compaction :: struct {
	_:        struct {} `wire:"type,const=abort_compaction"`,
	using on: On_Session,
}

Abort_Branch_Summary :: struct {
	_:        struct {} `wire:"type,const=abort_branch_summary"`,
	using on: On_Session,
}

Abort_Retry :: struct {
	_:        struct {} `wire:"type,const=abort_retry"`,
	using on: On_Session,
}

Execute_Bash_And_Wait :: struct {
	_:        struct {} `wire:"type,const=execute_bash_and_wait"`,
	using on: On_Session,
	command:  string,
}

Reload :: struct {
	_:        struct {} `wire:"type,const=reload"`,
	using on: On_Session,
}

New_Session :: struct {
	_:              struct {} `wire:"type,const=new_session"`,
	using on:       On_Session,
	parent_session: Maybe(string),
}

Switch_Session :: struct {
	_:            struct {} `wire:"type,const=switch_session"`,
	using on:     On_Session,
	session_path: string,
	cwd_override: Maybe(string),
}

Fork :: struct {
	_:        struct {} `wire:"type,const=fork"`,
	using on: On_Session,
	entry_id: string,
	position: Maybe(Fork_Position),
}

Navigate_Tree :: struct {
	_:                    struct {} `wire:"type,const=navigate_tree"`,
	using on:             On_Session,
	target_id:            string,
	summarize:            Maybe(bool),
	custom_instructions:  Maybe(string),
	replace_instructions: Maybe(bool),
	label:                Maybe(string),
	restore_files:        Maybe(bool),
	files_only:           Maybe(bool),
}

Import_Jsonl :: struct {
	_:            struct {} `wire:"type,const=import_jsonl"`,
	using on:     On_Session,
	input_path:   string,
	cwd_override: Maybe(string),
}

Export_Html :: struct {
	_:           struct {} `wire:"type,const=export_html"`,
	using on:    On_Session,
	output_path: Maybe(string),
}

Export_Jsonl :: struct {
	_:           struct {} `wire:"type,const=export_jsonl"`,
	using on:    On_Session,
	output_path: Maybe(string),
}

Set_Session_Name :: struct {
	_:            struct {} `wire:"type,const=set_session_name"`,
	using on:     On_Session,
	name:         string,
	worker_token: Maybe(string) `fmt:"-"`,
}

Get_Rlm_Max_Depth_Status :: struct {
	_:        struct {} `wire:"type,const=get_rlm_max_depth_status"`,
	using on: On_Session,
}

Set_Rlm_Max_Depth :: struct {
	_:         struct {} `wire:"type,const=set_rlm_max_depth"`,
	using on:  On_Session,
	max_depth: u64,
	global:    Maybe(bool),
}

Rename_Saved_Session :: struct {
	_:                 struct {} `wire:"type,const=rename_saved_session"`,
	using request:     Request,
	active_session_id: Maybe(string),
	session_path:      string,
	name:              string,
}

Delete_Saved_Session :: struct {
	_:                 struct {} `wire:"type,const=delete_saved_session"`,
	using request:     Request,
	active_session_id: Maybe(string),
	session_path:      string,
}

Get_Session_Context :: struct {
	_:        struct {} `wire:"type,const=get_session_context"`,
	using on: On_Session,
}

Get_Session_Tree :: struct {
	_:        struct {} `wire:"type,const=get_session_tree"`,
	using on: On_Session,
}

Get_User_Messages_For_Forking :: struct {
	_:        struct {} `wire:"type,const=get_user_messages_for_forking"`,
	using on: On_Session,
}

Get_Last_Assistant_Text :: struct {
	_:        struct {} `wire:"type,const=get_last_assistant_text"`,
	using on: On_Session,
}

Get_System_Prompt :: struct {
	_:        struct {} `wire:"type,const=get_system_prompt"`,
	using on: On_Session,
}

Get_Tool_Definition :: struct {
	_:        struct {} `wire:"type,const=get_tool_definition"`,
	using on: On_Session,
	name:     string,
}

Set_Session_Entry_Label :: struct {
	_:        struct {} `wire:"type,const=set_session_entry_label"`,
	using on: On_Session,
	entry_id: string,
	label:    Maybe(string),
}

Mark_Anthropic_Warning_Shown :: struct {
	_:        struct {} `wire:"type,const=mark_anthropic_warning_shown"`,
	using on: On_Session,
}

Prepare_Update_Restart :: struct {
	_:             struct {} `wire:"type,const=prepare_update_restart"`,
	using request: Request,
	update_id:     Maybe(string),
}

Commit_Update_Restart :: struct {
	_:             struct {} `wire:"type,const=commit_update_restart"`,
	using request: Request,
	update_id:     Maybe(string),
}

Update_Restore_Status :: struct {
	_:             struct {} `wire:"type,const=update_restore_status"`,
	using request: Request,
	update_id:     Maybe(string),
}

Restart :: struct {
	_:             struct {} `wire:"type,const=restart"`,
	using request: Request,
}

Shutdown :: struct {
	_:             struct {} `wire:"type,const=shutdown"`,
	using request: Request,
	force:         Maybe(bool),
}
