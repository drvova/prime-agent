package scope

import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

import "pa:wire"

@(private = "file")
NAME :: "PRIME_AGENT_SCOPE_TEST"

@(test)
a_session_sees_its_own_environment_and_directory :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	outside, _ := os.get_working_directory(context.allocator)
	above := os.dir(outside)
	scopes := [?]^Scope {
		create("one", above, {{NAME, "first"}, {"=C:", "x"}}, {"PATH"}),
		create("two", outside, {{NAME, "second=2"}}, {}),
	}
	values := [?]string{"first", "second=2"}
	directories := [?]string{above, outside}

	for session, i in scopes {
		enter(session)
		testing.expect_value(t, current(), session)
		value, is_set := variable(NAME)
		testing.expect(t, is_set)
		testing.expect_value(t, value, values[i])
		path, err := directory()
		testing.expect_value(t, err, nil)
		testing.expect_value(t, path, directories[i])
		_, sees_path := variable("PATH")
		testing.expect_value(t, sees_path, i == 1)

		all := variables()
		value, is_set = wire.text_of(all, NAME)
		testing.expect(t, is_set && value == values[i])
		_, sees_path = wire.text_of(all, "PATH")
		testing.expect_value(t, sees_path, i == 1)
		for later, j in all[1:] {
			testing.expect(t, all[j].name < later.name)
		}
	}
	// Out of the block, the thread is where it was.
	testing.expect(t, current() == nil)
	_, is_set := variable(NAME)
	testing.expect(t, !is_set)
}

@(test)
a_process_starts_in_the_scope_with_its_changes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	outside, _ := os.get_working_directory(context.allocator)
	session := create("one", os.dir(outside), {{NAME, "own"}, {"KEPT", "k"}}, {"PATH"})
	enter(session)

	has :: proc(process: os.Process_Desc, entry: string) -> bool {
		for own in process.env {
			if own == entry {
				return true
			}
		}
		return false
	}
	process := process_in_scope({}, {NAME, "changed"})
	testing.expect_value(t, process.working_dir, os.dir(outside))
	testing.expect(t, has(process, NAME + "=changed"))
	testing.expect(t, !has(process, NAME + "=own"))
	testing.expect(t, has(process, "KEPT=k"))
	for entry in process.env {
		testing.expect(t, !strings.has_prefix(entry, "PATH="))
	}
	named := process_in_scope({working_dir = outside})
	testing.expect_value(t, named.working_dir, outside)

	gone := create("gone", "/no/such/directory", {}, {})
	enter(gone)
	testing.expect_value(t, process_in_scope({}).working_dir, "")
}

@(test)
an_ended_lifetime_stops_its_work_and_writes_no_more :: proc(t: ^testing.T) {
	count :: proc(data: rawptr) {
		(^int)(data)^ += 1
	}
	stopped, late := 0, 0
	session := create("s1", "/", {}, {})
	defer destroy(session)
	at_end(session, {count, &stopped})
	at_end(session, {count, &stopped})
	enter(session)
	testing.expect_value(t, live_problem(), "")
	testing.expect_value(t, stopped, 0)

	end(session)
	testing.expect_value(t, stopped, 2)
	testing.expect_value(
		t,
		live_problem(),
		"session lifetime s1 has ended: its remaining threads do not write",
	)
	at_end(session, {count, &late})
	testing.expect_value(t, late, 1)
	end(session)
	testing.expect_value(t, stopped, 2)

	enter(nil)
	testing.expect_value(t, live_problem(), "")
}

@(test)
a_scope_is_a_threads_own_and_keeps_a_value_of_each_type :: proc(t: ^testing.T) {
	Seen :: struct {
		given:  ^Scope,
		before: ^Scope,
		inside: ^Scope,
	}
	session := create("s1", "/", {}, {})
	defer destroy(session)
	number, text := 7, "seven"
	set_value(session, &number)
	set_value(session, &text)
	testing.expect_value(t, value_of(session, int), &number)
	testing.expect_value(t, value_of(session, string), &text)
	testing.expect(t, value_of(session, bool) == nil)

	enter(session)
	seen := Seen {
		given = session,
	}
	worker := thread.create_and_start_with_poly_data(&seen, proc(seen: ^Seen) {
		seen.before = current()
		enter(seen.given)
		seen.inside = current()
	})
	defer thread.destroy(worker)
	thread.join(worker)
	testing.expect(t, seen.before == nil)
	testing.expect_value(t, seen.inside, session)
	testing.expect_value(t, current(), session)
}

@(test)
a_line_goes_to_the_sessions_log :: proc(t: ^testing.T) {
	lines: [dynamic]string
	defer delete(lines)
	log := Log {
		line = proc(data: rawptr, text: string) {
			append((^[dynamic]string)(data), text)
		},
		data = &lines,
	}
	session := create("s1", "/", {}, {}, log)
	defer destroy(session)
	enter(session)
	log_line("one")
	log_line("two")
	testing.expect_value(t, len(lines), 2)
	testing.expect_value(t, lines[1], "two")
}
