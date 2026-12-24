package agent_tests

import "core:mem/virtual"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "pa:agent"
import "pa:agent/scripted"
import "pa:json"
import "pa:wire"

// Longer than any test here takes: one that waits for what never comes fails then.
@(private = "file")
PATIENCE :: 20 * time.Second

// An agent over a scripted model, with what it did.
@(private = "file")
Fixture :: struct {
	provider: scripted.Provider,
	agent:    ^agent.Agent,
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	kinds:    [dynamic]typeid,
}

@(private = "file")
fixture_init :: proc(
	t: ^testing.T,
	f: ^Fixture,
	turns: []scripted.Turn,
	options: agent.Agent_Options,
) {
	testing.set_fail_timeout(t, PATIENCE)
	options := options
	f.provider = {
		model = MODEL,
		turns = turns,
	}
	f.kinds = make([dynamic]typeid)
	options.state.model = MODEL
	options.loop.stream = scripted.stream_fn(&f.provider)
	f.agent = agent.agent_make(options)
	agent.subscribe(f.agent, {f, proc(data: rawptr, event: agent.Agent_Event, _: ^agent.Abort_Signal) -> agent.Error {
				f := (^Fixture)(data)
				sync.guard(&f.mutex)
				append(&f.kinds, reflect.union_variant_typeid(event))
				sync.cond_broadcast(&f.cond)
				return nil
			}})
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	agent.agent_destroy(f.agent)
	scripted.destroy(&f.provider)
	delete(f.kinds)
}

// Wait until `count` events of a kind were seen.
@(private = "file")
await_event :: proc(f: ^Fixture, kind: typeid, count := 1) {
	sync.guard(&f.mutex)
	for slice.count(f.kinds[:], kind) < count {
		sync.cond_wait(&f.cond, &f.mutex)
	}
}

// Prompt from another thread, as a client does.
@(private = "file")
start_prompt :: proc(t: ^testing.T, f: ^Fixture, text: string) {
	asked := [1]agent.Agent_Message{agent.user_message(text)}
	testing.expect_value(t, agent.prompt_until_accepted(f.agent, asked[:]), nil)
}

@(private = "file")
prompt_and_wait :: proc(f: ^Fixture, text: string) -> agent.Error {
	asked := [1]agent.Agent_Message{agent.user_message(text)}
	return agent.prompt(f.agent, asked[:])
}

@(private = "file")
expect_error :: proc(t: ^testing.T, err: agent.Error, text: string, loc := #caller_location) {
	err := err
	testing.expect_value(t, agent.error_text(err), text, loc)
	wire.destroy(&err)
}

@(private = "file")
answer_of :: proc(state: agent.Agent_State, index: int) -> agent.Assistant_Message {
	answer, _ := state.messages[index].(agent.Assistant_Message)
	return answer
}

@(private = "file")
block_text :: proc(block: $T) -> string {
	text, _ := block.(agent.Text_Content)
	return text.text
}

EMPTY_ARGUMENTS := json.Value(json.Object{})

// A tool that runs until it is stopped, or `limit` has passed.
@(private = "file")
Slow_Tool :: struct {
	limit:   time.Duration,
	started: sync.One_Shot_Event,
	stopped: bool,
}

@(private = "file")
slow_tool :: proc(slow: ^Slow_Tool) -> agent.Agent_Tool {
	return {
		name = "slow",
		execution_mode = .Sequential,
		data = slow,
		execute = proc(
			data: rawptr,
			_: string,
			_: json.Value,
			signal: ^agent.Abort_Signal,
			_: agent.Tool_Update,
		) -> (
			agent.Agent_Tool_Result,
			agent.Error,
		) {
			slow := (^Slow_Tool)(data)
			sync.one_shot_event_signal(&slow.started)
			slow.stopped = agent.sleep_unless_aborted(signal, slow.limit)
			if slow.stopped {
				return {}, agent.Failure{"stopped"}
			}
			return agent.text_result("ran"), nil
		},
	}
}

