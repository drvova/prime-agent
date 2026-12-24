package incident

import "core:fmt"
import "core:slice"
import "core:strings"

import "pa:json"
import "pa:text"

// From the least.
Severity :: enum {
	Info,
	Warn,
	Error,
	Critical,
}

Category :: enum {
	Supervisor,
	Anomaly,
	Recovery,
}

Event :: struct {
	time_ms:  i64,
	severity: Severity,
	category: Category,
	class:    string,
	// Whose event it is: a worker, a session, or the daemon by its socket.
	subject:  string,
	summary:  string,
	// The ids and names it can be looked up by.
	tokens:   []string,
}

// What a line that fits `pattern` says. `subject`, `summary` and `tokens` are
// templates of the pattern's holes; without a subject the event is the daemon's.
@(private = "file")
Rule :: struct {
	pattern:   string,
	severity:  Severity,
	category:  Category,
	class:     string,
	subject:   string,
	summary:   string,
	tokens:    []string,
	// The hole that holds an error, which is shortened.
	error:     int,
	// The event is a timeout when the error says that the worker did not answer.
	times_out: bool,
	// Of a command that failed: what the event is depends on the error.
	command:   bool,
}

@(private = "file", rodata)
LINES := [?]Rule {
	{
		pattern = "Prime Agent daemon supervisor {S0} listening on {S0}",
		class = "supervisor-start",
		summary = "daemon supervisor listening",
	},
	{
		pattern = "Daemon supervisor startup failed: {R1}",
		severity = .Error,
		class = "supervisor-start",
		summary = "supervisor startup failed: {1}",
		error = 1,
	},
	{pattern = "Supervisor command {S1} failed: {R2}", error = 2, command = true},
	{
		pattern = "[Failed|could not][ to|] catch up [snapshot |]client {S0} for {S1}: {R2}",
		severity = .Warn,
		class = "command-failure",
		subject = "session {1}",
		summary = "client catch-up failed for session {1}: {2}",
		tokens = {"{1}"},
		error = 2,
		times_out = true,
	},
	{
		pattern = "[Failed|could not][ to|] catch up [snapshot |]client {S0}: {R2}",
		severity = .Warn,
		class = "command-failure",
		summary = "client catch-up failed: {2}",
		error = 2,
		times_out = true,
	},
	{
		pattern = "Could not list heartbeats from a worker: {R1}",
		severity = .Warn,
		class = "command-failure",
		summary = "worker heartbeat list failed: {1}",
		error = 1,
		times_out = true,
	},
	{
		pattern = "Recovered worker {S1} without replaying uncertain operations: {R2}",
		severity = .Warn,
		category = .Recovery,
		class = "recovery-replay",
		subject = "worker {1}",
		summary = "worker {1} recovered; {2}",
		tokens = {"{1}"},
	},
	{
		pattern = "Recovered worker {S1}",
		category = .Recovery,
		class = "recovery-replay",
		subject = "worker {1}",
		summary = "worker {1} recovered",
		tokens = {"{1}"},
	},
	{
		pattern = "Could not adopt worker {S1}: {R2}",
		severity = .Warn,
		category = .Recovery,
		class = "recovery-failure",
		subject = "worker {1}",
		summary = "could not adopt worker {1}: {2}",
		tokens = {"{1}"},
		error = 2,
	},
	{
		pattern = "Could not recover worker {S1}: {R2}",
		severity = .Error,
		category = .Recovery,
		class = "recovery-failure",
		subject = "worker {1}",
		summary = "could not recover worker {1}: {2}",
		tokens = {"{1}"},
		error = 2,
	},
	{
		pattern = "Worker {S1} failed after three recovery attempts",
		severity = .Error,
		category = .Recovery,
		class = "recovery-failure",
		subject = "worker {1}",
		summary = "worker {1} failed after three recovery attempts",
		tokens = {"{1}"},
	},
	{
		pattern = "Worker {S1} is unresponsive; parked failed after {D0} probe rounds",
		severity = .Error,
		category = .Recovery,
		class = "recovery-failure",
		subject = "worker {1}",
		summary = "{4}",
		tokens = {"{1}"},
	},
	{
		pattern = "Reclaimed stale registration for stopped worker {S1}",
		category = .Recovery,
		class = "recovery-action",
		subject = "worker {1}",
		summary = "reclaimed stale registration for stopped worker {1}",
		tokens = {"{1}"},
	},
	{
		pattern = "Migrated {D1} scheduled jobs into session artifacts",
		category = .Recovery,
		class = "recovery-action",
		summary = "migrated {1} scheduled jobs into session artifacts",
	},
	{
		pattern = "launched replacement supervisor on {S0}",
		category = .Recovery,
		class = "recovery-action",
		summary = "{4}",
	},
	{
		pattern = "Woke session worker for a due scheduled job: {S0}",
		class = "supervisor-action",
		summary = "{4}",
	},
	{
		pattern = "Evicted idle worker {S1} root=[{S0}|] idleMinutes={D2} sessions={D3}",
		class = "worker-stop",
		subject = "worker {1}",
		summary = "evicted idle worker {1} (idle {2}m, {3} session(s))",
		tokens = {"{1}"},
	},
	{
		pattern = "Evicted empty session worker {S1} root={S0} on last client detach",
		class = "worker-stop",
		subject = "worker {1}",
		summary = "evicted empty session worker {1} on last detach",
		tokens = {"{1}"},
	},
}

