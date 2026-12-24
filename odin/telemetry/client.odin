package telemetry

import "base:intrinsics"
import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"
import "pa:json"
import "pa:wire"

// An event older than this is not sent any more.
MAX_AGE :: 24 * time.Hour

Outcome :: enum {
	// The sink did not take the batch. The client keeps it for another try.
	Dropped,
	Sent,
}

// Where batches go. `send` is called by the client's worker, one batch at a
// time. It bounds its own time, because `flush` and `shutdown` wait for it, and
// what it allocates in `context.allocator` is freed after it returns.
Sink :: struct {
	send: proc(data: rawptr, install_id: string, events: []Event) -> Outcome,
	data: rawptr,
}

// Whether telemetry is on, asked by the worker whenever it has events in hand;
// it may read a file. While it answers false, everything in hand is dropped, so
// that turning telemetry on again sends nothing from the time it was off.
Switch :: struct {
	is_on: proc(data: rawptr) -> bool,
	data:  rawptr,
}

Config :: struct {
	// The pseudonym this installation reports as (`install_id`).
	install_id:      string,
	// Carried by every event, under its own properties.
	base_properties: []Property,
	// Each receives every event.
	sinks:           []Sink,
	// Without one, telemetry is on.
	switch_:         Switch,
	// A sink is sent to once this many events wait for it, or once one has
	// waited for `flush_interval`.
	batch_size:      int,
	flush_interval:  time.Duration,
	// The most events that wait for one sink. The oldest go first.
	queue_capacity:  int,
	// The most JSON in one batch, except that one event always fits.
	batch_bytes:     int,
	// How often a batch is tried before its events are dropped. After try `n`
	// the sink rests for `flush_interval * 2^n`, at most `max_backoff`.
	max_attempts:    int,
	max_backoff:     time.Duration,
}

DEFAULT_CONFIG :: Config {
	batch_size     = 20,
	flush_interval = 10 * time.Second,
	queue_capacity = 256,
	batch_bytes    = 30_000,
	max_attempts   = 5,
	max_backoff    = time.Minute,
}

/*
Delivers events from a thread of its own, so that `track` never waits for a
sink. Telemetry must not fail its caller: what cannot be delivered is dropped
and counted.
*/
Client :: struct {
	config:       Config,
	allocator:    mem.Allocator,
	worker:       ^thread.Thread,
	dropped:      u64,
	// Held only to move events and to read or set the fields below, never while
	// a sink works.
	mutex:        sync.Mutex,
	changed:      sync.Cond,
	settled:      sync.Cond,
	state:        State,
	inbox:        [dynamic]Event,
	flushes:      int,
	flushes_done: int,
	// The worker's own.
	channels:     []Channel,
}

@(private = "file")
State :: enum {
	Running,
	Stopping,
	Stopped,
}

// What waits for one sink, oldest first. Each sink has a queue of its own, so a
// batch that one refused never goes twice to another.
@(private = "file")
Channel :: struct {
	sink:    Sink,
	queue:   [dynamic]Entry,
	// When the queue is to be sent even if it holds less than a batch.
	due:     time.Tick,
	// A batch was refused: nothing is sent before `due`, a full batch included.
	resting: bool,
}

@(private = "file")
Entry :: struct {
	event:    Event,
	bytes:    int,
	attempts: int,
}

// Starts a client. It copies `config`, but what the sinks and the switch point
// to must outlive it. `allocator` must be safe to use from any thread. Without
// a thread to work on, the client counts every event as dropped.
create :: proc(config: Config, allocator := context.allocator) -> ^Client {
	client := new(Client, allocator)
	client.allocator = allocator
	client.config = wire.clone(config, allocator)
	client.inbox.allocator = allocator
	client.channels = make([]Channel, len(config.sinks), allocator)
	for &channel, i in client.channels {
		channel.sink = config.sinks[i]
		channel.queue.allocator = allocator
	}
	client.worker = thread.create_and_start_with_poly_data(client, work, context)
	if client.worker == nil {
		client.state = .Stopped
	}
	return client
}

// Shuts the client down and frees it.
destroy :: proc(client: ^Client) {
	shutdown(client)
	if client.worker != nil {
		thread.destroy(client.worker)
	}
	for &channel in client.channels {
		delete(channel.queue)
	}
	delete(client.channels, client.allocator)
	delete(client.inbox)
	wire.destroy(&client.config, client.allocator)
	free(client, client.allocator)
}