@(test)
an_abort_while_the_model_streams_keeps_what_it_said :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "partial before abort", stalls = true}}, {})
	defer fixture_destroy(&f)
	start_prompt(t, &f, "hello")
	// Its text start, its three pieces, and its text end.
	await_event(&f, agent.Message_Update, 5)
	agent.abort_run(f.agent)
	agent.wait_for_idle(f.agent)

	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, len(state.messages), 2)
	answer := answer_of(state, 1)
	testing.expect_value(t, answer.stop_reason, agent.Stop_Reason.Aborted)
	testing.expect_value(t, answer.error_message.?, "Request was aborted")
	testing.expect_value(t, block_text(answer.content[0]), "partial before abort")
	testing.expect(t, !state.is_streaming && state.streaming_message == nil)
}

@(test)
an_abort_while_a_tool_runs_ends_the_run_after_its_result :: proc(t: ^testing.T) {
	slow := Slow_Tool {
		limit = time.Hour,
	}
	call := agent.Tool_Call{id = "c1", name = "slow", arguments = EMPTY_ARGUMENTS}
	f: Fixture
	fixture_init(t, &f, {{calls = {call}}}, {state = {tools = {slow_tool(&slow)}}})
	defer fixture_destroy(&f)
	start_prompt(t, &f, "go")
	sync.one_shot_event_wait(&slow.started)
	agent.abort_run(f.agent)
	agent.wait_for_idle(f.agent)

	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, len(state.messages), 3)
	result, _ := state.messages[2].(agent.Tool_Result_Message)
	testing.expect(t, result.is_error)
	testing.expect_value(t, block_text(result.content[0]), "Tool execution aborted")
	status, _ := json.get(result.details, "status").(string)
	testing.expect_value(t, status, "aborted")
	testing.expect_value(t, len(state.pending_tool_calls), 0)
}

@(test)
what_is_steered_while_a_tool_runs_is_in_the_next_request :: proc(t: ^testing.T) {
	Steerer :: struct {
		agent: ^agent.Agent,
	}
	steerer: Steerer
	tool := agent.Agent_Tool {
		name = "steer",
		data = &steerer,
		execute = proc(
			data: rawptr,
			_: string,
			_: json.Value,
			_: ^agent.Abort_Signal,
			_: agent.Tool_Update,
		) -> (
			agent.Agent_Tool_Result,
			agent.Error,
		) {
			said := [1]agent.Agent_Message{agent.user_message("steered")}
			agent.enqueue((^Steerer)(data).agent, .Steering, said[:])
			return agent.text_result("ok"), nil
		},
	}
	call := agent.Tool_Call{id = "c1", name = "steer", arguments = EMPTY_ARGUMENTS}
	f: Fixture
	fixture_init(t, &f, {{calls = {call}}, {text = "done"}}, {state = {tools = {tool}}})
	defer fixture_destroy(&f)
	steerer.agent = f.agent
	testing.expect_value(t, prompt_and_wait(&f, "go"), nil)

	testing.expect_value(t, len(f.provider.requests), 2)
	sent := f.provider.requests[1].messages
	last, _ := sent[len(sent) - 1].(agent.User_Message)
	testing.expect_value(t, last.content.(string), "steered")
}

@(test)
one_run_at_a_time :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "streaming", stalls = true}}, {})
	defer fixture_destroy(&f)
	start_prompt(t, &f, "first")
	expect_error(
		t,
		prompt_and_wait(&f, "second"),
		"Agent is already processing a prompt. Use steer() or followUp() to queue messages, or wait for completion.",
	)
	expect_error(
		t,
		agent.resume(f.agent),
		"Agent is already processing. Wait for completion before continuing.",
	)
	agent.abort_run(f.agent)
}

@(test)
a_reserved_agent_starts_nothing_until_released :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "one", pause = 20 * time.Millisecond}, {text = "two"}}, {})
	defer fixture_destroy(&f)
	start_prompt(t, &f, "first")
	agent.reserve_idle(f.agent)
	testing.expect(t, !agent.is_running(f.agent))
	waiting := thread.create_and_start_with_poly_data(&f, proc(f: ^Fixture) {
			err := prompt_and_wait(f, "second")
			wire.destroy(&err)
		}, init_context = context)
	testing.expect_value(t, len(f.provider.requests), 1)
	testing.expect(t, !agent.is_running(f.agent))
	agent.release_idle(f.agent)
	thread.destroy(waiting)
	testing.expect_value(t, len(f.provider.requests), 2)
}

