package incident

import "core:strings"
import "core:unicode/utf8"

import "pa:text"

// What a pattern's holes hold. Hole 0 is the one nobody asks for, and hole 4 the
// whole line.
@(private)
Holes :: [5]string

@(private = "file")
ID_LENGTH :: 12

/*
Whether `line` is `pattern`, and what its holes hold. A pattern is text with

	{S1}     hole 1: characters without white space
	{R1}     anything on the line
	{D1}     decimal digits
	{H1}     a worker's id: twelve lowercase hexadecimal digits
	{X1}     lowercase hexadecimal digits
	{Q1}     characters without a quote
	{N1}     a quoted text with its quotes, or as `S`
	{*1}     whatever follows, further lines and none included
	[a|b]    one of these, tried in order; a pattern themselves

A hole takes as much as it can with the rest of the pattern still fitting, and
all but `*` take something.
*/
@(private)
fits :: proc(line, pattern: string) -> (holes: Holes, ok: bool) {
	ok = fits_with(line, pattern, "", &holes)
	holes[4] = line
	return holes, ok
}

// `after` is what follows the alternative that `pattern` is.
@(private = "file")
fits_with :: proc(line, pattern, after: string, holes: ^Holes) -> bool {
	if pattern == "" {
		return line == "" if after == "" else fits_with(line, after, "", holes)
	}
	switch pattern[0] {
	case '[':
		alternatives, _, rest := strings.partition(pattern[1:], "]")
		// None holds alternatives itself, so nothing follows one inside another.
		assert(after == "")
		for alternative in strings.split_iterator(&alternatives, "|") {
			if fits_with(line, alternative, rest, holes) {
				return true
			}
		}
		// The iterator does not give an empty last one.
		return strings.has_suffix(pattern[1:strings.index(pattern, "]")], "|") &&
			fits_with(line, rest, "", holes)
	case '{':
		kind, hole := pattern[1], int(pattern[2] - '0')
		least := 1
		switch kind {
		case '*':
			least = 0
		case 'H':
			least = ID_LENGTH
		}
		for length := longest(line, kind); length >= least; {
			if fits_with(line[length:], pattern[4:], after, holes) {
				holes[hole] = line[:length]
				return true
			}
			_, width := utf8.decode_last_rune(line[:length])
			length -= max(width, 1)
		}
		return false
	}
	if line == "" || line[0] != pattern[0] {
		return false
	}
	return fits_with(line[1:], pattern[1:], after, holes)
}

@(private = "file")
longest :: proc(line: string, kind: u8) -> int {
	if kind == '*' {
		return len(line)
	}
	if kind == 'N' && strings.has_prefix(line, `"`) {
		if end := strings.index(line[1:], `"`); end >= 0 {
			return end + 2
		}
	}
	for r, i in line {
		belongs: bool
		switch kind {
		case 'S', 'N':
			belongs = !text.is_space(r)
		case 'R':
			belongs = r != '\n'
		case 'D':
			belongs = '0' <= r && r <= '9'
		case 'H', 'X':
			belongs = '0' <= r && r <= '9' || 'a' <= r && r <= 'f'
		case 'Q':
			belongs = r != '"'
		}
		if !belongs || kind == 'H' && i == ID_LENGTH {
			return i
		}
	}
	return len(line)
}

// `template` with each `{1}` replaced by that hole.
@(private)
filled :: proc(template: string, holes: Holes) -> string {
	b := strings.builder_make()
	for i := 0; i < len(template); i += 1 {
		if template[i] == '{' {
			strings.write_string(&b, holes[template[i + 1] - '0'])
			i += 2
		} else {
			strings.write_byte(&b, template[i])
		}
	}
	return strings.to_string(b)
}
