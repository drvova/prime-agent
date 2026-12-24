package frames

import "core:slice"
import "core:testing"

import "pa:json"

// The test runner reports what the decoder leaves behind.
@(test)
frames_come_whole_however_the_stream_is_cut :: proc(t: ^testing.T) {
	own := context.allocator
	context.allocator = context.temp_allocator
	header, _ := json.parse(`{"id":1}`)
	payloads := [?][]byte{{1, 2, 3}, {}, {0, 0, 0, 1, 0}}
	stream := make([dynamic]byte)
	for payload in payloads {
		before, problem := head(header, len(payload))
		testing.expect_value(t, problem, "")
		append(&stream, ..before)
		append(&stream, ..payload)
	}
	for size in 1 ..= len(stream) {
		decoder := Decoder {
			limits = DEFAULT_LIMITS,
		}
		decoder.bytes.allocator = own
		count := 0
		for start := 0; start < len(stream); start += size {
			found, problem := push(&decoder, stream[start:min(start + size, len(stream))])
			testing.expect_value(t, problem, "")
			for frame in found {
				testing.expect(t, json.equal(frame.header, header))
				testing.expect(t, slice.equal(frame.payload, payloads[count]))
				count += 1
			}
		}
		testing.expect_value(t, count, len(payloads))
		testing.expect_value(t, end_problem(decoder), "")
		destroy_decoder(&decoder)
	}
}