@(test)
resuming_reads_what_is_queued_before_it_refuses :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "one"}, {refused = "no route"}, {text = "two"}}, {})
	defer fixture_destroy(&f)
	expect_error(t, agent.resume(f.agent), "No messages to continue from")

	said := [1]agent.Agent_Message{agent.user_message("queued")}
	agent.enqueue(f.agent, .Follow_Up, said[:])
	testing.expect_value(t, agent.resume(f.agent), nil)
	refused := agent.resume(f.agent)
	reason, _ := refused.(agent.Continue_Error)
	testing.expect_value(t, reason.code, agent.Continue_Refusal.Nothing_To_Continue)
	expect_error(t, refused, "Cannot continue from message role: assistant")

	// A request that failed is answered again from the same transcript.
	expect_error(t, prompt_and_wait(&f, "again"), "no route")
	agent.edit_state(f.agent, {nil, proc(_: rawptr, state: ^agent.Agent_State) {
				failure := pop(&state.messages)
				wire.destroy(&failure)
			}})
	testing.expect_value(t, agent.resume(f.agent), nil)
	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, len(state.messages), 4)
	testing.expect_value(t, block_text(answer_of(state, 3).content[0]), "two")
}

@(test)
queues_keep_batches_whole_and_in_order :: proc(t: ^testing.T) {
	previews :: proc(queue: agent.Queue, f: ^Fixture) -> string {
		context.allocator = context.temp_allocator
		all: [dynamic]string
		for batch in agent.queued(f.agent, queue) {
			append(&all, agent.batch_preview(batch))
		}
		return strings.join(all[:], "|")
	}
	says_b := agent.Message_Test {
		nil,
		proc(_: rawptr, message: agent.Agent_Message) -> bool {
			user, _ := message.(agent.User_Message)
			text, _ := user.content.(string)
			return text == "b"
		},
	}
	f: Fixture
	fixture_init(t, &f, {}, {})
	defer fixture_destroy(&f)
	pictured := agent.user_prompt("parts", {{data = "QUJD", mime_type = "image/png"}})
	defer delete(pictured.(agent.User_Message).content.([]agent.User_Part))
	agent.enqueue(f.agent, .Steering, {agent.user_message("a")})
	agent.enqueue(f.agent, .Steering, {agent.user_message("b"), agent.user_message("c")})
	outranks_pairs := agent.Batch_Test{nil, proc(_: rawptr, batch: agent.Batch) -> bool {
			return len(batch) == 2
		}}
	agent.enqueue(f.agent, .Steering, {agent.user_message("urgent")}, outranks_pairs)
	agent.enqueue(f.agent, .Follow_Up, {pictured})
	testing.expect_value(t, previews(.Steering, &f), "a|urgent|b c")
	testing.expect_value(t, previews(.Follow_Up, &f), "parts")

	testing.expect(t, agent.any_queued(f.agent, says_b))
	removed := agent.remove_queued(f.agent, says_b)
	defer wire.destroy(&removed)
	testing.expect_value(t, len(removed), 2)
	testing.expect(t, !agent.any_queued(f.agent, says_b))
	testing.expect_value(t, previews(.Steering, &f), "a|urgent")

	agent.reset(f.agent)
	testing.expect(t, !agent.any_queued(f.agent))
}

