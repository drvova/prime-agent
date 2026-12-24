package providers

import "core:fmt"
import "core:strings"
import "core:testing"

import "pa:ai"
import "pa:json"
import "pa:scope"
import "pa:wire"
import "pa:wire/recorded"


// All that is told of a failure.
@(private = "file")
told :: proc(error: Provider_Error) -> json.Value {
	return recorded.list(error_text(error), failure_text(error), failure_info(error), diagnostic_error(error))
}

@(private = "file")
maybe_text :: proc(document: json.Value) -> Maybe(string) {
	said, is_text := document.(string)
	return said if is_text else nil
}

@(private = "file")
maybe_number :: proc(document: json.Value) -> Maybe(u64) {
	number, is_number := document.(i64)
	return u64(number) if is_number else nil
}

@(private = "file")
maybe_status :: proc(document: json.Value) -> Maybe(u16) {
	number, is_number := document.(i64)
	return u16(number) if is_number else nil
}

// Runs `answer` in a session that has the variables and no other.
@(private = "file")
in_scope :: proc(variables: json.Value) -> ^scope.Scope {
	set := make([dynamic]wire.Text)
	append(&set, ..([]wire.Text)(recorded.as(wire.Texts, variables)))
	if _, has_home := json.get(variables, "HOME"); !has_home {
		append(&set, wire.Text{"HOME", "/nowhere"})
	}
	hidden := make([dynamic]string)
	for variable in scope.variables() {
		append(&hidden, variable.name)
	}
	return scope.create("s", "/", wire.Texts(set[:]), hidden[:])
}

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"classify_failure", proc(given: json.Value) -> json.Value {
			type := recorded.item(given, 0).(string) or_else ""
			return wire.encode(classify_failure(type, maybe_status(recorded.item(given, 1))))
		}},
	{"failure_message", proc(given: json.Value) -> json.Value {
			detail := maybe_text(json.get(given, "detail"))
			return failure_message(recorded.as(Failure_Info, json.without(given, "detail")), detail)
		}},
	{"http_failure", proc(given: json.Value) -> json.Value {
			headers := recorded.as(wire.Texts, json.get(given, "headers"))
			body := json.get(given, "body").(string)
			status := maybe_status(json.get(given, "status"))
			message, is_told := json.get(given, "message").(string)
			if !is_told {
				return told(status_failure(status.?, body, headers))
			}
			return told(
				Http_Failure {
					message = message,
					status = status,
					body = body,
					headers = headers,
					request_id = maybe_text(json.get(given, "requestId")),
					name = maybe_text(json.get(given, "name")),
					retry_after_ms = maybe_number(json.get(given, "retryAfterMs")),
					provider_error_type = maybe_text(json.get(given, "code")),
				},
			)
		}},
	{"connection_failure", proc(given: json.Value) -> json.Value {
			return told(
				Connection_Failure {
					profile = recorded.as(Connection_Profile, recorded.item(given, 0)),
					cause = recorded.as(Connection_Cause, recorded.item(given, 1)),
					detail = "the cause",
					address = "bedrock.example:443",
				},
			)
		}},
	{"http2_failure", proc(given: json.Value) -> json.Value {
			return told(
				Http2_Failure{recorded.as(Http2_Cause, recorded.item(given, 0)), recorded.item(given, 1).(string), recorded.item(given, 2).(bool)},
			)
		}},
	{"socket_failure", proc(given: json.Value) -> json.Value {
			return told(Socket_Failure{recorded.item(given, 0).(string), maybe_status(recorded.item(given, 1))})
		}},
	{"text_failure", proc(given: json.Value) -> json.Value {
			return told(Text_Failure(given.(string)))
		}},
	{"abort", proc(given: json.Value) -> json.Value {
			return told(Abort{})
		}},
	{"stop_reason_failure", proc(given: json.Value) -> json.Value {
			return told(stop_reason_failure(maybe_text(recorded.item(given, 0)), maybe_text(recorded.item(given, 1))))
		}},
	{"dropped_stream", proc(given: json.Value) -> json.Value {
			return told(dropped_stream(recorded.as(Open_Block, given) if given != nil else .None))
		}},
	{"shortened_payload", proc(given: json.Value) -> json.Value {
			return shortened_payload(strings.repeat(recorded.item(given, 0).(string), int(recorded.item(given, 1).(i64))))
		}},
	{"retry_after", proc(given: json.Value) -> json.Value {
			return wire.encode(retry_after(recorded.as(wire.Texts, given)))
		}},
	{"reset_wait", proc(given: json.Value) -> json.Value {
			return wire.encode(reset_wait(given.(string)))
		}},
	{"limit_report", proc(given: json.Value) -> json.Value {
			return wire.encode(limit_report(recorded.as(wire.Texts, given)))
		}},
	{"text_says_overflow", proc(given: json.Value) -> json.Value {
			return text_says_overflow(given.(string))
		}},
	{"is_context_overflow", proc(given: json.Value) -> json.Value {
			return is_context_overflow(recorded.as(ai.Assistant_Message, recorded.item(given, 0)), maybe_number(recorded.item(given, 1)))
		}},
	{"classify_billing", proc(given: json.Value) -> json.Value {
			recorded_cost, _ := json.as_f64(recorded.item(given, 4))
			return wire.encode(
				billing_mode(
					recorded.item(given, 0).(string),
					recorded.item(given, 1).(string),
					recorded.as(Credential, recorded.item(given, 2)),
					recorded.as(ai.Model_Cost, recorded.item(given, 3)),
					recorded_cost,
				),
			)
		}},
	{"image_limits", proc(given: json.Value) -> json.Value {
			limits := image_limits(given.(string))
			return recorded.list(limits.count, limits.image_bytes, limits.total_bytes)
		}},
	{"image_tokens", proc(given: json.Value) -> json.Value {
			tokens := image_tokens(recorded.item(given, 0).(string), recorded.as(u32, recorded.item(given, 1)), recorded.as(u32, recorded.item(given, 2)))
			return wire.encode(tokens)
		}},
	{"has_standard_cache_prices", proc(given: json.Value) -> json.Value {
			return has_standard_cache_prices(recorded.as(ai.Model, given))
		}},
	{"cache_prices", proc(given: json.Value) -> json.Value {
			input, _ := json.as_f64(recorded.item(given, 0))
			retention := recorded.as(ai.Cache_Retention, recorded.item(given, 1))
			written: Maybe(Cache_Creation)
			if recorded.item(given, 2) != nil {
				written = recorded.as(Cache_Creation, recorded.item(given, 2))
			}
			read, _ := cache_prices(input, retention)
			return recorded.list(read, cache_write_price(input, retention, written))
		}},
	{"default_max_tokens", proc(given: json.Value) -> json.Value {
			return wire.encode(default_max_tokens(recorded.as(ai.Model, given)))
		}},
	{"room_for_thinking", proc(given: json.Value) -> json.Value {
			budgets: ai.Thinking_Budgets
			if recorded.item(given, 3) != nil {
				budgets = recorded.as(ai.Thinking_Budgets, recorded.item(given, 3))
			}
			total, thinking, problem := room_for_thinking(
				recorded.as(u64, recorded.item(given, 0)),
				recorded.as(u64, recorded.item(given, 1)),
				recorded.as(ai.Thinking_Level, recorded.item(given, 2)),
				budgets,
			)
			return problem if problem != "" else recorded.list(total, thinking)
		}},
	{"key_variables", proc(given: json.Value) -> json.Value {
			variables := key_variables(given.(string))
			return wire.encode(variables) if len(variables) > 0 else nil
		}},
	{"keys", proc(given: json.Value) -> json.Value {
			session := in_scope(recorded.item(given, 1))
			defer scope.destroy(session)
			scope.enter(session)
			provider := recorded.item(given, 0).(string)
			set := set_key_variables(provider)
			key, has_key := environment_key(provider)
			return recorded.list(
				wire.encode(set) if len(set) > 0 else nil,
				recorded.when_ok(key, has_key),
				key_pool(provider),
			)
		}},
	{"filled_base_url", proc(given: json.Value) -> json.Value {
			session := in_scope(recorded.item(given, 1))
			defer scope.destroy(session)
			scope.enter(session)
			url, problem := filled_base_url(recorded.item(given, 0).(string))
			return problem if problem != "" else recorded.list(url)
		}},
	{"short_hash", proc(given: json.Value) -> json.Value {
			return short_hash(given.(string))
		}},
	{"replayable", proc(given: json.Value) -> json.Value {
			rule :: proc(id: string, model: ai.Model, reply: ai.Assistant_Message) -> string {
				renamed, _ := strings.replace_all(id, "|", "_")
				return renamed
			}
			replayed := replayable(recorded.as([]ai.Message, recorded.item(given, 0)), recorded.as(ai.Model, recorded.item(given, 1)), rule)
			for &message in replayed {
				if result, is_result := &message.(ai.Tool_Result_Message); is_result {
					if said, _ := ai.block_text(result.content[0]); said == "No result provided" {
						result.timestamp = 0
					}
				}
			}
			return wire.encode(replayed)
		}},
	{"name_calls", proc(given: json.Value) -> json.Value {
			reply := recorded.as(ai.Assistant_Message, given)
			name_calls(&reply)
			return wire.encode(reply)
		}},
	{"guard_level", proc(given: json.Value) -> json.Value {
			return wire.encode(default_guard_level(given.(string)))
		}},
	{"guard", guarded},
}

