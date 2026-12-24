/*
The agent loop: assistant turns, their tool calls, and what is said to the agent
while it works.

A run is a tree of procedures that block. Each waits for what it calls, and each
joins the threads it started before it returns, so a run that has returned has
left nothing running. Everything a run makes is immutable and lives in the arena
the run is given as `context.allocator`, so its parts share messages freely
between threads.
*/
package agent

import "core:time"

import "pa:abort"
import "pa:json"

// How a call that takes long is shown to still run: nothing for `after`, then an
// event `every` so often. Zero is a minute.
Tool_Progress :: struct {
	after, every: time.Duration,
}

// When a tool call may start.
Tool_Start :: enum {
	// Once its whole message has streamed.
	At_Message_End,
	// Once its own block has, when its tool runs one at a time.
	At_Block_End,
}

// A turn that ended, and the run up to it.
Turn_Context :: struct {
	message:      Assistant_Message,
	tool_results: []Tool_Result_Message,
	agent:        Agent_Context,
	new_messages: []Agent_Message,
}

Before_Tool_Call_Context :: struct {
	message:   Assistant_Message,
	tool_call: Tool_Call,
	args:      json.Value,
	agent:     Agent_Context,
}

// A blocked call answers the model with `reason` and does not run.
Before_Tool_Call_Result :: struct {
	block:  bool,
	reason: Maybe(string),
}

After_Tool_Call_Context :: struct {
	using before: Before_Tool_Call_Context,
	result:       Agent_Tool_Result,
	is_error:     bool,
}

// What replaces parts of a result; an unset part stays.
After_Tool_Call_Result :: struct {
	content:   Maybe([]Tool_Result_Content),
	details:   Maybe(json.Value),
	is_error:  Maybe(bool),
	terminate: Maybe(bool),
}

// Told of each event in order. Calls that run at the same time send theirs from
// their own threads, so a sink is called from several at once. A sink that fails
// fails the run.
Event_Sink :: Hook(proc(data: rawptr, event: Agent_Event) -> Error)

Convert_To_Llm :: Hook(proc(data: rawptr, messages: []Agent_Message) -> ([]Message, Error))

Transform_Context :: Hook(
	proc(
		data: rawptr,
		messages: []Agent_Message,
		signal: ^abort.Signal,
	) -> (
		[]Agent_Message,
		Error,
	),
)

Get_System_Prompt :: Hook(proc(data: rawptr) -> string)

Get_Api_Key :: Hook(proc(data: rawptr, provider: string) -> (Maybe(string), Error))

Should_Stop_After_Turn :: Hook(proc(data: rawptr, turn: Turn_Context) -> (bool, Error))

Should_Stop_Before_Turn :: Hook(proc(data: rawptr) -> bool)

Poll_Messages :: Hook(proc(data: rawptr) -> ([]Agent_Message, Error))

Get_Continuation_Messages :: Hook(
	proc(data: rawptr, turn: Turn_Context, signal: ^abort.Signal) -> ([]Agent_Message, Error),
)

Before_Tool_Call :: Hook(
	proc(
		data: rawptr,
		call: Before_Tool_Call_Context,
		signal: ^abort.Signal,
	) -> (
		Before_Tool_Call_Result,
		Error,
	),
)

After_Tool_Call :: Hook(
	proc(
		data: rawptr,
		call: After_Tool_Call_Context,
		signal: ^abort.Signal,
	) -> (
		After_Tool_Call_Result,
		Error,
	),
)

