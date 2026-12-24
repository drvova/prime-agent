package events

import "core:fmt"
import "core:strings"

// Slash-separated levels an event is published on.
Topic :: distinct string

MAX_TOPIC_LEVELS :: 16
MAX_TOPIC_BYTES :: 256

// Why `text` is no topic, in `context.temp_allocator`; "" when it is one. `+` and
// `#` are what a filter matches levels with.
topic_problem :: proc(text: string) -> (problem: string) {
	levels := strings.split(text, "/", context.temp_allocator)
	if text == "" || len(text) > MAX_TOPIC_BYTES || len(levels) > MAX_TOPIC_LEVELS {
		return fmt.tprintf(
			"a topic has 1 to %d levels and at most %d bytes: %s",
			MAX_TOPIC_LEVELS,
			MAX_TOPIC_BYTES,
			quoted(text),
		)
	}
	wildcards := false
	for level in levels {
		if level == "" {
			return fmt.tprintf("topic %s has an empty level", quoted(text))
		}
		if level == "+" || level == "#" {
			wildcards = true
			continue
		}
		for c in transmute([]byte)level {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', ':', '@', '~':
			case:
				return fmt.tprintf(
					"topic level %s of %s is not letters, digits, `-`, `_`, `.`, `:`, `@` and `~`",
					quoted(level),
					quoted(text),
				)
			}
		}
	}
	if wildcards {
		return fmt.tprintf(
			"`+` and `#` are filter wildcards, not topic levels: %s",
			quoted(text),
		)
	}
	return ""
}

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
