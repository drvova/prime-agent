package ai

import "core:testing"

import "pa:json"
import "pa:wire"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"kernel_tool_language", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(kernel_tool_language(given.(string)))
		}},
	{"parse_diff_cut", proc(given: json.Value) -> json.Value {
			cut, ok := parse_diff_cut(given.(string))
			return recorded.list(cut.added, cut.removed) if ok else nil
		}},
	{"diff_cut_text", proc(given: json.Value) -> json.Value {
			counts := recorded.as([]u64, given)
			return diff_cut_text({counts[0], counts[1]})
		}},
	{"block", proc(given: json.Value) -> json.Value {
			block := recorded.as(User_Block, given)
			data, mime_type, is_image := block_image(block)
			return recorded.list(
				recorded.when_ok(block_text(block)),
				recorded.list(data, mime_type) if is_image else nil,
			)
		}},
	{"content_text", proc(given: json.Value) -> json.Value {
			return content_text(recorded.as(User_Content, given))
		}},
	{"native_compaction", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(native_compaction(recorded.as(User_Message, given)))
		}},
	{"set_native_compaction", proc(given: json.Value) -> json.Value {
			message := recorded.as(User_Message, recorded.item(given, 0))
			set_native_compaction(
				&message,
				recorded.as(Native_Compaction, recorded.item(given, 1)),
			)
			return wire.encode(message)
		}},
	{"billing", proc(given: json.Value) -> json.Value {
			split: Billing_Split
			for call in recorded.item(given, 0).(json.Array) {
				mode: Billing_Mode
				if document := recorded.item(call, 0); document != nil {
					mode = recorded.as(Billing_Mode, document)
				}
				bill(&split, mode, recorded.as(f64, recorded.item(call, 1)))
			}
			merge_split(&split, recorded.as(Billing_Split, recorded.item(given, 1)))
			return wire.encode(split)
		}},
	{"thinking", proc(given: json.Value) -> json.Value {
			Answer :: struct {
				supports: bool,
				levels:   [dynamic]Thinking_Level,
				clamped:  [dynamic]Thinking_Level,
				minimum:  json.Value,
			}
			model := recorded.as(Model, given)
			answer := Answer {
				supports = supports_thinking(model),
				minimum  = recorded.when_ok(minimum_reasoning(model)),
			}
			for level in supported_thinking_levels(model) {
				append(&answer.levels, level)
			}
			for level in Thinking_Level {
				append(&answer.clamped, clamp_thinking_level(model, level))
			}
			return wire.encode(answer)
		}},
	{"service_tiers", proc(given: json.Value) -> json.Value {
			Answer :: struct {
				supports:              [dynamic]bool,
				clamped:               [dynamic]Maybe(Service_Tier),
				clamped_without_model: [dynamic]Maybe(Service_Tier),
				unset:                 Maybe(Service_Tier) `wire:",nullable"`,
				fast:                  bool,
			}
			model := recorded.as(Model, given)
			answer := Answer {
				unset = clamp_service_tier(&model, nil),
				fast  = supports_fast_mode(model),
			}
			for tier in Service_Tier {
				append(&answer.supports, model_supports_service_tier(model, tier))
				append(&answer.clamped, clamp_service_tier(&model, tier))
				append(&answer.clamped_without_model, clamp_service_tier(nil, tier))
			}
			return wire.encode(answer)
		}},
	{"same_model", proc(given: json.Value) -> json.Value {
			models: [2]Model
			present: [2]^Model
			for &model, i in models {
				if document := recorded.item(given, i); document != nil {
					model = recorded.as(Model, document)
					present[i] = &model
				}
			}
			return same_model(present[0], present[1])
		}},
	{"compat_kind", proc(given: json.Value) -> json.Value {
			kind, ok := compat_kind(recorded.as(Model_Compat, given))
			if !ok {
				return nil
			}
			switch compat in kind {
			case Anthropic_Compat:
				return recorded.list("anthropic", compat)
			case Responses_Compat:
				return recorded.list("responses", compat)
			case Completions_Compat:
				return recorded.list("completions", compat)
			}
			return nil
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
