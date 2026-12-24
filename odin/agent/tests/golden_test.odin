/*
The agent against the Rust release: `scenarios.json` says what to do, and
`golden.json` what the Rust agent did with it, recorded by
`crates/pa-agent/examples/record_golden.rs` before that crate was removed.
*/
package agent_tests

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "pa:agent"
import "pa:agent/scripted"
import "pa:json"
import "pa:wire"

@(private = "file")
SCENARIOS := #load("../testdata/scenarios.json", string)
@(private = "file")
GOLDEN := #load("../testdata/golden.json", string)

MODEL :: agent.Model {
	id             = "test-model",
	name           = "Test Model",
	api            = "test-api",
	provider       = "test-provider",
	context_window = 100_000,
	max_tokens     = 4_096,
}

@(private = "file")
cases :: proc(section: string) -> (given, expected: json.Array) {
	scenarios, _ := json.parse(SCENARIOS)
	golden, _ := json.parse(GOLDEN)
	given = json.get(scenarios, section).(json.Array)
	expected = json.get(golden, section).(json.Array)
	assert(len(given) == len(expected))
	return given, expected
}

@(test)
messages_read_and_write_as_the_rust_release_does :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	given, expected := cases("messages")
	for text, i in given {
		document, _ := json.parse(text.(string))
		message: agent.Agent_Message
		answer: json.Value
		if wire.decode(document, &message) {
			answer = json.to_string(wire.encode(message))
		}
		testing.expectf(
			t,
			json.equal(answer, expected[i]),
			"%v\n  odin %v\n  rust %v",
			text,
			answer,
			expected[i],
		)
	}
}

@(test)
arguments_are_coerced_and_refused_as_the_rust_release_does :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	given, expected := cases("validation")
	for call, i in given {
		args, err := agent.validate_tool_arguments(
			"t",
			json.get(call, "schema"),
			json.get(call, "args"),
		)
		answer := err == nil ? object({"ok", json.to_string(args)}) : object({"err", agent.error_text(err)})
		testing.expectf(
			t,
			json.equal(answer, expected[i]),
			"%s\n  odin %s\n  rust %s",
			json.to_string(call),
			json.to_string(answer),
			json.to_string(expected[i]),
		)
	}
}

@(test)
runs_match_the_rust_release_event_for_event :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	given, expected := cases("scenarios")
	for scenario, i in given {
		answer := json.to_string(play(scenario))
		recorded := json.to_string(expected[i])
		if answer == recorded {
			continue
		}
		at := 0
		for at < min(len(answer), len(recorded)) && answer[at] == recorded[at] {
			at += 1
		}
		testing.expectf(
			t,
			false,
			"%v differs at byte %d\n  odin %s\n  rust %s",
			json.get(scenario, "name"),
			at,
			answer[max(at - 300, 0):min(at + 200, len(answer))],
			recorded[max(at - 300, 0):min(at + 200, len(recorded))],
		)
	}
}

@(private = "file")
object :: proc(members: ..json.Member) -> json.Value {
	return json.Object(slice.clone(members))
}

// Clock readings are not behaviour: they read 0.
@(private = "file")
settle :: proc(value: json.Value) -> json.Value {
	#partial switch v in value {
	case json.Object:
		members := slice.clone(([]json.Member)(v))
		for &member in members {
			clock := member.key == "timestamp" || member.key == "durationMs"
			member.value = clock ? json.Value(i64(0)) : settle(member.value)
		}
		return json.Object(members)
	case json.Array:
		items := slice.clone(([]json.Value)(v))
		for &item in items {
			item = settle(item)
		}
		return json.Array(items)
	}
	return value
}

@(private = "file")
Recording :: struct {
	scenario:  json.Value,
	events:    [dynamic]json.Value,
	continued: int,
	turns:     int,
}

