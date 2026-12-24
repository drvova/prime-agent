package control

import "core:testing"

import "pa:json"
import "pa:wire/recorded"

// The members are in the order of a call's list.
@(private = "file")
config_of :: proc(given: json.Value) -> Config {
	of := recorded.as([]u64, given)
	return {
		initial_concurrency = u32(of[0]),
		min_concurrency = u32(of[1]),
		max_concurrency = u32(of[2]),
		initial_rate_per_min = u32(of[3]),
		min_rate_per_min = u32(of[4]),
		max_rate_per_min = u32(of[5]),
		rate_step_per_min = u32(of[6]),
		decrease_keep_pct = u32(of[7]),
		latency_keep_pct = u32(of[8]),
		latency_rise_pct = u32(of[9]),
		latency_rise_samples = u32(of[10]),
		headroom_pct = u32(of[11]),
		decrease_spacing_ms = of[12],
		ceiling_ttl_ms = of[13],
	}
}

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"service_deadline", proc(given: json.Value) -> json.Value {
			return json.from_u64(
				service_deadline(
					recorded.as(Priority, recorded.item(given, 0)),
					recorded.as(u64, recorded.item(given, 1)),
				),
			)
		}},
	{"bucket", proc(given: json.Value) -> json.Value {
			bucket := make_bucket(
				recorded.as(u32, recorded.item(given, 0)),
				recorded.as(u64, recorded.item(given, 1)),
			)
			told := make([dynamic]json.Value)
			for step in recorded.item(given, 2).(json.Array) {
				first := recorded.as(u64, recorded.item(step, 1))
				switch recorded.item(step, 0).(string) {
				case "take":
					wait_ms, taken := take_token(&bucket, first)
					append(&told, json.Value(true) if taken else json.from_u64(wait_ms))
				case "rate":
					set_rate(&bucket, u32(first), recorded.as(u64, recorded.item(step, 2)))
					append(&told, nil)
				case "sync":
					reset_ms: Maybe(u64)
					if document := recorded.item(step, 2); document != nil {
						reset_ms = recorded.as(u64, document)
					}
					now_ms := recorded.as(u64, recorded.item(step, 3))
					sync_bucket(&bucket, first, reset_ms, now_ms)
					append(&told, nil)
				}
			}
			return json.Array(told[:])
		}},
	{"controller", proc(given: json.Value) -> json.Value {
			config := config_of(recorded.item(given, 0))
			now_ms := recorded.as(u64, recorded.item(given, 2))
			controller := make_controller(config, now_ms)
			if learned := recorded.item(given, 1); learned != nil {
				controller = restore_controller(config, recorded.as(Learned, learned), now_ms)
			}
			told := make([dynamic]json.Value)
			append(&told, recorded.list(target(controller), controller.learned))
			for step in recorded.item(given, 3).(json.Array) {
				next := observe(
					&controller,
					recorded.as(Observation, recorded.item(step, 0)),
					recorded.as(u64, recorded.item(step, 1)),
				)
				append(&told, recorded.list(next, controller.learned))
			}
			return json.Array(told[:])
		}},
	{"depth", proc(given: json.Value) -> json.Value {
			depth := Depth {
				max_depth = DEPTH_INITIAL,
			}
			told := make([dynamic]json.Value)
			for outcome in recorded.as([]Delegation_Outcome, given) {
				change := observe_delegation(&depth, outcome)
				append(&told, recorded.list(change, depth.max_depth))
			}
			return json.Array(told[:])
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
