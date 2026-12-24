package partial

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "pa:json"

@(private = "file")
Outcome :: enum {
	Read,
	// The document ends inside this value and leaves nothing of it to use.
	Cut,
	Invalid,
}

@(private = "file")
Cursor :: struct {
	text:  string,
	at:    int,
	depth: int,
}

/*
What can be used of a document that may end anywhere: a string as far as it goes, a
container with the members that are whole or usable, a number up to its last digit.
A member cut before its value, or in a word such as `true`, is left out. What no
continuation makes valid is refused, but commas may be doubled or trail.
*/
parse_cut :: proc(document: string) -> (value: json.Value, ok: bool) {
	c := Cursor {
		text = document,
	}
	skip_space(&c)
	outcome: Outcome
	value, outcome = parse_value(&c)
	skip_space(&c)
	if outcome != .Read || c.at < len(c.text) {
		return nil, false
	}
	return value, true
}

// The next byte, 0 at the end. A document has no use for a 0 outside a string.
@(private = "file")
peek :: proc(c: ^Cursor) -> byte {
	return c.text[c.at] if c.at < len(c.text) else 0
}

@(private = "file")
is_at_end :: proc(c: ^Cursor) -> bool {
	return c.at >= len(c.text)
}

@(private = "file")
skip_space :: proc(c: ^Cursor) {
	for !is_at_end(c) && strings.index_byte(" \t\n\r", peek(c)) >= 0 {
		c.at += 1
	}
}

@(private = "file")
parse_value :: proc(c: ^Cursor) -> (value: json.Value, outcome: Outcome) {
	switch peek(c) {
	case '{':
		return parse_object(c)
	case '[':
		return parse_array(c)
	case '"':
		text, is_valid := parse_string(c)
		return text, .Read if is_valid else .Invalid
	case 't':
		return parse_word(c, "true", true)
	case 'f':
		return parse_word(c, "false", false)
	case 'n':
		return parse_word(c, "null", nil)
	case '-', '0' ..= '9':
		return parse_number(c)
	}
	return nil, .Invalid
}

@(private = "file")
parse_word :: proc(c: ^Cursor, word: string, value: json.Value) -> (json.Value, Outcome) {
	rest := c.text[c.at:]
	if len(rest) < len(word) {
		c.at = len(c.text)
		return nil, .Cut if strings.has_prefix(word, rest) else .Invalid
	}
	c.at += len(word)
	return value, .Read if rest[:len(word)] == word else .Invalid
}

// The longest start of what looks like a number that is one, all of it taken.
@(private = "file")
parse_number :: proc(c: ^Cursor) -> (value: json.Value, outcome: Outcome) {
	start := c.at
	for !is_at_end(c) && strings.index_byte("0123456789-+.eE", peek(c)) >= 0 {
		c.at += 1
	}
	for number := c.text[start:c.at]; number != ""; number = number[:len(number) - 1] {
		parsed, err := json.parse(number)
		if err != nil {
			continue
		}
		// Past an `i64` it is a float here, and `-0` the integer.
		#partial switch v in parsed {
		case u64:
			return f64(v), .Read
		case f64:
			if whole, is_whole := strconv.parse_i64_of_base(number, 10); is_whole {
				return whole, .Read
			}
		}
		return parsed, .Read
	}
	return nil, .Invalid
}