@(private = "file")
play :: proc(scenario: json.Value) -> json.Value {
	recording := Recording {
		scenario = scenario,
		events   = make([dynamic]json.Value),
	}
	turns := items(scenario, "turns")
	provider := scripted.Provider {
		model = MODEL,
		turns = make([]scripted.Turn, len(turns)),
	}
	for turn, i in turns {
		provider.turns[i] = scripted_turn(turn)
	}

	names := items(scenario, "tools")
	tools := make([]agent.Agent_Tool, len(names))
	for name, i in names {
		tools[i] = golden_tool(name.(string))
	}
	early, _ := json.get(scenario, "early").(bool)
	sequential, _ := json.get(scenario, "sequential").(bool)
	queue_all, _ := json.get(scenario, "queueAll").(bool)
	options := agent.Agent_Options {
		state = {
			system_prompt = "system",
			model = MODEL,
			tools = tools,
			continuation = {&recording, continue_with},
		},
		loop = {
			stream = scripted.stream_fn(&provider),
			tool_execution = sequential ? .Sequential : .Parallel,
			tool_start = early ? .At_Block_End : .At_Message_End,
			should_stop_after_turn = {&recording, stop_after},
			should_stop_before_turn = {&recording, stop_before},
		},
		queue_modes = queue_all ? {.Steering = .All, .Follow_Up = .All} : {},
	}
	if _, blocks := json.get(scenario, "block"); blocks {
		options.loop.before_tool_call = {&recording, block}
	}
	if _, overrides := json.get(scenario, "after"); overrides {
		options.loop.after_tool_call = {&recording, override}
	}

	under_test := agent.agent_make(options)
	defer agent.agent_destroy(under_test)
	agent.subscribe(under_test, {&recording, record})
	for text in items(scenario, "steer") {
		agent.enqueue(under_test, .Steering, {agent.user_message(text.(string))})
	}
	for text in items(scenario, "followUp") {
		agent.enqueue(under_test, .Follow_Up, {agent.user_message(text.(string))})
	}
	asked := agent.user_prompt(json.get(scenario, "prompt").(string))
	err := agent.prompt(under_test, {asked})

	state := agent.state_of(under_test)
	requests := make([]json.Value, len(provider.requests))
	for request, i in provider.requests {
		offered := make([]json.Value, len(request.tools))
		for tool, j in request.tools {
			offered[j] = tool.name
		}
		requests[i] = object(
			{"systemPrompt", request.system_prompt},
			{"messages", settle(wire.encode(request.messages))},
			{"tools", json.Array(offered)},
		)
	}
	ended := object(
		{"messages", settle(wire.encode(state.messages))},
		{"errorMessage", wire.encode(state.error_message)},
	)
	failed: json.Value
	if err != nil {
		failed = agent.error_text(err)
	}
	return object(
		{"name", json.get(scenario, "name")},
		{"error", failed},
		{"events", json.Array(recording.events[:])},
		{"requests", json.Array(requests)},
		{"state", ended},
	)
}

@(private = "file")
items :: proc(value: json.Value, key: string) -> json.Array {
	array, _ := json.get(value, key).(json.Array)
	return array
}

@(private = "file")
scripted_turn :: proc(turn: json.Value) -> (scripted_turn: scripted.Turn) {
	if reason, refused := json.get(turn, "failStart").(string); refused {
		return {refused = reason}
	}
	if failure := items(turn, "failure"); failure != nil {
		return {text = failure[0].(string), error = failure[1].(string)}
	}
	if text, says := json.get(turn, "text").(string); says {
		scripted_turn.text = text
	}
	calls := items(turn, "calls")
	scripted_turn.calls = make([]agent.Tool_Call, len(calls))
	for call, i in calls {
		parts := call.(json.Array)
		scripted_turn.calls[i] = {
			id        = parts[0].(string),
			name      = parts[1].(string),
			arguments = parts[2],
		}
	}
	pause, _ := json.get(turn, "tailMs").(i64)
	scripted_turn.pause = time.Duration(pause) * time.Millisecond
	if cut, _ := json.get(turn, "length").(bool); cut {
		scripted_turn.stop_reason = .Length
	}
	if error, fails := json.get(turn, "error").(string); fails {
		scripted_turn.error = error
	}
	return scripted_turn
}

@(private = "file")
golden_tool :: proc(name: string) -> agent.Agent_Tool {
	SCHEMA :: `{"type":"object","properties":{"text":{"type":"string"},"delayMs":{"type":"integer"}},"required":["text"]}`
	schema, _ := json.parse(name == "stop_tool" ? `{"type":"object","properties":{}}` : SCHEMA)
	tool := agent.Agent_Tool {
		name        = name,
		description = "A golden tool.",
		parameters  = schema,
		data        = new_clone(name),
		execute     = golden_execute,
	}
	switch name {
	case "echo":
		tool.accepts_alias = proc(_: rawptr, name: string) -> bool {
			return name == "old_echo"
		}
	case "cell":
		tool.execution_mode = .Sequential
	case "prep":
		tool.prepare_arguments = proc(_: rawptr, arguments: json.Value) -> json.Value {
			return object({"text", arguments})
		}
	}
	return tool
}

@(private = "file")
golden_execute :: proc(
	data: rawptr,
	_: string,
	params: json.Value,
	signal: ^agent.Abort_Signal,
	on_update: agent.Tool_Update,
) -> (
	result: agent.Agent_Tool_Result,
	err: agent.Error,
) {
	name := (^string)(data)^
	delay, _ := json.get(params, "delayMs").(i64)
	agent.sleep_unless_aborted(signal, time.Duration(delay) * time.Millisecond)
	switch name {
	case "bad_tool":
		return {}, agent.Failure{"boom from bad_tool"}
	case "stop_tool":
		result = agent.text_result("stopping")
		result.terminate = true
		return result, nil
	case "chatty":
		on_update.call(on_update.data, agent.text_result("one"))
		on_update.call(on_update.data, agent.text_result("two"))
	}
	return agent.text_result(strings.concatenate({name, ":", json.get(params, "text").(string)})), nil
}

