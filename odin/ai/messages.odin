/*
What the product and a model say to each other: messages, the events of a reply
being streamed, and how a call was paid for; and the models themselves, with
what each supports (`model.odin`, `compat.odin`).

Every type is its own JSON (`pa:wire`). What a document holds beyond the fields
declared here is kept in `rest`, so a row a newer release wrote survives.
*/
package ai

import "core:strings"

import "pa:json"
import "pa:wire"

Text_Content :: struct {
	_:              struct {} `wire:"type,const=text"`,
	text:           string,
	// OpenAI's: a `Text_Signature`, as text.
	text_signature: Maybe(string),
	rest:           json.Value `wire:",flatten"`,
}

Text_Signature :: struct {
	v:     u32,
	id:    string,
	phase: Maybe(Text_Phase),
}

Text_Phase :: enum {
	Commentary,
	Final_Answer,
}

Thinking_Content :: struct {
	_:                  struct {} `wire:"type,const=thinking"`,
	thinking:           string,
	thinking_signature: Maybe(string),
	// Safety filters redacted the thinking: its opaque payload is the signature,
	// which goes back to the provider.
	redacted:           Maybe(bool),
	rest:               json.Value `wire:",flatten"`,
}

// `data` is base64.
Image_Content :: struct {
	_:         struct {} `wire:"type,const=image"`,
	data:      string,
	mime_type: string,
	rest:      json.Value `wire:",flatten"`,
}

Tool_Call :: struct {
	_:                 struct {} `wire:"type,const=toolCall"`,
	id:                string,
	name:              string,
	arguments:         json.Object,
	// Google's opaque signature for reusing the thought before the call.
	thought_signature: Maybe(string),
	rest:              json.Value `wire:",flatten"`,
}

// A block of a kind this release does not know is kept as it came.
User_Block :: union {
	Text_Content,
	Image_Content,
	json.Value,
}

Assistant_Block :: union {
	Text_Content,
	Thinking_Content,
	Tool_Call,
}

User_Content :: union #no_nil {
	string,
	[]User_Block,
}

Usage_Cost :: struct {
	input:       wire.Js_Number,
	output:      wire.Js_Number,
	cache_read:  wire.Js_Number,
	cache_write: wire.Js_Number,
	total:       wire.Js_Number,
}

Usage :: struct {
	input:        u64,
	output:       u64,
	cache_read:   u64,
	cache_write:  u64,
	total_tokens: u64,
	cost:         Usage_Cost,
	// A mode this release does not know reads as none.
	billing:      Billing_Mode `wire:",lenient"`,
}

Stop_Reason :: enum {
	Stop,
	Length,
	Tool_Use,
	Error,
	Aborted,
}

User_Message :: struct {
	_:         struct {} `wire:"role,const=user"`,
	content:   User_Content,
	timestamp: u64,
	rest:      json.Value `wire:",flatten"`,
}

Assistant_Message :: struct {
	_:               struct {} `wire:"role,const=assistant"`,
	content:         []Assistant_Block,
	api:             string,
	provider:        string,
	model:           string,
	// The model that answered, when it is not the one asked for.
	response_model:  Maybe(string),
	response_id:     Maybe(string),
	diagnostics:     Maybe([]Diagnostic),
	usage:           Usage,
	stop_reason:     Stop_Reason,
	// The provider's own reason, when it reads as `Error` here.
	stop_reason_raw: Maybe(string),
	error_message:   Maybe(string),
	timestamp:       u64,
	rest:            json.Value `wire:",flatten"`,
}

Tool_Result_Message :: struct {
	_:            struct {} `wire:"role,const=toolResult"`,
	tool_call_id: string,
	tool_name:    string `wire:",omit"`,
	content:      []User_Block,
	details:      json.Value `wire:",omit"`,
	is_error:     bool,
	timestamp:    u64,
	rest:         json.Value `wire:",flatten"`,
}

Message :: union {
	User_Message,
	Assistant_Message,
	Tool_Result_Message,
}

