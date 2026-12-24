package agent

import "core:time"

import "pa:abort"
import "pa:json"

Thinking_Level :: enum {
	Off,
	Minimal,
	Low,
	Medium,
	High,
	Xhigh,
	Max,
}

Service_Tier :: enum {
	Auto,
	Default,
	Flex,
	Scale,
	Priority,
}

// How long a provider with explicit cache markers keeps the prompt: `Short` is
// its default, `Long` its extended lifetime, `None` places no markers.
Cache_Retention :: enum {
	None,
	Short,
	Long,
}

Transport :: enum {
	Sse,
	Websocket,
	Websocket_Cached,
	Auto,
}

Loop_Guard_Level :: enum {
	Off,
	Exact,
	Semantic,
}

Tool_Execution_Mode :: enum {
	// Prepared one after another, then run at the same time.
	Parallel,
	Sequential,
}

Stop_Reason :: enum {
	Stop,
	Length,
	Tool_Use,
	Error,
	Aborted,
}

Text_Content :: struct {
	_:              struct {} `wire:"type,const=text"`,
	text:           string,
	text_signature: Maybe(string),
}

Thinking_Content :: struct {
	_:                  struct {} `wire:"type,const=thinking"`,
	thinking:           string,
	thinking_signature: Maybe(string),
	// Safety filters redacted the thinking: its opaque payload is the signature,
	// which goes back to the provider.
	redacted:           Maybe(bool),
}

// `data` is base64.
Image_Content :: struct {
	_:         struct {} `wire:"type,const=image"`,
	data:      string,
	mime_type: string,
}

Tool_Call :: struct {
	_:                 struct {} `wire:"type,const=toolCall"`,
	id:                string,
	name:              string,
	arguments:         json.Value,
	// Google's opaque signature for reusing the thought before the call.
	thought_signature: Maybe(string),
}

Assistant_Content :: union {
	Text_Content,
	Thinking_Content,
	Tool_Call,
}

User_Part :: union {
	Text_Content,
	Image_Content,
}

User_Content :: union #no_nil {
	string,
	[]User_Part,
}

Tool_Result_Content :: union {
	Text_Content,
	Image_Content,
}

Usage_Cost :: struct {
	input:       f64 `wire:",optional"`,
	output:      f64 `wire:",optional"`,
	cache_read:  f64 `wire:",optional"`,
	cache_write: f64 `wire:",optional"`,
	total:       f64 `wire:",optional"`,
}

Usage :: struct {
	input:        u64 `wire:",optional"`,
	output:       u64 `wire:",optional"`,
	cache_read:   u64 `wire:",optional"`,
	cache_write:  u64 `wire:",optional"`,
	total_tokens: u64 `wire:",optional"`,
	cost:         Usage_Cost `wire:",optional"`,
}

// `error` is the error-info object the session reads: `{"message": ...}`.
Diagnostic :: struct {
	kind:      string `wire:"type"`,
	timestamp: i64 `wire:",optional"`,
	error:     json.Value `wire:",omit"`,
	details:   json.Value `wire:",omit"`,
}

User_Message :: struct {
	_:         struct {} `wire:"role,const=user"`,
	content:   User_Content `wire:",optional"`,
	timestamp: i64 `wire:",optional"`,
}

Assistant_Message :: struct {
	_:               struct {} `wire:"role,const=assistant"`,
	content:         []Assistant_Content,
	api:             string `wire:",optional"`,
	provider:        string `wire:",optional"`,
	model:           string `wire:",optional"`,
	// The model that answered, when it is not the one asked for.
	response_model:  Maybe(string),
	response_id:     Maybe(string),
	diagnostics:     Maybe([]Diagnostic),
	usage:           Usage,
	stop_reason:     Stop_Reason,
	// The provider's own reason, when it reads as `Error` here.
	stop_reason_raw: Maybe(string),
	error_message:   Maybe(string),
	timestamp:       i64 `wire:",optional"`,
}

Tool_Result_Message :: struct {
	_:            struct {} `wire:"role,const=toolResult"`,
	tool_call_id: string,
	tool_name:    string,
	content:      []Tool_Result_Content,
	details:      json.Value `wire:",omit"`,
	is_error:     bool,
	timestamp:    i64 `wire:",optional"`,
}

// A host's own row: any role, and whatever else its object holds. A document
// with a standard role that does not fit that role's message reads as one too.
Custom_Message :: struct {
	_:       struct {} `wire:",fallback"`,
	role:    string,
	payload: json.Value `wire:",flatten"`,
}

// What a model reads.
Message :: union {
	User_Message,
	Assistant_Message,
	Tool_Result_Message,
}

// What a transcript holds.
Agent_Message :: union {
	User_Message,
	Assistant_Message,
	Tool_Result_Message,
	Custom_Message,
}