// Hands an event over and returns; no sink, disk or network is waited for. The
// event keeps copies of `name` and `properties`.
track :: proc(client: ^Client, name: string, properties: []Property) {
	event := wire.clone(
		Event{name = name, at = time.now(), properties = properties},
		client.allocator,
	)
	refused: Maybe(Event) = event
	sync.lock(&client.mutex)
	if client.state == .Running {
		refused = nil
		if len(client.inbox) >= client.config.queue_capacity {
			refused = client.inbox[0]
			ordered_remove(&client.inbox, 0)
		}
		append(&client.inbox, event)
		sync.cond_signal(&client.changed)
	}
	sync.unlock(&client.mutex)
	if gone, any := refused.?; any {
		drop(client, &gone)
	}
}

// `track` for an event with a type of its own (`lifecycle.odin`).
track_event :: proc(client: ^Client, event: $T) where intrinsics.type_is_struct(T) {
	name, properties := fields_of(event, client.allocator)
	defer delete(properties)
	track(client, name, properties[:])
}

// Waits until what was tracked so far was sent once to every sink that is not
// resting after a refusal. It takes as long as the sinks do: never call it
// where the user waits for a frame.
flush :: proc(client: ^Client) {
	sync.guard(&client.mutex)
	client.flushes += 1
	mine := client.flushes
	sync.cond_signal(&client.changed)
	for client.flushes_done < mine && client.state != .Stopped {
		sync.cond_wait(&client.settled, &client.mutex)
	}
}

// Sends what waits, once and without resting, and stops the worker. A sink that
// refuses a batch is offered no more, so each can hold this up for one send.
// Events tracked from here on are dropped.
shutdown :: proc(client: ^Client) {
	sync.guard(&client.mutex)
	if client.state == .Running {
		client.state = .Stopping
		sync.cond_signal(&client.changed)
	}
	for client.state != .Stopped {
		sync.cond_wait(&client.settled, &client.mutex)
	}
}

// How many events were dropped: no room, too old, refused too often, tracked
// while telemetry was off or after the end. One counts for each sink it missed.
dropped_count :: proc(client: ^Client) -> u64 {
	return sync.atomic_load(&client.dropped)
}

@(private = "file")
drop :: proc(client: ^Client, event: ^Event) {
	wire.destroy(event, client.allocator)
	sync.atomic_add(&client.dropped, 1)
}

@(private = "file")
drop_entries :: proc(client: ^Client, channel: ^Channel, count: int) {
	for &entry in channel.queue[:count] {
		drop(client, &entry.event)
	}
	remove_range(&channel.queue, 0, count)
}

@(private = "file")
Pass :: enum {
	// Channels whose time has come.
	Due,
	// Every channel that is not resting.
	Flush,
	// Every channel; what a sink refuses is dropped.
	Final,
}

