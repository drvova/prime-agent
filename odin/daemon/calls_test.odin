package daemon

import "core:reflect"
import "core:slice"
import "core:testing"

import "pa:json"
import "pa:wire"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"replay_since", proc(given: json.Value) -> json.Value {
			resume: Maybe(Resume_Cursor)
			if document := recorded.item(given, 0); document != nil {
				resume = recorded.as(Resume_Cursor, document)
			}
			last_sequence := recorded.as(u64, recorded.item(given, 1))
			return wire.encode(
				replay_since(resume, last_sequence, recorded.item(given, 2).(string)),
			)
		}},
	{"is_mutating", proc(given: json.Value) -> json.Value {
			return is_mutating(given.(string))
		}},
	{"ends_a_run", proc(given: json.Value) -> json.Value {
			return ends_a_run(given.(string))
		}},
	{"command_name", proc(given: json.Value) -> json.Value {
			return json.get(wire.encode(recorded.as(Command, given)), "type")
		}},
	{"reads_history", proc(given: json.Value) -> json.Value {
			return reads_history(recorded.as(Transcript_Page, given))
		}},
	{"decode_delta", proc(given: json.Value) -> json.Value {
			decoder: Delta_Decoder
			told := make([dynamic]json.Value)
			for envelope in given.(json.Array) {
				whole, outcome := decode_delta(&decoder, envelope)
				append(&told, recorded.list(outcome, whole))
			}
			return json.Array(told[:])
		}},
	{"roster", proc(given: json.Value) -> json.Value {
			return recorded.list(
				agent_status(given, false),
				agent_status(given, true),
				agent_id(given),
				activity_text(given, "heart", "none"),
				slim_summary(given),
			)
		}},
	{"marker_expiry", proc(given: json.Value) -> json.Value {
			return wire.encode(
				marker_expiry(
					recorded.item(given, 0).(string),
					recorded.item(given, 1).(string),
				),
			)
		}},
	{"update_budget", proc(given: json.Value) -> json.Value {
			budget := update_budget(recorded.as(wire.Texts, given))
			told := make([dynamic]json.Value)
			for field in reflect.struct_fields_zipped(Update_Budget) {
				append(&told, wire.encode(reflect.struct_field_value(budget, field)))
			}
			return json.Array(told[:])
		}},
	{"update_paths", proc(given: json.Value) -> json.Value {
			names := recorded.as([]string, given)
			socket_dir := socket_update_dir(names[0], names[1])
			prepared := update_prepared_dir(socket_dir, names[2])
			return recorded.list(
				update_restarts_dir(names[0]),
				socket_dir,
				update_intent_path(socket_dir),
				update_status_path(socket_dir),
				prepared,
				update_roster_path(prepared),
				update_marker_path(prepared),
				legacy_update_restarts_dir(names[0]),
				legacy_update_status_path(names[0]),
			)
		}},
	{"update_successors", proc(given: json.Value) -> json.Value {
			names := make([dynamic]string)
			for state in UPDATE_SUCCESSORS[recorded.as(Update_State, given)] {
				append(&names, wire.name_of(state))
			}
			slice.sort(names[:])
			return wire.encode(names)
		}},
	{"launch_env", proc(given: json.Value) -> json.Value {
			return wire.encode(launch_env(recorded.as(wire.Texts, given)))
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	// A marker is written by this product, with capitals and to the millisecond.
	others := []recorded.Other_Answer {
		{"marker_expiry", `["2026-09-10T20:23:25z","2026-09-10T20:23:24Z"]`, `"malformed"`},
		{"marker_expiry", `["2026-09-10T20:23:24Z","2026-09-10T20:23:25z"]`, `"malformed"`},
		{
			"marker_expiry",
			`["2026-09-10T20:23:24.500000001Z","2026-09-10T20:23:24.5Z"]`,
			`"expired"`,
		},
	}
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS, others)
}
