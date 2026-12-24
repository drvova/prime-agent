#+build linux, darwin, freebsd, openbsd, netbsd
package platform

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

import "pa:scope"

// Tells a process from a later one with its number: when it started, as
// `proc:<ticks>` or, where there is no `/proc`, `ps:<date>`. False for a process
// that is gone.
process_start_id :: proc(
	pid: u32,
	allocator := context.allocator,
) -> (
	id: string,
	ok: bool,
) {
	(pid != 0) or_return
	buffer: [4096]byte
	if stat, is_read := read_proc(pid, "stat", buffer[:]); is_read {
		// The program's name, in parentheses, may hold spaces and parentheses.
		_, _, rest := strings.partition(stat[strings.last_index_byte(stat, ')') + 1:], " ")
		index := 0
		for field in strings.split_iterator(&rest, " ") {
			if index == 19 {
				return strings.concatenate({"proc:", field}, allocator), true
			}
			index += 1
		}
	}
	(exists(pid) or_else true) or_return
	started := ask_ps(pid, "lstart=") or_return
	(started != "") or_return
	return strings.concatenate({"ps:", started}, allocator), true
}

@(private = "file")
read_proc :: proc(pid: u32, name: string, buffer: []byte) -> (text: string, ok: bool) {
	file, err := os.open(fmt.tprintf("/proc/%d/%s", pid, name))
	(err == nil) or_return
	defer os.close(file)
	count, _ := os.read(file, buffer)
	return string(buffer[:max(count, 0)]), count > 0
}

// One thing `ps` knows of a process, in the same words in every locale and zone.
@(private = "file")
ask_ps :: proc(pid: u32, column: string) -> (answer: string, ok: bool) {
	command := []string{"ps", "-p", fmt.tprint(pid), "-o", column}
	_, output, _, err := os.process_exec(
		scope.process_in_scope(
			{command = command},
			{"LC_ALL", "C"},
			{"LC_TIME", "C"},
			{"LANG", "C"},
			{"TZ", "UTC"},
		),
		context.temp_allocator,
	)
	return strings.trim_space(string(output)), err == nil
}

// Whether there is a process of this number, one that has ended but was not waited
// for included. Another user's is there too.
@(private = "file")
exists :: proc(pid: u32) -> (is_there: bool, ok: bool) {
	// Past it a number would name a group, or every process.
	if pid > u32(max(posix.pid_t)) {
		return false, true
	}
	if posix.kill(posix.pid_t(pid), .NONE) == .OK {
		return true, true
	}
	#partial switch posix.errno() {
	case .ESRCH:
		return false, true
	case .EPERM:
		return true, true
	}
	return false, false
}

// Whether the process runs: one that ended and was not waited for does not.
is_process_alive :: proc(pid: u32) -> (is_alive: bool, problem: string) {
	if pid == 0 {
		return false, ""
	}
	buffer: [4096]byte
	if status, is_read := read_proc(pid, "status", buffer[:]); is_read {
		_, _, state := strings.partition(status, "\nState:")
		return !strings.has_prefix(strings.trim_left_space(state), "Z"), ""
	}
	is_there, is_known := exists(pid)
	if !is_known {
		return false, fmt.tprintf("kill(0) liveness probe failed: %s", errno_text())
	}
	if !is_there {
		return false, ""
	}
	state, is_told := ask_ps(pid, "stat=")
	if !is_told {
		return false, "ps cannot be run"
	}
	return !strings.has_prefix(state, "Z"), ""
}

@(private)
errno_text :: proc() -> string {
	return string(posix.strerror(posix.errno()))
}

// The program a process runs, where the system tells.
process_executable_path :: proc(
	pid: u32,
	allocator := context.allocator,
) -> (
	path: string,
	ok: bool,
) {
	when ODIN_OS == .Linux {
		(pid != 0) or_return
		link, err := os.read_link(fmt.tprintf("/proc/%d/exe", pid), allocator)
		return link, err == nil
	} else {
		return "", false
	}
}

process_elevation :: proc() -> Elevation {
	return .Elevated if posix.geteuid() == 0 else .Standard
}

// Stops the process and its group, as the terminal's Ctrl+Z does. It returns when
// they are continued.
stop_own_process_group :: proc() -> (problem: string) {
	if posix.kill(0, .SIGTSTP) != .OK {
		return fmt.tprintf("stopping the process group failed: %s", errno_text())
	}
	return ""
}

// From before a stop until `end_interrupt_shield`, a Ctrl+C at the shell does not
// end the process. A handler takes it, because the system reads what is to be done
// with a signal only as it delivers it: one left ignored would wait, and end the
// process once the default is back.
begin_interrupt_shield :: proc() -> (problem: string) {
	return set_interrupt(proc "c" (_: posix.Signal) {}, "ignoring SIGINT for suspend")
}

end_interrupt_shield :: proc() -> (problem: string) {
	// One sent under the shield may still wait for a thread to take it. Ignoring the
	// signal discards it. Only the signals this thread blocks are seen waiting.
	interrupt, before, waiting: posix.sigset_t
	posix.sigemptyset(&interrupt)
	posix.sigaddset(&interrupt, .SIGINT)
	posix.pthread_sigmask(.BLOCK, &interrupt, &before)
	defer posix.pthread_sigmask(.SETMASK, &before, nil)
	if posix.sigpending(&waiting) == .OK && posix.sigismember(&waiting, .SIGINT) == 1 {
		problem = set_interrupt(
			auto_cast posix.SIG_IGN,
			"discarding the SIGINT pending after suspend",
		)
		if problem != "" {
			return problem
		}
	}
	return set_interrupt(auto_cast posix.SIG_DFL, "restoring the default SIGINT after suspend")
}

@(private = "file")
set_interrupt :: proc(handler: proc "c" (_: posix.Signal), doing: string) -> (problem: string) {
	action := posix.sigaction_t {
		sa_handler = handler,
		sa_flags   = {.RESTART},
	}
	if posix.sigaction(.SIGINT, &action, nil) != .OK {
		return fmt.tprintf("%s failed: %s", doing, errno_text())
	}
	return ""
}

// False for a moment the calendar cannot hold.
local_time :: proc(unix_ms: i64) -> (local: Local_Time, ok: bool) {
	seconds := posix.time_t(unix_ms / 1000 - i64(unix_ms % 1000 < 0))
	parts: posix.tm
	(posix.localtime_r(&seconds, &parts) != nil) or_return
	return {
			year = int(parts.tm_year) + 1900,
			month = int(parts.tm_mon) + 1,
			day = int(parts.tm_mday),
			weekday = int(parts.tm_wday),
			hour = int(parts.tm_hour),
			minute = int(parts.tm_min),
		},
		true
}

// Has glibc share a few heaps among all threads. It gives each thread one of its
// own otherwise, which keeps what a thread freed. Called before threads start.
share_thread_heaps :: proc() {
	when ODIN_OS == .Linux {
		M_ARENA_MAX :: -8
		HEAPS :: 8
		if symbol := posix.dlsym(nil, "mallopt"); symbol != nil {
			(proc "c" (option, value: i32) -> i32)(symbol)(M_ARENA_MAX, HEAPS)
		}
	}
}

// Gives freed memory back to the system, where it is glibc that keeps it. Worth its
// time only after freeing a megabyte or more.
release_freed_memory :: proc() {
	when ODIN_OS == .Linux {
		if symbol := posix.dlsym(nil, "malloc_trim"); symbol != nil {
			(proc "c" (keep: uint) -> i32)(symbol)(0)
		}
	}
}
