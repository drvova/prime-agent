// Text as Unicode has it, where core's own procedures differ from that.
package text

import "core:strings"

// Unicode's `White_Space`. Core's `is_space` also takes the zero-width and
// direction marks.
is_space :: proc(r: rune) -> bool {
	switch r {
	case '\t' ..= '\r', ' ', 0x85, 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		return true
	}
	return false
}

trim :: proc(text: string) -> string {
	return strings.trim_right_proc(strings.trim_left_proc(text, is_space), is_space)
}

// The first line of `text`, trimmed.
first_line :: proc(text: string) -> string {
	line, _, _ := strings.partition(text, "\n")
	return trim(line)
}

// `text` trimmed, and cut after `count` characters with `...` in place of the
// rest.
shortened :: proc(text: string, count: int, allocator := context.allocator) -> string {
	whole := trim(text)
	seen := 0
	for _, i in whole {
		if seen == count {
			return strings.concatenate({whole[:i], "..."}, allocator)
		}
		seen += 1
	}
	return strings.clone(whole, allocator)
}

// A whole number written in decimal digits alone; false past the largest `u64`.
whole_number :: proc(text: string) -> (number: u64, ok: bool) {
	for c in transmute([]byte)text {
		('0' <= c && c <= '9') or_return
		digit := u64(c - '0')
		(number <= (max(u64) - digit) / 10) or_return
		number = number * 10 + digit
	}
	return number, text != ""
}
