package partial

import "core:strings"

import "pa:json"
import "pa:text"

// The best reading of a document that is still being written: an empty object when
// there is none.
parse :: proc(document: string) -> json.Value {
	if text.trim(document) == "" {
		return json.Object{}
	}
	if value, ok := parse_repaired(document); ok {
		return value
	}
	if value, ok := parse_cut(document); ok {
		return value
	}
	if value, ok := parse_cut(repair(document)); ok {
		return value
	}
	return json.Object{}
}

/*
A document as it streams in, read as it grows. Reading all of it for every delta
would take quadratic time, so past `EAGER_LENGTH` it is read again only once it grew
by a sixteenth. Whoever needs all of it calls `flush` at its end.

What is read is in `context.allocator`; the document is in that of its first delta.
*/
Streamed :: struct {
	document: strings.Builder,
	// In UTF-16 units, as every release has counted it.
	length:   int,
	read:     int,
}

@(private)
EAGER_LENGTH :: 8 * 1024

// Adds `delta`. False when what was read last still has to do.
add :: proc(s: ^Streamed, delta: string) -> (value: json.Value, is_read: bool) {
	if s.document.buf.allocator.procedure == nil {
		s.document = strings.builder_make()
	}
	strings.write_string(&s.document, delta)
	for r in delta {
		s.length += 2 if r > 0xffff else 1
	}
	if s.length > EAGER_LENGTH && 16 * (s.length - s.read) < s.read {
		return nil, false
	}
	return read(s), true
}

// Reads the document unless what was read last had all of it.
flush :: proc(s: ^Streamed) -> (value: json.Value, is_read: bool) {
	if s.read == s.length {
		return nil, false
	}
	return read(s), true
}

@(private = "file")
read :: proc(s: ^Streamed) -> json.Value {
	s.read = s.length
	return parse(strings.to_string(s.document))
}
