package sources

import "core:fmt"
import "core:strings"
import "core:time"

import "pa:events"

/*
When a timer fires, and when a scheduled job runs next. All times are Unix
milliseconds, and cron fields are read in UTC.

What a procedure of this file refuses it words for whoever wrote it, in
`context.temp_allocator`; "" is no refusal.
*/
Schedule :: union #no_nil {
	Every,
	Cron,
	At,
}

// Each `interval_ms` after the last fire, or after the start before the first.
Every :: struct {
	interval_ms: u64,
}

// Once.
At :: struct {
	unix_ms: u64,
}

// A five-field cron expression: a minute fires when every field matches it, the
// day of the month and the weekday included.
Cron :: struct {
	// The five fields as written, an alias spelled out.
	expression:    string,
	minutes:       Values,
	hours:         Values,
	days_of_month: Values,
	months:        Values,
	// 0 is Sunday; a 7 in the expression is folded into it.
	days_of_week:  Values,
}

@(private)
Values :: bit_set[0 ..< 64;u64]

@(private)
MINUTE_MS :: 60_000
@(private)
DAY_MINUTES :: 24 * 60
// How far a cron search looks, in days. After 28 years dates fall on the same
// weekdays again, except across a century that is no leap year: a weekday on 29
// February can be 40 years from the last one, and then it is not found.
@(private = "file")
HORIZON_DAYS :: 28 * 366

// A scheduled job's sentence, read at `now_ms`: `in <delay>`, `every <interval>`
// or `each <interval>` of at least `shortest`, `at <ISO time>` after now, or
// else a cron expression. The keywords are read in any case, and one pair of
// matching quotes may go around it all. `expression` is what the job keeps: the
// sentence without its quotes, a cron alias spelled out. It and the schedule
// share the memory of `text`.
parse_schedule :: proc(
	text: string,
	now_ms: u64,
	shortest: time.Duration,
) -> (
	schedule: Schedule,
	expression: string,
	problem: string,
) {
	text := text
	text = strings.trim_space(text)
	if n := len(text); n >= 2 && text[0] == text[n - 1] && (text[0] == '"' || text[0] == '\'') {
		text = text[1:n - 1]
	}
	if text == "" {
		return {}, "", "A schedule cannot be empty"
	}
	keyword, _, rest := strings.partition(strings.to_lower(text, context.temp_allocator), " ")
	has_rest := len(keyword) < len(text)
	switch {
	case has_rest && keyword == "in":
		delay, ok := parse_duration(rest, .From_Minutes)
		if !ok || delay > max(u64) - now_ms {
			return {}, "", fmt.tprintf(
				"`in` takes a delay of minutes, hours or days (in 10m, in 2 hours), got %s",
				events.quoted(text),
			)
		}
		return At{now_ms + delay}, text, ""
	case has_rest && (keyword == "every" || keyword == "each"):
		schedule, problem = parse_every(rest, shortest)
		return schedule, text, problem
	case has_rest && keyword == "at":
		at, ok := parse_instant(rest)
		if !ok {
			return {}, "", "Invalid one-shot schedule. Use: at <ISO date>"
		}
		if at <= now_ms {
			return {}, "", "One-shot schedule must be in the future"
		}
		return At{at}, text, ""
	}
	cron: Cron
	cron, problem = parse_cron(text)
	if problem != "" {
		return {}, "", fmt.tprintf(
			"%s; a schedule is `in <delay>`, `every <interval>`, `at <ISO date>` or a cron expression",
			problem,
		)
	}
	return cron, cron.expression, ""
}

// An interval of at least `shortest`.
parse_every :: proc(text: string, shortest: time.Duration) -> (every: Every, problem: string) {
	interval_ms, ok := parse_duration(text, .With_Seconds)
	if !ok {
		return {}, fmt.tprintf(
			"an interval is like 30s, 10m, 1h30m or 2 hours, got %s",
			events.quoted(text),
		)
	}
	if interval_ms < max(1, u64(shortest / time.Millisecond)) {
		seconds := int(shortest / time.Second)
		return {}, fmt.tprintf(
			"Recurring interval must be at least %d second%s",
			seconds,
			seconds == 1 ? "" : "s",
		)
	}
	return {interval_ms}, ""
}

// Once, at an ISO time, past or not.
parse_at :: proc(text: string) -> (at: At, problem: string) {
	unix_ms, ok := parse_instant(text)
	if !ok {
		return {}, fmt.tprintf(
			"`at` is an ISO time such as 2026-11-25T09:30:00Z, got %s",
			events.quoted(text),
		)
	}
	return {unix_ms}, ""
}

