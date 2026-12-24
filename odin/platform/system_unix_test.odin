#+build linux, darwin, freebsd, openbsd, netbsd
package platform

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Runs `body` in a process of its own, for what is a whole process's, and tells how
// that ended. What it returns is the exit code.
@(private = "file")
in_child :: proc(body: proc() -> c.int, flags: posix.Wait_Flags = {}) -> (posix.pid_t, c.int) {
	child := posix.fork()
	if child == 0 {
		// Another thread may hold the lock of the allocator the tests are tracked by.
		context = runtime.default_context()
		posix._exit(body())
	}
	status: c.int
	posix.waitpid(child, &status, flags)
	return child, status
}

@(test)
the_mode_and_the_link_are_kept_as_asked :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	mode_of :: proc(path: string) -> os.Permissions {
		info, _ := os.stat(path, context.temp_allocator)
		return info.mode
	}
	path := fmt.tprintf("%s/real", directory)
	link := fmt.tprintf("%s/link", directory)
	OWNERS :: os.Permissions{.Read_User, .Write_User}
	SHARED :: OWNERS + {.Read_Group, .Execute_User}

	testing.expect_value(t, replace_file(path, {'a'}, {}), nil)
	testing.expect_value(t, mode_of(path), OWNERS)
	os.change_mode(path, SHARED)
	testing.expect_value(t, os.symlink("real", link), nil)

	kept := Replace_Options {
		keeps_mode   = true,
		follows_link = true,
	}
	testing.expect_value(t, replace_file(link, {'b'}, kept), nil)
	bytes, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(bytes), "b")
	testing.expect_value(t, mode_of(path), SHARED)
	target, _ := os.read_link(link, context.temp_allocator)
	testing.expect_value(t, target, "real")

	testing.expect_value(t, replace_file(link, {'c'}, {}), nil)
	bytes, _ = os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(bytes), "b")
	_, unread := os.read_link(link, context.temp_allocator)
	testing.expect(t, unread != nil)

	// A link that leads to nothing is replaced itself; one that leads round is an error.
	os.remove(link)
	testing.expect_value(t, os.symlink("none", link), nil)
	testing.expect_value(t, replace_file(link, {'d'}, kept), nil)
	bytes, _ = os.read_entire_file(link, context.temp_allocator)
	testing.expect_value(t, string(bytes), "d")
	round := fmt.tprintf("%s/round", directory)
	testing.expect_value(t, os.symlink("round", round), nil)
	testing.expect(t, replace_file(round, {'e'}, kept) != nil)
	testing.expect(t, replace_file(round, {'e'}, {keeps_mode = true}) != nil)
}

@(test)
a_process_is_told_from_a_later_one :: proc(t: ^testing.T) {
	own := u32(os.get_pid())
	id, is_known := process_start_id(own, context.temp_allocator)
	testing.expect(t, is_known && len(id) > len("proc:"))
	again, _ := process_start_id(own, context.temp_allocator)
	testing.expect_value(t, again, id)
	is_alive, problem := is_process_alive(own)
	testing.expect(t, is_alive && problem == "")

	child := posix.fork()
	if child == 0 {
		posix._exit(0)
	}
	// Ended and not waited for.
	info: posix.siginfo_t
	posix.waitid(.P_PID, posix.id_t(child), &info, {.EXITED, .NOWAIT})
	is_alive, problem = is_process_alive(u32(child))
	testing.expect(t, !is_alive && problem == "")
	posix.waitpid(child, nil, {})

	for gone in ([]u32{0, u32(child), max(u32), u32(max(posix.pid_t)) + 1}) {
		is_alive, problem = is_process_alive(gone)
		testing.expectf(t, !is_alive && problem == "", "%d: %s", gone, problem)
		_, is_known = process_start_id(gone, context.temp_allocator)
		testing.expectf(t, !is_known, "%d", gone)
	}
	when ODIN_OS == .Linux {
		path, has_path := process_executable_path(own, context.temp_allocator)
		testing.expect(t, has_path && os.exists(path))
		_, has_path = process_executable_path(0, context.temp_allocator)
		testing.expect(t, !has_path)
	}
}

