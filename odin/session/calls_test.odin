package session

import "core:testing"

import "pa:json"
import "pa:wire"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"composer_outcome", proc(given: json.Value) -> json.Value {
			submitted: Maybe(string)
			if text, was_sent := recorded.item(given, 2).(string); was_sent {
				submitted = text
			}
			return wire.encode(
				composer_outcome(
					recorded.item(given, 0).(string),
					recorded.item(given, 1).(string),
					submitted,
				),
			)
		}},
	{"parse_skill_block", proc(given: json.Value) -> json.Value {
			block, ok := parse_skill_block(given.(string))
			if !ok {
				return nil
			}
			return recorded.list(block.name, block.location, block.content, block.user_message)
		}},
	{"traffic_preview", proc(given: json.Value) -> json.Value {
			return traffic_preview(given.(string))
		}},
	{"context_usage", proc(given: json.Value) -> json.Value {
			counts := recorded.as([]u64, given)
			return wire.encode(context_usage(counts[0], counts[1]))
		}},
	{"context_tokens", proc(given: json.Value) -> json.Value {
			return json.from_u64(context_tokens(given))
		}},
	{"finished_usage", proc(given: json.Value) -> json.Value {
			usage, _ := finished_usage(given)
			return usage
		}},
	{"estimated_tokens", proc(given: json.Value) -> json.Value {
			return json.from_u64(estimated_tokens(given))
		}},
	{"is_compaction_threshold", proc(given: json.Value) -> json.Value {
			return is_compaction_threshold(recorded.as(f64, given))
		}},
	{"used_fraction", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(used_fraction(recorded.as(Quota_Window, given)))
		}},
	{"total_tokens", proc(given: json.Value) -> json.Value {
			return json.from_u64(total_tokens(recorded.as(Spend, given)))
		}},
	{"has_choice", proc(given: json.Value) -> json.Value {
			item := recorded.as(Question_Item, recorded.item(given, 0))
			return has_choice(item, recorded.item(given, 1).(string))
		}},
	{"question_item", proc(given: json.Value) -> json.Value {
			question := recorded.as(Question, recorded.item(given, 0))
			item := question_item(&question, recorded.as(int, recorded.item(given, 1)))
			return item.text if item != nil else nil
		}},
	{"form_answer", proc(given: json.Value) -> json.Value {
			values := recorded.as(Form_Values, recorded.item(given, 0))
			return wire.encode(form_answer(values, recorded.as(int, recorded.item(given, 1))))
		}},
	{"image_bytes", proc(given: json.Value) -> json.Value {
			return i64(image_bytes(recorded.as(Note_Image, given)))
		}},
	{"image_size_text", proc(given: json.Value) -> json.Value {
			return image_size_text(recorded.as(u64, given))
		}},
	{"image_too_large", proc(given: json.Value) -> json.Value {
			return image_too_large(recorded.as(u64, given))
		}},
	{"todo", proc(given: json.Value) -> json.Value {
			list := recorded.as(Todo_List, given)
			active: json.Value
			if item := active_item(list); item != nil {
				active = wire.encode(item^)
			}
			phases := make([dynamic]json.Value)
			for phase in todo_phases(list) {
				append(&phases, recorded.list(phase.name, phase.items))
			}
			return recorded.list(closed_count(list), active, json.Array(phases[:]))
		}},
	{"row_place", proc(given: json.Value) -> json.Value {
			id, parent_id, timestamp := row_place(recorded.as(Row, given))
			return recorded.list(id, parent_id, timestamp)
		}},
	{"credential_pin", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(credential_pin(recorded.as(Header, given)))
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