Diagnostic :: struct {
	kind:      string `wire:"type"`,
	timestamp: u64,
	error:     Maybe(Diagnostic_Error),
	details:   Maybe(json.Object),
}

Diagnostic_Error :: struct {
	name:    Maybe(string),
	message: string,
	stack:   Maybe(string),
	code:    union {
		string,
		wire.Js_Number,
	} `wire:",omit"`,
	rest:    json.Value `wire:",flatten"`,
}

Tool :: struct {
	name:        string,
	description: string,
	// A JSON Schema.
	parameters:  json.Value,
}

// What a model is asked with.
Request_Context :: struct {
	system_prompt: Maybe(string),
	messages:      []Message,
	tools:         Maybe([]Tool),
}

// A reply as it streams. `partial` is the message so far, this event included.
Stream_Event :: union {
	Reply_Start,
	Text_Start,
	Text_Delta,
	Text_End,
	Thinking_Start,
	Thinking_Delta,
	Thinking_End,
	Tool_Call_Start,
	Tool_Call_Delta,
	Tool_Call_End,
	Reply_Done,
	Reply_Error,
}

Reply_Start :: struct {
	_:       struct {} `wire:"type,const=start"`,
	partial: Assistant_Message,
}

Block_Start :: struct {
	content_index: u64,
	partial:       Assistant_Message,
}

Block_Delta :: struct {
	content_index: u64,
	delta:         string,
	partial:       Assistant_Message,
}

Block_End :: struct {
	content_index: u64,
	content:       string,
	partial:       Assistant_Message,
}

Text_Start :: struct {
	_:           struct {} `wire:"type,const=text_start"`,
	using block: Block_Start,
}

Text_Delta :: struct {
	_:           struct {} `wire:"type,const=text_delta"`,
	using block: Block_Delta,
}

Text_End :: struct {
	_:           struct {} `wire:"type,const=text_end"`,
	using block: Block_End,
}

Thinking_Start :: struct {
	_:           struct {} `wire:"type,const=thinking_start"`,
	using block: Block_Start,
}

Thinking_Delta :: struct {
	_:           struct {} `wire:"type,const=thinking_delta"`,
	using block: Block_Delta,
}

Thinking_End :: struct {
	_:           struct {} `wire:"type,const=thinking_end"`,
	using block: Block_End,
}

Tool_Call_Start :: struct {
	_:           struct {} `wire:"type,const=toolcall_start"`,
	using block: Block_Start,
}

Tool_Call_Delta :: struct {
	_:           struct {} `wire:"type,const=toolcall_delta"`,
	using block: Block_Delta,
}

Tool_Call_End :: struct {
	_:             struct {} `wire:"type,const=toolcall_end"`,
	content_index: u64,
	tool_call:     Tool_Call,
	partial:       Assistant_Message,
}

Reply_Done :: struct {
	_:       struct {} `wire:"type,const=done"`,
	reason:  enum {
		Stop,
		Length,
		Tool_Use,
	},
	message: Assistant_Message,
}

Reply_Error :: struct {
	_:      struct {} `wire:"type,const=error"`,
	reason: enum {
		Aborted,
		Error,
	},
	error:  Assistant_Message,
}

@(init, private)
declare_message_rules :: proc "contextless" () {
	wire.declare(Text_Phase, {spelling = .Snake})
	wire.declare(Stop_Reason, {also = "tool_calls", means = "toolUse"})
	wire.declare(Cost_Source, {spelling = .Snake})
	wire.declare(Native_Compaction_Format, {spelling = .Kebab})
}

// The text of a block of whatever kind.
block_text :: proc(block: User_Block) -> (text: string, ok: bool) {
	switch b in block {
	case Text_Content:
		return b.text, true
	case Image_Content:
	case json.Value:
		return json.get(b, "text").(string)
	}
	return "", false
}

// The image of a block of whatever kind.
block_image :: proc(block: User_Block) -> (data, mime_type: string, ok: bool) {
	switch b in block {
	case Text_Content:
	case Image_Content:
		return b.data, b.mime_type, true
	case json.Value:
		data = json.get(b, "data").(string) or_return
		mime_type = json.get(b, "mimeType").(string) or_return
		return data, mime_type, true
	}
	return "", "", false
}