@(test)
an_interrupt_under_the_shield_does_nothing :: proc(t: ^testing.T) {
	// Delivered, and still waiting when the shield goes.
	_, status := in_child(proc() -> c.int {
		if begin_interrupt_shield() != "" {
			return 1
		}
		posix.kill(posix.getpid(), .SIGINT)
		interrupt: posix.sigset_t
		posix.sigemptyset(&interrupt)
		posix.sigaddset(&interrupt, .SIGINT)
		posix.pthread_sigmask(.BLOCK, &interrupt, nil)
		posix.kill(posix.getpid(), .SIGINT)
		if end_interrupt_shield() != "" {
			return 2
		}
		posix.pthread_sigmask(.UNBLOCK, &interrupt, nil)
		return 0
	})
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0)

	_, status = in_child(proc() -> c.int {
		begin_interrupt_shield()
		end_interrupt_shield()
		posix.kill(posix.getpid(), .SIGINT)
		return 0
	})
	testing.expect(t, posix.WIFSIGNALED(status) && posix.WTERMSIG(status) == .SIGINT)
}

@(test)
the_group_stops_until_it_is_continued :: proc(t: ^testing.T) {
	child, status := in_child(proc() -> c.int {
			posix.setpgid(0, 0)
			return 7 if stop_own_process_group() == "" else 1
		}, {.UNTRACED})
	testing.expect(t, posix.WIFSTOPPED(status) && posix.WSTOPSIG(status) == .SIGTSTP)
	posix.kill(child, .SIGCONT)
	posix.waitpid(child, &status, {})
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 7)
}

@(test)
the_local_time_is_the_systems :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		for ms in ([]i64{0, -1, 1_790_000_000_999, 951_827_696_000}) {
			seconds := ms / 1000 - i64(ms % 1000 < 0)
			_, output, _, err := os.process_exec(
				{command = {"date", "-d", fmt.tprintf("@%d", seconds), "+%Y %-m %-d %w %-H %-M"}},
				context.temp_allocator,
			)
			testing.expect_value(t, err, nil)
			at, ok := local_time(ms)
			testing.expect(t, ok)
			told := fmt.tprintln(at.year, at.month, at.day, at.weekday, at.hour, at.minute)
			testing.expect_value(t, told, string(output))
		}
	}
}

// Beside `stty sane`, on a terminal a program left raw.
@(test)
the_terminal_is_left_as_a_shell_expects_it :: proc(t: ^testing.T) {
	IMAXBEL := transmute(posix.CInput_Flags)posix.tcflag_t(0x2000)
	open_pair :: proc() -> (controller: posix.FD, name: string) {
		controller = posix.posix_openpt({.RDWR, .NOCTTY})
		assert(controller >= 0)
		posix.grantpt(controller)
		posix.unlockpt(controller)
		return controller, strings.clone_from(posix.ptsname(controller), context.temp_allocator)
	}
	controller, name := open_pair()
	defer posix.close(controller)
	terminal, err := os.open(name, {.Read, .Write})
	testing.expect_value(t, err, nil)
	defer os.close(terminal)
	fd := posix.FD(os.fd(terminal))
	state_of :: proc(fd: posix.FD) -> (state: posix.termios) {
		posix.tcgetattr(fd, &state)
		return state
	}
	stty :: proc(terminal: ^os.File, word: string) -> os.Error {
		process := os.process_start({command = {"stty", word}, stdin = terminal}) or_return
		_ = os.process_wait(process) or_return
		return nil
	}
	testing.expect_value(t, stty(terminal, "raw"), nil)
	raw := state_of(fd)
	testing.expect(t, !is_sound(raw))

	made := raw
	make_sound(&made)
	testing.expect(t, is_sound(made))
	testing.expect(t, posix.tcsetattr(fd, .TCSANOW, &made) == .OK)
	made = state_of(fd)
	testing.expect_value(t, stty(terminal, "sane"), nil)
	sane := state_of(fd)
	testing.expect_value(t, made.c_cc, sane.c_cc)
	testing.expect_value(t, made.c_oflag, sane.c_oflag)
	testing.expect_value(t, sane.c_iflag - made.c_iflag - {.BRKINT}, IMAXBEL)
	testing.expect_value(t, transmute(posix.tcflag_t)(sane.c_lflag - made.c_lflag), ECHOCTL)
	testing.expect(t, sane.c_iflag >= made.c_iflag && sane.c_lflag >= made.c_lflag)

	// The same through the process's own terminal.
	posix.tcsetattr(fd, .TCSANOW, &raw)
	child := posix.fork()
	if child == 0 {
		context = runtime.default_context()
		posix.setsid()
		if posix.open(strings.clone_to_cstring(name), {.RDWR}) < 0 {
			posix._exit(1)
		}
		first, second := repair_terminal(), repair_terminal()
		restart_output()
		posix._exit(0 if first == .Repaired && second == .Sound else 2)
	}
	status: c.int
	posix.waitpid(child, &status, {})
	testing.expect_value(t, posix.WEXITSTATUS(status), 0)
	testing.expect(t, is_sound(state_of(fd)))

	_, status = in_child(proc() -> c.int {
		posix.setsid()
		posix.close(0)
		return c.int(repair_terminal())
	})
	testing.expect_value(t, Terminal_Repair(posix.WEXITSTATUS(status)), Terminal_Repair.Unavailable)
}

