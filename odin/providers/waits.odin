package providers

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

import "pa:text"
import "pa:wire"

// The first header of that name, in whatever case.
header :: proc(headers: wire.Texts, name: string) -> (value: string, ok: bool) {
	for header in headers {
		if strings.equal_fold(header.name, name) {
			return header.value, true
		}
	}
	return "", false
}

now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// How many milliseconds the response asks to be left alone, by its `retry-after-ms`
// or `retry-after`.
retry_after :: proc(headers: wire.Texts) -> Maybe(u64) {
	if ms, is_count := count(header(headers, "retry-after-ms") or_else ""); is_count {
		return milliseconds(ms)
	}
	raw := header(headers, "retry-after") or_else ""
	if seconds, is_count := count(raw); is_count {
		return milliseconds(seconds * 1000)
	}
	if at, is_date := http_date(raw); is_date {
		return wait_until(at)
	}
	return nil
}

// The latest reset the response's `x-ratelimit-reset*` headers name: every limit that
// is used up has to reset before a retry can pass.
limit_reset :: proc(headers: wire.Texts) -> (wait: Maybe(u64)) {
	NAMES := [?]string{"x-ratelimit-reset", "x-ratelimit-reset-requests", "x-ratelimit-reset-tokens"}
	for name in NAMES {
		if ms, is_wait := reset_wait(header(headers, name) or_else "").?; is_wait {
			wait = max(ms, wait.? or_else 0)
		}
	}
	return wait
}

/*
What a rate-limit reset header asks for: a duration (`1m30s`), seconds, or a moment,
as an RFC 3339 time or since the epoch. A number is seconds since the epoch from 10^9
on, and milliseconds from 10^12.
*/
reset_wait :: proc(raw: string) -> Maybe(u64) {
	said := text.trim(raw)
	if number, is_count := count(said); is_count {
		switch {
		case number >= 1e12:
			return wait_until(i64(milliseconds(number)))
		case number >= 1e9:
			return wait_until(i64(milliseconds(number * 1000)))
		}
		return milliseconds(number * 1000)
	}
	if ms, is_duration := duration(said); is_duration {
		return milliseconds(ms)
	}
	// A time of the day and its zone have to be there.
	if len(said) >= len("2006-01-02T15:04:05Z") {
		upper := strings.to_upper(said, context.temp_allocator)
		if strings.has_suffix(upper, "Z") || upper[len(upper) - 3] == ':' {
			if at, is_time := text.parse_time(upper); is_time {
				return wait_until(at)
			}
		}
	}
	return nil
}

@(private = "file")
wait_until :: proc(at_ms: i64) -> u64 {
	return u64(max(at_ms - now_ms(), 0))
}

// Of a number that is not negative, as many as an `i64` can count.
@(private = "file")
milliseconds :: proc(ms: f64) -> u64 {
	return u64(min(ms, 1 << 62))
}

// A decimal number that is finite and not negative.
@(private = "file")
count :: proc(raw: string) -> (number: f64, ok: bool) {
	for c in transmute([]byte)raw {
		strings.contains_rune("0123456789.+-eE", rune(c)) or_return
	}
	number = strconv.parse_f64(raw) or_return
	return number, number >= 0 && number <= max(f64)
}

// `1h2m3.5s`, in milliseconds.
@(private = "file")
duration :: proc(raw: string) -> (ms: f64, ok: bool) {
	rest := raw
	for rest != "" {
		digits := len(rest) - len(strings.trim_left(rest, "0123456789."))
		amount := count(rest[:digits]) or_return
		rest = rest[digits:]
		unit := strings.index_any(rest, "0123456789.")
		if unit < 0 {
			unit = len(rest)
		}
		switch rest[:unit] {
		case "h":
			ms += amount * 3_600_000
		case "m":
			ms += amount * 60_000
		case "s":
			ms += amount * 1000
		case "ms":
			ms += amount
		case:
			return 0, false
		}
		rest = rest[unit:]
	}
	return ms, raw != ""
}

// `Sun, 06 Nov 1994 08:49:37 GMT`, in milliseconds since the epoch.
@(private = "file")
http_date :: proc(raw: string) -> (at_ms: i64, ok: bool) {
	fields := strings.fields(raw, context.temp_allocator)
	(len(fields) >= 6 && len(fields[2]) == 3 && len(fields[4]) == 8) or_return
	MONTHS :: "janfebmaraprmayjunjulaugsepoctnovdec"
	month := strings.index(MONTHS, strings.to_lower(fields[2], context.temp_allocator))
	(month >= 0 && month % 3 == 0) or_return
	day := text.whole_number(fields[1]) or_return
	return text.parse_time(fmt.tprintf("%s-%02d-%02dT%s", fields[3], month / 3 + 1, day, fields[4]))
}
