package agent

import "pa:abort"

// One assistant message being streamed.
@(private = "file")
Response :: struct {
	run:       ^Run,
	early:     ^Early,
	announced: bool,
	partial:   Maybe(Assistant_Message),
}

// Ask the model for one message. An abort is an answer too: what had streamed,
// with `Aborted` as its stop reason.
@(private)
stream_response :: proc(
	run: ^Run,
	early: ^Early,
) -> (
	message: Assistant_Message,
	err: Error,
) {
	response := Response {
		run   = run,
		early = early,
	}
	failed: Error
	message, failed = request(&response)
	if failed != nil {
		if _, aborted := failed.(Aborted); !aborted || !abort.is_raised(run.signal) {
			return {}, failed
		}
		message = aborted_message(run.config.model, response.partial)
	}
	if !response.announced {
		send(run, Message_Start{message}) or_return
	}
	send(run, Message_End{message}) or_return
	return message, nil
}

@(private = "file")
request :: proc(response: ^Response) -> (message: Assistant_Message, err: Error) {
	run, config := response.run, response.run.config
	refuse_if_aborted(run.signal) or_return
	messages := run.messages[:]
	if hook := config.transform_context; hook.call != nil {
		messages = settle(run.signal, hook.call(hook.data, messages, run.signal)) or_return
		refuse_if_aborted(run.signal) or_return
	}
	readable := settle(run.signal, convert_to_llm(config.convert_to_llm, messages)) or_return
	if config.stream.call == nil {
		return {}, Failure {
			"No stream function provided; the agent loop requires a model stream function (pa-ai integration supplies the default)",
		}
	}
	refuse_if_aborted(run.signal) or_return
	api_key := config.api_key
	if hook := config.get_api_key; hook.call != nil {
		key := settle(run.signal, hook.call(hook.data, config.model.provider)) or_return
		api_key = key != nil ? key : api_key
	}
	system_prompt := run.system_prompt
	if hook := config.get_system_prompt; hook.call != nil {
		system_prompt = hook.call(hook.data)
	}
	tools := make([]Tool_Definition, len(run.tools))
	for tool, i in run.tools {
		tools[i] = {tool.name, tool.description, tool.parameters}
	}

	refuse_if_aborted(run.signal) or_return
	stream, refused := config.stream.call(
		config.stream.data,
		config.model,
		{system_prompt, readable, tools},
		{
			temperature = config.temperature,
			max_tokens = config.max_tokens,
			reasoning = config.reasoning,
			session_id = config.session_id,
			transport = config.transport,
			service_tier = config.service_tier,
			api_key = api_key,
			signal = run.signal,
		},
	)
	settle(run.signal, refused) or_return
	defer stream.close(stream.data)
	for {
		refuse_if_aborted(run.signal) or_return
		event, more, failed := stream.next(stream.data)
		settle(run.signal, failed) or_return
		if !more {
			break
		}
		if final, terminal := terminal_message(event); terminal {
			message, failed = settle(run.signal, stream.result(stream.data))
			if _, aborted := failed.(Aborted); aborted {
				// The message was whole before the abort.
				return final, nil
			}
			return message, failed
		}
		show(response, event) or_return
	}
	return settle(run.signal, stream.result(stream.data))
}

// Pass on one step of the message, and to `early` where its blocks begin and end.
@(private = "file")
show :: proc(response: ^Response, event: Assistant_Message_Event) -> Error {
	run := response.run
	switch e in event {
	case nil, Stream_Done, Stream_Failed:
	case Stream_Start:
		response.partial = e.partial
		response.announced = true
		early_message_started(response.early, e.partial)
		return send(run, Message_Start{e.partial})
	case Block_Start:
		response.partial = e.partial
		send(run, Message_Update{e.partial, event}) or_return
		early_block_started(response.early)
	case Block_Delta:
		response.partial = e.partial
		return send(run, Message_Update{e.partial, event})
	case Block_End:
		response.partial = e.partial
		send(run, Message_Update{e.partial, event}) or_return
		if call, is_call := e.partial.content[e.content_index].(Tool_Call); is_call {
			early_block_ended(response.early, call, e.partial)
		}
	}
	return nil
}

@(private = "file")
convert_to_llm :: proc(hook: Convert_To_Llm, messages: []Agent_Message) -> ([]Message, Error) {
	if hook.call != nil {
		return hook.call(hook.data, messages)
	}
	readable := make([dynamic]Message, 0, len(messages))
	for message in messages {
		switch m in message {
		case nil, Custom_Message:
		case User_Message:
			append(&readable, m)
		case Assistant_Message:
			append(&readable, m)
		case Tool_Result_Message:
			append(&readable, m)
		}
	}
	return readable[:], nil
}

@(private = "file")
aborted_message :: proc(model: Model, partial: Maybe(Assistant_Message)) -> Assistant_Message {
	message := empty_message(model, .Aborted, error_text(Aborted{}))
	if streamed, started := partial.?; started {
		message.content = streamed.content
		message.api = streamed.api
		message.provider = streamed.provider
		message.model = streamed.model
		message.usage = streamed.usage
	}
	return message
}

// A message of `model` that says nothing but why it stopped.
@(private)
empty_message :: proc(model: Model, reason: Stop_Reason, error: string) -> Assistant_Message {
	content := make([]Assistant_Content, 1)
	content[0] = Text_Content{}
	return {
		content = content,
		api = model.api,
		provider = model.provider,
		model = model.id,
		stop_reason = reason,
		error_message = error,
		timestamp = now_ms(),
	}
}
