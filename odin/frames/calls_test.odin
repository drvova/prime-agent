package frames

import "core:encoding/hex"
import "core:strings"
import "core:testing"

import "pa:json"
import "pa:wire/recorded"

@(private = "file")
limits_of :: proc(given: json.Value) -> Limits {
	return {
		header_bytes = recorded.as(int, recorded.item(given, 0)),
		payload_bytes = recorded.as(int, recorded.item(given, 1)),
	}
}

@(private = "file")
bytes_of :: proc(document: json.Value) -> []byte {
	bytes, _ := hex.decode(transmute([]byte)document.(string))
	return bytes
}

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"frame", proc(given: json.Value) -> json.Value {
			payload := bytes_of(recorded.item(given, 3))
			start, problem := head(recorded.item(given, 2), len(payload), limits_of(given))
			if problem != "" {
				return problem
			}
			text := strings.concatenate({string(hex.encode(start)), string(hex.encode(payload))})
			return recorded.list(text)
		}},
	{"push", proc(given: json.Value) -> json.Value {
			decoder := Decoder {
				limits = limits_of(given),
			}
			told := make([dynamic]json.Value)
			for chunk in recorded.item(given, 2).(json.Array) {
				frames, problem := push(&decoder, bytes_of(chunk))
				if problem != "" {
					// What follows is the parser's own account of the JSON.
					words, _, _ := strings.partition(problem, " JSON: ")
					append(&told, words)
					return json.Array(told[:])
				}
				whole := make([dynamic]json.Value)
				for frame in frames {
					payload := string(hex.encode(frame.payload))
					append(&whole, recorded.list(frame.header, payload))
				}
				append(&told, json.Array(whole[:]))
			}
			append(&told, end_problem(decoder))
			return json.Array(told[:])
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