// The first fire strictly after `after`; nil when there is none.
next_after :: proc(schedule: Schedule, after: u64) -> Maybe(u64) {
	switch s in schedule {
	case Every:
		if after <= max(u64) - s.interval_ms {
			return after + s.interval_ms
		}
	case Cron:
		first := after / MINUTE_MS + 1
		for day in first / DAY_MINUTES ..< first / DAY_MINUTES + HORIZON_DAYS {
			if !day_matches(s, day) {
				continue
			}
			for minute in max(first, day * DAY_MINUTES) ..< (day + 1) * DAY_MINUTES {
				if minute_matches(s, minute) {
					return minute * MINUTE_MS
				}
			}
		}
	case At:
		if s.unix_ms > after {
			return s.unix_ms
		}
	}
	return nil
}

// The latest fire in `due ..= now` of a schedule that fires at `due`: what a
// fire that makes up for missed ones is for. `due` when `now` is before it.
latest_due :: proc(schedule: Schedule, due, now: u64) -> u64 {
	if now <= due {
		return due
	}
	switch s in schedule {
	case Every:
		return now - (now - due) % s.interval_ms
	case Cron:
		first := (due + MINUTE_MS - 1) / MINUTE_MS
		for last := now / MINUTE_MS; last >= first; {
			start := last / DAY_MINUTES * DAY_MINUTES
			if day_matches(s, last / DAY_MINUTES) {
				for minute := last + 1; minute > max(start, first); minute -= 1 {
					if minute_matches(s, minute - 1) {
						return (minute - 1) * MINUTE_MS
					}
				}
			}
			if start == 0 {
				break
			}
			last = start - 1
		}
	case At:
	}
	return due
}

Duration_Units :: enum {
	With_Seconds,
	From_Minutes,
}

// Milliseconds in one or more `<count><unit>` parts (`30s`, `1h30m`, `2 hours`);
// false when `text` is not that or does not fit.
parse_duration :: proc(text: string, units: Duration_Units) -> (total: u64, ok: bool) {
	rest := strings.trim_space(text)
	if rest == "" {
		return 0, false
	}
	for rest != "" {
		after := strings.trim_left(rest, "0123456789")
		count := digits(rest[:len(rest) - len(after)]) or_return
		rest = strings.trim_left_space(after)
		after = strings.trim_left_proc(rest, proc(c: rune) -> bool {
			return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		})
		unit: u64
		switch rest[:len(rest) - len(after)] {
		case "s", "sec", "secs", "second", "seconds":
			if units == .From_Minutes {
				return 0, false
			}
			unit = 1000
		case "m", "min", "mins", "minute", "minutes":
			unit = MINUTE_MS
		case "h", "hr", "hrs", "hour", "hours":
			unit = 60 * MINUTE_MS
		case "d", "day", "days":
			unit = DAY_MINUTES * MINUTE_MS
		case:
			return 0, false
		}
		if count > (max(u64) - total) / unit {
			return 0, false
		}
		total += count * unit
		rest = strings.trim_left_space(after)
	}
	return total, true
}

// Unix milliseconds of an ISO 8601 time: a date from 1970 to 9999, `T`, a time
// `HH`, `HH:MM` or `HH:MM:SS[.fraction]`, and an offset `Z`, `+HH`, `-HH:MM`;
// without one it is UTC. False when `text` is not that, or is before 1970.
parse_instant :: proc(text: string) -> (unix_ms: u64, ok: bool) {
	text := text
	text = strings.trim_space(text)
	split := strings.index_any(text, "Tt")
	if split < 0 {
		return 0, false
	}
	date := numbers(text[:split], "-", 3, 3) or_return
	year, month, day := date[0], date[1], date[2]
	if year < 1970 || year > 9999 || month < 1 || month > 12 || day < 1 {
		return 0, false
	}
	if day > days_in_month(year, month) {
		return 0, false
	}
	clock := text[split + 1:]
	offset_ms: u64
	ahead := true
	if strings.has_suffix(clock, "Z") || strings.has_suffix(clock, "z") {
		clock = clock[:len(clock) - 1]
	} else if sign := strings.last_index_any(clock, "+-"); sign >= 0 {
		offset := numbers(clock[sign + 1:], ":", 1, 2) or_return
		if offset[0] > 23 || offset[1] > 59 {
			return 0, false
		}
		offset_ms = (offset[0] * 60 + offset[1]) * MINUTE_MS
		ahead = clock[sign] == '+'
		clock = clock[:sign]
	}
	millis: u64
	if dot := strings.index_byte(clock, '.'); dot >= 0 {
		if strings.count(clock[:dot], ":") != 2 {
			return 0, false
		}
		scale: u64 = 100
		for c in transmute([]byte)clock[dot + 1:] {
			if c < '0' || c > '9' {
				return 0, false
			}
			millis += u64(c - '0') * scale
			scale /= 10
		}
		if dot == len(clock) - 1 {
			return 0, false
		}
		clock = clock[:dot]
	}
	hms := numbers(clock, ":", 1, 3) or_return
	if hms[0] > 23 || hms[1] > 59 || hms[2] > 59 {
		return 0, false
	}
	minutes := (days_since_1970(year, month, day) * 24 + hms[0]) * 60 + hms[1]
	local := minutes * MINUTE_MS + hms[2] * 1000 + millis
	if ahead {
		return local - min(local, offset_ms), local >= offset_ms
	}
	return local + offset_ms, true
}

