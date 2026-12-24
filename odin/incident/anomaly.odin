package incident

import "core:fmt"
import "core:slice"
import "core:strings"

// Commands that got no answer further apart than this are not one stall.
STALL_WINDOW_MS :: 30 * 60 * 1000
@(private = "file")
BURST_WINDOW_MS :: 10 * 60 * 1000
@(private = "file")
BURST_COUNT :: 3
// A session that logs nothing for this long.
@(private = "file")
GAP_MS :: 10 * 60 * 1000

// `3s`, `2m5s` or `1h30m`: never nothing.
duration_text :: proc(ms: i64, allocator := context.allocator) -> string {
	total := max((ms + 500) / 1000, 1)
	hours, minutes, seconds := total / 3600, total / 60 % 60, total % 60
	first, second := seconds, i64(0)
	units := [2]string{"s", ""}
	switch {
	case hours > 0:
		first, second, units = hours, minutes, {"h", "m"}
	case minutes > 0:
		first, second, units = minutes, seconds, {"m", "s"}
	}
	if second == 0 {
		return fmt.aprintf("%d%s", first, units[0], allocator = allocator)
	}
	return fmt.aprintf("%d%s%d%s", first, units[0], second, units[1], allocator = allocator)
}

// The most events, by time, that lie within `window_ms`; the first such run.
@(private = "file")
densest_run :: proc(events: []Event, window_ms: i64) -> (run: []Event) {
	start := 0
	for event, end in events {
		for event.time_ms - events[start].time_ms > window_ms {
			start += 1
		}
		if end - start + 1 > len(run) {
			run = events[start:end + 1]
		}
	}
	return run
}

// The events of `subject` of any of `classes`, or of all, by time.
@(private = "file")
select :: proc(events: []Event, subject: string, classes: ..string) -> []Event {
	selected := make([dynamic]Event)
	for event in events {
		if event.subject == subject &&
		   (len(classes) == 0 || slice.contains(classes, event.class)) {
			append(&selected, event)
		}
	}
	slice.stable_sort_by(selected[:], proc(a, b: Event) -> bool {return a.time_ms < b.time_ms})
	return selected[:]
}

@(private = "file")
subjects_of :: proc(events: []Event) -> []string {
	subjects := make([dynamic]string)
	for event in events {
		if !slice.contains(subjects[:], event.subject) {
			append(&subjects, event.subject)
		}
	}
	return subjects[:]
}

// What a subject's events say together: commands left without an answer, many
// warnings at once, a session gone quiet.
anomalies_of :: proc(events: []Event) -> []Event {
	told := make([dynamic]Event)
	for event in events {
		if event.category != .Anomaly {
			append(&told, event)
		}
	}
	anomalies := make([dynamic]Event)
	for subject in subjects_of(told[:]) {
		stall := densest_run(select(told[:], subject, "timeout"), STALL_WINDOW_MS)
		if len(stall) >= 2 {
			append(&anomalies, anomaly(stall, .Error, "command timeouts"))
		}
		troubles := select(told[:], subject, "command-failure", "auth", "diagnostic")
		if burst := densest_run(troubles, BURST_WINDOW_MS); len(burst) >= BURST_COUNT {
			severity := Severity.Info
			for event in burst {
				severity = max(severity, event.severity)
			}
			append(&anomalies, anomaly(burst, severity, "warnings/errors"))
		}
		if strings.has_prefix(subject, "session ") {
			own := select(told[:], subject)
			for event, i in own[1:] {
				if gap := event.time_ms - own[i].time_ms; gap >= GAP_MS {
					append(
						&anomalies,
						Event {
							time_ms = own[i].time_ms,
							severity = .Warn,
							category = .Anomaly,
							class = "anomaly",
							subject = subject,
							summary = fmt.aprintf(
								"%s: %s event gap (no logged events)",
								subject,
								duration_text(gap),
							),
						},
					)
				}
			}
		}
	}
	slice.stable_sort_by(anomalies[:], proc(a, b: Event) -> bool {return a.time_ms < b.time_ms})
	return anomalies[:]

	anomaly :: proc(run: []Event, severity: Severity, what: string) -> Event {
		subject := run[0].subject
		return {
			time_ms = run[0].time_ms,
			severity = severity,
			category = .Anomaly,
			class = "anomaly",
			subject = subject,
			summary = fmt.aprintf(
				"%s: %d %s over %s",
				subject,
				len(run),
				what,
				duration_text(run[len(run) - 1].time_ms - run[0].time_ms),
			),
		}
	}
}

Stall :: struct {
	subject:         string,
	last_timeout_ms: i64,
}

// Each subject's stall, by when it last got no answer: until then a notice of it
// that the user dismissed stays dismissed.
stalls_of :: proc(events: []Event) -> []Stall {
	stalls := make([dynamic]Stall)
	for subject in subjects_of(events) {
		run := densest_run(select(events, subject, "timeout"), STALL_WINDOW_MS)
		if len(run) >= 2 {
			append(&stalls, Stall{subject, run[len(run) - 1].time_ms})
		}
	}
	return stalls[:]
}
