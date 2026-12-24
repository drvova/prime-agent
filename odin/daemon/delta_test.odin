package daemon

import "core:testing"

import "pa:json"

// The test runner reports what the decoder leaves behind or frees twice.
@(test)
a_delta_decoder_owns_what_it_keeps :: proc(t: ^testing.T) {
	events := []struct {
		envelope: string,
		outcome:  Delta_Outcome,
	} {
		{
			`{"type":"session_event","activeSessionId":"a","event":{"type":"message_start","message":{"role":"assistant","content":[{"type":"text","text":"on"}]}}}`,
			.Passed,
		},
		{
			`{"type":"session_event","activeSessionId":"a","event":{"type":"message_update","messageDelta":{"content":[{"index":0,"field":"text","from":2,"append":"e"}]}}}`,
			.Restored,
		},
		{
			`{"type":"session_event","activeSessionId":"b","event":{"type":"message_start","message":{"role":"assistant","content":[]}}}`,
			.Passed,
		},
		{
			`{"type":"session_event","activeSessionId":"a","event":{"type":"message_update","messageDelta":{"content":[{"index":0,"field":"text","from":2,"append":"!"}]}}}`,
			.Out_Of_Step,
		},
		{
			`{"type":"session_event","activeSessionId":"a","event":{"type":"message_update","messageDelta":{"set":{"usage":1}}}}`,
			.Out_Of_Step,
		},
	}
	decoder: Delta_Decoder
	defer destroy_delta_decoder(&decoder)
	own := context.allocator
	for event in events {
		// Each envelope is gone before the next comes.
		context.allocator = context.temp_allocator
		envelope, _ := json.parse(event.envelope)
		context.allocator = own
		_, outcome := decode_delta(&decoder, envelope)
		testing.expect_value(t, outcome, event.outcome)
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, len(decoder.messages), 1)
}
