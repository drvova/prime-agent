package agent

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:sync"
import "core:thread"

import "pa:abort"
import "pa:json"
import "pa:wire"

// The model that serves the runs started while it is set, in place of the
// session's.
Model_Override :: struct {
	model:          Model,
	thinking_level: Thinking_Level,
}

Agent_State :: struct {
	system_prompt:      string,
	model:              Model,
	thinking_level:     Thinking_Level,
	tools:              []Agent_Tool,
	messages:           [dynamic]Agent_Message,
	model_override:     Maybe(Model_Override),
	// Asked, when a run would stop with nothing queued, what to go on with.
	continuation:       Get_Continuation_Messages,
	// Rewrites a message as it lands: the transcript and every listener get the
	// rewritten one. It runs under the state's lock, so it must not use the agent.
	landing:            Hook(proc(data: rawptr, message: Agent_Message) -> Agent_Message),
	// The rest is the agent's to set.
	is_streaming:       bool,
	streaming_message:  Maybe(Agent_Message),
	pending_tool_calls: [dynamic]string,
	error_message:      Maybe(string),
}

// Told of each event with its run's signal, one event and one listener at a
// time, in the order they subscribed. It may use the agent, but must not run it
// or wait for it. What it keeps of the event it must clone: an event is the
// run's memory. A listener that fails fails the run.
Agent_Listener :: Hook(
	proc(data: rawptr, event: Agent_Event, signal: ^abort.Signal) -> Error,
)

Listener_Id :: distinct u64

// `loop` is what every run of the agent is made of; the agent sets its model,
// reasoning and message sources itself. The strings in it stay the caller's and
// must outlive the agent.
Agent_Options :: struct {
	state:       Agent_State,
	loop:        Loop_Config,
	queue_modes: [Queue]Queue_Mode,
}

@(private)
Subscription :: struct {
	id:       Listener_Id,
	listener: Agent_Listener,
}

// A transcript, the queues beside it, and at most one run at a time over them.
// Every procedure may be called from any thread. Locks are taken in the order
// admission, delivery, state, then the run's and the queues'.
Agent :: struct {
	// Owns what the agent keeps between runs; shared between threads.
	allocator:     mem.Allocator,
	loop:          Loop_Config,
	// Held while a run is admitted, and by who keeps the agent idle.
	admission:     sync.Mutex,
	// Serializes the reduction of events and their delivery. Listeners run under
	// it and not under `state_mutex`, so they may read and change the state.
	delivery:      sync.Mutex,
	state_mutex:   sync.Mutex,
	state:         Agent_State,
	subscriptions: [dynamic]Subscription,
	last_listener: Listener_Id,
	run_mutex:     sync.Mutex,
	run:           ^Active_Run,
	runs_ended:    u64,
	idle:          sync.Cond,
	// The thread of the last run without a caller, joined before the next run.
	// Guarded by `admission`.
	worker:        ^thread.Thread,
	queue_mutex:   sync.Mutex,
	queues:        [Queue]Message_Queue,
}

// A run and everything it made.
@(private)
Active_Run :: struct {
	agent:         ^Agent,
	arena:         virtual.Arena,
	signal:        abort.Signal,
	// The model as the run began, which its failure is reported for.
	model:         Model,
	reasoning:     Thinking_Level,
	// The prompt was itself taken from the steering queue.
	skip_steering: bool,
	prompts:       []Agent_Message,
	resumes:       bool,
}

// An agent in `context.allocator`, which must be safe to share between threads.
agent_make :: proc(options: Agent_Options) -> ^Agent {
	agent := new(Agent)
	agent.allocator = context.allocator
	agent.loop = options.loop
	agent.state = wire.clone(options.state)
	if agent.state.model == {} {
		agent.state.model = wire.clone(UNKNOWN_MODEL)
	}
	agent.subscriptions = make([dynamic]Subscription)
	for &queue, kind in agent.queues {
		queue = {options.queue_modes[kind], make([dynamic]Batch)}
	}
	return agent
}

// Waits for a run under way; abort it first to stop it.
agent_destroy :: proc(agent: ^Agent) {
	reserve_idle(agent)
	join_worker(agent)
	release_idle(agent)
	for queue in Queue {
		clear_queue(agent, queue)
		delete(agent.queues[queue].batches)
	}
	delete(agent.subscriptions)
	wire.destroy(&agent.state, agent.allocator)
	free(agent, agent.allocator)
}