@(private = "file")
Echo :: struct {
	listener: Listener,
	served:   int,
	err:      os.Error,
}

// Sends each client back what it sends, until the listener is stopped.
@(private = "file")
echo :: proc(echo: ^Echo) {
	for {
		stream, err, is_listening := accept(echo.listener)
		if !is_listening || err != nil {
			echo.err = err
			return
		}
		echo.served += 1
		buffer: [4096]byte
		for {
			count, ended := read_stream(&stream, buffer[:])
			if ended != nil || write_stream(&stream, buffer[:count]) != nil {
				break
			}
		}
		close_stream(&stream)
	}
}

@(test)
a_stream_carries_both_ways_whatever_the_length_of_its_path :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	deep := strings.concatenate(
		{directory, "/", strings.repeat("d", 120, context.temp_allocator)},
		context.temp_allocator,
	)
	testing.expect_value(t, os.make_directory(deep), nil)
	at_the_limit := strings.concatenate(
		{
			directory,
			"/",
			strings.repeat("s", LONGEST_ADDRESS - len(directory) - 1, context.temp_allocator),
		},
		context.temp_allocator,
	)
	paths := []string {
		fmt.tprintf("%s/a.sock", directory),
		at_the_limit,
		fmt.tprintf("%s/a.sock", deep),
	}
	for path in paths {
		listener, problem := listen(path)
		testing.expectf(t, problem == nil, "%s: %v", path, problem)
		testing.expect(t, os.exists(path))
		// One that answers there is not replaced.
		_, problem = listen(path)
		testing.expect(t, problem != nil)

		server := Echo {
			listener = listener,
		}
		worker := thread.create_and_start_with_poly_data(&server, echo)
		testing.expect(t, !is_listener_gone(path))
		stream: Stream
		stream, problem = connect(path)
		testing.expectf(t, problem == nil, "%s: %v", path, problem)
		sent := make([]byte, 300_000, context.temp_allocator)
		for &b, i in sent {
			b = byte(i * 7)
		}
		got := make([dynamic]byte, context.temp_allocator)
		for start := 0; start < len(sent); start += 4096 {
			part := sent[start:min(start + 4096, len(sent))]
			testing.expect_value(t, write_stream(&stream, part), nil)
			until := len(got) + len(part)
			for len(got) < until {
				buffer: [1000]byte
				count, err := read_stream(&stream, buffer[:])
				if !testing.expect_value(t, err, nil) {
					return
				}
				append(&got, ..buffer[:count])
			}
		}
		testing.expect(t, slice.equal(got[:], sent))
		close_stream(&stream)

		stop_listening(listener)
		thread.join(worker)
		thread.destroy(worker)
		close_listener(listener)
		testing.expect_value(t, server.served, 2)
		testing.expect_value(t, server.err, nil)
		testing.expect(t, is_listener_gone(path))
	}
	testing.expect(t, !is_listener_gone(fmt.tprintf("%s/none", directory)))
	_, problem := connect(paths[0])
	testing.expect(t, problem != nil)
	_, problem = connect(fmt.tprintf("%s/none", directory))
	testing.expect_value(t, problem.(os.Error), os.General_Error.Not_Exist)
	long := strings.concatenate(
		{directory, "/", strings.repeat("n", 120, context.temp_allocator)},
		context.temp_allocator,
	)
	_, problem = listen(long)
	testing.expect_value(
		t,
		problem.(string),
		fmt.tprintf("AF_UNIX socket path exceeds the %d-byte limit: %s", LONGEST_ADDRESS, long),
	)
}

