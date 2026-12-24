package providers

import "core:fmt"
import "core:slice"

import "pa:ai"
import "pa:text"

// The id a call of another model's reply is replayed under. Providers differ in what
// they take for one.
Call_Id_Rule :: proc(id: string, model: ai.Model, reply: ai.Assistant_Message) -> string

/*
The conversation as `model` can be asked with it. Replies that failed are left out, and
so are calls without a name, which strict providers refuse in every request after. A
call with no result gets one that says so, and a result without its call is dropped.

Only the model that thought a thought gets its signature: another reads it as text.
A model that sees no images reads that there was one.

What is replayed as it was still belongs to `messages`.
*/
replayable :: proc(messages: []ai.Message, model: ai.Model, call_id: Call_Id_Rule = nil) -> []ai.Message {
	replayed := make([dynamic]ai.Message, 0, len(messages))
	ids := make(map[string]string, context.temp_allocator)
	open := make([dynamic]Open_Call, context.temp_allocator)
	sees_images := slice.contains(model.input, ai.Model_Input.Image)
	for message in messages {
		switch m in message {
		case ai.User_Message:
			close_calls(&open, &replayed)
			user := m
			if blocks, is_blocks := m.content.([]ai.User_Block); is_blocks && !sees_images {
				user.content = without_images(blocks, "(image omitted: model does not support images)")
			}
			append(&replayed, user)
		case ai.Assistant_Message:
			// Its calls are renamed even if it is left out: their results come by the
			// ids they had.
			reply, is_empty := replayed_reply(m, model, call_id, &ids)
			close_calls(&open, &replayed)
			if is_empty || m.stop_reason == .Error || m.stop_reason == .Aborted {
				continue
			}
			for block in reply.content {
				if call, is_call := block.(ai.Tool_Call); is_call {
					append(&open, Open_Call{call.id, call.name, false})
				}
			}
			append(&replayed, reply)
		case ai.Tool_Result_Message:
			result := m
			result.tool_call_id = ids[m.tool_call_id] or_else m.tool_call_id
			is_expected := false
			for &call in open {
				if call.id == result.tool_call_id {
					call.is_answered, is_expected = true, true
				}
			}
			if !is_expected {
				continue
			}
			if !sees_images {
				result.content = without_images(m.content, "(tool image omitted: model does not support images)")
			}
			append(&replayed, result)
		}
	}
	close_calls(&open, &replayed)
	return replayed[:]
}

@(private = "file")
Open_Call :: struct {
	id, name:    string,
	is_answered: bool,
}

@(private = "file")
close_calls :: proc(open: ^[dynamic]Open_Call, replayed: ^[dynamic]ai.Message) {
	for call in open {
		if !call.is_answered {
			content := make([]ai.User_Block, 1)
			content[0] = ai.Text_Content {
				text = "No result provided",
			}
			result := ai.Tool_Result_Message {
				tool_call_id = call.id,
				tool_name    = call.name,
				content      = content,
				is_error     = true,
				timestamp    = u64(now_ms()),
			}
			append(replayed, result)
		}
	}
	clear(open)
}

// `is_empty` when the reply had nothing but calls without a name.
@(private = "file")
replayed_reply :: proc(
	reply: ai.Assistant_Message,
	model: ai.Model,
	call_id: Call_Id_Rule,
	ids: ^map[string]string,
) -> (
	replayed: ai.Assistant_Message,
	is_empty: bool,
) {
	is_own := reply.provider == model.provider && reply.api == model.api && reply.model == model.id
	blocks := make([dynamic]ai.Assistant_Block, 0, len(reply.content))
	has_unnamed := false
	for block in reply.content {
		switch b in block {
		case ai.Text_Content:
			append(&blocks, b)
		case ai.Thinking_Content:
			is_redacted := b.redacted.? or_else false
			switch {
			case is_own && (is_redacted || b.thinking_signature != nil):
				append(&blocks, b)
			case is_redacted || text.trim(b.thinking) == "":
			case is_own:
				append(&blocks, b)
			case:
				append(&blocks, ai.Text_Content{text = b.thinking})
			}
		case ai.Tool_Call:
			if is_unnamed(b) {
				has_unnamed = true
				continue
			}
			call := b
			if !is_own {
				call.thought_signature = nil
				if call_id != nil {
					call.id = call_id(b.id, model, reply)
				}
				if call.id != b.id {
					ids[b.id] = call.id
				}
			}
			append(&blocks, call)
		}
	}
	replayed = reply
	replayed.content = blocks[:]
	return replayed, has_unnamed && len(blocks) == 0
}

// The blocks with `placeholder` for each run of images.
@(private = "file")
without_images :: proc(blocks: []ai.User_Block, placeholder: string) -> []ai.User_Block {
	kept := make([dynamic]ai.User_Block, 0, len(blocks))
	after_placeholder := false
	for block in blocks {
		if _, is_image := block.(ai.Image_Content); is_image {
			if !after_placeholder {
				append(&kept, ai.Text_Content{text = placeholder})
			}
			after_placeholder = true
			continue
		}
		said, is_text := block.(ai.Text_Content)
		after_placeholder = is_text && said.text == placeholder
		append(&kept, block)
	}
	return kept[:]
}

// Some gateways lose the name of a call they make up from the model's own format.
@(private = "file")
is_unnamed :: proc(call: ai.Tool_Call) -> bool {
	return text.trim(call.name) == ""
}

/*
Drops the calls a finished reply has without a name. If it was to call tools and none
has one, they are all called `unknown_tool` instead: the model then reads that there is
no such tool and can try again, where the turn would else just end.

Changes `reply.content` where it is.
*/
name_calls :: proc(reply: ^ai.Assistant_Message) {
	has_named := false
	for block in reply.content {
		if call, is_call := block.(ai.Tool_Call); is_call && !is_unnamed(call) {
			has_named = true
		}
	}
	if !has_named && reply.stop_reason == .Tool_Use {
		for &block, i in reply.content {
			if call, is_call := &block.(ai.Tool_Call); is_call {
				call.name = "unknown_tool"
				if call.id == "" {
					call.id = fmt.aprintf("call_unnamed_%d_%d", reply.timestamp, i)
				}
			}
		}
		return
	}
	kept := 0
	for block in reply.content {
		if call, is_call := block.(ai.Tool_Call); is_call && is_unnamed(call) {
			continue
		}
		reply.content[kept] = block
		kept += 1
	}
	reply.content = reply.content[:kept]
}
