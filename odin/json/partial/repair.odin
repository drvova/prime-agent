/*
JSON as a model writes it: a call's arguments, which stream in and may end anywhere,
with escapes JSON does not have and line breaks inside strings.
*/
package partial

import "core:fmt"
import "core:strings"

import "pa:json"

/*
`document` with its strings made valid: a control character in one is escaped, and
so is a backslash that starts no escape. `\u` starts one with four hexadecimal
digits after it.
*/
repair :: proc(document: string) -> string {
	b := strings.builder_make(0, len(document))
	in_string := false
	for i := 0; i < len(document); i += 1 {
		c := document[i]
		switch {
		case c == '"':
			in_string = !in_string
			strings.write_byte(&b, c)
		case !in_string:
			strings.write_byte(&b, c)
		case c == '\\':
			length := escape_length(document[i:])
			if length == 0 {
				strings.write_string(&b, `\\`)
				continue
			}
			strings.write_string(&b, document[i:][:length])
			i += length - 1
		case c < 0x20:
			switch c {
			case '\b':
				strings.write_string(&b, `\b`)
			case '\f':
				strings.write_string(&b, `\f`)
			case '\n':
				strings.write_string(&b, `\n`)
			case '\r':
				strings.write_string(&b, `\r`)
			case '\t':
				strings.write_string(&b, `\t`)
			case:
				fmt.sbprintf(&b, `\u%04x`, c)
			}
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// The length of the escape that `text`, which starts with a backslash, starts with;
// 0 when it is none.
@(private = "file")
escape_length :: proc(text: string) -> int {
	if len(text) < 2 {
		return 0
	}
	switch text[1] {
	case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
		return 2
	case 'u':
		if len(text) >= 6 && is_hex(text[2:6]) {
			return 6
		}
	}
	return 0
}

@(private)
is_hex :: proc(text: string) -> bool {
	for c in transmute([]byte)text {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

// Parses `document`, repaired if it has to be. A document whose repair does not help
// is refused.
parse_repaired :: proc(document: string) -> (value: json.Value, ok: bool) {
	err: json.Error
	if value, err = json.parse(document); err == nil {
		return value, true
	}
	value, err = json.parse(repair(document))
	return value, err == nil
}
