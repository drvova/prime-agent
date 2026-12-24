package text

import "core:testing"

@(test)
a_time_is_read_as_iso_8601_has_it :: proc(t: ^testing.T) {
	MINUTE :: i64(60_000)
	times := []struct {
		text: string,
		ms:   Maybe(i64),
	} {
		{"1970-01-01", 0},
		{" 1970-01-01T00:00Z\n", 0},
		{"1969-12-31 23:59:59.999", -1},
		{"0000-01-01", -62_167_219_200_000},
		{"0000-03-01", -62_162_035_200_000},
		{"1900-03-01", -2_203_891_200_000},
		{"2000-02-29T12:34:56Z", 951_827_696_000},
		{"1970-01-01T00:00:00.009Z", 9},
		{"2024-12-31T23:59:59.1Z", 1_735_689_599_100},
		{"2024-12-31T23:59:59.123456789Z", 1_735_689_599_123},
		{"9999-12-31", 253_402_214_400_000},
		{"1970-01-01T00:00:00+01:30", -90 * MINUTE},
		{"1970-01-01T00:00:00-0130", 90 * MINUTE},
		{"1970-01-01T00:00+02", -120 * MINUTE},
		{"2023-02-29", nil},
		{"1900-02-29", nil},
		{"2024-13-01", nil},
		{"2024-00-01", nil},
		{"2024-04-31", nil},
		{"2024-04-00", nil},
		{"2024-04-01T24:00", nil},
		{"2024-04-01T00:60", nil},
		{"2024-04-01T00:00:60", nil},
		{"2024-04-01T00:00:00.", nil},
		{"2024-04-01T00:00+24:00", nil},
		{"2024-04-01T00:00+01:60", nil},
		{"2024-04-01T00", nil},
		{"2024-04-01x", nil},
		{"2024-4-1", nil},
		{"", nil},
	}
	for time in times {
		ms, ok := parse_time(time.text)
		expected, is_time := time.ms.?
		testing.expectf(t, ok == is_time, "%q", time.text)
		if is_time {
			testing.expectf(t, ms == expected, "%q: %d, not %d", time.text, ms, expected)
		}
	}
}

@(test)
text_is_cut_by_characters :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, shortened("\u00a0 äöü\u2003", 3), "äöü")
	testing.expect_value(t, shortened("äöüß", 3), "äöü...")
	testing.expect_value(t, shortened(" ", 0), "")
	// Not a space to Unicode.
	testing.expect_value(t, trim("\u200ba"), "\u200ba")
	testing.expect_value(t, first_line(" one \r\ntwo"), "one")
}

@(test)
a_whole_number_is_digits_alone :: proc(t: ^testing.T) {
	number, ok := whole_number("18446744073709551615")
	testing.expect(t, ok && number == max(u64))
	number, ok = whole_number("007")
	testing.expect(t, ok && number == 7)
	for wrong in ([]string{"", "18446744073709551616", "99999999999999999999", "+1", "-1", " 1", "1_0"}) {
		_, ok = whole_number(wrong)
		testing.expectf(t, !ok, "%q", wrong)
	}
}