Model :: struct {
	id:                  string,
	name:                string `wire:",optional"`,
	api:                 string,
	provider:            string,
	base_url:            string `wire:"base_url,optional"`,
	reasoning:           bool `wire:",optional"`,
	cost:                Usage_Cost `wire:",optional"`,
	context_window:      u64 `wire:",optional"`,
	max_tokens:          u64 `wire:",optional"`,
	// `max_tokens` was configured, not looked up in the catalog.
	max_tokens_explicit: bool `wire:",omit"`,
}

UNKNOWN_MODEL :: Model {
	id       = "unknown",
	name     = "unknown",
	api      = "unknown",
	provider = "unknown",
}

Agent_Tool_Result :: struct {
	content:   []Tool_Result_Content,
	details:   json.Value `wire:",optional"`,
	// The agent should stop after this batch of calls.
	terminate: Maybe(bool),
}

// A procedure with the data it was made with. Its zero value is no hook.
//
// What a hook, a tool or a stream returns must live until the run ends. Its
// `context.allocator` is the run's arena, so what it allocates there does, and
// nothing allocated there outlives the run.
Hook :: struct($P: typeid) {
	data: rawptr,
	call: P,
}

// A tool the model may call. `params` are the call's arguments after
// `prepare_arguments`, coerced to `parameters` (a JSON Schema) and checked
// against it. `execute` must return soon after `signal` aborts, and may call
// `on_update` from any thread until it returns.
Agent_Tool :: struct {
	name:              string,
	description:       string,
	parameters:        json.Value,
	// How a message with a call to this tool runs its calls; unset, as the run says.
	execution_mode:    Maybe(Tool_Execution_Mode),
	data:              rawptr,
	execute:           proc(
		data: rawptr,
		tool_call_id: string,
		params: json.Value,
		signal: ^abort.Signal,
		on_update: Tool_Update,
	) -> (
		Agent_Tool_Result,
		Error,
	),
	// Optional: rewrites a call's raw arguments before they are checked.
	prepare_arguments: proc(data: rawptr, arguments: json.Value) -> json.Value,
	// Optional: whether a call to `name`, which names no tool, means this one.
	accepts_alias:     proc(data: rawptr, name: string) -> bool,
}

Tool_Update :: Hook(proc(data: rawptr, partial: Agent_Tool_Result))

Agent_Context :: struct {
	system_prompt: string,
	messages:      []Agent_Message,
	tools:         []Agent_Tool,
}

Agent_Start :: struct {}

// The last event of a run, with every message the run produced.
Agent_End :: struct {
	messages: []Agent_Message,
}

Turn_Start :: struct {}

Turn_End :: struct {
	message:      Assistant_Message,
	tool_results: []Tool_Result_Message,
}

Message_Start :: struct {
	message: Agent_Message,
}

// An assistant message as far as it has streamed, and the event that moved it.
Message_Update :: struct {
	message: Assistant_Message,
	event:   Assistant_Message_Event,
}

Message_End :: struct {
	message: Agent_Message,
}

Tool_Execution_Start :: struct {
	tool_call_id: string,
	tool_name:    string,
	args:         json.Value,
}

// A call still runs: sent on `Loop_Config.tool_progress`.
Tool_Execution_Progress :: struct {
	tool_call_id: string,
	tool_name:    string,
	elapsed:      time.Duration,
}

Tool_Execution_Update :: struct {
	tool_call_id:   string,
	tool_name:      string,
	args:           json.Value,
	partial_result: Agent_Tool_Result,
}

Tool_Execution_End :: struct {
	tool_call_id: string,
	tool_name:    string,
	result:       Agent_Tool_Result,
	is_error:     bool,
}

Agent_Event :: union {
	Agent_Start,
	Agent_End,
	Turn_Start,
	Turn_End,
	Message_Start,
	Message_Update,
	Message_End,
	Tool_Execution_Start,
	Tool_Execution_Progress,
	Tool_Execution_Update,
	Tool_Execution_End,
}

role_of :: proc(message: Agent_Message) -> string {
	switch m in message {
	case nil:
		return ""
	case User_Message:
		return "user"
	case Assistant_Message:
		return "assistant"
	case Tool_Result_Message:
		return "toolResult"
	case Custom_Message:
		return m.role
	}
	return ""
}

user_message :: proc(text: string) -> Agent_Message {
	return User_Message{content = text, timestamp = now_ms()}
}

text_result :: proc(text: string) -> Agent_Tool_Result {
	content := make([]Tool_Result_Content, 1)
	content[0] = Text_Content {
		text = text,
	}
	return {content = content}
}

// The calls a message asks for, in order.
tool_calls_of :: proc(message: Assistant_Message) -> []Tool_Call {
	calls: [dynamic]Tool_Call
	for part in message.content {
		if call, is_call := part.(Tool_Call); is_call {
			append(&calls, call)
		}
	}
	return calls[:]
}

@(private)
now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1e6
}
