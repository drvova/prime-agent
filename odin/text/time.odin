package text

import "core:fmt"
import "core:strings"
import "core:time"

// Unix milliseconds of an ISO 8601 date, or date and time; without a zone it is
// UTC.
parse_time :: proc(text: string) -> (ms: i64, ok: bool) {
	rest := trim(text)
	year := digits(&rest, 4) or_return
	skip(&rest, "-") or_return
	month := digits(&rest, 2) or_return
	skip(&rest, "-") or_return
	day := digits(&rest, 2) or_return
	hour, minute, second, fraction, offset: i64
	if rest != "" {
		(skip(&rest, "T") || skip(&rest, " ")) or_return
		hour = digits(&rest, 2) or_return
		skip(&rest, ":") or_return
		minute = digits(&rest, 2) or_return
		if skip(&rest, ":") {
			second = digits(&rest, 2) or_return
			if skip(&rest, ".") {
				// Milliseconds, whatever the number of digits.
				DIGIT_MS := [?]i64{100, 10, 1}
				count := 0
				for ; count < len(rest) && '0' <= rest[count] && rest[count] <= '9'; count += 1 {
					if count < 3 {
						fraction += i64(rest[count] - '0') * DIGIT_MS[count]
					}
				}
				(count > 0) or_return
				rest = rest[count:]
			}
		}
		if rest != "" && rest != "Z" {
			sign: i64 = -1 if skip(&rest, "-") else 1
			(sign == -1 || skip(&rest, "+")) or_return
			zone_hour := digits(&rest, 2) or_return
			zone_minute: i64
			if rest != "" {
				skip(&rest, ":")
				zone_minute = digits(&rest, 2) or_return
			}
			(rest == "" && zone_hour <= 23 && zone_minute <= 59) or_return
			offset = sign * (zone_hour * 60 + zone_minute) * 60_000
		}
	}
	(1 <= month && month <= 12 && 1 <= day) or_return
	(hour <= 23 && minute <= 59 && second <= 59) or_return
	is_leap := year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
	MONTH_DAYS := [?]i64{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	(day <= MONTH_DAYS[month - 1] + i64(is_leap && month == 2)) or_return
	days := year * 365 + (year + 3) / 4 - (year + 99) / 100 + (year + 399) / 400
	for length in MONTH_DAYS[:month - 1] {
		days += length
	}
	days += i64(is_leap && month > 2) + day - 1
	// To the start of 1970 from that of the year 0.
	days -= 719_528
	return ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000 + fraction - offset, true

	digits :: proc(rest: ^string, count: int) -> (value: i64, ok: bool) {
		(len(rest) >= count) or_return
		for c in transmute([]byte)rest[:count] {
			('0' <= c && c <= '9') or_return
			value = value * 10 + i64(c - '0')
		}
		rest^ = rest[count:]
		return value, true
	}
	skip :: proc(rest: ^string, prefix: string) -> bool {
		if !strings.has_prefix(rest^, prefix) {
			return false
		}
		rest^ = rest[len(prefix):]
		return true
	}
}

// Unix milliseconds in UTC: `2026-09-29T16:51:45.951Z`.
time_text :: proc(ms: i64) -> string {
	at := time.unix(0, ms * 1_000_000)
	year, month, day := time.date(at)
	hour, minute, second := time.clock(at)
	return fmt.aprintf(
		"%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
		year,
		int(month),
		day,
		hour,
		minute,
		second,
		ms %% 1000,
	)
}
