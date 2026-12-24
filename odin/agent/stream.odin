package agent

import "core:sync"
import "core:thread"

import "pa:abort"
import "pa:json"

// One step of a model's answer. `partial` is the message as far as it has
// streamed; a stream ends with `Done` or `Failed`, which carry the whole one.
Stream_Start :: struct {
	partial: Assistant_Message,
}

Block_Kind :: enum {
	Text,
	Thinking,
	Tool_Call,
}

Block_Start :: struct {
	kind:          Block_Kind,
	content_index: int,
	partial:       Assistant_Message,
}

Block_Delta :: struct {
	kind:          Block_Kind,
	content_index: int,
	delta:         string,
	partial:       Assistant_Message,
}

// The block is `partial.content[content_index]`.
Block_End :: struct {
	kind:          Block_Kind,
	content_index: int,
	partial:       Assistant_Message,
}

Stream_Done :: struct {
	message: Assistant_Message,
}

// A provider's failure is an answer, not an `Error`: its message says why.
Stream_Failed :: struct {
	message: Assistant_Message,
}

Assistant_Message_Event :: union {
	Stream_Start,
	Block_Start,
	Block_Delta,
	Block_End,
	Stream_Done,
	Stream_Failed,
}

terminal_message :: proc(event: Assistant_Message_Event) -> (Assistant_Message, bool) {
	#partial switch e in event {
	case Stream_Done:
		return e.message, true
	case Stream_Failed:
		return e.message, true
	}
	return {}, false
}

Tool_Definition :: struct {
	name:        string,
	description: string,
	parameters:  json.Value,
}

Llm_Context :: struct {
	system_prompt: string,
	messages:      []Message,
	tools:         []Tool_Definition,
}

Header :: struct {
	name, value: string,
}

Provider_Response :: struct {
	status:  u16,
	headers: []Header,
}

// What a request asks for beside its context. An unset option is the provider's
// choice.
Stream_Request_Options :: struct {
	temperature:              Maybe(f64),
	max_tokens:               Maybe(u64),
	reasoning:                Thinking_Level,
	session_id:               Maybe(string),
	transport:                Maybe(Transport),
	service_tier:             Maybe(Service_Tier),
	cache_retention:          Maybe(Cache_Retention),
	// How many leading bytes of the system prompt stay the same between requests.
	cached_system_prefix_len: Maybe(int),
	// Whether the provider may keep that prefix in a server-side cache entry.
	explicit_cache:           Maybe(bool),
	api_key:                  Maybe(string) `fmt:"-"`,
	signal:                   ^abort.Signal,
	// Sees the request's payload before it is sent, and answers the one to send.
	on_payload:               Hook(proc(data: rawptr, payload: json.Value, model: Model) -> json.Value),
	// Sees the response before its body is read.
	on_response:              Hook(proc(data: rawptr, response: Provider_Response, model: Model)),
	headers:                  []Header,
	loop_guard:               Maybe(Loop_Guard_Level),
}

// A model's answer as it streams, read from one thread. `next` and `result`
// block, and fail with `Aborted` soon after the request's signal aborts.
Model_Stream :: struct {
	data:   rawptr,
	// The next event; false after the last one.
	next:   proc(data: rawptr) -> (Assistant_Message_Event, bool, Error),
	// The whole message, once the stream has ended.
	result: proc(data: rawptr) -> (Assistant_Message, Error),
	// Called once, after the last read, however the reading ended. When it
	// returns nothing the stream started still runs.
	close:  proc(data: rawptr),
}

Stream_Fn :: Hook(
	proc(
		data: rawptr,
		model: Model,
		llm_context: Llm_Context,
		options: Stream_Request_Options,
	) -> (
		Model_Stream,
		Error,
	),
)

// A queue between the thread that produces a model's events and the run that
// reads them.
Event_Stream :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	events:   [dynamic]Assistant_Message_Event,
	taken:    int,
	result:   Maybe(Assistant_Message),
	ended:    bool,
	closed:   bool,
	signal:   ^abort.Signal,
	listener: abort.Listener,
	producer: ^thread.Thread,
}

// A stream whose events `produce(data, stream)` pushes, on a thread of its own.
// The producer must return soon after a push answers false or `signal` aborts.
event_stream :: proc(
	signal: ^abort.Signal,
	data: rawptr,
	produce: proc(data: rawptr, stream: ^Event_Stream),
) -> (
	Model_Stream,
	Error,
) {
	Producer :: struct {
		stream: ^Event_Stream,
		data:   rawptr,
		run:    proc(data: rawptr, stream: ^Event_Stream),
	}
	stream := new(Event_Stream)
	stream.events = make([dynamic]Assistant_Message_Event)
	stream.signal = signal
	stream.listener.notify = proc(listener: ^abort.Listener) {
		stream := container_of(listener, Event_Stream, "listener")
		sync.guard(&stream.mutex)
		sync.cond_broadcast(&stream.cond)
	}
	abort.listen(signal, &stream.listener)
	stream.producer = start_thread(Producer{stream, data, produce}, proc(p: Producer) {
		p.run(p.data, p.stream)
		event_stream_end(p.stream)
	})
	if stream.producer == nil {
		abort.unlisten(signal, &stream.listener)
		return {}, Failure{"Could not start a thread for the model stream"}
	}
	return {
			data = stream,
			next = event_stream_next,
			result = event_stream_result,
			close = event_stream_close,
		},
		nil
}

// Add an event. False once nobody reads: the stream was closed, or ended.
event_stream_push :: proc(stream: ^Event_Stream, event: Assistant_Message_Event) -> bool {
	sync.guard(&stream.mutex)
	if stream.ended || stream.closed {
		return false
	}
	append(&stream.events, event)
	if message, terminal := terminal_message(event); terminal && stream.result == nil {
		stream.result = message
	}
	sync.cond_broadcast(&stream.cond)
	return true
}

@(private = "file")
event_stream_end :: proc(stream: ^Event_Stream) {
	sync.guard(&stream.mutex)
	stream.ended = true
	sync.cond_broadcast(&stream.cond)
}

@(private = "file")
event_stream_next :: proc(data: rawptr) -> (Assistant_Message_Event, bool, Error) {
	stream := (^Event_Stream)(data)
	sync.guard(&stream.mutex)
	for stream.taken == len(stream.events) {
		if abort.is_raised(stream.signal) {
			return nil, false, Aborted{}
		}
		if stream.ended {
			return nil, false, nil
		}
		sync.cond_wait(&stream.cond, &stream.mutex)
	}
	stream.taken += 1
	return stream.events[stream.taken - 1], true, nil
}

@(private = "file")
event_stream_result :: proc(data: rawptr) -> (Assistant_Message, Error) {
	stream := (^Event_Stream)(data)
	sync.guard(&stream.mutex)
	for {
		if message, ready := stream.result.?; ready {
			return message, nil
		}
		if abort.is_raised(stream.signal) {
			return {}, Aborted{}
		}
		if stream.ended {
			return {}, Failure {
				"Assistant message event stream ended without a terminal done/error event",
			}
		}
		sync.cond_wait(&stream.cond, &stream.mutex)
	}
}

@(private = "file")
event_stream_close :: proc(data: rawptr) {
	stream := (^Event_Stream)(data)
	{
		sync.guard(&stream.mutex)
		stream.closed = true
	}
	thread.destroy(stream.producer)
	abort.unlisten(stream.signal, &stream.listener)
}
