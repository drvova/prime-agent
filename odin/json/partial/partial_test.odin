package partial

import "core:strings"
import "core:testing"

import "pa:json"
import "pa:wire/recorded"

@(private = "file")
one :: proc(value: json.Value, ok: bool) -> json.Value {
	if !ok {
		return nil
	}
	items := make([]json.Value, 1)
	items[0] = value
	return json.Array(items)
}

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"repair", proc(given: json.Value) -> json.Value {
			return repair(given.(string))
		}},
	{"parse_cut", proc(given: json.Value) -> json.Value {
			return one(parse_cut(given.(string)))
		}},
	{"parse", proc(given: json.Value) -> json.Value {
			return parse(given.(string))
		}},
	{"stream", proc(given: json.Value) -> json.Value {
			s: Streamed
			told := make([dynamic]json.Value)
			for delta in given.(json.Array) {
				append(&told, one(add(&s, delta.(string))))
			}
			append(&told, one(flush(&s)), one(flush(&s)))
			return json.Array(told[:])
		}},
	{"parsed_at", proc(given: json.Value) -> json.Value {
			s: Streamed
			add(&s, recorded.item(given, 0).(string))
			parsed := make([dynamic]json.Value)
			for i in 0 ..< recorded.item(given, 2).(i64) {
				if _, is_read := add(&s, recorded.item(given, 1).(string)); is_read {
					append(&parsed, i)
				}
			}
			_, is_read := flush(&s)
			return recorded.list(json.Value(json.Array(parsed[:])), is_read)
		}},
}

/*
The Rust release repeated the last digit of an escape it had no need to repair, so
`é` came out as `é9` once anything else in the document was repaired. It also gave up
on a second half of a surrogate pair that was cut or was none.
*/
@(private = "file")
OTHERS := []recorded.Other_Answer {
	{"repair", `"\"\\u00e9"`, `"\"\\u00e9"`},
	{"repair", `"\"\\u00e9\""`, `"\"\\u00e9\""`},
	{"parse_cut", `"\"\\ud83d\\ude0"`, `[""]`},
	{"parse_cut", `"\"\\ud83d\\ud83d\""`, `["��"]`},
	{"parse", `"\"\\ud83d\\ude0"`, `""`},
	{"parse", `"\"\\ud83d\\ud83d\""`, `"��"`},
}

@(test)
documents_are_read_as_the_rust_release_does :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS, OTHERS)
}

// The Rust release read any depth, and overflowed its stack on enough of it.
@(test)
nesting_past_the_limit_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	_, within := parse_cut(strings.repeat("[", 127))
	testing.expect(t, within)
	_, past := parse_cut(strings.repeat(`{"a":`, 128))
	testing.expect(t, !past)
	testing.expect_value(t, json.to_string(parse(strings.repeat("[", 1 << 20))), "{}")
}

