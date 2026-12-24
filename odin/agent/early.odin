package agent

import "core:sync"
import "core:thread"

import "pa:abort"

/*
The calls of one message that start before it ends.

A call starts once the block after its own does: a reply cut at the output limit
cuts only its last block, so a block with another after it is whole. Only calls
that lead the message start so, and only of tools that run one at a time, one
after another on a lane of their own, so the batch runs in the order it would
have run in after the message.

What is early is `begin` and `perform`. Their events are held until the message
ends and are sent then, and `conclude` waits for that too, so its hook reads the
whole message and listeners see the order they always do. A message that fails
stops the calls it started and drops their results.
*/
@(private)
Early :: struct {
	run:           ^Run,
	// Whether the next call may still start early.
	open:          bool,
	agent:         Agent_Context,
	// The last call whose block ended, until the next block starts.
	pending:       Maybe(Early_Call),
	// Stops the lane's calls: when the run aborts, or the message is done with them.
	stop:          abort.Signal,
	run_aborted:   abort.Listener,
	lane:          ^thread.Thread,
	// Guards what the lane and the run's thread share, below.
	mutex:         sync.Mutex,
	cond:          sync.Cond,
	calls:         [dynamic]^Early_Call,
	ran:           int,
	sealed:        bool,
	// Guards the events the lane sent, until they are `released`.
	holding:       sync.Mutex,
	held:          [dynamic]Agent_Event,
	released:      bool,
}

@(private)
Early_Call :: struct {
	using pipeline: Pipeline,
	// Stopped before its turn came: it never began.
	dropped:        bool,
}

@(private)
early_make :: proc(run: ^Run) -> ^Early {
	early := new(Early)
	early.run = run
	early.open = run.config.tool_start == .At_Block_End
	early.calls = make([dynamic]^Early_Call)
	early.held = make([dynamic]Agent_Event)
	early.run_aborted.notify = proc(listener: ^abort.Listener) {
		abort.raise(&container_of(listener, Early, "run_aborted").stop)
	}
	return early
}

@(private)
early_message_started :: proc(early: ^Early, partial: Assistant_Message) {
	if !early.open {
		return
	}
	run := early.run
	messages := make([]Agent_Message, len(run.messages) + 1)
	copy(messages, run.messages[:])
	messages[len(run.messages)] = partial
	early.agent = {run.system_prompt, messages, run.tools}
}

@(private)
early_block_ended :: proc(early: ^Early, call: Tool_Call, partial: Assistant_Message) {
	early_block_started(early)
	if !early.open {
		return
	}
	early.pending = Early_Call {
		pipeline = {
			config = early.run.config,
			signal = &early.stop,
			emit = {early, hold},
			agent = early.agent,
			message = partial,
			call = call,
		},
	}
}

// The call whose block ended last is whole: it starts, if it may.
@(private)
early_block_started :: proc(early: ^Early) {
	pending := early.pending.? or_else {}
	if early.pending == nil {
		return
	}
	early.pending = nil
	config := early.run.config
	if pending.call.id == "" || !runs_alone(config, early.run.tools, pending.call.name) {
		early.open = false
		return
	}
	if early.lane == nil {
		early.lane = start_thread(early, run_lane)
		if early.lane == nil {
			early.open = false
			return
		}
		abort.listen(early.run.signal, &early.run_aborted)
	}
	if hook := config.tool_started_early; hook.call != nil {
		hook.call(hook.data)
	}
	sync.guard(&early.mutex)
	append(&early.calls, new_clone(pending))
	sync.cond_broadcast(&early.cond)
}

@(private = "file")
run_lane :: proc(early: ^Early) {
	for index := 0; ; index += 1 {
		call: ^Early_Call
		{
			sync.guard(&early.mutex)
			for index == len(early.calls) {
				if early.sealed {
					return
				}
				sync.cond_wait(&early.cond, &early.mutex)
			}
			call = early.calls[index]
		}
		if abort.is_raised(&early.stop) {
			call.dropped = true
		} else {
			begin(call)
			perform(call)
		}
		sync.guard(&early.mutex)
		early.ran += 1
		sync.cond_broadcast(&early.cond)
	}
}

@(private = "file")
hold :: proc(data: rawptr, event: Agent_Event) -> Error {
	early := (^Early)(data)
	sync.guard(&early.holding)
	if early.released {
		return send(early.run, event)
	}
	append(&early.held, event)
	return nil
}

// The message ended well: send what its early calls held, and from now on what
// they send.
@(private)
early_release :: proc(early: ^Early) -> Error {
	sync.guard(&early.holding)
	early.released = true
	for event in early.held {
		send(early.run, event) or_return
	}
	return nil
}

// The message's `index`th call, once it ran, ready to conclude with the whole
// message. False when it did not start early, and then none after it did.
@(private)
early_settled :: proc(
	early: ^Early,
	index: int,
	message: Assistant_Message,
	call: Tool_Call,
) -> (
	pipeline: ^Pipeline,
	ok: bool,
) {
	started: ^Early_Call
	{
		sync.guard(&early.mutex)
		if index >= len(early.calls) || early.calls[index].call.id != call.id {
			return nil, false
		}
		started = early.calls[index]
		for early.ran <= index {
			sync.cond_wait(&early.cond, &early.mutex)
		}
	}
	started.agent = snapshot(early.run)
	started.message = message
	return started, !started.dropped
}

// Stop what still runs early and wait for it. Safe to call again.
@(private)
early_close :: proc(early: ^Early) {
	early.open = false
	if early.lane == nil {
		return
	}
	abort.raise(&early.stop)
	{
		sync.guard(&early.mutex)
		early.sealed = true
		sync.cond_broadcast(&early.cond)
	}
	thread.destroy(early.lane)
	early.lane = nil
	abort.unlisten(early.run.signal, &early.run_aborted)
}