@(private = "file")
continue_with :: proc(
	data: rawptr,
	_: agent.Turn_Context,
	_: ^agent.Abort_Signal,
) -> (
	[]agent.Agent_Message,
	agent.Error,
) {
	recording := (^Recording)(data)
	left := items(recording.scenario, "continuations")[recording.continued:]
	if len(left) == 0 {
		return nil, nil
	}
	recording.continued += 1
	return slice.clone([]agent.Agent_Message{agent.user_message(left[0].(string))}), nil
}

@(private = "file")
stop_after :: proc(data: rawptr, _: agent.Turn_Context) -> (bool, agent.Error) {
	recording := (^Recording)(data)
	recording.turns += 1
	return reached(recording, "stopAfterAfter"), nil
}

@(private = "file")
stop_before :: proc(data: rawptr) -> bool {
	return reached((^Recording)(data), "stopBeforeAfter")
}

@(private = "file")
reached :: proc(recording: ^Recording, key: string) -> bool {
	limit, limited := json.get(recording.scenario, key).(i64)
	return limited && i64(recording.turns) >= limit
}

@(private = "file")
block :: proc(
	data: rawptr,
	_: agent.Before_Tool_Call_Context,
	_: ^agent.Abort_Signal,
) -> (
	verdict: agent.Before_Tool_Call_Result,
	err: agent.Error,
) {
	verdict.block = true
	if reason, given := json.get((^Recording)(data).scenario, "block").(string); given {
		verdict.reason = reason
	}
	return verdict, nil
}

@(private = "file")
override :: proc(
	data: rawptr,
	_: agent.After_Tool_Call_Context,
	_: ^agent.Abort_Signal,
) -> (
	overrides: agent.After_Tool_Call_Result,
	err: agent.Error,
) {
	after := json.get((^Recording)(data).scenario, "after")
	if message, fails := json.get(after, "fail").(string); fails {
		return {}, agent.Failure{message}
	}
	if text, given := json.get(after, "text").(string); given {
		overrides.content = agent.text_result(text).content
	}
	if details, given := json.get(after, "details"); given {
		overrides.details = details
	}
	if is_error, given := json.get(after, "isError").(bool); given {
		overrides.is_error = is_error
	}
	if terminate, given := json.get(after, "terminate").(bool); given {
		overrides.terminate = terminate
	}
	return overrides, nil
}

@(private = "file")
UPDATES := [agent.Block_Kind][3]string {
	.Text      = {"textStart", "textDelta", "textEnd"},
	.Thinking  = {"thinkingStart", "thinkingDelta", "thinkingEnd"},
	.Tool_Call = {"toolCallStart", "toolCallDelta", "toolCallEnd"},
}

@(private = "file")
record :: proc(
	data: rawptr,
	event: agent.Agent_Event,
	_: ^agent.Abort_Signal,
) -> agent.Error {
	recording := (^Recording)(data)
	context.allocator = context.temp_allocator
	row: json.Value
	switch e in event {
	case nil:
	case agent.Agent_Start:
		row = object({"type", "agentStart"})
	case agent.Agent_End:
		row = object({"type", "agentEnd"}, {"messages", wire.encode(e.messages)})
	case agent.Turn_Start:
		row = object({"type", "turnStart"})
	case agent.Turn_End:
		// The Rust release writes a tool result that is not in a transcript
		// without its role.
		results := make([]json.Value, len(e.tool_results))
		for result, i in e.tool_results {
			tagged := wire.encode(result).(json.Object)
			results[i] = json.Object(tagged[1:])
		}
		row = object(
			{"type", "turnEnd"},
			{"message", wire.encode(e.message)},
			{"toolResults", json.Array(results)},
		)
	case agent.Message_Start:
		row = object({"type", "messageStart"}, {"message", wire.encode(e.message)})
	case agent.Message_Update:
		update: string
		#partial switch step in e.event {
		case agent.Block_Start:
			update = UPDATES[step.kind][0]
		case agent.Block_Delta:
			update = UPDATES[step.kind][1]
		case agent.Block_End:
			update = UPDATES[step.kind][2]
		}
		row = object({"type", "messageUpdate"}, {"message", wire.encode(e.message)}, {"update", update})
	case agent.Message_End:
		row = object({"type", "messageEnd"}, {"message", wire.encode(e.message)})
	case agent.Tool_Execution_Start:
		row = object(
			{"type", "toolExecutionStart"},
			{"toolCallId", e.tool_call_id},
			{"toolName", e.tool_name},
			{"args", e.args},
		)
	case agent.Tool_Execution_Progress:
		return agent.Failure{"no call outlives a minute"}
	case agent.Tool_Execution_Update:
		row = object(
			{"type", "toolExecutionUpdate"},
			{"toolCallId", e.tool_call_id},
			{"toolName", e.tool_name},
			{"args", e.args},
			{"partialResult", wire.encode(e.partial_result)},
		)
	case agent.Tool_Execution_End:
		row = object(
			{"type", "toolExecutionEnd"},
			{"toolCallId", e.tool_call_id},
			{"toolName", e.tool_name},
			{"result", wire.encode(e.result)},
			{"isError", e.is_error},
		)
	}
	append(&recording.events, wire.clone(settle(row), recording.events.allocator))
	return nil
}