@(test)
a_listener_may_change_the_state_the_next_one_reads :: proc(t: ^testing.T) {
	Reader :: struct {
		agent:  ^agent.Agent,
		misses: int,
	}
	f: Fixture
	fixture_init(t, &f, {{text = "ok"}}, {})
	defer fixture_destroy(&f)
	reader := Reader {
		agent = f.agent,
	}
	agent.subscribe(f.agent, {&reader, proc(data: rawptr, _: agent.Agent_Event, _: ^agent.Abort_Signal) -> agent.Error {
				reader := (^Reader)(data)
				restored := MODEL
				restored.id = "restored"
				agent.set(reader.agent, &reader.agent.state.model, restored)
				return nil
			}})
	agent.subscribe(f.agent, {&reader, proc(data: rawptr, _: agent.Agent_Event, _: ^agent.Abort_Signal) -> agent.Error {
				reader := (^Reader)(data)
				state := agent.state_of(reader.agent)
				reader.misses += state.model.id == "restored" ? 0 : 1
				return nil
			}})
	testing.expect_value(t, prompt_and_wait(&f, "go"), nil)
	testing.expect_value(t, reader.misses, 0)
}

@(test)
a_failing_listener_fails_the_run :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "ok"}}, {})
	defer fixture_destroy(&f)
	id := agent.subscribe(f.agent, {nil, proc(_: rawptr, event: agent.Agent_Event, _: ^agent.Abort_Signal) -> agent.Error {
				_, ended := event.(agent.Turn_End)
				return ended ? agent.Failure{"the disk is full"} : nil
			}})
	expect_error(t, prompt_and_wait(&f, "go"), "the disk is full")
	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, len(state.messages), 3)
	testing.expect_value(t, state.error_message.?, "the disk is full")
	testing.expect_value(t, answer_of(state, 2).diagnostics.?[0].kind, "agent_lifecycle_failure")

	agent.unsubscribe(f.agent, id)
	expect_error(
		t,
		prompt_and_wait(&f, "go"),
		"ScriptedProvider exhausted: no scripted turn available",
	)
	agent.reset(f.agent)
	fresh := agent.state_of(f.agent)
	defer wire.destroy(&fresh)
	testing.expect_value(t, len(fresh.messages), 0)
	testing.expect(t, fresh.error_message == nil)
}

@(test)
a_message_lands_as_its_transform_wrote_it :: proc(t: ^testing.T) {
	f: Fixture
	fixture_init(t, &f, {{text = "ok"}}, {state = {landing = {nil, proc(_: rawptr, message: agent.Agent_Message) -> agent.Agent_Message {
						answer, is_answer := message.(agent.Assistant_Message)
						if !is_answer {
							return message
						}
						answer.model = "rewritten"
						return answer
					}}}})
	defer fixture_destroy(&f)
	testing.expect_value(t, prompt_and_wait(&f, "go"), nil)
	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, answer_of(state, 1).model, "rewritten")
}

@(test)
an_override_serves_its_runs_and_owns_their_failures :: proc(t: ^testing.T) {
	routed := MODEL
	routed.id = "image-model"
	f: Fixture
	fixture_init(t, &f, {{refused = "provider exploded"}, {refused = "again"}}, {})
	defer fixture_destroy(&f)
	agent.set(f.agent, &f.agent.state.model_override, agent.Model_Override{routed, .High})
	expect_error(t, prompt_and_wait(&f, "hi"), "provider exploded")
	agent.set(f.agent, &f.agent.state.model_override, nil)
	expect_error(t, prompt_and_wait(&f, "hi"), "again")

	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, state.model.id, "test-model")
	testing.expect_value(t, answer_of(state, 1).model, "image-model")
	testing.expect_value(t, answer_of(state, 3).model, "test-model")
}

@(test)
a_state_edit_is_never_seen_half_done :: proc(t: ^testing.T) {
	SWITCHES :: 2_000
	f: Fixture
	fixture_init(t, &f, {}, {})
	defer fixture_destroy(&f)
	switcher := thread.create_and_start_with_poly_data(&f, proc(f: ^Fixture) {
			for i in 0 ..< SWITCHES {
				even := i % 2 == 0
				agent.edit_state(f.agent, {&even, proc(data: rawptr, state: ^agent.Agent_State) {
							even := (^bool)(data)^
							model := MODEL
							model.id = even ? "high-model" : "off-model"
							wire.destroy(&state.model)
							state.model = wire.clone(model)
							state.thinking_level = even ? .High : .Off
						}})
			}
		}, init_context = context)
	mixed := 0
	for _ in 0 ..< SWITCHES {
		state := agent.state_of(f.agent)
		mixed += (state.model.id == "high-model") == (state.thinking_level == .High) ? 0 : 1
		wire.destroy(&state)
	}
	thread.destroy(switcher)
	testing.expect_value(t, mixed, 0)
}

