/*
A model that answers from a script, for tests of what runs on the agent loop.
*/
package scripted

import "core:slice"
import "core:sync"
import "core:time"

import "pa:agent"
import "pa:json"
import "pa:wire"

// One answer: its text streams in pieces, then its calls, then it ends.
Turn :: struct {
	text:        Maybe(string),
	calls:       []agent.Tool_Call,
	stop_reason: agent.Stop_Reason,
	// The answer ends as a provider's failure.
	error:       Maybe(string),
	// How long the end waits after the last block.
	pause:       time.Duration,
	// The end never comes: only an abort ends the stream.
	stalls:      bool,
	// The request itself fails, and nothing streams.
	refused:     Maybe(string),
}

// Serves `turns` in order, and keeps each request it was sent.
Provider :: struct {
	model:    agent.Model,
	turns:    []Turn,
	mutex:    sync.Mutex,
	requests: [dynamic]agent.Llm_Context,
}

// `provider` stays where it is while an agent streams from it.
stream_fn :: proc(provider: ^Provider) -> agent.Stream_Fn {
	if provider.requests.allocator.procedure == nil {
		provider.requests.allocator = context.allocator
	}
	return {provider, answer}
}

destroy :: proc(provider: ^Provider) {
	wire.destroy(&provider.requests, provider.requests.allocator)
}

@(private)
Script :: struct {
	turn:   Turn,
	events: []agent.Assistant_Message_Event,
	signal: ^agent.Abort_Signal,
}

@(private)
answer :: proc(
	data: rawptr,
	_: agent.Model,
	llm_context: agent.Llm_Context,
	options: agent.Stream_Request_Options,
) -> (
	agent.Model_Stream,
	agent.Error,
) {
	provider := (^Provider)(data)
	turn: Turn
	{
		sync.guard(&provider.mutex)
		served := len(provider.requests)
		append(&provider.requests, wire.clone(llm_context, provider.requests.allocator))
		if served >= len(provider.turns) {
			return {}, agent.Failure{"ScriptedProvider exhausted: no scripted turn available"}
		}
		turn = provider.turns[served]
	}
	if reason, refused := turn.refused.?; refused {
		return {}, agent.Failure{reason}
	}
	script := new_clone(Script{turn, events_of(provider.model, turn), options.signal})
	return agent.event_stream(options.signal, script, play)
}

@(private)
play :: proc(data: rawptr, stream: ^agent.Event_Stream) {
	script := (^Script)(data)
	last := len(script.events) - 1
	for event, i in script.events {
		if i == last {
			if script.turn.stalls {
				for !agent.sleep_unless_aborted(script.signal, time.Hour) {}
				return
			}
			if agent.sleep_unless_aborted(script.signal, script.turn.pause) {
				return
			}
		}
		if !agent.event_stream_push(stream, event) {
			return
		}
	}
}

@(private)
events_of :: proc(model: agent.Model, turn: Turn) -> []agent.Assistant_Message_Event {
	PIECE :: 8
	partial := agent.Assistant_Message {
		api       = model.api,
		provider  = model.provider,
		model     = model.id,
		timestamp = time.to_unix_nanoseconds(time.now()) / 1e6,
	}
	events: [dynamic]agent.Assistant_Message_Event
	append(&events, agent.Stream_Start{partial})
	if text, says := turn.text.?; says {
		partial = with_block(partial, 0, agent.Text_Content{})
		append(&events, agent.Block_Start{.Text, 0, partial})
		for from := 0; from < len(text); from += PIECE {
			to := min(from + PIECE, len(text))
			partial = with_block(partial, 0, agent.Text_Content{text = text[:to]})
			append(&events, agent.Block_Delta{.Text, 0, text[from:to], partial})
		}
		append(&events, agent.Block_End{.Text, 0, partial})
	}
	for call in turn.calls {
		index := len(partial.content)
		append(&events, agent.Block_Start{.Tool_Call, index, partial})
		append(
			&events,
			agent.Block_Delta{.Tool_Call, index, json.to_string(call.arguments), partial},
		)
		partial = with_block(partial, index, call)
		append(&events, agent.Block_End{.Tool_Call, index, partial})
	}
	partial.stop_reason = turn.stop_reason
	if turn.error != nil {
		partial.stop_reason = .Error
		partial.error_message = turn.error
		append(&events, agent.Stream_Failed{partial})
	} else {
		append(&events, agent.Stream_Done{partial})
	}
	return events[:]
}

// `message` with `block` as its last block, at `index`.
@(private)
with_block :: proc(
	message: agent.Assistant_Message,
	index: int,
	block: agent.Assistant_Content,
) -> agent.Assistant_Message {
	longer := message
	longer.content = slice.concatenate(
		[][]agent.Assistant_Content{message.content[:index], {block}},
	)
	return longer
}
