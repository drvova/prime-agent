package agent

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"

import "pa:abort"
import "pa:json"

// One tool call on its way through three stages: `begin` announces and prepares
// it, `perform` runs it, `conclude` lets the hook have its say and announces its
// result. The ways a batch runs differ only in when, and on which thread, each
// stage does: one call after another, all `perform`ed at once, or begun while
// their message still streams.
@(private)
Pipeline :: struct {
	config:   ^Loop_Config,
	signal:   ^abort.Signal,
	emit:     Event_Sink,
	agent:    Agent_Context,
	message:  Assistant_Message,
	call:     Tool_Call,
	// Nil once the call is refused: `result` then says why.
	tool:     ^Agent_Tool,
	args:     json.Value,
	result:   Agent_Tool_Result,
	is_error: bool,
	// Why the run cannot go on: its sink failed.
	err:      Error,
}

// The tool `name` calls: the one of that name before one that answers to it.
@(private)
find_tool :: proc(tools: []Agent_Tool, name: string) -> ^Agent_Tool {
	for &tool in tools {
		if tool.name == name {
			return &tool
		}
	}
	for &tool in tools {
		if tool.accepts_alias != nil && tool.accepts_alias(tool.data, name) {
			return &tool
		}
	}
	return nil
}

@(private)
runs_alone :: proc(config: ^Loop_Config, tools: []Agent_Tool, name: string) -> bool {
	tool := find_tool(tools, name)
	return(
		config.tool_execution == .Sequential ||
		tool != nil && tool.execution_mode == .Sequential \
	)
}

// Run a message's calls and answer their results in the message's order: those
// that began while it streamed settle first, the rest run as its tools allow.
// `terminate`: one of them ends the turn's work, whatever the others say.
@(private)
run_tool_calls :: proc(
	run: ^Run,
	message: Assistant_Message,
	calls: []Tool_Call,
	early: ^Early,
) -> (
	results: []Tool_Result_Message,
	terminate: bool,
	err: Error,
) {
	settled: [dynamic]Tool_Result_Message
	early_release(early) or_return
	for i in 0 ..< len(calls) {
		pipeline := early_settled(early, i, message, calls[i]) or_break
		conclude(pipeline)
		terminate ||= pipeline.result.terminate == true
		append(&settled, report(pipeline) or_return)
	}
	early_close(early)

	alone := false
	for call in calls {
		alone ||= runs_alone(run.config, run.tools, call.name)
	}
	rest := make([]Pipeline, len(calls) - len(settled))
	for &pipeline, i in rest {
		pipeline = {
			config  = run.config,
			signal  = run.signal,
			emit    = run.emit,
			agent   = snapshot(run),
			message = message,
			call    = calls[len(settled) + i],
		}
	}
	switch {
	case message.stop_reason == .Length:
		for &pipeline in rest {
			refuse_cut_off(&pipeline)
			append(&settled, report(&pipeline) or_return)
		}
	case alone:
		for &pipeline in rest {
			if abort.is_raised(run.signal) {
				break
			}
			begin(&pipeline)
			perform(&pipeline)
			conclude(&pipeline)
			terminate ||= pipeline.result.terminate == true
			append(&settled, report(&pipeline) or_return)
		}
	case:
		perform_together(rest)
		for &pipeline in rest {
			if pipeline.err != nil {
				return nil, false, pipeline.err
			}
		}
		for &pipeline in rest {
			terminate ||= pipeline.result.terminate == true
			append(&settled, report(&pipeline) or_return)
		}
	}
	return settled[:], terminate, nil
}

