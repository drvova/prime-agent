/*
Frames on a byte stream: the lengths of a JSON header and of a payload, each four
bytes with the highest first, then the two. A header is an object; a payload is
whatever its header says.
*/
package frames

import "core:encoding/endian"
import "core:fmt"
import "core:slice"

import "pa:json"

Limits :: struct {
	header_bytes:  int,
	payload_bytes: int,
}

DEFAULT_LIMITS :: Limits {
	header_bytes  = 1 << 20,
	payload_bytes = 1 << 30,
}

Frame :: struct {
	header:  json.Value,
	payload: []byte,
}

@(private = "file")
PREFIX_BYTES :: 8

// What goes before a payload of `payload_bytes`, so that a large one is written as
// it is and never copied.
head :: proc(
	header: json.Value,
	payload_bytes: int,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (
	bytes: []byte,
	problem: string,
) {
	context.allocator = context.temp_allocator
	text := json.to_string(header)
	if problem = lengths_problem(len(text), payload_bytes, limits); problem != "" {
		return nil, problem
	}
	bytes = make([]byte, PREFIX_BYTES + len(text), allocator)
	endian.unchecked_put_u32be(bytes, u32(len(text)))
	endian.unchecked_put_u32be(bytes[4:], u32(payload_bytes))
	copy(bytes[PREFIX_BYTES:], text)
	return bytes, ""
}

// In `context.temp_allocator`.
@(private = "file")
lengths_problem :: proc(header_bytes, payload_bytes: int, limits: Limits) -> string {
	switch {
	case header_bytes > limits.header_bytes:
		return fmt.tprintf("Invalid private frame header length: %d", header_bytes)
	case payload_bytes > limits.payload_bytes:
		return fmt.tprintf("Invalid private frame payload length: %d", payload_bytes)
	case header_bytes == 0:
		return "Private frame header cannot be empty"
	}
	return ""
}

// Cuts a stream into its frames as its bytes come. The zero value with limits is
// ready; it keeps the bytes of a frame that is not whole yet in the allocator of the
// first `push`.
Decoder :: struct {
	limits: Limits,
	bytes:  [dynamic]byte,
}

// The frames that `chunk` completes, in `context.allocator`. After a problem the
// stream cannot be read on.
push :: proc(decoder: ^Decoder, chunk: []byte) -> (frames: []Frame, problem: string) {
	append(&decoder.bytes, ..chunk)
	found: [dynamic]Frame
	rest := decoder.bytes[:]
	for len(rest) >= PREFIX_BYTES {
		header_bytes := int(endian.unchecked_get_u32be(rest))
		payload_bytes := int(endian.unchecked_get_u32be(rest[4:]))
		problem = lengths_problem(header_bytes, payload_bytes, decoder.limits)
		if problem != "" {
			return found[:], problem
		}
		payload := PREFIX_BYTES + header_bytes
		if len(rest) < payload + payload_bytes {
			break
		}
		header, wrong := json.parse(string(rest[PREFIX_BYTES:payload]))
		if wrong != nil {
			return found[:], fmt.tprintf("Invalid private frame header JSON: %v", wrong)
		}
		if _, is_object := header.(json.Object); !is_object {
			return found[:], "Invalid private frame routing header"
		}
		append(&found, Frame{header, slice.clone(rest[payload:][:payload_bytes])})
		rest = rest[payload + payload_bytes:]
	}
	remove_range(&decoder.bytes, 0, len(decoder.bytes) - len(rest))
	return found[:], ""
}

// Why a stream may not end here, in `context.temp_allocator`; "" when it may.
end_problem :: proc(decoder: Decoder) -> string {
	if len(decoder.bytes) == 0 {
		return ""
	}
	return fmt.tprintf(
		"Private frame channel ended with %d incomplete bytes",
		len(decoder.bytes),
	)
}

destroy_decoder :: proc(decoder: ^Decoder) {
	delete(decoder.bytes)
	decoder^ = {}
}
