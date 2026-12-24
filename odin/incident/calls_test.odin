package incident

import "core:testing"

import "pa:json"
import "pa:text"
import "pa:wire/recorded"

@(private = "file")
told_entry :: proc(entry: Entry, ok: bool) -> json.Value {
	if !ok {
		return nil
	}
	return recorded.list(
		entry.time_ms,
		entry.level,
		entry.component,
		entry.msg,
		entry.socket_path,
		entry.pid,
		entry.fields,
	)
}

@(private = "file")
told_events :: proc(events: []Event) -> json.Value {
	told := make([]json.Value, len(events))
	for event, i in events {
		told[i] = recorded.list(
			event.time_ms,
			event.severity,
			event.category,
			event.class,
			event.subject,
			event.summary,
			event.tokens,
		)
	}
	return json.Array(told)
}

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"duration_text", proc(given: json.Value) -> json.Value {
			return duration_text(given.(i64))
		}},
	{"parse_time", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(text.parse_time(given.(string)))
		}},
	{"worker_of_socket", proc(given: json.Value) -> json.Value {
			return recorded.when_ok(worker_of_socket(given.(string)))
		}},
	{"parse_log_line", proc(given: json.Value) -> json.Value {
			return told_entry(parse_log_line(given.(string)))
		}},
	{"parse_daemon_log_line", proc(given: json.Value) -> json.Value {
			return told_entry(parse_daemon_log_line(given.(string)))
		}},
	{"story", proc(given: json.Value) -> json.Value {
			entries := make([dynamic]Entry)
			for line in recorded.as([]string, given) {
				entry, ok := parse_log_line(line)
				if !ok {
					entry = parse_daemon_log_line(line) or_continue
				}
				append(&entries, entry)
			}
			events := events_of(entries[:], sightings_of(entries[:]))
			stalls := make([dynamic]json.Member)
			for stall in stalls_of(events) {
				append(&stalls, json.Member{stall.subject, stall.last_timeout_ms})
			}
			return recorded.list(
				told_events(events),
				told_events(anomalies_of(events)),
				json.Object(stalls[:]),
			)
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS)
}
