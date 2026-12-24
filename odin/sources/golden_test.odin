package sources

import "core:strings"
import "core:testing"
import "core:time"

import "pa:json"
import "pa:wire"

// What the Rust release answered, recorded by running it (`odin/README.md`).
Golden :: struct {
	clocks:     []u64,
	durations:  []Golden_Duration,
	instants:   []Golden_Instant,
	crons:      []Golden_Cron,
	sentences:  []Golden_Sentence,
	glob_paths: []string,
	globs:      []Golden_Glob,
	schemas:    []Golden_Schema,
	starts:     []Golden_Start,
	exchanges:  []Golden_Exchange,
}

Golden_Duration :: struct {
	text:         string,
	with_seconds: Maybe(u64),
	from_minutes: Maybe(u64),
}

Golden_Instant :: struct {
	text:    string,
	unix_ms: Maybe(u64),
}

Golden_Cron :: struct {
	text:       string,
	error:      Maybe(string),
	expression: Maybe(string),
	runs:       []Golden_Runs `wire:",optional"`,
}

Golden_Runs :: struct {
	next:       []Maybe(u64),
	latest_due: u64,
}

Golden_Sentence :: struct {
	text:    string,
	answers: []struct {
		error:      Maybe(string),
		schedule:   struct {
			every: Maybe(u64),
			at:    Maybe(u64),
			cron:  Maybe(string),
		} `wire:",optional"`,
		expression: Maybe(string),
		next:       Maybe(u64),
		latest_due: Maybe(u64),
	},
}

Golden_Glob :: struct {
	pattern: string,
	error:   Maybe(string),
	matches: []i64 `wire:",optional"`,
}

Golden_Schema :: struct {
	kind:   Kind,
	schema: json.Value,
}

Golden_Start :: struct {
	kind:    Kind,
	name:    string,
	options: json.Value `wire:",optional"`,
	error:   Maybe(string),
}

Golden_Exchange :: struct {
	options:        json.Value,
	// A character a byte.
	sent:           string,
	ends:           bool,
	runtime_closed: bool,
	statuses:       []i64,
	closes:         bool,
	// Each as the text of its JSON.
	events:         []string,
}

// In `context.allocator`.
golden :: proc(t: ^testing.T) -> (g: Golden) {
	document, err := json.parse(#load("testdata/golden.json", string))
	testing.expect_value(t, err, nil)
	testing.expect(t, wire.decode(document, &g), "the recording has another shape")
	return g
}

@(test)
durations_and_instants_read_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g := golden(t)
	maybe :: proc(value: u64, ok: bool) -> Maybe(u64) {
		return ok ? value : nil
	}
	for c in g.durations {
		testing.expectf(
			t,
			maybe(parse_duration(c.text, .With_Seconds)) == c.with_seconds,
			"%q",
			c.text,
		)
		testing.expectf(
			t,
			maybe(parse_duration(c.text, .From_Minutes)) == c.from_minutes,
			"%q",
			c.text,
		)
	}
	for c in g.instants {
		testing.expectf(t, maybe(parse_instant(c.text)) == c.unix_ms, "%q", c.text)
	}
}

@(test)
crons_run_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g := golden(t)
	for c in g.crons {
		cron, problem := parse_cron(c.text)
		testing.expect_value(t, problem, c.error.? or_else "")
		if problem != "" {
			continue
		}
		testing.expect_value(t, cron.expression, c.expression.? or_else "")
		testing.expect_value(t, len(c.runs), len(g.clocks))
		for runs, i in c.runs {
			after := g.clocks[i]
			for expected in runs.next {
				testing.expect_value(t, next_after(cron, after), expected)
				after = expected.? or_else max(u64)
			}
			first := runs.next[0].? or_else 0
			testing.expect_value(
				t,
				latest_due(cron, first, first + 400 * DAY_MINUTES * MINUTE_MS + 1),
				runs.latest_due,
			)
		}
	}
}

@(test)
sentences_read_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g := golden(t)
	for c in g.sentences {
		for answer, i in c.answers {
			now := g.clocks[i]
			schedule, expression, problem := parse_schedule(c.text, now, 10 * time.Second)
			testing.expect_value(t, problem, answer.error.? or_else "")
			if problem != "" {
				continue
			}
			testing.expect_value(t, expression, answer.expression.? or_else "")
			every, _ := schedule.(Every)
			at, _ := schedule.(At)
			cron, _ := schedule.(Cron)
			testing.expect_value(t, every.interval_ms, answer.schedule.every.? or_else 0)
			testing.expect_value(t, at.unix_ms, answer.schedule.at.? or_else 0)
			testing.expect_value(t, cron.expression, answer.schedule.cron.? or_else "")
			testing.expect_value(t, next_after(schedule, now), answer.next)
			testing.expect_value(
				t,
				latest_due(schedule, now, now + 90 * DAY_MINUTES * MINUTE_MS + 12_345),
				answer.latest_due.? or_else 0,
			)
		}
	}
}

@(test)
globs_match_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g := golden(t)
	for c in g.globs {
		glob, problem := parse_glob(c.pattern)
		testing.expect_value(t, problem, c.error.? or_else "")
		if problem != "" {
			continue
		}
		matches: [dynamic]string
		for path in g.glob_paths {
			if glob_matches(glob, path) {
				append(&matches, path)
			}
		}
		expected: [dynamic]string
		for index in c.matches {
			append(&expected, g.glob_paths[index])
		}
		testing.expectf(
			t,
			strings.join(matches[:], "|") == strings.join(expected[:], "|"),
			"%q matches %q, recorded %q",
			c.pattern,
			matches,
			expected,
		)
	}
}