// From `least` to `most` numbers with `separator` between them; one that is
// left out is 0.
@(private = "file")
numbers :: proc(text, separator: string, least, most: int) -> (found: [3]u64, ok: bool) {
	count := 0
	rest := text
	for part in strings.split_iterator(&rest, separator) {
		if count == most {
			return {}, false
		}
		found[count] = digits(part) or_return
		count += 1
	}
	return found, count >= least && !strings.has_suffix(text, separator)
}

@(private = "file")
days_in_month :: proc(year, month: u64) -> u64 {
	switch month {
	case 2:
		return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

// Howard Hinnant's `days_from_civil`.
@(private = "file")
days_since_1970 :: proc(year, month, day: u64) -> u64 {
	march_year := month <= 2 ? year - 1 : year
	year_of_era := march_year % 400
	day_of_year := (153 * ((month + 9) % 12) + 2) / 5 + day - 1
	day_of_era := year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
	return march_year / 400 * 146_097 + day_of_era - 719_468
}

// `minute hour day-of-month month day-of-week`, each `*`, a number, a range
// `a-b`, a step `*/n` or `a-b/n` (`n` at most the field's largest value), or a
// comma list of those; or `@hourly`, `@daily` (`@midnight`), `@weekly`,
// `@monthly`, `@yearly` (`@annually`). Refused when it matches no date. The
// expression shares the memory of `text`.
parse_cron :: proc(text: string) -> (cron: Cron, problem: string) {
	cron.expression = strings.trim_space(text)
	switch cron.expression {
	case "@hourly":
		cron.expression = "0 * * * *"
	case "@daily", "@midnight":
		cron.expression = "0 0 * * *"
	case "@weekly":
		cron.expression = "0 0 * * 0"
	case "@monthly":
		cron.expression = "0 0 1 * *"
	case "@yearly", "@annually":
		cron.expression = "0 0 1 1 *"
	}
	fields := strings.fields(cron.expression, context.temp_allocator)
	if len(fields) != 5 {
		return {}, fmt.tprintf(
			"a cron expression has five fields (minute hour day-of-month month day-of-week) or is @hourly, @daily, @weekly, @monthly or @yearly, got %s",
			events.quoted(text),
		)
	}
	Field :: struct {
		values:        ^Values,
		text:          string,
		least, most: int,
	}
	for field in ([]Field {
			{&cron.days_of_week, fields[4], 0, 7},
			{&cron.minutes, fields[0], 0, 59},
			{&cron.hours, fields[1], 0, 23},
			{&cron.days_of_month, fields[2], 1, 31},
			{&cron.months, fields[3], 1, 12},
		}) {
		ok: bool
		if field.values^, ok = parse_field(field.text, field.least, field.most); !ok {
			return {}, fmt.tprintf(
				"cron field %s is not values in %d-%d",
				events.quoted(field.text),
				field.least,
				field.most,
			)
		}
	}
	if 7 in cron.days_of_week {
		cron.days_of_week = cron.days_of_week - {7} + {0}
	}
	if next_after(cron, 0) == nil {
		return {}, fmt.tprintf("the cron expression %s matches no date", events.quoted(text))
	}
	return cron, ""
}

@(private = "file")
parse_field :: proc(text: string, least, most: int) -> (values: Values, ok: bool) {
	for part in strings.split(text, ",", context.temp_allocator) {
		range, slash, step_text := strings.partition(part, "/")
		first, last, step := u64(least), u64(most), u64(1)
		if slash != "" {
			step = digits(step_text) or_return
		}
		if range != "*" {
			start, dash, end := strings.partition(range, "-")
			first = digits(start) or_return
			last = dash == "" ? first : digits(end) or_return
		}
		if step == 0 || step > u64(most) {
			return {}, false
		}
		if first < u64(least) || first > last || last > u64(most) {
			return {}, false
		}
		for value := first; value <= last; value += step {
			values += {int(value)}
		}
	}
	return values, true
}

// Whether the `day`th day since 1970 matches; its month and day are Howard
// Hinnant's `civil_from_days`.
@(private = "file")
day_matches :: proc(cron: Cron, day: u64) -> bool {
	day_of_era := (day + 719_468) % 146_097
	year_of_era :=
		(day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365
	day_of_year := day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100)
	month_from_march := (5 * day_of_year + 2) / 153
	day_of_month := day_of_year - (153 * month_from_march + 2) / 5 + 1
	month := (month_from_march + 2) % 12 + 1
	weekday := (day + 4) % 7 // 1970-01-01 was a Thursday.
	return(
		int(month) in cron.months &&
		int(day_of_month) in cron.days_of_month &&
		int(weekday) in cron.days_of_week \
	)
}

@(private = "file")
minute_matches :: proc(cron: Cron, minute: u64) -> bool {
	return int(minute / 60 % 24) in cron.hours && int(minute % 60) in cron.minutes
}
