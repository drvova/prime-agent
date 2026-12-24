package session

import "core:strings"
import "core:testing"

import "pa:json"
import "pa:wire"

// Lines of real sessions, and of ones other programs wrote.
@(test)
a_captured_line_is_written_back_as_it_was :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	CAPTURED :: [?]string {
		#load("testdata/captured.jsonl", string),
		#load("testdata/foreign.jsonl", string),
	}
	count := 0
	for lines in CAPTURED {
		rest := lines
		for line in strings.split_lines_iterator(&rest) {
			document, err := json.parse(line)
			testing.expect_value(t, err, nil)
			row: Row
			testing.expectf(t, wire.decode(document, &row), "not read: %s", line)
			// The one spelling of another program that is read as ours.
			if stop, _ := json.pointer(document, "/message/stopReason"); json.equal(stop, "tool_calls") {
				document = json.with(
					document,
					"message",
					json.with(json.get(document, "message"), "stopReason", "toolUse"),
				)
			}
			written := wire.encode(row)
			testing.expectf(
				t,
				json.equal(written, document),
				"%s\nwas written back as\n%s",
				line,
				json.to_string(written),
			)
			count += 1
		}
	}
	testing.expect_value(t, count, 47)
}

@(test)
a_session_id_is_no_path :: proc(t: ^testing.T) {
	for wrong in ([]string{"", ".", "..", "a/b", `a\b`, "c:"}) {
		testing.expectf(t, !is_session_id(wrong), "%q", wrong)
	}
	for id in ([]string{"019a0b4f-6000-7000", "...", "a.b"}) {
		testing.expectf(t, is_session_id(id), "%q", id)
	}
}