// The text blocks of `content`, joined by spaces.
content_text :: proc(content: User_Content, allocator := context.allocator) -> string {
	switch c in content {
	case string:
		return strings.clone(c, allocator)
	case []User_Block:
		texts := make([dynamic]string, context.temp_allocator)
		for block in c {
			if text, is_text := block.(Text_Content); is_text {
				append(&texts, text.text)
			}
		}
		return strings.join(texts[:], " ", allocator)
	}
	return ""
}

Native_Compaction_Format :: enum {
	Anthropic_Compaction,
	Openai_Responses_Compact,
}

// A provider's own compaction of a conversation, which only the provider and
// model that wrote it can read back.
Native_Compaction :: struct {
	format:    Native_Compaction_Format,
	provider:  string,
	api:       string,
	model:     string,
	payload:   json.Value,
	// What is said beside it to a model that cannot read the payload.
	companion: string `wire:",omit"`,
}

NATIVE_COMPACTION_KEY :: "nativeCompaction"

// The compaction a summary message carries for its provider to replay.
native_compaction :: proc(message: User_Message) -> (native: Native_Compaction, ok: bool) {
	document := json.get(message.rest, NATIVE_COMPACTION_KEY) or_return
	ok = wire.decode(document, &native)
	return native, ok
}

// Puts `native` in `message`. What it adds is in `context.allocator`.
set_native_compaction :: proc(message: ^User_Message, native: Native_Compaction) {
	message.rest = json.with(message.rest, NATIVE_COMPACTION_KEY, wire.encode(native))
}

// How a call was paid for.
Billing_Mode :: union {
	Pay_As_You_Go,
	Plan,
	Flat_Rate,
	Free,
	Unknown_Billing,
}

Pay_As_You_Go :: struct {
	_:      struct {} `wire:"mode,const=pay_as_you_go"`,
	source: Cost_Source,
}

// Where a call's cost was read.
Cost_Source :: enum {
	Catalog,
	Provider_Reported,
}

Plan :: struct {
	_:              struct {} `wire:"mode,const=plan"`,
	// The provider reports how much of the plan is used.
	provider_quota: bool,
}

Flat_Rate :: struct {
	_: struct {} `wire:"mode,const=flat_rate"`,
}

Free :: struct {
	_: struct {} `wire:"mode,const=free"`,
}

Unknown_Billing :: struct {
	_: struct {} `wire:"mode,const=unknown"`,
}

Mode_Spend :: struct {
	calls: u64 `wire:",optional"`,
	cost:  f64 `wire:",optional"`,
}

Billing_Split :: struct {
	pay_as_you_go: Mode_Spend `wire:",optional"`,
	plan:          Mode_Spend `wire:",optional"`,
	flat_rate:     Mode_Spend `wire:",optional"`,
	free:          Mode_Spend `wire:",optional"`,
	unknown:       Mode_Spend `wire:",optional"`,
	// Calls recorded without a mode.
	unclassified:  Mode_Spend `wire:",optional"`,
}

bill :: proc(split: ^Billing_Split, mode: Billing_Mode, cost: f64) {
	spend: ^Mode_Spend
	switch _ in mode {
	case Pay_As_You_Go:
		spend = &split.pay_as_you_go
	case Plan:
		spend = &split.plan
	case Flat_Rate:
		spend = &split.flat_rate
	case Free:
		spend = &split.free
	case Unknown_Billing:
		spend = &split.unknown
	case:
		spend = &split.unclassified
	}
	spend.calls += 1
	spend.cost += cost
}

merge_split :: proc(split: ^Billing_Split, other: Billing_Split) {
	MODES :: size_of(Billing_Split) / size_of(Mode_Spend)
	others := transmute([MODES]Mode_Spend)other
	for &spend, i in (^[MODES]Mode_Spend)(split) {
		spend.calls += others[i].calls
		spend.cost += others[i].cost
	}
}
