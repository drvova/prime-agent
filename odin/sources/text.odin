#+private
package sources

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// `text` in double quotes with what a line of output cannot show escaped, for a
// message about it.
quoted :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for c in text {
		switch c {
		case '"', '\\':
			strings.write_byte(&b, '\\')
			strings.write_rune(&b, c)
		case '\n':
			strings.write_string(&b, "\\n")
		case '\r':
			strings.write_string(&b, "\\r")
		case '\t':
			strings.write_string(&b, "\\t")
		case 0:
			strings.write_string(&b, "\\0")
		case:
			if c < ' ' || (c >= 0x7f && c < 0xa0) {
				fmt.sbprintf(&b, "\\u{{%x}}", int(c))
			} else {
				strings.write_rune(&b, c)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// `bytes` as text, each part that is not UTF-8 replaced by one U+FFFD: a part
// is as much as could have begun a character.
lossy :: proc(bytes: []byte) -> string {
	if utf8.valid_string(string(bytes)) {
		return string(bytes)
	}
	b := strings.builder_make(context.temp_allocator)
	for rest := bytes; len(rest) > 0; {
		c, size := utf8.decode_rune(rest)
		if c == utf8.RUNE_ERROR && size == 1 {
			size = begun(rest)
			strings.write_rune(&b, utf8.RUNE_ERROR)
		} else {
			strings.write_bytes(&b, rest[:size])
		}
		rest = rest[size:]
	}
	return strings.to_string(b)
}

// How many bytes at the start of `bytes` begin a character that they do not
// finish; 1 when the first begins none.
@(private = "file")
begun :: proc(bytes: []byte) -> int {
	length: int
	low, high: byte = 0x80, 0xbf
	switch bytes[0] {
	case 0xc2 ..= 0xdf:
		length = 2
	case 0xe0 ..= 0xef:
		length = 3
		if bytes[0] == 0xe0 {
			low = 0xa0
		}
		if bytes[0] == 0xed {
			high = 0x9f
		}
	case 0xf0 ..= 0xf4:
		length = 4
		if bytes[0] == 0xf0 {
			low = 0x90
		}
		if bytes[0] == 0xf4 {
			high = 0x8f
		}
	}
	for i in 1 ..< min(length, len(bytes)) {
		if bytes[i] < low || bytes[i] > high {
			return i
		}
		low, high = 0x80, 0xbf
	}
	return clamp(length, 1, len(bytes))
}

// A number written as digits and nothing else; false when it is not one or
// does not fit.
digits :: proc(text: string) -> (number: u64, ok: bool) {
	for c in transmute([]byte)text {
		if c < '0' || c > '9' || number > (max(u64) - u64(c - '0')) / 10 {
			return 0, false
		}
		number = number * 10 + u64(c - '0')
	}
	return number, len(text) > 0
}
