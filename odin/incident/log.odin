/*
What the daemon did, told from the logs it wrote.

A line of a log is read as an `Entry`, an entry classified as an `Event` by the
tables in `classify.odin`, and events that belong together are told as one
anomaly. Nothing here finds, reads or shows a log.

All of it allocates in `context.allocator`, shares the text it was given, and
frees nothing: give it an arena.
*/
package incident

import "core:math"
import "core:strings"

import "pa:json"
import "pa:text"

Entry :: struct {
	time_ms:     i64,
	level:       string,
	component:   string,
	msg:         string,
	socket_path: Maybe(string),
	pid:         Maybe(i64),
	// The whole record.
	fields:      json.Object,
}

SUPERVISOR :: "coding-agent.daemon-supervisor"
DAEMON :: "coding-agent.daemon"

// One line of the structured log.
parse_log_line :: proc(line: string) -> (entry: Entry, ok: bool) {
	document, problem := json.parse(text.trim(line))
	if problem != nil {
		return {}, false
	}
	entry.fields = document.(json.Object) or_return
	entry.msg = json.get(document, "msg").(string) or_return
	entry.time_ms = text.parse_time(json.get(document, "ts").(string) or_return) or_return
	entry.level = json.get(document, "level").(string) or_else "warn"
	entry.component = json.get(document, "component").(string) or_else "unknown"
	if path, is_text := json.get(document, "socketPath").(string); is_text {
		entry.socket_path = path
	}
	pid, _ := json.get(document, "pid")
	#partial switch v in pid {
	case i64:
		entry.pid = v
	case u64:
		entry.pid = max(i64)
	case f64:
		if math.trunc(v) == v {
			entry.pid = max(i64) if v >= 1 << 63 else i64(max(v, -(1 << 63)))
		}
	}
	return entry, true
}

// One line of a daemon's own log: `[time] supervisor: message` or `[time] message`.
parse_daemon_log_line :: proc(line: string) -> (entry: Entry, ok: bool) {
	trimmed := text.trim(line)
	strings.has_prefix(trimmed, "[") or_return
	time_text, _, rest := strings.partition(trimmed[1:], "]")
	entry.time_ms = text.parse_time(time_text) or_return
	entry.msg = strings.trim_left_proc(rest, text.is_space)
	entry.level = "warn"
	entry.component = DAEMON
	if strings.has_prefix(entry.msg, "supervisor:") {
		entry.component = SUPERVISOR
		entry.msg = text.trim(entry.msg[len("supervisor:"):])
	}
	return entry, entry.msg != "" && !strings.contains(entry.msg, "\n")
}