@(private = "file")
work :: proc(client: ^Client) {
	// The ids are random UUIDs, which need the system's generator.
	context.random_generator = crypto.random_generator()
	arrived := make([dynamic]Event, client.allocator)
	for running := true; running; {
		pass, flushes := wait_for_work(client, &arrived)
		running = pass != .Final
		is_on := client.config.switch_.is_on
		if is_on == nil || is_on(client.config.switch_.data) {
			for event in arrived {
				admit(client, event)
			}
			for &channel in client.channels {
				deliver(client, &channel, pass)
			}
			for &event in arrived {
				wire.destroy(&event, client.allocator)
			}
		} else {
			for &event in arrived {
				drop(client, &event)
			}
			for &channel in client.channels {
				drop_entries(client, &channel, len(channel.queue))
			}
		}
		clear(&arrived)
		free_all(context.temp_allocator)

		sync.lock(&client.mutex)
		client.flushes_done = flushes
		if !running {
			client.state = .Stopped
		}
		sync.cond_broadcast(&client.settled)
		sync.unlock(&client.mutex)
	}
	delete(arrived)
	// A thread that starts with a given context keeps its temp allocator until told.
	runtime.default_temp_allocator_destroy(
		(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
	)
}

// Waits for an event, a flush, the end, or a channel's time, and moves the
// events that came into `arrived`, which is empty.
@(private = "file")
wait_for_work :: proc(client: ^Client, arrived: ^[dynamic]Event) -> (pass: Pass, flushes: int) {
	next: Maybe(time.Tick)
	for channel in client.channels {
		if len(channel.queue) == 0 {
			continue
		}
		if at, waiting := next.?; !waiting || time.tick_diff(channel.due, at) > 0 {
			next = channel.due
		}
	}
	sync.guard(&client.mutex)
	for client.state == .Running &&
	    client.flushes == client.flushes_done &&
	    len(client.inbox) == 0 {
		at, waiting := next.?
		if !waiting {
			sync.cond_wait(&client.changed, &client.mutex)
			continue
		}
		left := time.tick_diff(time.tick_now(), at)
		if left <= 0 {
			break
		}
		sync.cond_wait_with_timeout(&client.changed, &client.mutex, left)
	}
	client.inbox, arrived^ = arrived^, client.inbox
	switch {
	case client.state != .Running:
		pass = .Final
	case client.flushes > client.flushes_done:
		pass = .Flush
	}
	return pass, client.flushes
}

// Gives the event its id and its final properties, and every channel a copy.
@(private = "file")
admit :: proc(client: ^Client, tracked: Event) {
	config := &client.config
	merged := make([dynamic]Property, context.temp_allocator)
	for properties in ([?][]Property{config.base_properties, tracked.properties}) {
		for property in properties {
			set(&merged, property)
		}
	}
	event := tracked
	event.id = uuid.to_string(uuid.generate_v4(), context.temp_allocator)
	event.properties = sanitize(tracked.name, merged[:], context.temp_allocator)
	bytes: int
	{
		context.allocator = context.temp_allocator
		bytes = len(json.to_string(event_document(event)))
	}
	for &channel in client.channels {
		if len(channel.queue) >= config.queue_capacity {
			drop_entries(client, &channel, 1)
		}
		if len(channel.queue) == 0 {
			channel.due = time.tick_add(time.tick_now(), config.flush_interval)
			channel.resting = false
		}
		append(&channel.queue, Entry{event = wire.clone(event, client.allocator), bytes = bytes})
	}
}

@(private = "file")
deliver :: proc(client: ^Client, channel: ^Channel, pass: Pass) {
	config := &client.config
	due := time.tick_diff(channel.due, time.tick_now()) >= 0
	switch pass {
	case .Due:
		full := len(channel.queue) >= config.batch_size
		if !due && (channel.resting || !full) {
			return
		}
	case .Flush:
		if !due && channel.resting {
			return
		}
	case .Final:
	}
	for {
		stale := 0
		for stale < len(channel.queue) && time.since(channel.queue[stale].event.at) >= MAX_AGE {
			stale += 1
		}
		drop_entries(client, channel, stale)
		if len(channel.queue) == 0 {
			return
		}
		batch := make([dynamic]Event, context.temp_allocator)
		bytes := 0
		for entry in channel.queue[:min(len(channel.queue), config.batch_size)] {
			bytes += entry.bytes
			if len(batch) > 0 && bytes > config.batch_bytes {
				break
			}
			append(&batch, entry.event)
		}
		if send(channel.sink, config.install_id, batch[:]) == .Sent {
			for &entry in channel.queue[:len(batch)] {
				wire.destroy(&entry.event, client.allocator)
			}
			remove_range(&channel.queue, 0, len(batch))
			continue
		}
		if pass == .Final {
			drop_entries(client, channel, len(channel.queue))
			return
		}
		attempts, spent := 0, 0
		for &entry in channel.queue[:len(batch)] {
			entry.attempts += 1
			attempts = max(attempts, entry.attempts)
			// The oldest have been tried most, so these come first.
			spent += int(entry.attempts >= config.max_attempts)
		}
		drop_entries(client, channel, spent)
		channel.resting = true
		channel.due = time.tick_add(
			time.tick_now(),
			min(config.flush_interval << uint(min(attempts, 16)), config.max_backoff),
		)
		return
	}
}

@(private = "file")
send :: proc(sink: Sink, install_id: string, events: []Event) -> Outcome {
	context.allocator = context.temp_allocator
	return sink.send(sink.data, install_id, events)
}