subscribe :: proc(agent: ^Agent, listener: Agent_Listener) -> Listener_Id {
	sync.guard(&agent.state_mutex)
	agent.last_listener += 1
	append(&agent.subscriptions, Subscription{agent.last_listener, listener})
	return agent.last_listener
}

// An event already on its way still reaches the listener: its data must last
// until the run under way ends.
unsubscribe :: proc(agent: ^Agent, id: Listener_Id) {
	sync.guard(&agent.state_mutex)
	for subscription, i in agent.subscriptions {
		if subscription.id == id {
			ordered_remove(&agent.subscriptions, i)
			return
		}
	}
}

// The state as it is now, in `context.allocator`; `wire.destroy` frees it.
state_of :: proc(agent: ^Agent) -> Agent_State {
	sync.guard(&agent.state_mutex)
	return wire.clone(agent.state)
}

// Replace one field of `agent.state` with a copy of `value`.
set :: proc(agent: ^Agent, field: ^$T, value: T) {
	fresh := wire.clone(value, agent.allocator)
	sync.guard(&agent.state_mutex)
	wire.destroy(field, agent.allocator)
	field^ = fresh
}

// Change the state in one step that no reader sees half of. `change` runs with
// the agent's allocator, which owns what the state holds: `wire.destroy` what it
// replaces and `wire.clone` what it puts in.
edit_state :: proc(agent: ^Agent, change: Hook(proc(data: rawptr, state: ^Agent_State))) {
	context.allocator = agent.allocator
	sync.guard(&agent.state_mutex)
	change.call(change.data, &agent.state)
	agent.state.messages.allocator = agent.allocator
}

// Forget the transcript and everything queued.
reset :: proc(agent: ^Agent) {
	{
		sync.guard(&agent.state_mutex)
		wire.destroy(&agent.state.messages, agent.allocator)
		agent.state.messages.allocator = agent.allocator
		wire.destroy(&agent.state.error_message, agent.allocator)
		forget_run(agent)
	}
	for queue in Queue {
		clear_queue(agent, queue)
	}
}

is_running :: proc(agent: ^Agent) -> bool {
	sync.guard(&agent.run_mutex)
	return agent.run != nil
}

// Ask the run under way to stop. It has once `wait_for_idle` returns.
abort_run :: proc(agent: ^Agent) {
	sync.guard(&agent.run_mutex)
	if agent.run != nil {
		abort.raise(&agent.run.signal)
	}
}

// Wait for the run under way, its listeners included.
wait_for_idle :: proc(agent: ^Agent) {
	sync.guard(&agent.run_mutex)
	ended := agent.runs_ended
	for agent.run != nil && agent.runs_ended == ended {
		sync.cond_wait(&agent.idle, &agent.run_mutex)
	}
}

// Wait until the agent is idle and keep it so: no run starts until
// `release_idle`. Queues still take messages.
reserve_idle :: proc(agent: ^Agent) {
	for {
		sync.lock(&agent.admission)
		if !is_running(agent) {
			return
		}
		sync.unlock(&agent.admission)
		wait_for_idle(agent)
	}
}

release_idle :: proc(agent: ^Agent) {
	sync.unlock(&agent.admission)
}

// What a user says: text, then images.
user_prompt :: proc(text: string, images: []Image_Content = nil) -> Agent_Message {
	parts := make([]User_Part, 1 + len(images))
	parts[0] = Text_Content {
		text = text,
	}
	for image, i in images {
		parts[i + 1] = image
	}
	return User_Message{content = parts, timestamp = now_ms()}
}

@(private = "file")
BUSY :: "Agent is already processing a prompt. Use steer() or followUp() to queue messages, or wait for completion."

// Run the agent on `messages` and wait for the run. An error an agent's
// procedure answers belongs to the caller, in `context.allocator`.
prompt :: proc(agent: ^Agent, messages: []Agent_Message) -> Error {
	if is_running(agent) {
		return wire.clone((Error)(Failure{BUSY}))
	}
	return run_and_wait(agent, {prompts = messages})
}

// Start the agent on `messages` and return once its run is under way. How the run
// ends is told to the listeners.
prompt_until_accepted :: proc(agent: ^Agent, messages: []Agent_Message) -> Error {
	if is_running(agent) {
		return wire.clone((Error)(Failure{BUSY}))
	}
	sync.guard(&agent.admission)
	run, refused := admit(agent, {prompts = messages})
	if refused != nil {
		return refused
	}
	caller := context.allocator
	context.allocator = agent.allocator
	agent.worker = start_thread(run, proc(run: ^Active_Run) {
		_ = carry_out(run)
		release(run)
	})
	if agent.worker == nil {
		release(run)
		return wire.clone((Error)(Failure{"Could not start a thread for the run"}), caller)
	}
	return nil
}