// What a worker says of itself. Hole 0 is the worker.
@(private = "file", rodata)
WORKER_LINES := [?]Rule {
	{
		pattern = "Prime Agent daemon listening on {S1}",
		class = "worker-start",
		subject = "worker {0}",
		summary = "worker {0} started",
		tokens = {"{0}"},
	},
	{
		pattern = CRASH,
		severity = .Critical,
		class = "worker-crash",
		subject = "worker {0}",
		summary = "worker {0} crashed: {4}",
		tokens = {"{0}"},
		error = 4,
	},
	{
		pattern = "shutting down (exit {D1}); closing {D2} active session(s)",
		class = "worker-stop",
		subject = "worker {0}",
		summary = "worker {0} stopped (exit {1}, {2} session(s) closed)",
		tokens = {"{0}"},
	},
	{
		pattern = "received {S1}; shutting down",
		class = "worker-stop",
		subject = "worker {0}",
		summary = "worker {0} received {1}; shutting down",
		tokens = {"{0}"},
	},
	{
		pattern = "shutdown command received over socket; {D1} active session(s) will be closed",
		class = "worker-stop",
		subject = "worker {0}",
		summary = "worker {0} stop requested ({1} active session(s))",
		tokens = {"{0}"},
	},
	{
		pattern = "Passivated idle child sessionId={S1} name={N2} idleMinutes={D3}",
		class = "worker-passivation",
		subject = "session {1}",
		summary = "passivated idle child session {1} (idle {3}m)",
		tokens = {"{0}", "{1}", "{2}"},
	},
}

@(private = "file")
CRASH :: "[uncaught exception|unhandled rejection]: {R1}"

@(private = "file")
NO_ANSWER :: "Timed out waiting for daemon worker response"

@(private = "file")
SUMMARY_LENGTH :: 120
@(private = "file")
ERROR_LENGTH :: 100

