package providers

import "core:fmt"
import "core:strings"

import "pa:ai"

// The level a model is guarded at when nobody says. Claude's thinking is a summary that
// may say the same again while hidden work goes on; those of the other families named here
// drift into loops that paraphrase themselves.
default_guard_level :: proc(model_id: string) -> ai.Loop_Guard_Level {
	id := strings.to_lower(model_id, context.temp_allocator)
	if strings.contains(id, "claude") {
		return .Off
	}
	for family in ([?]string{"gemini", "deepseek", "grok"}) {
		if strings.contains(id, family) {
			return .Semantic
		}
	}
	return .Exact
}

/*
Watches one reply for a model that only repeats itself, which would else go on until
its limit: no timeout notices a stream that lives.

It holds all its memory itself, a few hundred kilobytes: too much for a thread's stack.
*/
Loop_Guard :: struct {
	level:             ai.Loop_Guard_Level,
	thinking, text:    Loop_Detector,
	// Text has started, so that what is still thought is past its loops.
	is_answering:      bool,
	// A call has started: what follows are its arguments.
	is_calling:        bool,
	streamed_bytes:    int,
	is_tripped:        bool,
}

/*
Takes the reply's next event, and says what goes on in its place: the event itself, or
the end of the reply when it completes a loop. Then `is_cut`, and the caller aborts the
request. What was streamed is left out of the reply that ends, so that it is never
replayed.
*/
screen :: proc(guard: ^Loop_Guard, event: ai.Stream_Event) -> (screened: ai.Stream_Event, is_cut: bool) {
	if guard.level == .Off || guard.is_tripped {
		return event, false
	}
	whose, loop, reply := observe(guard, event)
	if loop == "" {
		return event, false
	}
	guard.is_tripped = true
	detail := fmt.tprintf("the %s %s; cut after %d streamed bytes", whose, loop, guard.streamed_bytes)
	failure := settled_failure({kind = .Repetition_Loop, provider_error_type = "repetition_loop"}, detail)
	reply.content = nil
	reply.stop_reason = .Error
	reply.error_message = failure.message
	record_failure(&reply, failure)
	return ai.Reply_Error{reason = .Error, error = reply}, true
}

// What the event completes, in `context.temp_allocator`, or "".
@(private = "file")
observe :: proc(guard: ^Loop_Guard, event: ai.Stream_Event) -> (whose, loop: string, reply: ai.Assistant_Message) {
	is_semantic := guard.level == .Semantic
	switch e in event {
	case ai.Thinking_Delta:
		guard.streamed_bytes += len(e.delta)
		if !guard.is_answering {
			return "thinking", feed(&guard.thinking, e.delta, is_semantic), e.partial
		}
	case ai.Thinking_End:
		if !guard.is_answering {
			return "thinking", finish(&guard.thinking, is_semantic), e.partial
		}
	case ai.Text_Delta:
		guard.streamed_bytes += len(e.delta)
		guard.is_answering ||= e.delta != ""
		if !guard.is_calling {
			return "answer", feed(&guard.text, e.delta, is_semantic), e.partial
		}
	case ai.Tool_Call_Start, ai.Tool_Call_Delta, ai.Tool_Call_End:
		guard.is_calling = true
	case ai.Reply_Done:
		if !guard.is_answering {
			if loop = finish(&guard.thinking, is_semantic); loop != "" {
				return "thinking", loop, e.message
			}
		}
		if !guard.is_calling {
			return "answer", finish(&guard.text, is_semantic), e.message
		}
	case ai.Reply_Start, ai.Text_Start, ai.Text_End, ai.Thinking_Start, ai.Reply_Error:
	}
	return "", "", {}
}
