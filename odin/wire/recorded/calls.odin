package recorded

import "core:mem/virtual"
import "core:testing"

import "pa:json"
import "pa:wire"

// A function of the package, called with what a call of the recording is `given`.
Function :: struct {
	name:   string,
	answer: proc(given: json.Value) -> json.Value,
}

// A call the package is known to answer otherwise than the Rust release did.
Other_Answer :: struct {
	function: string,
	given:    string,
	answer:   string,
}

/*
Makes the calls in `testdata/calls.json` and compares what they answer with what the
Rust release did (`record_calls` in the crate's history recorded it). `functions` has
one for every name of the recording; every one of `others` has to be there still.
*/
replay_calls :: proc(
	t: ^testing.T,
	recording: string,
	functions: []Function,
	others: []Other_Answer = {},
	loc := #caller_location,
) {
	Call :: struct {
		given:  json.Value,
		answer: json.Value,
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	document, err := json.parse(recording)
	testing.expect_value(t, err, nil, loc)
	met := make([]bool, len(others))
	made := 0
	for function in functions {
		calls, is_recorded := json.get(document, function.name).(json.Array)
		testing.expectf(t, is_recorded, "%s is not recorded", function.name, loc = loc)
		made += int(is_recorded)
		for recorded in calls {
			call := as(Call, recorded)
			here := function.answer(call.given)
			if same(here, call.answer) {
				continue
			}
			given, told := json.to_string(call.given), json.to_string(here)
			is_known := false
			for other, i in others {
				if other == {function.name, given, told} {
					met[i], is_known = true, true
				}
			}
			testing.expectf(
				t,
				is_known,
				"%s of %s\n    is  %s\n    not %s",
				function.name,
				given,
				told,
				json.to_string(call.answer),
				loc = loc,
			)
		}
	}
	testing.expect_value(t, made, len(document.(json.Object)), loc)
	for other, i in others {
		testing.expectf(t, met[i], "no longer answers so: %v", other, loc = loc)
	}
}

as :: proc($T: typeid, document: json.Value, loc := #caller_location) -> (value: T) {
	assert(wire.decode(document, &value), "a call is given what it cannot take", loc)
	return value
}

item :: proc(document: json.Value, index: int) -> json.Value {
	return document.(json.Array)[index]
}

list :: proc(items: ..any) -> json.Value {
	documents := make([]json.Value, len(items))
	for value, i in items {
		documents[i] = wire.encode(value)
	}
	return json.Array(documents)
}

when_ok :: proc(value: any, ok: bool) -> json.Value {
	return wire.encode(value) if ok else nil
}
