package commands

import "core:testing"

import "pa:json"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"table", proc(given: json.Value) -> json.Value {
			rows := make([dynamic]json.Value)
			for command in BUILTIN {
				hint := recorded.when_ok(command.argument_hint, command.argument_hint != "")
				append(
					&rows,
					recorded.list(
						command.name,
						recorded.list(command.alias) if command.alias != "" else recorded.list(),
						command.description,
						hint,
						command.runs_in == .Session,
						command.takes_argument,
					),
				)
			}
			return json.Array(rows[:])
		}},
	{"names", proc(given: json.Value) -> json.Value {
			return recorded.list(names()).(json.Array)[0]
		}},
	{"find", proc(given: json.Value) -> json.Value {
			command := find(given.(string))
			return recorded.list(
				recorded.when_ok(command.name if command != nil else "", command != nil),
				takes_argument(given.(string)),
				command != nil,
			)
		}},
	{"parse_line", proc(given: json.Value) -> json.Value {
			name, arguments, ok := parse_line(given.(string))
			return recorded.list(name, arguments) if ok else nil
		}},
	{"suggestion", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(suggestion(given.(string), names()))
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