// The worker whose socket this is.
worker_of_socket :: proc(path: string) -> (worker: string, ok: bool) {
	name := path[strings.last_index_any(path, `/\`) + 1:]
	holes: Holes
	holes, ok = fits(name, "[prime-agent-|]worker-{X0}-{H1}[.sock|]")
	return holes[1], ok
}

// A worker a log line shows to have had a process id.
Sighting :: struct {
	time_ms: i64,
	pid:     i64,
	worker:  string,
}

// By time. A process id can be given again, so its owner depends on when.
sightings_of :: proc(entries: []Entry) -> []Sighting {
	seen := make([dynamic]Sighting)
	for entry in entries {
		pid, has_pid := entry.pid.?
		path, has_path := entry.socket_path.?
		if worker, is_worker := worker_of_socket(path); has_pid && has_path && is_worker {
			append(&seen, Sighting{entry.time_ms, pid, worker})
		}
	}
	slice.stable_sort_by(seen[:], proc(a, b: Sighting) -> bool {return a.time_ms < b.time_ms})
	return seen[:]
}

// What an entry tells; false when nothing worth telling.
classify :: proc(entry: Entry, sightings: []Sighting) -> (event: Event, ok: bool) {
	msg := text.first_line(entry.msg)
	path, has_path := entry.socket_path.?
	worker, is_worker := worker_of_socket(path)
	daemon := path if has_path else "daemon"
	event.time_ms = entry.time_ms

	if entry.component == "ai.provider" {
		return provider_failure(entry, sightings), true
	}
	if holes, forwarded := fits(entry.msg, "Session worker {H1} stderr:[ |]{*2}"); forwarded {
		return worker_event(entry, holes[1], holes[2], true)
	}
	if known, is_known := by_rules(LINES[:], entry, msg, daemon, ""); is_known {
		return known, true
	}
	if holes, failed := fits(msg, `daemon command "{Q1}" failed: {R2}`); failed {
		event = command_failure(entry, holes[1], holes[2])
		event.subject = "worker"
		if is_worker {
			event.subject = fmt.aprintf("worker %s", worker)
			event.tokens = slice.concatenate([][]string{{worker}, event.tokens})
		}
		return event, true
	}
	if entry.component == DAEMON {
		if is_worker {
			// As the supervisor's copy of the line is told, so that the two are one.
			if own, is_own := worker_event(entry, worker, msg, false); is_own {
				return own, true
			}
		} else if _, crashed := fits(msg, CRASH); crashed {
			event.severity = .Critical
			event.class = "worker-crash"
			event.subject = "worker"
			event.summary = fmt.aprintf("worker crashed: %s", text.shortened(msg, ERROR_LENGTH))
			return event, true
		}
	}
	if entry.component == SUPERVISOR || entry.component == DAEMON {
		// A line nobody knows may still matter.
		event.severity = .Error if entry.level == "error" else .Warn
		event.class = "diagnostic"
		event.subject = fmt.aprintf("worker %s", worker) if is_worker else daemon
		event.summary = text.shortened(msg, SUMMARY_LENGTH)
		return event, true
	}
	return {}, false
}

@(private = "file")
by_rules :: proc(
	rules: []Rule,
	entry: Entry,
	line, daemon, worker: string,
) -> (
	event: Event,
	ok: bool,
) {
	for rule in rules {
		holes := fits(line, rule.pattern) or_continue
		holes[0] = worker
		if rule.command {
			event = command_failure(entry, holes[1], holes[2])
			event.subject = daemon
			return event, true
		}
		event = {
			time_ms  = entry.time_ms,
			severity = rule.severity,
			category = rule.category,
			class    = rule.class,
			subject  = daemon,
		}
		if rule.subject != "" {
			event.subject = filled(rule.subject, holes)
		}
		tokens := make([dynamic]string)
		for template in rule.tokens {
			// A session without a name is logged with an empty one.
			if token := strings.trim(filled(template, holes), `"`); token != "" {
				append(&tokens, token)
			}
		}
		event.tokens = tokens[:]
		if rule.error != 0 {
			error := holes[rule.error]
			switch {
			case rule.class == "supervisor-start" && is_lock_held(error):
				event.severity = .Warn
				event.summary = "supervisor startup blocked: another daemon holds the lock"
				return event, true
			case:
				if rule.times_out && strings.contains(error, NO_ANSWER) {
					event.severity = .Error
					event.class = "timeout"
				}
				holes[rule.error] = text.shortened(error_text(error), ERROR_LENGTH)
			}
		} else if rule.class == "recovery-replay" && holes[2] != "" {
			holes[2] = lost_operations(holes[2])
		}
		event.summary = filled(rule.summary, holes)
		return event, true
	}
	return {}, false

	is_lock_held :: proc(error: string) -> bool {
		lower := strings.to_lower(error, context.temp_allocator)
		return strings.contains(lower, "lock file is already being held")
	}
}

@(private = "file")
error_text :: proc(error: string) -> string {
	line := text.first_line(error)
	if strings.has_prefix(line, "Error:") {
		return strings.trim_left_proc(line[len("Error:"):], text.is_space)
	}
	return line
}

// What a worker wrote to its standard error. A line nobody knows is only told
// if `any_line`.
@(private = "file")
worker_event :: proc(
	entry: Entry,
	worker, body: string,
	any_line: bool,
) -> (
	event: Event,
	ok: bool,
) {
	// Blank lines and the frames of a stack belong to the event before them.
	start := strings.trim_left_proc(body, text.is_space)
	after := strings.trim_prefix(start, "at")
	if start == "" ||
	   len(after) < len(start) && strings.trim_left_proc(after, text.is_space) != after {
		return {}, false
	}
	line := text.first_line(body)
	event, ok = by_rules(WORKER_LINES[:], entry, line, "", worker)
	if ok || !any_line {
		return event, ok
	}
	return {
			time_ms = entry.time_ms,
			severity = .Warn,
			class = "worker-stderr",
			subject = fmt.aprintf("worker %s", worker),
			summary = fmt.aprintf(
				"worker %s stderr: %s",
				worker,
				text.shortened(line, ERROR_LENGTH),
			),
			tokens = slice.clone([]string{worker}),
		},
		true
}