@(private = "file")
CATALOG_PRICE :: `{"mode":"pay_as_you_go","source":"catalog"}`

// An address is four numbers here, where the Rust release took the short forms of one.
// A count has no sign.
@(private = "file")
OTHERS := []recorded.Other_Answer {
	{"classify_billing", `["vllm","http://127.1/","key",{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75},0.5]`, CATALOG_PRICE},
	{"classify_billing", `["vllm","http://127.1/","none",{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75},0.5]`, CATALOG_PRICE},
	{"classify_billing", `["vllm","http://2130706433/","key",{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75},0.5]`, CATALOG_PRICE},
	{
		"limit_report",
		`{"x-ratelimit-limit-requests":"+7"}`,
		`{"requests":{"limit":null,"remaining":null,"reset_ms":null},"tokens":{"limit":null,"remaining":null,"reset_ms":null},"retry_after_ms":null}`,
	},
}

// The stream `given` has through a guard, its texts cut into deltas.
@(private = "file")
guarded :: proc(given: json.Value) -> json.Value {
	Stream :: struct {
		level:  ai.Loop_Guard_Level,
		size:   int,
		events: json.Array,
	}
	Watch :: struct {
		guard: ^Loop_Guard,
		seen:  int,
	}
	stream := recorded.as(Stream, given)
	partial := ai.Assistant_Message {
		content     = {ai.Text_Content{text = "so far"}},
		api         = "faux",
		provider    = "faux",
		model       = "faux-1",
		stop_reason = .Stop,
	}
	watch := Watch {
		guard = new(Loop_Guard),
	}
	watch.guard.level = stream.level
	cut_at :: proc(watch: ^Watch, event: ai.Stream_Event) -> json.Value {
		watch.seen += 1
		screened, is_cut := screen(watch.guard, event)
		if !is_cut {
			return nil
		}
		reply := screened.(ai.Reply_Error).error
		for &diagnostic in reply.diagnostics.? {
			diagnostic.timestamp = 0
		}
		return recorded.list(watch.seen, reply)
	}
	for row in stream.events {
		kind := recorded.item(row, 0).(string)
		whole := strings.repeat(recorded.item(row, 1).(string), int(recorded.item(row, 2).(i64)))
		for rest := whole; rest != "" && (kind == "text" || kind == "thinking"); {
			size := min(len(rest), stream.size)
			for size < len(rest) && rest[size] & 0xc0 == 0x80 {
				size += 1
			}
			block := ai.Block_Delta {
				delta   = rest[:size],
				partial = partial,
			}
			rest = rest[size:]
			event: ai.Stream_Event = ai.Text_Delta{block = block}
			if kind == "thinking" {
				event = ai.Thinking_Delta{block = block}
			}
			if answer := cut_at(&watch, event); answer != nil {
				return answer
			}
		}
		answer: json.Value
		switch kind {
		case "text", "thinking":
		case "thinking_end":
			answer = cut_at(&watch, ai.Thinking_End{block = {partial = partial}})
		case "call":
			answer = cut_at(&watch, ai.Tool_Call_Start{block = {partial = partial}})
		case "done":
			answer = cut_at(&watch, ai.Reply_Done{message = partial})
		case:
			fmt.panicf("no such event: %s", kind)
		}
		if answer != nil {
			return answer
		}
	}
	return nil
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	// The failures it records are logged where a session's are.
	quiet := scope.create("s", "/", {}, {}, scope.Log{line = proc(data: rawptr, text: string) {}})
	defer scope.destroy(quiet)
	scope.enter(quiet)
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS, OTHERS)
}