// Called with `admission` held, while no run is under way.
@(private = "file")
join_worker :: proc(agent: ^Agent) {
	if agent.worker != nil {
		thread.destroy(agent.worker)
		agent.worker = nil
	}
}

// Go on from the transcript as it is, or from what is queued when that ends with
// the agent's own words. A `Continue_Error` says why nothing ran.
resume :: proc(agent: ^Agent) -> Error {
	refuse :: proc(code: Continue_Refusal, message: string) -> Error {
		return wire.clone((Error)(Continue_Error{code, message}))
	}
	if is_running(agent) {
		return refuse(
			.Busy,
			"Agent is already processing. Wait for completion before continuing.",
		)
	}
	ends_with := transcript_end(agent)
	if ends_with != .Request {
		for queue in Queue {
			// Taken by one run or by none: a drain is a removal.
			messages := drain(agent, queue)
			defer wire.destroy(&messages)
			if len(messages) > 0 {
				return run_and_wait(
					agent,
					{prompts = messages, skip_steering = queue == .Steering},
				)
			}
		}
	}
	switch ends_with {
	case .Nothing:
		return refuse(.Nothing_To_Continue, "No messages to continue from")
	case .Answer:
		return refuse(.Nothing_To_Continue, "Cannot continue from message role: assistant")
	case .Custom, .Request:
	}
	return run_and_wait(agent, {resumes = true})
}

@(private = "file")
Transcript_End :: enum {
	Nothing,
	Answer,
	Custom,
	Request,
}

@(private = "file")
transcript_end :: proc(agent: ^Agent) -> Transcript_End {
	sync.guard(&agent.state_mutex)
	messages := agent.state.messages
	if len(messages) == 0 {
		return .Nothing
	}
	switch role_of(messages[len(messages) - 1]) {
	case "assistant":
		return .Answer
	case "custom":
		return .Custom
	}
	return .Request
}

// What a run is asked for: the fields of an `Active_Run` its starter sets.
@(private = "file")
Request :: struct {
	prompts:       []Agent_Message,
	skip_steering: bool,
	resumes:       bool,
}

@(private = "file")
run_and_wait :: proc(agent: ^Agent, request: Request) -> Error {
	sync.lock(&agent.admission)
	run, refused := admit(agent, request)
	sync.unlock(&agent.admission)
	if refused != nil {
		return refused
	}
	err := wire.clone(carry_out(run))
	release(run)
	return err
}

// Make `request` the agent's run, or refuse while there is one. Called with
// `admission` held.
@(private = "file")
admit :: proc(agent: ^Agent, request: Request) -> (run: ^Active_Run, err: Error) {
	if is_running(agent) {
		return nil, wire.clone((Error)(Failure{"Agent is already processing."}))
	}
	join_worker(agent)
	run = new(Active_Run, agent.allocator)
	if virtual.arena_init_growing(&run.arena) != nil {
		free(run, agent.allocator)
		return nil, wire.clone((Error)(Failure{"Out of memory for a run"}))
	}
	context.allocator = virtual.arena_allocator(&run.arena)
	run.agent = agent
	run.prompts = wire.clone(request.prompts)
	run.skip_steering = request.skip_steering
	run.resumes = request.resumes
	{
		sync.guard(&agent.state_mutex)
		serving := Model_Override{agent.state.model, agent.state.thinking_level}
		serving = agent.state.model_override.? or_else serving
		run.model = wire.clone(serving.model)
		run.reasoning = serving.thinking_level
		agent.state.is_streaming = true
		agent.state.streaming_message = nil
		wire.destroy(&agent.state.error_message, agent.allocator)
	}
	sync.guard(&agent.run_mutex)
	agent.run = run
	return run, nil
}

@(private = "file")
carry_out :: proc(run: ^Active_Run) -> Error {
	agent := run.agent
	context.allocator = virtual.arena_allocator(&run.arena)
	config := agent.loop
	config.model = run.model
	config.reasoning = run.reasoning
	config.get_steering_messages = {run, read_steering}
	config.get_follow_up_messages = {run, read_follow_ups}
	agent_context: Agent_Context
	{
		sync.guard(&agent.state_mutex)
		config.get_continuation_messages = agent.state.continuation
		agent_context = {
			wire.clone(agent.state.system_prompt),
			wire.clone(agent.state.messages[:]),
			wire.clone(agent.state.tools),
		}
	}
	sink := Event_Sink{run, deliver}
	err: Error
	if run.resumes {
		_, err = continue_agent_loop(agent_context, &config, sink, &run.signal)
	} else {
		_, err = run_agent_loop(run.prompts, agent_context, &config, sink, &run.signal)
	}
	if err != nil {
		report_failure(run, err)
	}
	return err
}