// Every call begins in order, then runs on a thread of its own: each result is
// announced as its call ends.
@(private = "file")
perform_together :: proc(calls: []Pipeline) {
	finish :: proc(pipeline: ^Pipeline) {
		perform(pipeline)
		conclude(pipeline)
	}
	threads := make([dynamic]^thread.Thread, 0, len(calls))
	defer for t in threads {
		thread.destroy(t)
	}
	for &pipeline in calls {
		begin(&pipeline)
		if pipeline.err != nil {
			return
		}
		if pipeline.tool != nil {
			if t := start_thread(&pipeline, finish); t != nil {
				append(&threads, t)
				continue
			}
		}
		finish(&pipeline)
	}
}

// The model's reply was cut at the output limit, which may have cut the call's
// arguments.
@(private = "file")
refuse_cut_off :: proc(pipeline: ^Pipeline) {
	announce(pipeline)
	refuse(
		pipeline,
		fmt.aprintf(
			"Tool call \"%s\" was not run: the reply was cut off at the output limit, so its arguments may be incomplete. Issue it again with complete arguments; split a long cell or write long text to a file in several calls.",
			pipeline.call.name,
		),
	)
	conclude(pipeline)
}

@(private = "file")
announce :: proc(pipeline: ^Pipeline) {
	call := pipeline.call
	pipeline.err = tell(pipeline, Tool_Execution_Start{call.id, call.name, call.arguments})
}

@(private = "file")
tell :: proc(pipeline: ^Pipeline, event: Agent_Event) -> Error {
	return pipeline.emit.call == nil ? nil : pipeline.emit.call(pipeline.emit.data, event)
}

@(private = "file")
refuse :: proc(pipeline: ^Pipeline, reason: string) {
	pipeline.tool = nil
	pipeline.result = error_result(reason, json.Object{})
	pipeline.is_error = true
}

@(private = "file")
error_result :: proc(text: string, details: json.Value) -> Agent_Tool_Result {
	result := text_result(text)
	result.details = details
	return result
}

@(private)
begin :: proc(pipeline: ^Pipeline) {
	announce(pipeline)
	if pipeline.err != nil {
		return
	}
	call := pipeline.call
	pipeline.tool = find_tool(pipeline.agent.tools, call.name)
	if pipeline.tool == nil {
		refuse(pipeline, fmt.aprintf("Tool %s not found", call.name))
		return
	}
	if err := prepare(pipeline); err != nil {
		refuse(pipeline, error_text(err))
	}
}

@(private = "file")
prepare :: proc(pipeline: ^Pipeline) -> Error {
	tool, call := pipeline.tool, pipeline.call
	arguments := call.arguments
	if tool.prepare_arguments != nil {
		arguments = tool.prepare_arguments(tool.data, arguments)
	}
	pipeline.args = validate_tool_arguments(call.name, tool.parameters, arguments) or_return
	hook := pipeline.config.before_tool_call
	if hook.call == nil {
		return nil
	}
	refuse_if_aborted(pipeline.signal) or_return
	verdict := settle(
		pipeline.signal,
		hook.call(hook.data, before_context(pipeline), pipeline.signal),
	) or_return
	if verdict.block {
		return Failure{verdict.reason.? or_else "Tool execution was blocked"}
	}
	return nil
}

@(private = "file")
before_context :: proc(pipeline: ^Pipeline) -> Before_Tool_Call_Context {
	return {pipeline.message, pipeline.call, pipeline.args, pipeline.agent}
}

// What a running call reports: its updates while it is `open`, and that it still
// runs, until `returned`.
@(private = "file")
Reporter :: struct {
	pipeline: ^Pipeline,
	started:  time.Tick,
	returned: abort.Signal,
	mutex:    sync.Mutex,
	open:     bool,
	err:      Error,
}

