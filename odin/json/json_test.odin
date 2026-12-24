package json

import "core:strings"
import "core:testing"

// Each text in `scenarios.json` answers what serde_json answered for it.
@(test)
documents_read_and_write_as_the_rust_release_does :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	scenarios, _ := parse(#load("../agent/testdata/scenarios.json", string))
	golden, _ := parse(#load("../agent/testdata/golden.json", string))
	texts := get(scenarios, "json").(Array)
	expected := get(golden, "json").(Array)
	testing.expect_value(t, len(texts), len(expected))
	for text, i in texts {
		value, err := parse(text.(string))
		answer: Value
		if err == nil {
			items := make([]Value, 2)
			items[0], items[1] = to_string(value), to_string(value, .Pretty)
			answer = Array(items)
		}
		testing.expectf(
			t,
			equal(answer, expected[i]),
			"%s\n  odin %s (%v)\n  rust %s",
			text,
			to_string(answer),
			err,
			to_string(expected[i]),
		)
	}
}

@(test)
nesting_past_the_limit_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	nested :: proc(depth: int) -> string {
		return strings.concatenate({strings.repeat("[", depth), strings.repeat("]", depth)})
	}
	_, within := parse(nested(MAX_DEPTH - 1))
	testing.expect_value(t, within, nil)
	_, past := parse(nested(MAX_DEPTH))
	testing.expect_value(t, past, Error.Max_Depth_Exceeded)
}
