package session

import "core:unicode/utf8"

import "pa:ai"
import "pa:control"
import "pa:json"
import "pa:wire"

// How full a session's context is.
Context_Usage :: struct {
	// Unknown until a reply has said.
	tokens:         Maybe(u64) `wire:",nullable"`,
	context_window: u64,
	percent:        Maybe(f64) `wire:",nullable"`,
	estimated:      bool `wire:",omit"`,
	last_request:   Maybe(Request_Cache),
}

context_usage :: proc(tokens, window: u64) -> Context_Usage {
	return {tokens = tokens, context_window = window, percent = f64(tokens) / f64(window) * 100}
}

// The tokens of its context a reply's `usage` accounts for.
context_tokens :: proc(usage: json.Value) -> (tokens: u64) {
	if total := count_of(usage, "totalTokens"); total > 0 {
		return total
	}
	for part in ([?]string{"input", "output", "cacheRead", "cacheWrite"}) {
		tokens += count_of(usage, part)
	}
	return tokens
}

@(private = "file")
count_of :: proc(value: json.Value, key: string) -> (count: u64) {
	return wire.decode(json.get(value, key), &count) ? count : 0
}

// The usage of an assistant message that was answered in full.
finished_usage :: proc(message: json.Value) -> (usage: json.Value, ok: bool) {
	role, _ := json.get(message, "role").(string)
	(role == "assistant") or_return
	stop, _ := json.get(message, "stopReason").(string)
	(stop != "aborted" && stop != "error") or_return
	usage = json.get(message, "usage")
	return usage, usage != nil
}

// What a message takes of the context when no reply has counted it: a token for
// each four characters, an image for 1,200.
estimated_tokens :: proc(message: json.Value) -> u64 {
	IMAGE_CHARACTERS :: 4800
	characters := 0
	#partial switch content in json.get(message, "content") {
	case string:
		role, _ := json.get(message, "role").(string)
		switch role {
		case "user", "custom", "toolResult":
			characters = utf8.rune_count(content)
		}
	case json.Array:
		for block in content {
			kind, _ := json.get(block, "type").(string)
			counted := kind
			switch kind {
			case "text", "thinking":
			case "toolCall":
				counted = "name"
				if arguments, given := json.get(block, "arguments"); given {
					written := json.to_string(arguments)
					characters += utf8.rune_count(written)
					delete(written)
				}
			case "image":
				characters += IMAGE_CHARACTERS
				continue
			case:
				continue
			}
			text, _ := json.get(block, counted).(string)
			characters += utf8.rune_count(text)
		}
	}
	return u64(characters + 3) / 4
}

is_compaction_threshold :: proc(percent: f64) -> bool {
	return 1 <= percent && percent <= 100
}

// What a session's context is made of, and what it cost.
Context_Breakdown :: struct {
	_:                struct {} `wire:",optional"`,
	categories:       Maybe(Context_Categories),
	// Why there are none.
	categories_error: Maybe(string),
	cache:            Cache_Totals,
	compaction:       Compaction_History,
	cost:             Session_Cost,
	agents:           []Agent_Context,
}

Category_Usage :: struct {
	_:      struct {} `wire:",optional"`,
	tokens: u64,
	items:  u64,
}

Context_Categories :: struct {
	_:              struct {} `wire:",optional"`,
	system_static:  Category_Usage,
	system_dynamic: Category_Usage,
	tools:          Category_Usage,
	messages:       Category_Usage,
	tool_calls:     Category_Usage,
	tool_results:   Category_Usage,
	images:         Category_Usage,
	thinking:       Category_Usage,
	harness_digest: Category_Usage,
	thinning:       Maybe(Thinning_Savings),
}

// What was left out of old results in the request, but not in the transcript.
Thinning_Savings :: struct {
	_:               struct {} `wire:",optional"`,
	thinned_results: u64,
	tokens_saved:    u64,
}

Cache_Totals :: struct {
	_:            struct {} `wire:",optional"`,
	input:        u64,
	output:       u64,
	cache_read:   u64,
	cache_write:  u64,
	last_request: Maybe(Request_Cache),
}

Request_Cache :: struct {
	_:           struct {} `wire:",optional"`,
	input:       u64,
	cache_read:  u64,
	cache_write: u64,
}

