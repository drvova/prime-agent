package agent

import "core:strings"
import "core:sync"

import "pa:wire"

// What waits to be said to the agent: `Steering` between its turns, `Follow_Up`
// once it would stop.
Queue :: enum {
	Steering,
	Follow_Up,
}

// How much of a queue one read takes.
Queue_Mode :: enum {
	One_At_A_Time,
	All,
}

// Messages queued together are read together, whatever the mode.
Batch :: []Agent_Message

Batch_Test :: Hook(proc(data: rawptr, batch: Batch) -> bool)

Message_Test :: Hook(proc(data: rawptr, message: Agent_Message) -> bool)

@(private)
Message_Queue :: struct {
	mode:    Queue_Mode,
	batches: [dynamic]Batch,
}

// Queue `messages` as one batch, at the end, but ahead of the batches there that
// `behind` matches: those it outranks.
enqueue :: proc(agent: ^Agent, queue: Queue, messages: []Agent_Message, behind := Batch_Test{}) {
	if len(messages) == 0 {
		return
	}
	batch := wire.clone(messages, agent.allocator)
	sync.guard(&agent.queue_mutex)
	batches := &agent.queues[queue].batches
	index := len(batches)
	for index > 0 && behind.call != nil && behind.call(behind.data, batches[index - 1]) {
		index -= 1
	}
	inject_at(batches, index, batch)
}

set_queue_mode :: proc(agent: ^Agent, queue: Queue, mode: Queue_Mode) {
	sync.guard(&agent.queue_mutex)
	agent.queues[queue].mode = mode
}

queue_mode :: proc(agent: ^Agent, queue: Queue) -> Queue_Mode {
	sync.guard(&agent.queue_mutex)
	return agent.queues[queue].mode
}

// The batches that wait, in order, in `context.allocator`; `wire.destroy` frees them.
queued :: proc(agent: ^Agent, queue: Queue) -> []Batch {
	sync.guard(&agent.queue_mutex)
	return wire.clone(agent.queues[queue].batches[:])
}

// The text of a batch's user messages, as a queue view shows it.
batch_preview :: proc(batch: Batch) -> string {
	texts: [dynamic]string
	defer delete(texts)
	for message in batch {
		user := message.(User_Message) or_continue
		switch content in user.content {
		case string:
			append(&texts, content)
		case []User_Part:
			for part in content {
				if text, is_text := part.(Text_Content); is_text {
					append(&texts, text.text)
				}
			}
		}
	}
	return strings.join(texts[:], " ")
}

// Take every batch out that holds a message `matches` does, from both queues,
// and answer their messages in `context.allocator`.
remove_queued :: proc(agent: ^Agent, matches: Message_Test) -> []Agent_Message {
	removed := make([dynamic]Agent_Message)
	sync.guard(&agent.queue_mutex)
	for &queue in agent.queues {
		for i := 0; i < len(queue.batches); {
			if !any_matches(queue.batches[i], matches) {
				i += 1
				continue
			}
			take_batch(agent, &queue, i, &removed)
		}
	}
	return removed[:]
}

// Whether a message that waits matches; with no test, whether any waits.
any_queued :: proc(agent: ^Agent, matches := Message_Test{}) -> bool {
	sync.guard(&agent.queue_mutex)
	for queue in agent.queues {
		for batch in queue.batches {
			if any_matches(batch, matches) {
				return true
			}
		}
	}
	return false
}

clear_queue :: proc(agent: ^Agent, queue: Queue) {
	sync.guard(&agent.queue_mutex)
	batches := &agent.queues[queue].batches
	for &batch in batches {
		wire.destroy(&batch, agent.allocator)
	}
	clear(batches)
}

// What one read of `queue` takes, in `context.allocator`.
@(private)
drain :: proc(agent: ^Agent, queue: Queue) -> []Agent_Message {
	drained := make([dynamic]Agent_Message)
	sync.guard(&agent.queue_mutex)
	waiting := &agent.queues[queue]
	for len(waiting.batches) > 0 {
		take_batch(agent, waiting, 0, &drained)
		if waiting.mode == .One_At_A_Time {
			break
		}
	}
	return drained[:]
}

@(private = "file")
any_matches :: proc(batch: Batch, matches: Message_Test) -> bool {
	for message in batch {
		if matches.call == nil || matches.call(matches.data, message) {
			return true
		}
	}
	return false
}

@(private = "file")
take_batch :: proc(
	agent: ^Agent,
	queue: ^Message_Queue,
	index: int,
	into: ^[dynamic]Agent_Message,
) {
	batch := queue.batches[index]
	ordered_remove(&queue.batches, index)
	for message in batch {
		append(into, wire.clone(message))
	}
	wire.destroy(&batch, agent.allocator)
}