@(test)
a_connection_that_fails_closes_its_own_socket_alone :: proc(t: ^testing.T) {
	_, status := in_child(proc() -> c.int {
		free := posix.dup(0)
		posix.close(free)
		for _ in 0 ..< 3 {
			if _, problem := connect("/no/such/socket"); problem == nil {
				return 1
			}
		}
		next := posix.dup(0)
		return 0 if next == free else 2
	})
	testing.expect_value(t, posix.WEXITSTATUS(status), 0)
}

@(test)
a_waiting_read_ends_by_time_by_hang_up_and_by_the_other_side :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	path := fmt.tprintf("%s/a.sock", directory)
	listener, _ := listen(path)
	defer close_listener(listener)
	client, _ := connect(path)
	server, _, _ := accept(listener)
	buffer: [8]byte

	testing.expect_value(t, set_read_timeout(&client, 20 * time.Millisecond), nil)
	_, err := read_stream(&client, buffer[:])
	testing.expect_value(t, err, os.General_Error.Timeout)
	testing.expect_value(t, set_read_timeout(&client, 0), nil)

	Waiting :: struct {
		stream: ^Stream,
		err:    os.Error,
	}
	waiting := Waiting {
		stream = &client,
	}
	worker := thread.create_and_start_with_poly_data(&waiting, proc(waiting: ^Waiting) {
		buffer: [8]byte
		_, waiting.err = read_stream(waiting.stream, buffer[:])
	})
	hang_up(&client)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, waiting.err, io.Error.EOF)
	_, err = read_stream(&server, buffer[:])
	testing.expect_value(t, err, io.Error.EOF)
	close_stream(&client)
	testing.expect_value(t, write_stream(&server, {1}), os.General_Error.Broken_Pipe)
	close_stream(&server)
}

@(test)
a_socket_another_user_serves_is_refused :: proc(t: ^testing.T) {
	OTHER :: 65534
	if posix.geteuid() != 0 {
		// Nobody else can serve as another user.
		return
	}
	directory := temporary_directory()
	defer os.remove_all(directory)
	os.change_mode(directory, os.Permissions_All)
	path := fmt.tprintf("%s/a.sock", directory)
	child := posix.fork()
	if child == 0 {
		context = runtime.default_context()
		posix.setuid(OTHER)
		listener, problem := listen(path)
		if problem != nil {
			posix._exit(1)
		}
		accept(listener)
		posix._exit(0)
	}
	defer posix.waitpid(child, nil, {})
	defer posix.kill(child, .SIGKILL)
	problem: Endpoint_Problem
	for _ in 0 ..< 500 {
		_, problem = connect(path)
		if _, is_told := problem.(string); is_told {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	told, _ := problem.(string)
	testing.expect_value(
		t,
		told,
		fmt.tprintf(
			"Socket %s is served by uid %d, not the current user (uid %d)",
			path,
			OTHER,
			posix.geteuid(),
		),
	)
}