// What a run is made of. Its zero value but for `model` and `stream` is a run
// with no hooks that reads the standard messages and runs calls in parallel.
Loop_Config :: struct {
	model:                     Model,
	stream:                    Stream_Fn,
	api_key:                   Maybe(string) `fmt:"-"`,
	temperature:               Maybe(f64),
	max_tokens:                Maybe(u64),
	reasoning:                 Thinking_Level,
	session_id:                Maybe(string),
	transport:                 Maybe(Transport),
	service_tier:              Maybe(Service_Tier),
	// The transcript as the model reads it. Unset, it leaves out a host's own rows.
	convert_to_llm:            Convert_To_Llm,
	// Rewrites the transcript for one request, before `convert_to_llm`.
	transform_context:         Transform_Context,
	// Answers the system prompt of each request, in place of the context's.
	get_system_prompt:         Get_System_Prompt,
	// Answers the key of each request; none leaves `api_key`.
	get_api_key:               Get_Api_Key,
	// Asked once a turn has ended, before anything queued is read.
	should_stop_after_turn:    Should_Stop_After_Turn,
	// Asked before each turn but the first.
	should_stop_before_turn:   Should_Stop_Before_Turn,
	// What was said while the agent worked, read between turns.
	get_steering_messages:     Poll_Messages,
	// What was said for after its work, read when it would stop.
	get_follow_up_messages:    Poll_Messages,
	// What to go on with when nothing is queued either.
	get_continuation_messages: Get_Continuation_Messages,
	tool_execution:            Tool_Execution_Mode,
	tool_progress:             Tool_Progress,
	tool_start:                Tool_Start,
	// Told of each call that starts before its message ends.
	tool_started_early:        Hook(proc(data: rawptr)),
	before_tool_call:          Before_Tool_Call,
	after_tool_call:           After_Tool_Call,
}

@(private)
Run :: struct {
	config:        ^Loop_Config,
	signal:        ^abort.Signal,
	emit:          Event_Sink,
	system_prompt: string,
	tools:         []Agent_Tool,
	// Only grows, so a slice of it is a snapshot that stays true.
	messages:      [dynamic]Agent_Message,
	new_messages:  [dynamic]Agent_Message,
}

// Run the agent on `prompts`, added to `agent_context`, and answer every message
// the run made, `prompts` first. The run's memory is `context.allocator`: an
// arena, safe to share between threads, that outlives the answer.
run_agent_loop :: proc(
	prompts: []Agent_Message,
	agent_context: Agent_Context,
	config: ^Loop_Config,
	emit: Event_Sink,
	signal: ^abort.Signal,
) -> (
	new_messages: []Agent_Message,
	err: Error,
) {
	run := run_make(agent_context, config, emit, signal)
	send(&run, Agent_Start{}) or_return
	send(&run, Turn_Start{}) or_return
	for prompt in prompts {
		send(&run, Message_Start{prompt}) or_return
		send(&run, Message_End{prompt}) or_return
	}
	record(&run, prompts)
	run_turns(&run) or_return
	return run.new_messages[:], nil
}

// Run the agent on what it already has, which must not end with its own words.
continue_agent_loop :: proc(
	agent_context: Agent_Context,
	config: ^Loop_Config,
	emit: Event_Sink,
	signal: ^abort.Signal,
) -> (
	new_messages: []Agent_Message,
	err: Error,
) {
	if len(agent_context.messages) == 0 {
		return nil, Failure{"Cannot continue: no messages in context"}
	}
	if role_of(agent_context.messages[len(agent_context.messages) - 1]) == "assistant" {
		return nil, Failure{"Cannot continue from message role: assistant"}
	}
	run := run_make(agent_context, config, emit, signal)
	send(&run, Agent_Start{}) or_return
	send(&run, Turn_Start{}) or_return
	run_turns(&run) or_return
	return run.new_messages[:], nil
}

@(private = "file")
run_make :: proc(
	agent_context: Agent_Context,
	config: ^Loop_Config,
	emit: Event_Sink,
	signal: ^abort.Signal,
) -> (
	run: Run,
) {
	run = {
		config        = config,
		signal        = signal,
		emit          = emit,
		system_prompt = agent_context.system_prompt,
		tools         = agent_context.tools,
		messages      = make([dynamic]Agent_Message),
		new_messages  = make([dynamic]Agent_Message),
	}
	append(&run.messages, ..agent_context.messages)
	return run
}

@(private)
send :: proc(run: ^Run, event: Agent_Event) -> Error {
	return run.emit.call == nil ? nil : run.emit.call(run.emit.data, event)
}

@(private)
record :: proc(run: ^Run, messages: []Agent_Message) {
	append(&run.messages, ..messages)
	append(&run.new_messages, ..messages)
}

@(private)
snapshot :: proc(run: ^Run) -> Agent_Context {
	return {run.system_prompt, run.messages[:], run.tools}
}

