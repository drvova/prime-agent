package telemetry

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import "pa:json"
import "pa:wire"

// A condition that never comes true fails its test after this long.
@(private = "file")
PATIENCE :: 30 * time.Second

// Keeps every batch it is offered.
@(private)
Recorder :: struct {
	allocator: mem.Allocator,
	mutex:     sync.Mutex,
	offered:   sync.Cond,
	batches:   [dynamic][]Event,
	outcomes:  [dynamic]Outcome,
	// How many batches to refuse before it takes one.
	refusals:  int,
	// While set, a batch is held until `gate` opens.
	held:      bool,
	gate:      sync.One_Shot_Event,
}

@(private = "file")
recorder_sink :: proc(recorder: ^Recorder) -> Sink {
	recorder.allocator = context.allocator
	recorder.batches.allocator = context.allocator
	recorder.outcomes.allocator = context.allocator
	return {proc(data: rawptr, install_id: string, events: []Event) -> Outcome {
			recorder := (^Recorder)(data)
			assert(install_id == "install-1")
			sync.lock(&recorder.mutex)
			outcome := len(recorder.batches) < recorder.refusals ? Outcome.Dropped : .Sent
			append(&recorder.batches, wire.clone(events, recorder.allocator))
			append(&recorder.outcomes, outcome)
			sync.cond_broadcast(&recorder.offered)
			sync.unlock(&recorder.mutex)
			if recorder.held {
				sync.one_shot_event_wait(&recorder.gate)
			}
			return outcome
		}, recorder}
}

@(private = "file")
recorder_destroy :: proc(recorder: ^Recorder) {
	for &batch in recorder.batches {
		wire.destroy(&batch, recorder.allocator)
	}
	delete(recorder.batches)
	delete(recorder.outcomes)
}

@(private = "file")
wait_for_batches :: proc(recorder: ^Recorder, count: int) {
	sync.guard(&recorder.mutex)
	for len(recorder.batches) < count {
		sync.cond_wait(&recorder.offered, &recorder.mutex)
	}
}

// The names in the batches the recorder took, batches apart: `a b|c`.
@(private = "file")
taken :: proc(recorder: ^Recorder) -> string {
	sync.guard(&recorder.mutex)
	text := ""
	for batch, i in recorder.batches {
		if recorder.outcomes[i] == .Dropped {
			continue
		}
		text = fmt.tprintf("%s%s", text, text == "" ? "" : "|")
		for event, j in batch {
			text = fmt.tprintf("%s%s%s", text, j == 0 ? "" : " ", event.name)
		}
	}
	return text
}

// A configuration whose timer does not fire during a test.
@(private = "file")
config_for :: proc(sinks: []Sink) -> Config {
	config := DEFAULT_CONFIG
	config.install_id = "install-1"
	config.sinks = sinks
	config.flush_interval = time.Hour
	config.max_backoff = 24 * time.Hour
	return config
}

@(test)
a_full_batch_and_a_flush_send_and_the_end_sends_the_rest :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	a, b: Recorder
	defer recorder_destroy(&a)
	defer recorder_destroy(&b)
	config := config_for({recorder_sink(&a), recorder_sink(&b)})
	config.batch_size = 3
	client := create(config)
	defer destroy(client)
	for name in ([?]string{"a", "b", "c"}) {
		track(client, name, nil)
	}
	wait_for_batches(&b, 1)
	track(client, "d", nil)
	flush(client)
	testing.expect_value(t, taken(&a), "a b c|d")
	track(client, "e", nil)
	shutdown(client)
	testing.expect_value(t, taken(&a), "a b c|d|e")
	testing.expect_value(t, taken(&b), "a b c|d|e")
	testing.expect_value(t, dropped_count(client), 0)
	// An event nobody can take is freed, whatever its name.
	track(client, "", nil)
	flush(client)
	testing.expect_value(t, taken(&a), "a b c|d|e")
	testing.expect_value(t, dropped_count(client), 1)
}

@(test)
an_event_waits_no_longer_than_the_interval :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder: Recorder
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.flush_interval = 5 * time.Millisecond
	client := create(config)
	defer destroy(client)
	track(client, "a", nil)
	wait_for_batches(&recorder, 1)
	testing.expect_value(t, taken(&recorder), "a")
}

// The user never waits for telemetry: whatever a sink does, `track` returns.
// Were it to wait, the gate would never open.
@(test)
a_hanging_sink_never_holds_a_caller :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder := Recorder {
		held = true,
	}
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.batch_size = 1
	config.queue_capacity = 4
	client := create(config)
	defer destroy(client)
	track(client, "stuck", nil)
	wait_for_batches(&recorder, 1)
	for name in ([?]string{"a", "b", "c", "d", "e", "f", "g"}) {
		track(client, name, nil)
	}
	// Only the newest four found room.
	testing.expect_value(t, dropped_count(client), 3)
	sync.one_shot_event_signal(&recorder.gate)
	shutdown(client)
	testing.expect_value(t, taken(&recorder), "stuck|d|e|f|g")
}