@(test)
a_long_call_shows_it_still_runs_until_it_ends :: proc(t: ^testing.T) {
	slow := Slow_Tool {
		limit = time.Hour,
	}
	call := agent.Tool_Call{id = "c1", name = "slow", arguments = EMPTY_ARGUMENTS}
	f: Fixture
	fixture_init(
		t,
		&f,
		{{calls = {call}}},
		{
			state = {tools = {slow_tool(&slow)}},
			loop = {tool_progress = {time.Millisecond, time.Millisecond}},
		},
	)
	defer fixture_destroy(&f)
	start_prompt(t, &f, "go")
	await_event(&f, agent.Tool_Execution_Progress, 3)
	agent.abort_run(f.agent)
	agent.wait_for_idle(f.agent)
	ended := false
	for kind in f.kinds {
		ended ||= kind == agent.Tool_Execution_End
		testing.expect(t, !ended || kind != agent.Tool_Execution_Progress)
	}
	testing.expect(t, ended)
}

@(private = "file")
two_slow_calls :: proc() -> [2]agent.Tool_Call {
	return {
		{id = "c1", name = "slow", arguments = EMPTY_ARGUMENTS},
		{id = "c2", name = "slow", arguments = EMPTY_ARGUMENTS},
	}
}

@(test)
a_call_starts_once_its_block_is_whole :: proc(t: ^testing.T) {
	slow: Slow_Tool
	early := 0
	calls := two_slow_calls()
	f: Fixture
	// The first message never ends: a call that ran was started before its end.
	fixture_init(
		t,
		&f,
		{{calls = calls[:], stalls = true}},
		{
			state = {tools = {slow_tool(&slow)}},
			loop = {tool_start = .At_Block_End, tool_started_early = {&early, proc(data: rawptr) {
							(^int)(data)^ += 1
						}}},
		},
	)
	defer fixture_destroy(&f)
	start_prompt(t, &f, "go")
	sync.one_shot_event_wait(&slow.started)
	agent.abort_run(f.agent)
	agent.wait_for_idle(f.agent)
	// The message's last call waits for its end, and nothing of a dropped call shows.
	testing.expect_value(t, early, 1)
	testing.expect_value(t, slice.count(f.kinds[:], agent.Tool_Execution_Start), 0)
}

@(test)
a_failed_message_stops_the_call_it_started :: proc(t: ^testing.T) {
	slow := Slow_Tool {
		limit = time.Hour,
	}
	calls := two_slow_calls()
	f: Fixture
	fixture_init(
		t,
		&f,
		{{calls = calls[:], pause = 50 * time.Millisecond, error = "the stream broke"}},
		{state = {tools = {slow_tool(&slow)}}, loop = {tool_start = .At_Block_End}},
	)
	defer fixture_destroy(&f)
	testing.expect_value(t, prompt_and_wait(&f, "go"), nil)
	testing.expect(t, slow.stopped)
	state := agent.state_of(f.agent)
	defer wire.destroy(&state)
	testing.expect_value(t, len(state.messages), 2)
	testing.expect_value(t, slice.count(f.kinds[:], agent.Tool_Execution_Start), 0)
}

@(test)
a_stream_that_ends_early_is_an_error :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	signal: agent.Abort_Signal
	stream, _ := agent.event_stream(&signal, nil, proc(_: rawptr, stream: ^agent.Event_Stream) {
		agent.event_stream_push(stream, agent.Stream_Start{})
	})
	defer stream.close(stream.data)
	_, more, _ := stream.next(stream.data)
	testing.expect(t, more)
	_, more, _ = stream.next(stream.data)
	testing.expect(t, !more)
	_, err := stream.result(stream.data)
	testing.expect_value(
		t,
		agent.error_text(err),
		"Assistant message event stream ended without a terminal done/error event",
	)
}
