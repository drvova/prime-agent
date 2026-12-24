package telemetry

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "pa:json"
import "pa:wire"

@(private)
INSTALL_ID :: "0b5f4c1e-6a59-4c6e-9d3a-2f1e8b7c9a10"

@(private = "file")
directory :: proc(t: ^testing.T) -> string {
	path, err := os.make_directory_temp("", "telemetry-*", context.temp_allocator)
	assert(err == nil)
	testing.cleanup(t, proc(data: rawptr) {
			path := (^string)(data)
			os.remove_all(path^)
			delete(path^)
			free(path)
		}, new_clone(strings.clone(path)))
	return path
}

@(private = "file")
read :: proc(path: string) -> string {
	text, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(text) : "<none>"
}

// The events whose body and mirror lines the Rust crate wrote into the recording.
@(private)
recorded_events :: proc() -> []Event {
	properties := []Property {
		{"version", "9.9.9"},
		{"quote", "a \"b\"\n"},
		{"cost", 1.0},
		{"usage_complete", true},
		{"visible_ttft_ms", nil},
		{"phase_timings", Timings{{"daemon_ready", 120}}},
	}
	events := make([]Event, 4)
	ids := [4]string {
		"0197d0a0-8f5c-4f2a-b0e3-000000000000",
		"0197d0a0-8f5c-4f2a-b0e3-000000000001",
		"0197d0a0-8f5c-4f2a-b0e3-000000000002",
		"0197d0a0-8f5c-4f2a-b0e3-000000000003",
	}
	for milliseconds, i in ([4]i64{0, 951_825_600_500, 1_790_700_705_951, 4_102_444_800_000}) {
		events[i] = {
			id   = ids[i],
			name = "startup",
			at   = time.unix(0, milliseconds * i64(time.Millisecond)),
		}
	}
	events[0].properties = wire.clone(properties)
	return events
}

@(private)
recorded_text :: proc(section: string) -> string {
	golden, _ := json.parse(#load("testdata/golden.json", string))
	return json.get(golden, section).(string)
}

@(test)
the_mirror_writes_the_rust_releases_lines_and_keeps_them_private :: proc(t: ^testing.T) {
	root := directory(t)
	context.allocator = context.temp_allocator
	path, _ := os.join_path({root, MIRROR_FILE}, context.allocator)
	// A mirror that was there already, open to others.
	testing.expect(t, os.write_entire_file(path, "", os.Permissions_Read_All + {.Write_User}) == nil)
	mirror := Mirror{path, MIRROR_MAX_BYTES}
	sink := mirror_sink(&mirror)
	testing.expect_value(t, sink.send(sink.data, INSTALL_ID, recorded_events()), Outcome.Sent)
	want := recorded_text("mirror")
	testing.expect_value(t, read(path), want)
	when ODIN_OS != .Windows {
		info, _ := os.stat(path, context.allocator)
		testing.expect_value(t, info.mode & os.Permissions_All, OWNER_ONLY)
	}

	mirror.max_bytes = i64(len(want))
	testing.expect_value(t, sink.send(sink.data, INSTALL_ID, {{name = "next"}}), Outcome.Sent)
	testing.expect_value(t, read(strings.concatenate({path, ".1"})), want)
	testing.expect_value(t, strings.count(read(path), "\n"), 1)

	mirror.path = strings.concatenate({root, "/none/", MIRROR_FILE})
	testing.expect_value(t, sink.send(sink.data, INSTALL_ID, {{name = "lost"}}), Outcome.Dropped)
}

@(test)
an_installation_keeps_its_id :: proc(t: ^testing.T) {
	root := directory(t)
	context.allocator = context.temp_allocator
	agent, _ := os.join_path({root, "deep", "agent"}, context.allocator)
	_, existed := existing_install_id(agent)
	testing.expect(t, !existed)
	testing.expect(t, !os.exists(agent))
	id, err := install_id(agent)
	testing.expect_value(t, err, nil)
	testing.expect(t, is_installation_id(id))
	again, _ := install_id(agent)
	testing.expect_value(t, again, id)
	stored, _ := existing_install_id(agent)
	testing.expect_value(t, stored, id)

	path, _ := os.join_path({agent, "telemetry.json"}, context.allocator)
	want := strings.concatenate({"{\n  \"version\": 1,\n  \"installationId\": \"", id, "\"\n}"})
	testing.expect_value(t, read(path), want)
	when ODIN_OS != .Windows {
		info, _ := os.stat(path, context.allocator)
		testing.expect_value(t, info.mode & os.Permissions_All, OWNER_ONLY)
	}
	// No candidate is left beside it.
	files, _ := os.read_all_directory_by_path(agent, context.allocator)
	testing.expect_value(t, len(files), 1)

	invalid := [?]string {
		"",
		"{",
		`{"version":1,"installationId":"garbage"}`,
		`{"version":2,"installationId":"550e8400-e29b-41d4-a716-446655440000"}`,
		`{"version":1,"installationId":"550e8400-e29b-91d4-a716-446655440000"}`,
		`{"version":1,"installationId":"550e8400-e29b-41d4-c716-446655440000"}`,
	}
	for text in invalid {
		testing.expect(t, os.write_entire_file(path, text) == nil)
		_, valid := existing_install_id(agent)
		testing.expectf(t, !valid, "%s has an id", text)
		fresh, failed := install_id(agent)
		testing.expect_value(t, failed, nil)
		kept, _ := existing_install_id(agent)
		testing.expect_value(t, kept, fresh)
	}
	upper := `{"version":1,"installationId":"550E8400-E29B-11D4-A716-446655440000"}`
	testing.expect(t, os.write_entire_file(path, upper) == nil)
	_, valid := existing_install_id(agent)
	testing.expect(t, valid)
}

@(test)
callers_at_the_same_time_answer_one_id :: proc(t: ^testing.T) {
	CALLERS :: 16
	Race :: struct {
		start:     sync.Barrier,
		directory: string,
		ids:       [CALLERS]string,
	}
	for _ in 0 ..< 32 {
		race: Race
		race.directory = directory(t)
		sync.barrier_init(&race.start, CALLERS)
		callers: [CALLERS]^thread.Thread
		for &caller, i in callers {
			caller = thread.create_and_start_with_poly_data2(&race, i, proc(race: ^Race, i: int) {
				sync.barrier_wait(&race.start)
				race.ids[i], _ = install_id(race.directory, runtime.heap_allocator())
			})
		}
		for caller in callers {
			thread.destroy(caller)
		}
		stored, _ := existing_install_id(race.directory, context.temp_allocator)
		testing.expect(t, stored != "")
		for id in race.ids {
			testing.expect_value(t, id, stored)
			delete(id, runtime.heap_allocator())
		}
	}
}