// The sink rests after its first batch, so each flush only adds to its queue.
@(test)
a_sinks_queue_keeps_the_newest_events :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder := Recorder {
		refusals = 1,
	}
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.queue_capacity = 2
	client := create(config)
	defer destroy(client)
	for name in ([?]string{"a", "b", "c"}) {
		track(client, name, nil)
		flush(client)
	}
	testing.expect_value(t, dropped_count(client), 1)
	shutdown(client)
	testing.expect_value(t, taken(&recorder), "b c")
}

@(test)
a_refused_batch_is_sent_again_as_it_was :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	flaky := Recorder {
		refusals = 2,
	}
	healthy: Recorder
	defer recorder_destroy(&flaky)
	defer recorder_destroy(&healthy)
	config := config_for({recorder_sink(&flaky), recorder_sink(&healthy)})
	config.flush_interval = time.Millisecond
	client := create(config)
	defer destroy(client)
	track(client, "a", nil)
	wait_for_batches(&flaky, 3)
	shutdown(client)
	testing.expect_value(t, taken(&flaky), "a")
	testing.expect_value(t, taken(&healthy), "a")
	testing.expect_value(t, dropped_count(client), 0)
	first := flaky.batches[0][0]
	testing.expect(t, is_installation_id(first.id))
	for batch in flaky.batches {
		testing.expect_value(t, batch[0].id, first.id)
		testing.expect_value(t, batch[0].at, first.at)
	}
}

@(test)
an_event_refused_too_often_is_dropped :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder := Recorder {
		refusals = max(int),
	}
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.flush_interval = time.Millisecond
	config.max_attempts = 3
	client := create(config)
	defer destroy(client)
	track(client, "a", nil)
	wait_for_batches(&recorder, 3)
	shutdown(client)
	testing.expect_value(t, len(recorder.batches), 3)
	testing.expect_value(t, dropped_count(client), 1)
}

// A resting sink is left alone, by a flush and by a full batch, and the end
// offers it one batch and no more.
@(test)
a_refusing_sink_rests_and_holds_the_end_up_once :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder := Recorder {
		refusals = max(int),
	}
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.batch_size = 2
	client := create(config)
	defer destroy(client)
	track(client, "a", nil)
	flush(client)
	for name in ([?]string{"b", "c", "d", "e"}) {
		track(client, name, nil)
	}
	flush(client)
	testing.expect_value(t, len(recorder.batches), 1)
	shutdown(client)
	testing.expect_value(t, len(recorder.batches), 2)
	testing.expect_value(t, dropped_count(client), 5)
}

@(test)
a_batch_holds_no_more_than_its_bytes :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder: Recorder
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.batch_bytes = 1000
	client := create(config)
	defer destroy(client)
	padding: [600]byte
	for &c in padding {
		c = 'x'
	}
	small := string(padding[:100])
	fat := string(padding[:])
	for text, i in ([?]string{small, small, fat, fat}) {
		track(client, i < 2 ? "small" : "fat", {{"padding", text}})
	}
	flush(client)
	testing.expect_value(t, taken(&recorder), "small small|fat|fat")
}

@(test)
an_event_older_than_a_day_is_dropped :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder: Recorder
	defer recorder_destroy(&recorder)
	client := create(config_for({recorder_sink(&recorder)}))
	defer destroy(client)
	stale := wire.clone(Event{name = "stale", at = time.time_add(time.now(), -MAX_AGE)})
	sync.lock(&client.mutex)
	append(&client.inbox, stale)
	sync.unlock(&client.mutex)
	track(client, "fresh", nil)
	flush(client)
	testing.expect_value(t, taken(&recorder), "fresh")
	testing.expect_value(t, dropped_count(client), 1)
}

@(test)
nothing_tracked_while_telemetry_is_off_is_ever_sent :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder := Recorder {
		refusals = 1,
	}
	defer recorder_destroy(&recorder)
	on := true
	config := config_for({recorder_sink(&recorder)})
	config.switch_ = {proc(data: rawptr) -> bool {
			return sync.atomic_load((^bool)(data))
		}, &on}
	client := create(config)
	defer destroy(client)
	track(client, "queued", nil)
	flush(client)
	sync.atomic_store(&on, false)
	track(client, "off", nil)
	flush(client)
	sync.atomic_store(&on, true)
	track(client, "on", nil)
	flush(client)
	testing.expect_value(t, taken(&recorder), "on")
	testing.expect_value(t, dropped_count(client), 2)
}

// Base properties go under the event's own, and only what the catalog declares
// reaches a sink.
@(test)
a_sink_sees_merged_and_sanitized_properties :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, PATIENCE)
	recorder: Recorder
	defer recorder_destroy(&recorder)
	config := config_for({recorder_sink(&recorder)})
	config.base_properties = {{"version", "1.0.0"}, {"execution_mode", "print"}}
	client := create(config)
	defer destroy(client)
	track(
		client,
		"agent run completed",
		{{"secret_path", "/home/user"}, {"trigger", "spontaneous"}, {"execution_mode", "rpc"}},
	)
	track_event(client, Homebrew_Refusal{kind = "cask"})
	flush(client)
	context.allocator = context.temp_allocator
	documents := [2]string {
		`{"version":"1.0.0","execution_mode":"rpc","trigger":"unknown"}`,
		`{"version":"1.0.0","execution_mode":"print","kind":"cask"}`,
	}
	for want, i in documents {
		got := json.to_string(properties_document(recorder.batches[0][i].properties))
		testing.expect_value(t, got, want)
	}
}