// Turns until nothing asks for another, then the run's last event. A turn is
// asked for by tool results, or by messages: steering between turns, and once
// the agent would stop, follow-ups, then a continuation.
@(private = "file")
run_turns :: proc(run: ^Run) -> Error {
	pending := poll(run, run.config.get_steering_messages) or_return
	first := true
	turns: for {
		refuse_if_aborted(run.signal) or_return
		if !first {
			send(run, Turn_Start{}) or_return
		}
		first = false
		turn, more := run_turn(run, pending) or_return
		if turn.message.stop_reason == .Error ||
		   turn.message.stop_reason == .Aborted ||
		   abort.is_raised(run.signal) ||
		   (stops_after(run, turn) or_return) ||
		   stops_before(run) {
			break
		}

		stopped: bool
		pending, stopped = settled(run, poll(run, run.config.get_steering_messages)) or_return
		if stopped || len(pending) == 0 && stops_before(run) {
			break
		}
		if more || len(pending) > 0 {
			continue
		}
		for source in ([]proc(run: ^Run, turn: Turn_Context) -> ([]Agent_Message, Error) {
				follow_ups,
				continuation,
			}) {
			if stops_before(run) {
				break turns
			}
			pending, stopped = settled(run, source(run, turn)) or_return
			if stopped {
				break turns
			}
			if len(pending) > 0 {
				continue turns
			}
		}
		break
	}
	return send(run, Agent_End{run.new_messages[:]})
}

// One turn: `said` joins the transcript, the model answers, and the calls it asks
// for run. `more`: their results ask for another turn.
@(private = "file")
run_turn :: proc(
	run: ^Run,
	said: []Agent_Message,
) -> (
	turn: Turn_Context,
	more: bool,
	err: Error,
) {
	for message in said {
		send(run, Message_Start{message}) or_return
		send(run, Message_End{message}) or_return
	}
	record(run, said)

	early := early_make(run)
	defer early_close(early)
	message := stream_response(run, early) or_return
	record(run, {message})

	results: []Tool_Result_Message
	if message.stop_reason != .Error && message.stop_reason != .Aborted {
		if calls := tool_calls_of(message); len(calls) > 0 {
			terminate: bool
			results, terminate = run_tool_calls(run, message, calls, early) or_return
			more = !terminate
			for result in results {
				record(run, {result})
			}
		}
	}
	send(run, Turn_End{message, results}) or_return
	return {message, results, snapshot(run), run.new_messages[:]}, more, nil
}

@(private = "file")
stops_before :: proc(run: ^Run) -> bool {
	hook := run.config.should_stop_before_turn
	return hook.call != nil && hook.call(hook.data)
}

@(private = "file")
stops_after :: proc(run: ^Run, turn: Turn_Context) -> (stops: bool, err: Error) {
	hook := run.config.should_stop_after_turn
	if hook.call == nil {
		return false, nil
	}
	asked, failed := hook.call(hook.data, turn)
	aborted: bool
	asked, aborted = settled(run, asked, failed) or_return
	return asked || aborted, nil
}

// An answer to something asked between turns, where an abort ends the run in
// good order rather than failing it.
@(private = "file")
settled :: proc(run: ^Run, answer: $T, err: Error) -> (settled: T, aborted: bool, failed: Error) {
	if err == nil {
		return answer, false, nil
	}
	if abort.is_raised(run.signal) {
		return {}, true, nil
	}
	return {}, false, err
}

@(private = "file")
poll :: proc(run: ^Run, source: Poll_Messages) -> ([]Agent_Message, Error) {
	if source.call == nil || abort.is_raised(run.signal) {
		return nil, nil
	}
	return settle(run.signal, source.call(source.data))
}

@(private = "file")
follow_ups :: proc(run: ^Run, _: Turn_Context) -> ([]Agent_Message, Error) {
	return poll(run, run.config.get_follow_up_messages)
}

@(private = "file")
continuation :: proc(
	run: ^Run,
	turn: Turn_Context,
) -> (
	messages: []Agent_Message,
	err: Error,
) {
	hook := run.config.get_continuation_messages
	if hook.call == nil {
		return nil, nil
	}
	refuse_if_aborted(run.signal) or_return
	return hook.call(hook.data, turn, run.signal)
}