// A string as far as it goes. An escape that is cut is left out.
@(private = "file")
parse_string :: proc(c: ^Cursor) -> (text: string, is_valid: bool) {
	c.at += 1
	b := strings.builder_make()
	for {
		plain := strings.index_any(c.text[c.at:], `"\`)
		if plain < 0 {
			strings.write_string(&b, c.text[c.at:])
			c.at = len(c.text)
			return strings.to_string(b), true
		}
		strings.write_string(&b, c.text[c.at:][:plain])
		c.at += plain + 1
		if c.text[c.at - 1] == '"' {
			return strings.to_string(b), true
		}
		if is_at_end(c) {
			return strings.to_string(b), true
		}
		c.at += 1
		switch escaped := c.text[c.at - 1]; escaped {
		case '"', '\\', '/':
			strings.write_byte(&b, escaped)
		case 'b':
			strings.write_byte(&b, '\b')
		case 'f':
			strings.write_byte(&b, '\f')
		case 'n':
			strings.write_byte(&b, '\n')
		case 'r':
			strings.write_byte(&b, '\r')
		case 't':
			strings.write_byte(&b, '\t')
		case 'u':
			r, outcome := parse_unicode(c)
			switch outcome {
			case .Read:
				strings.write_rune(&b, r)
			case .Cut:
				c.at = len(c.text)
				return strings.to_string(b), true
			case .Invalid:
				return "", false
			}
		case:
			return "", false
		}
	}
}

// The character after `\u`. Half of a surrogate pair by itself reads as U+FFFD.
@(private = "file")
parse_unicode :: proc(c: ^Cursor) -> (r: rune, outcome: Outcome) {
	high := parse_unit(c) or_return
	if high < 0xd800 || high > 0xdfff {
		return high, .Read
	}
	if high < 0xdc00 && strings.has_prefix(c.text[c.at:], `\u`) {
		after_high := c.at
		c.at += 2
		low := parse_unit(c) or_return
		if 0xdc00 <= low && low <= 0xdfff {
			return 0x10000 + (high - 0xd800) << 10 + (low - 0xdc00), .Read
		}
		c.at = after_high
	}
	return utf8.RUNE_ERROR, .Read
}

@(private = "file")
parse_unit :: proc(c: ^Cursor) -> (unit: rune, outcome: Outcome) {
	digits := c.text[c.at:][:min(4, len(c.text) - c.at)]
	if !is_hex(digits) {
		return 0, .Invalid
	}
	if len(digits) < 4 {
		return 0, .Cut
	}
	c.at += 4
	number, _ := strconv.parse_int(digits, 16)
	return rune(number), .Read
}

@(private = "file")
parse_array :: proc(c: ^Cursor) -> (value: json.Value, outcome: Outcome) {
	enter(c) or_return
	defer c.depth -= 1
	items := make([dynamic]json.Value)
	for next_member(c, ']', len(items) > 0) or_return {
		item, read := parse_value(c)
		switch read {
		case .Read:
			append(&items, item)
		case .Cut:
		case .Invalid:
			return nil, .Invalid
		}
		end_member(c, ']') or_return
	}
	return json.Array(items[:]), .Read
}

@(private = "file")
parse_object :: proc(c: ^Cursor) -> (value: json.Value, outcome: Outcome) {
	enter(c) or_return
	defer c.depth -= 1
	members := make([dynamic]json.Member)
	members_loop: for next_member(c, '}', len(members) > 0) or_return {
		if peek(c) != '"' {
			return nil, .Invalid
		}
		key, is_valid := parse_string(c)
		if !is_valid {
			return nil, .Invalid
		}
		skip_space(c)
		// A key without its colon counts as cut there.
		if peek(c) != ':' {
			c.at = len(c.text)
			break
		}
		c.at += 1
		skip_space(c)
		if is_at_end(c) {
			break
		}
		item, read := parse_value(c)
		switch read {
		case .Read:
			put: {
				for &member in members {
					if member.key == key {
						member.value = item
						break put
					}
				}
				append(&members, json.Member{key, item})
			}
		case .Cut:
			break members_loop
		case .Invalid:
			return nil, .Invalid
		}
		end_member(c, '}') or_return
	}
	return json.Object(members[:]), .Read
}

@(private = "file")
enter :: proc(c: ^Cursor) -> Outcome {
	c.at += 1
	c.depth += 1
	return .Read if c.depth < json.MAX_DEPTH else .Invalid
}

// Whether another member starts here, past the commas before it; else the container
// is closed or cut.
@(private = "file")
next_member :: proc(c: ^Cursor, close: byte, has_members: bool) -> (starts: bool, outcome: Outcome) {
	skip_space(c)
	for peek(c) == ',' {
		if !has_members {
			return false, .Invalid
		}
		c.at += 1
		skip_space(c)
	}
	if peek(c) == close {
		c.at += 1
		return false, .Read
	}
	return !is_at_end(c), .Read
}

// Past the comma after a member, if one is there: nothing but a comma, the end of
// the container or of the document may follow one.
@(private = "file")
end_member :: proc(c: ^Cursor, close: byte) -> Outcome {
	skip_space(c)
	if peek(c) == ',' {
		c.at += 1
		return .Read
	}
	return .Read if is_at_end(c) || peek(c) == close else .Invalid
}