Compaction_History :: struct {
	_:     struct {} `wire:",optional"`,
	count: u64,
	last:  Maybe(Last_Compaction),
}

Last_Compaction :: struct {
	_:             struct {} `wire:",optional"`,
	tokens_before: u64,
	at_ms:         Maybe(u64),
}

Session_Cost :: struct {
	_:     struct {} `wire:",optional"`,
	own:   f64,
	// With its subagents'.
	total: f64,
}

Agent_Context :: struct {
	_:              struct {} `wire:",optional"`,
	label:          string,
	depth:          u32,
	status:         string,
	context_tokens: Maybe(u64),
	context_window: Maybe(u64),
	cost:           f64,
}

// The parts of the usage page, each asked for on its own.
Usage_Section :: enum {
	Quotas,
	Spend,
}

Quota_Report :: struct {
	providers: []Provider_Quota,
	pacing:    []Provider_Pacing `wire:",omit"`,
}

// How fast calls to a model are let through now.
Provider_Pacing :: struct {
	provider:            string,
	model:               string,
	concurrency:         u32,
	rate_per_min:        u32,
	concurrency_ceiling: Maybe(u32),
	rate_ceiling:        Maybe(u32),
	in_flight:           u32,
	reason:              control.Adjust_Reason,
}

Provider_Quota :: struct {
	provider:      string,
	plan:          Maybe(string),
	account:       Maybe(string),
	source:        enum {
		// The provider was asked.
		Provider,
		// A call's answer said.
		Observed_Response,
	},
	fetched_at_ms: i64,
	state:         Quota_State,
}

Quota_State :: union {
	Quota_Windows,
	Rate_Limited,
	Quota_Failed,
}

Quota_Windows :: struct {
	_:       struct {} `wire:"kind,const=windows"`,
	windows: []Quota_Window,
}

Rate_Limited :: struct {
	_:            struct {} `wire:"kind,const=rate_limited"`,
	resets_at_ms: Maybe(i64),
}

Quota_Failed :: struct {
	_:     struct {} `wire:"kind,const=failed"`,
	error: string,
}

Quota_Window :: struct {
	label:        string,
	used:         f64,
	limit:        Maybe(f64),
	unit:         enum {
		Percent,
		Requests,
	},
	resets_at_ms: Maybe(i64),
}

// How much of the window is used, 1 for all of it, where it has a limit.
used_fraction :: proc(window: Quota_Window) -> (fraction: f64, ok: bool) {
	limit := window.limit.? or_return
	return window.used / limit, limit > 0
}

Spend :: struct {
	_:                  struct {} `wire:",optional"`,
	input_tokens:       u64,
	output_tokens:      u64,
	cache_read_tokens:  u64,
	cache_write_tokens: u64,
	cost:               f64,
	requests:           u64,
	billing:            ai.Billing_Split,
}

total_tokens :: proc(spend: Spend) -> u64 {
	total := u128(spend.input_tokens) + u128(spend.output_tokens)
	total += u128(spend.cache_read_tokens) + u128(spend.cache_write_tokens)
	return u64(min(total, u128(max(u64))))
}

Spend_Over_Time :: struct {
	today:        Spend,
	last_7_days:  Spend `wire:"last7Days"`,
	last_30_days: Spend `wire:"last30Days"`,
	all_time:     Spend,
}

Daily_Spend :: struct {
	date:   string,
	totals: Spend,
}

Model_Spend :: struct {
	provider:    string,
	model:       string,
	mode:        Maybe(ai.Billing_Mode) `wire:",lenient"`,
	using spend: Spend_Over_Time,
}

Observed_Rate_Limit :: struct {
	provider:       string,
	observed_at_ms: i64,
	resets_at_ms:   Maybe(i64),
}

Spend_History :: struct {
	using spend: Spend_Over_Time,
	daily:       []Daily_Spend,
	models:      []Model_Spend,
	rate_limits: []Observed_Rate_Limit,
	sessions:    u64,
}

@(init, private)
declare_usage_rules :: proc "contextless" () {
	wire.declare(type_of(Provider_Quota{}.source), {spelling = .Snake})
}
