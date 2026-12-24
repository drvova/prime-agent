package json

import "core:math"
import "core:strconv"
import "core:strings"

Style :: enum {
	Compact,
	// Two-space indentation, one member or item a line.
	Pretty,
}

to_string :: proc(value: Value, style := Style.Compact) -> string {
	b := strings.builder_make()
	write(&b, value, style)
	return strings.to_string(b)
}

write :: proc(b: ^strings.Builder, value: Value, style := Style.Compact, depth := 0) {
	switch v in value {
	case nil:
		strings.write_string(b, "null")
	case bool:
		strings.write_string(b, v ? "true" : "false")
	case i64:
		strings.write_i64(b, v)
	case u64:
		strings.write_u64(b, v)
	case f64:
		write_float(b, v)
	case string:
		write_quoted(b, v)
	case Array:
		strings.write_byte(b, '[')
		for item, i in v {
			next_line(b, style, depth + 1, i > 0)
			write(b, item, style, depth + 1)
		}
		if len(v) > 0 {
			next_line(b, style, depth, false)
		}
		strings.write_byte(b, ']')
	case Object:
		strings.write_byte(b, '{')
		for member, i in v {
			next_line(b, style, depth + 1, i > 0)
			write_quoted(b, member.key)
			strings.write_string(b, style == .Pretty ? ": " : ":")
			write(b, member.value, style, depth + 1)
		}
		if len(v) > 0 {
			next_line(b, style, depth, false)
		}
		strings.write_byte(b, '}')
	}
}

@(private = "file")
next_line :: proc(b: ^strings.Builder, style: Style, depth: int, comma: bool) {
	if comma {
		strings.write_byte(b, ',')
	}
	if style == .Pretty {
		strings.write_byte(b, '\n')
		for _ in 0 ..< depth {
			strings.write_string(b, "  ")
		}
	}
}

@(private = "file")
write_quoted :: proc(b: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	plain := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= ' ' && c != '"' && c != '\\' {
			continue
		}
		strings.write_string(b, text[plain:i])
		plain = i + 1
		strings.write_byte(b, '\\')
		switch c {
		case '"', '\\':
			strings.write_byte(b, c)
		case '\b':
			strings.write_byte(b, 'b')
		case '\f':
			strings.write_byte(b, 'f')
		case '\n':
			strings.write_byte(b, 'n')
		case '\r':
			strings.write_byte(b, 'r')
		case '\t':
			strings.write_byte(b, 't')
		case:
			strings.write_string(b, "u00")
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 15])
		}
	}
	strings.write_string(b, text[plain:])
	strings.write_byte(b, '"')
}

// The shortest digits that read back as `number`: `0.<digits> * 10^point`.
@(private = "file")
Decimal :: struct {
	buffer:   [32]byte,
	count:    int,
	point:    int,
	negative: bool,
}

@(private = "file")
decimal :: proc(number: f64) -> (d: Decimal) {
	d.negative = math.sign_bit(number)
	scratch: [64]byte
	text := strconv.write_float(scratch[:], abs(number), 'e', -1, 64, {})
	mantissa, _, exponent := strings.partition(text, "e")
	for c in transmute([]byte)mantissa {
		if c != '.' && c != '+' {
			d.buffer[d.count] = c
			d.count += 1
		}
	}
	for d.count > 1 && d.buffer[d.count - 1] == '0' {
		d.count -= 1
	}
	power, _ := strconv.parse_int(exponent, 10)
	d.point = number == 0 ? 1 : power + 1
	return d
}

@(private = "file")
write_plain :: proc(b: ^strings.Builder, d: ^Decimal) {
	digits := string(d.buffer[:d.count])
	if d.point <= 0 {
		strings.write_string(b, "0.")
		for _ in d.point ..< 0 {
			strings.write_byte(b, '0')
		}
		strings.write_string(b, digits)
		return
	}
	for i in 0 ..< max(d.point, d.count) {
		if i == d.point {
			strings.write_byte(b, '.')
		}
		strings.write_byte(b, i < d.count ? digits[i] : '0')
	}
}

// A float in a document: it always reads back as a float (`1.0`), and turns to
// an exponent past 16 digits or below 1e-5.
@(private = "file")
write_float :: proc(b: ^strings.Builder, number: f64) {
	if number - number != 0 {
		// JSON has no infinity or NaN.
		strings.write_string(b, "null")
		return
	}
	d := decimal(number)
	if d.negative {
		strings.write_byte(b, '-')
	}
	if d.point > 16 || d.point < -4 {
		strings.write_byte(b, d.buffer[0])
		if d.count > 1 {
			strings.write_byte(b, '.')
			strings.write_string(b, string(d.buffer[1:d.count]))
		}
		strings.write_string(b, d.point > 0 ? "e+" : "e")
		strings.write_int(b, d.point - 1)
		return
	}
	write_plain(b, &d)
	if d.count <= d.point {
		strings.write_string(b, ".0")
	}
}

// A float in a sentence: plain digits, never an exponent, and no `.0`.
display_float :: proc(b: ^strings.Builder, number: f64) {
	d := decimal(number)
	if d.negative {
		strings.write_byte(b, '-')
	}
	write_plain(b, &d)
}
