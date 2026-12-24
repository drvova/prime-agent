package daemon

import "core:strings"

import "pa:json"
import "pa:wire"

/*
Restores the message events a daemon sends as deltas: while an assistant message
grows, an event may hold `messageDelta`, what changed since the event before, in
place of `message`.

	content  `{index, part}` puts a part, `{index, field, from, append}` adds to a
	         part's text that is `from` bytes long
	set      members of the message

Each session's last message is kept, in the allocator of the first `decode`, until
the message ends.
*/
Delta_Decoder :: struct {
	messages: map[string]json.Value,
}

Delta_Outcome :: enum {
	// It held no delta.
	Passed,
	Restored,
	// The delta does not follow what was seen: the client reads the session anew.
	Out_Of_Step,
}

// The envelope with its message whole. What it adds is in `context.temp_allocator`.
decode_delta :: proc(
	decoder: ^Delta_Decoder,
	envelope: json.Value,
) -> (
	whole: json.Value,
	outcome: Delta_Outcome,
) {
	event := json.get(envelope, "event")
	_, is_object := event.(json.Object)
	kind, _ := json.get(envelope, "type").(string)
	id, has_id := json.get(envelope, "activeSessionId").(string)
	if !is_object || !has_id || kind != "session_event" {
		return envelope, .Passed
	}
	if decoder.messages == nil {
		decoder.messages = make(map[string]json.Value)
	}
	if delta, is_delta := json.get(event, "messageDelta"); is_delta {
		context.allocator = context.temp_allocator
		event = json.without(event, "messageDelta")
		message, follows := apply_delta(decoder.messages[id], delta)
		if !follows {
			forget(decoder, id)
			return json.with(envelope, "event", event), .Out_Of_Step
		}
		keep(decoder, id, message)
		return json.with(envelope, "event", json.with(event, "message", message)), .Restored
	}
	message := json.get(event, "message")
	if role, _ := json.get(message, "role").(string); role != "assistant" {
		return envelope, .Passed
	}
	switch stage, _ := json.get(event, "type").(string); stage {
	case "message_start", "message_update":
		keep(decoder, id, message)
	case "message_end":
		forget(decoder, id)
	}
	return envelope, .Passed
}

destroy_delta_decoder :: proc(decoder: ^Delta_Decoder) {
	for id in decoder.messages {
		forget(decoder, id)
	}
	delete(decoder.messages)
	decoder^ = {}
}

@(private = "file")
keep :: proc(decoder: ^Delta_Decoder, id: string, message: json.Value) {
	allocator := decoder.messages.allocator
	kept := wire.clone(message, allocator)
	if old, known := &decoder.messages[id]; known {
		wire.destroy(old, allocator)
		old^ = kept
	} else {
		decoder.messages[strings.clone(id, allocator)] = kept
	}
}

@(private = "file")
forget :: proc(decoder: ^Delta_Decoder, id: string) {
	allocator := decoder.messages.allocator
	key, message := delete_key(&decoder.messages, id)
	delete(key, allocator)
	wire.destroy(&message, allocator)
}

@(private = "file")
apply_delta :: proc(base, delta: json.Value) -> (message: json.Value, ok: bool) {
	if _, is_object := base.(json.Object); !is_object {
		return nil, false
	}
	message = base
	if changes, given := json.get(delta, "content"); given {
		old := json.get(message, "content").(json.Array) or_return
		parts := make([dynamic]json.Value, 0, len(old) + 1)
		append(&parts, ..([]json.Value)(old))
		for change in changes.(json.Array) or_return {
			index: uint
			wire.decode(json.get(change, "index") or_return, &index) or_return
			if part, is_part := json.get(change, "part"); is_part {
				(index <= len(parts)) or_return
				if index == len(parts) {
					append(&parts, part)
				} else {
					parts[index] = part
				}
				continue
			}
			from: uint
			field := json.get(change, "field").(string) or_return
			wire.decode(json.get(change, "from") or_return, &from) or_return
			added := json.get(change, "append").(string) or_return
			(index < len(parts)) or_return
			text := json.get(parts[index], field).(string) or_return
			(len(text) == int(from)) or_return
			longer := strings.concatenate({text, added})
			parts[index] = json.with(parts[index], field, longer)
		}
		message = json.with(message, "content", json.Array(parts[:]))
	}
	if members, given := json.get(delta, "set"); given {
		for member in members.(json.Object) or_return {
			message = json.with(message, member.key, member.value)
		}
	}
	return message, true
}