@(private = "file")
read_steering :: proc(data: rawptr) -> ([]Agent_Message, Error) {
	run := (^Active_Run)(data)
	if run.skip_steering {
		run.skip_steering = false
		return nil, nil
	}
	return drain(run.agent, .Steering), nil
}

@(private = "file")
read_follow_ups :: proc(data: rawptr) -> ([]Agent_Message, Error) {
	return drain((^Active_Run)(data).agent, .Follow_Up), nil
}

// The run is over: the agent lets go of its memory, frees it, and is idle.
@(private = "file")
release :: proc(run: ^Active_Run) {
	agent := run.agent
	{
		sync.guard(&agent.state_mutex)
		forget_run(agent)
	}
	sync.guard(&agent.run_mutex)
	virtual.arena_destroy(&run.arena)
	free(run, agent.allocator)
	agent.run = nil
	agent.runs_ended += 1
	sync.cond_broadcast(&agent.idle)
}

// Drops what the state borrows from a run.
@(private = "file")
forget_run :: proc(agent: ^Agent) {
	agent.state.is_streaming = false
	agent.state.streaming_message = nil
	delete(agent.state.pending_tool_calls)
	agent.state.pending_tool_calls = {}
	agent.state.pending_tool_calls.allocator = agent.allocator
}

// Reduce one event into the state, then tell the listeners.
@(private = "file")
deliver :: proc(data: rawptr, event: Agent_Event) -> Error {
	run := (^Active_Run)(data)
	agent := run.agent
	event := event
	sync.guard(&agent.delivery)
	subscriptions: []Subscription
	{
		sync.guard(&agent.state_mutex)
		reduce(agent, &event)
		subscriptions = slice.clone(agent.subscriptions[:])
	}
	for subscription in subscriptions {
		listener := subscription.listener
		listener.call(listener.data, event, &run.signal) or_return
	}
	return nil
}

@(private = "file")
reduce :: proc(agent: ^Agent, event: ^Agent_Event) {
	state := &agent.state
	switch &e in event {
	case nil, Agent_Start, Turn_Start, Tool_Execution_Progress, Tool_Execution_Update:
	case Agent_End:
		state.streaming_message = nil
	case Turn_End:
		if e.message.error_message != nil {
			wire.destroy(&state.error_message, agent.allocator)
			state.error_message = wire.clone(e.message.error_message, agent.allocator)
		}
	case Message_Start:
		state.streaming_message = e.message
	case Message_Update:
		state.streaming_message = e.message
	case Message_End:
		if state.landing.call != nil {
			e.message = state.landing.call(state.landing.data, e.message)
		}
		state.streaming_message = nil
		append(&state.messages, wire.clone(e.message, agent.allocator))
	case Tool_Execution_Start:
		append(&state.pending_tool_calls, e.tool_call_id)
	case Tool_Execution_End:
		for id, i in state.pending_tool_calls {
			if id == e.tool_call_id {
				ordered_remove(&state.pending_tool_calls, i)
				break
			}
		}
	}
}

// A run that failed still ends as one: its reason is the agent's last message. A
// listener that fails here as well has nothing left to fail.
@(private = "file")
report_failure :: proc(run: ^Active_Run, err: Error) {
	agent := run.agent
	aborted := abort.is_raised(&run.signal)
	message := empty_message(run.model, aborted ? .Aborted : .Error, error_text(err))
	if !aborted {
		reason := make([]json.Member, 1)
		reason[0] = {"message", error_text(err)}
		source := make([]json.Member, 1)
		source[0] = {"source", "run_with_lifecycle"}
		diagnostics := make([]Diagnostic, 1)
		diagnostics[0] = {
			kind      = "agent_lifecycle_failure",
			timestamp = now_ms(),
			error     = json.Object(reason),
			details   = json.Object(source),
		}
		message.diagnostics = diagnostics
	}
	set(agent, &agent.state.error_message, error_text(err))
	messages := make([]Agent_Message, 1)
	messages[0] = message
	_ = deliver(run, Message_Start{message})
	_ = deliver(run, Message_End{message})
	_ = deliver(run, Agent_End{messages})
}