@(private = "file")
command_failure :: proc(entry: Entry, command, error: string) -> (event: Event) {
	KNOWN := [?]struct {
		says:     string,
		severity: Severity,
		class:    string,
		summary:  string,
	} {
		{NO_ANSWER, .Error, "timeout", "timed out waiting for worker response"},
		{"authentication failed", .Error, "auth", "worker authentication failed"},
		{"Session worker is starting", .Warn, "command-failure", "session worker is starting"},
		{"preparing an update", .Info, "command-failure", "update restart in preparation"},
		{"Session worker is recovering", .Warn, "command-failure", "session worker is recovering"},
	}
	event = {
		time_ms  = entry.time_ms,
		severity = .Warn,
		class    = "command-failure",
	}
	line := text.first_line(error)
	reason: string
	for known in KNOWN {
		said := line
		if known.class == "auth" {
			said = strings.to_lower(line, context.temp_allocator)
		}
		if strings.contains(said, known.says) {
			event.severity, event.class = known.severity, known.class
			reason = known.summary
			break
		}
	}
	if reason == "" {
		UNKNOWN :: "Unknown active session: "
		at := strings.index(line, UNKNOWN)
		id := line[at + len(UNKNOWN):] if at >= 0 else ""
		if end := strings.index_proc(id, text.is_space); end >= 0 {
			id = id[:end]
		}
		if id != "" {
			event.tokens = slice.clone([]string{id})
			reason = fmt.aprintf("unknown active session %s", id)
		} else {
			event.tokens = quoted_texts(line)
			reason = text.shortened(error_text(line), ERROR_LENGTH)
		}
	}
	event.summary = fmt.aprintf("command %s failed: %s", command, reason)
	return event
}

// What stands between each quote and the next: names of sessions, and what is
// between two of them.
@(private = "file")
quoted_texts :: proc(line: string) -> []string {
	found := make([dynamic]string)
	parts := strings.split(line, `"`, context.temp_allocator)
	for part, i in parts {
		if 0 < i && i < len(parts) - 1 && part != "" {
			append(&found, part)
		}
	}
	return found[:]
}

@(private = "file")
Operation_Count :: struct {
	name:  string,
	count: int,
}

// The operations a recovery did not repeat, the four most frequent by name.
@(private = "file")
lost_operations :: proc(list: string) -> string {
	SHOWN :: 4
	total, shown := 0, 0
	counts := make([dynamic]Operation_Count)
	remaining := list
	next: for item in strings.split_iterator(&remaining, ",") {
		name := text.trim(item)
		if name == "" {
			continue
		}
		total += 1
		for &known in counts {
			if known.name == name {
				known.count += 1
				continue next
			}
		}
		append(&counts, Operation_Count{name, 1})
	}
	slice.sort_by(counts[:], proc(a, b: Operation_Count) -> bool {
		return a.count > b.count || a.count == b.count && a.name < b.name
	})
	b := strings.builder_make()
	fmt.sbprintf(&b, "%d uncertain operation%s not replayed (", total, "" if total == 1 else "s")
	if total == 0 {
		strings.write_string(&b, "none listed")
	}
	for known, i in counts[:min(SHOWN, len(counts))] {
		fmt.sbprintf(&b, "%s%s x%d", ", " if i > 0 else "", known.name, known.count)
		shown += known.count
	}
	if len(counts) > SHOWN {
		fmt.sbprintf(&b, ", +%d more", total - shown)
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

@(private = "file")
provider_failure :: proc(entry: Entry, sightings: []Sighting) -> (event: Event) {
	event = {
		time_ms  = entry.time_ms,
		severity = .Error,
		category = .Anomaly,
		class    = "provider",
		subject  = "provider",
	}
	worker := ""
	if pid, has_pid := entry.pid.?; has_pid {
		event.subject = fmt.aprintf("pid %d", pid)
		for sighting in sightings {
			if sighting.pid == pid && sighting.time_ms <= entry.time_ms {
				worker = sighting.worker
			}
		}
	}
	if worker != "" {
		event.subject = fmt.aprintf("worker %s", worker)
	}
	if entry.msg != "provider stream failure" {
		event.summary = text.shortened(text.first_line(entry.msg), SUMMARY_LENGTH)
		return event
	}
	if worker != "" {
		event.tokens = slice.clone([]string{worker})
	}
	kind := json.get(entry.fields, "kind").(string) or_else "unknown"
	status := ""
	if code, is_number := json.get(entry.fields, "status").(i64); is_number {
		status = fmt.aprintf(" %d", code)
	}
	event.summary = fmt.aprintf(
		"provider stream failure (%s%s) for %s",
		kind,
		status,
		event.subject,
	)
	return event
}

// What all of `entries` tell. A worker's start, stop or crash is logged twice,
// by it and by the supervisor: of the same words from both within two seconds,
// one is kept.
events_of :: proc(entries: []Entry, sightings: []Sighting) -> []Event {
	Seen :: struct {
		time_ms:   i64,
		component: string,
	}
	last_seen := make(map[string]Seen, context.temp_allocator)
	events := make([dynamic]Event)
	for entry in entries {
		event := classify(entry, sightings) or_continue
		switch event.class {
		case "worker-start", "worker-stop", "worker-crash", "worker-passivation":
			seen, was_seen := last_seen[event.summary]
			if was_seen &&
			   seen.component != entry.component &&
			   abs(event.time_ms - seen.time_ms) <= 2000 {
				continue
			}
			last_seen[event.summary] = {event.time_ms, entry.component}
		}
		append(&events, event)
	}
	return events[:]
}