@(private)
perform :: proc(pipeline: ^Pipeline) {
	if pipeline.tool == nil || pipeline.err != nil {
		return
	}
	reporter := Reporter {
		pipeline = pipeline,
		started  = time.tick_now(),
		open     = true,
	}
	heartbeat := start_thread(&reporter, report_progress)
	err := refuse_if_aborted(pipeline.signal)
	if err == nil {
		tool := pipeline.tool
		pipeline.result, err = tool.execute(
			tool.data,
			pipeline.call.id,
			pipeline.args,
			pipeline.signal,
			{&reporter, report_update},
		)
	}
	abort.raise(&reporter.returned)
	if heartbeat != nil {
		thread.destroy(heartbeat)
	}
	sync.lock(&reporter.mutex)
	reporter.open = false
	if err == nil {
		err = reporter.err
	}
	sync.unlock(&reporter.mutex)
	if err != nil {
		aborted := abort.is_raised(pipeline.signal)
		details := make([]json.Member, 2)
		details[0] = {"status", aborted ? "aborted" : "error"}
		details[1] = {
			"durationMs",
			i64(time.tick_since(reporter.started) / time.Millisecond),
		}
		pipeline.is_error = true
		pipeline.result = error_result(
			aborted ? "Tool execution aborted" : error_text(err),
			json.Object(details),
		)
	}
}

@(private = "file")
report_progress :: proc(reporter: ^Reporter) {
	pipeline := reporter.pipeline
	progress := pipeline.config.tool_progress
	wait := progress.after == 0 ? time.Minute : progress.after
	for !abort.sleep(&reporter.returned, wait) {
		// The call's own result says whether the sink still works.
		_ = tell(
			pipeline,
			Tool_Execution_Progress {
				pipeline.call.id,
				pipeline.tool.name,
				time.tick_since(reporter.started),
			},
		)
		wait = progress.every == 0 ? time.Minute : progress.every
	}
}

@(private = "file")
report_update :: proc(data: rawptr, partial: Agent_Tool_Result) {
	reporter := (^Reporter)(data)
	pipeline := reporter.pipeline
	sync.guard(&reporter.mutex)
	if !reporter.open || reporter.err != nil || abort.is_raised(pipeline.signal) {
		return
	}
	reporter.err = tell(
		pipeline,
		Tool_Execution_Update {
			pipeline.call.id,
			pipeline.tool.name,
			pipeline.call.arguments,
			partial,
		},
	)
}

@(private)
conclude :: proc(pipeline: ^Pipeline) {
	if pipeline.err != nil {
		return
	}
	if pipeline.tool != nil && pipeline.config.after_tool_call.call != nil {
		if err := override(pipeline); err != nil {
			pipeline.result = error_result(error_text(err), json.Object{})
			pipeline.is_error = true
		}
	}
	pipeline.err = tell(
		pipeline,
		Tool_Execution_End {
			pipeline.call.id,
			pipeline.call.name,
			pipeline.result,
			pipeline.is_error,
		},
	)
}

@(private = "file")
override :: proc(pipeline: ^Pipeline) -> Error {
	refuse_if_aborted(pipeline.signal) or_return
	hook := pipeline.config.after_tool_call
	overrides := settle(
		pipeline.signal,
		hook.call(
			hook.data,
			{before_context(pipeline), pipeline.result, pipeline.is_error},
			pipeline.signal,
		),
	) or_return
	pipeline.result.content = overrides.content.? or_else pipeline.result.content
	pipeline.result.details = overrides.details.? or_else pipeline.result.details
	pipeline.is_error = overrides.is_error.? or_else pipeline.is_error
	if overrides.terminate != nil {
		pipeline.result.terminate = overrides.terminate
	}
	return nil
}

// A concluded call's result as the transcript's next row.
@(private)
report :: proc(pipeline: ^Pipeline) -> (result: Tool_Result_Message, err: Error) {
	if pipeline.err != nil {
		return {}, pipeline.err
	}
	result = {
		tool_call_id = pipeline.call.id,
		tool_name    = pipeline.call.name,
		content      = pipeline.result.content,
		details      = pipeline.result.details,
		is_error     = pipeline.is_error,
		timestamp    = now_ms(),
	}
	tell(pipeline, Message_Start{result}) or_return
	tell(pipeline, Message_End{result}) or_return
	return result, nil
}
