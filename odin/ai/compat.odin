package ai

import "pa:json"
import "pa:wire"

// Where a model's endpoint departs from its API's rules, as the catalog wrote it.
Model_Compat :: json.Object

Completions_Compat :: struct {
	supports_store:                                    Maybe(bool),
	supports_developer_role:                           Maybe(bool),
	supports_reasoning_effort:                         Maybe(bool),
	supports_usage_in_streaming:                       Maybe(bool),
	max_tokens_field:                                  Maybe(Max_Tokens_Field),
	requires_tool_result_name:                         Maybe(bool),
	requires_assistant_after_tool_result:              Maybe(bool),
	requires_thinking_as_text:                         Maybe(bool),
	requires_reasoning_content_on_assistant_messages:  Maybe(bool),
	thinking_format:                                   Maybe(Thinking_Format),
	open_router_routing:                               Maybe(Open_Router_Routing),
	vercel_gateway_routing:                            Maybe(Vercel_Gateway_Routing),
	zai_tool_stream:                                   Maybe(bool),
	supports_strict_mode:                              Maybe(bool),
	cache_control_format:                              Maybe(Cache_Control_Format),
	send_session_affinity_headers:                     Maybe(bool),
	supports_long_cache_retention:                     Maybe(bool),
}

Max_Tokens_Field :: enum {
	Max_Completion_Tokens,
	Max_Tokens,
}

Thinking_Format :: enum {
	Openai,
	Openrouter,
	Deepseek,
	Zai,
	Qwen,
	Qwen_Chat_Template,
}

Cache_Control_Format :: enum {
	Anthropic,
}

Responses_Compat :: struct {
	send_session_id_header:        Maybe(bool),
	supports_long_cache_retention: Maybe(bool),
	supports_native_compaction:    Maybe(bool),
}

Anthropic_Compat :: struct {
	supports_eager_tool_input_streaming: Maybe(bool),
	supports_long_cache_retention:       Maybe(bool),
	requires_thinking_signature:         Maybe(bool),
	supports_native_compaction:          Maybe(bool),
}

Compat_Kind :: union {
	Anthropic_Compat,
	Responses_Compat,
	Completions_Compat,
}

// The API a compat is for, told by the members only that API's has; without one
// it is OpenAI completions'. False when a member is not what it should be.
compat_kind :: proc(compat: Model_Compat) -> (kind: Compat_Kind, ok: bool) {
	document := json.Value(compat)
	_, is_eager := json.get(document, "supportsEagerToolInputStreaming")
	_, is_signed := json.get(document, "requiresThinkingSignature")
	_, is_responses := json.get(document, "sendSessionIdHeader")
	switch {
	case is_eager || is_signed:
		read: Anthropic_Compat
		ok = wire.decode(document, &read)
		return read, ok
	case is_responses:
		read: Responses_Compat
		ok = wire.decode(document, &read)
		return read, ok
	}
	read: Completions_Compat
	ok = wire.decode(document, &read)
	return read, ok
}

Open_Router_Routing :: struct {
	allow_fallbacks:          Maybe(bool),
	require_parameters:       Maybe(bool),
	data_collection:          Maybe(Data_Collection),
	zdr:                      Maybe(bool),
	enforce_distillable_text: Maybe(bool),
	order:                    Maybe([]string),
	only:                     Maybe([]string),
	ignore:                   Maybe([]string),
	quantizations:            Maybe([]string),
	sort:                     Open_Router_Sort `wire:",omit"`,
	max_price:                Maybe(Open_Router_Max_Price),
	preferred_min_throughput: Open_Router_Threshold `wire:",omit"`,
	preferred_max_latency:    Open_Router_Threshold `wire:",omit"`,
}

Data_Collection :: enum {
	Deny,
	Allow,
}

Open_Router_Sort :: union {
	string,
	Detailed_Sort,
}

Detailed_Sort :: struct {
	by:        Maybe(string),
	partition: Maybe(string),
}

Open_Router_Max_Price :: struct {
	prompt:     Number_Or_Text `wire:",omit"`,
	completion: Number_Or_Text `wire:",omit"`,
	image:      Number_Or_Text `wire:",omit"`,
	audio:      Number_Or_Text `wire:",omit"`,
	request:    Number_Or_Text `wire:",omit"`,
}

Number_Or_Text :: union {
	wire.Js_Number,
	string,
}

Open_Router_Threshold :: union {
	wire.Js_Number,
	Percentiles,
}

Percentiles :: struct {
	p50: Maybe(wire.Js_Number),
	p75: Maybe(wire.Js_Number),
	p90: Maybe(wire.Js_Number),
	p99: Maybe(wire.Js_Number),
}

Vercel_Gateway_Routing :: struct {
	only:  Maybe([]string),
	order: Maybe([]string),
}

@(init, private)
declare_compat_rules :: proc "contextless" () {
	wire.declare(Max_Tokens_Field, {spelling = .Snake})
	wire.declare(Thinking_Format, {spelling = .Kebab})
}
