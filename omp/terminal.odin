package main

// Terminal primitives for the full-screen UI (agent/tui.janet). Janet renders; the host
// only owns the terminal: raw mode on the alternate screen, restored on every exit path
// (normal return, SIGINT exit, SIGTERM, SIGHUP, and a native crash: SIGSEGV, SIGBUS,
// SIGILL, SIGFPE, SIGABRT, SIGTRAP, which an Odin panic or a Janet abort raises), the
// window size and resize notices.
//   (native/terminal :raw|:signals|:restore) -> whether stdin and stdout are a terminal.
//     :raw reads every key, Ctrl-C included, as bytes; :signals (during a turn, when keys
//     are not read) is raw but Ctrl-C raises SIGINT, which only cancels: the active
//     transfer or cell stops, and the process never exits on it; :restore leaves both.
//   (native/terminal-size) -> [columns rows], or nil when stdout is not a terminal
//   (native/terminal-read) -> bytes from stdin | nil at end of input | :resize
//   (native/terminal-wait) -> nil once stdin has input (or end of input), the window was
//     resized or the terminal restored; the calling fiber waits (on a thread), so an idle
//     UI neither polls nor keeps its event loop busy.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

@(private = "file")
TERMINAL_ENTER :: "\x1b[?1049h\x1b[?2004h" // alternate screen, bracketed paste
@(private = "file")
TERMINAL_LEAVE :: "\x1b[?2004l\x1b[?25h\x1b[0m\x1b[?1049l"

@(private = "file")
saved_termios: posix.termios
@(private = "file")
terminal_entered: bool
@(private = "file")
terminal_resized: bool

// Async-signal-safe; a no-op unless raw mode is active.
terminal_restore :: proc "contextless" () {
	if !sync.atomic_exchange(&terminal_entered, false) do return
	posix.tcsetattr(0, .TCSANOW, &saved_termios)
	linux.write(1, transmute([]u8)string(TERMINAL_LEAVE))
}

// SIGTERM and SIGHUP (main installs it): the host's process groups end (process.odin
// end_all_groups), the terminal is restored, and the host exits.
terminate :: proc "c" (sig: c.int) {
	end_all_groups()
	terminal_restore()
	libc._Exit(128 + sig)
}

// A crash restores the terminal and then dies of the same signal (default action, core
// dump included): the handler resets on entry, and the signal raised again is not blocked.
// Only async-signal-safe calls (tcsetattr, write, raise) run, on a stack of their own so a
// stack overflow is handled too.
@(private = "file")
crashed :: proc "c" (sig: posix.Signal) {
	end_all_groups()
	terminal_restore()
	posix.raise(sig)
}

@(private = "file")
crash_stack: [64 * 1024]u8

install_crash_restore :: proc() {
	stack := posix.stack_t{ss_sp = &crash_stack[0], ss_size = len(crash_stack)}
	posix.sigaltstack(&stack, nil)
	action := posix.sigaction_t{sa_handler = crashed, sa_flags = {.RESETHAND, .SA_NODEFER, .ONSTACK}}
	posix.sigemptyset(&action.sa_mask)
	for sig in ([]posix.Signal{.SIGSEGV, .SIGBUS, .SIGILL, .SIGFPE, .SIGABRT, .SIGTRAP}) {
		posix.sigaction(sig, &action, nil)
	}
}

@(private = "file")
cancel_turn :: proc "c" (sig: c.int) {
	sync.atomic_store(&cancel_requested, true)
}

@(private = "file")
resized :: proc "c" (sig: c.int) {
	sync.atomic_store(&terminal_resized, true)
	terminal_wake()
}

// Wakes native/terminal-wait: written from signal handlers and :restore.
@(private = "file")
wake_pipe := [2]linux.Fd{-1, -1}

@(private = "file")
terminal_wake :: proc "contextless" () {
	if w := sync.atomic_load(&wake_pipe[1]); w >= 0 do linux.write(w, {'.'})
}

native_terminal_wait :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	if wake_pipe[0] < 0 {
		fds: [2]linux.Fd
		if linux.pipe2(&fds, {.CLOEXEC, .NONBLOCK}) != .NONE do janet_panic("native/terminal-wait: cannot create pipe")
		wake_pipe[0] = fds[0]
		sync.atomic_store(&wake_pipe[1], fds[1])
	}
	await_thread(proc(data: rawptr) {
		fds := [2]linux.Poll_Fd{{fd = 0, events = {.IN}}, {fd = wake_pipe[0], events = {.IN}}}
		for {
			ready, err := linux.poll(fds[:], -1)
			if err != .EINTR || ready > 0 do break
		}
		drained: [64]u8
		for {
			n, err := linux.read(wake_pipe[0], drained[:])
			if err != .NONE || n <= 0 do break
		}
	}, proc(data: rawptr, resumed: bool) -> Janet {
		return janet_wrap_nil()
	}, nil, busy = false)
}

native_terminal :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	mode := argv[0]
	signals := mode == jkeyword("signals")
	if mode == jkeyword("restore") {
		libc.fflush(libc.stdout)
		terminal_restore()
		terminal_wake()
		libc.signal(libc.SIGINT, interrupt)
		return janet_wrap_boolean(1)
	}
	if !signals && mode != jkeyword("raw") do janet_panic("native/terminal: expected :raw, :signals or :restore")
	if !posix.isatty(0) || !posix.isatty(1) do return janet_wrap_boolean(0)
	if !sync.atomic_load(&terminal_entered) {
		if posix.tcgetattr(0, &saved_termios) != .OK do return janet_wrap_boolean(0)
		libc.signal(28 /* SIGWINCH */, resized)
		libc.fflush(libc.stdout)
		sync.atomic_store(&terminal_entered, true)
		linux.write(1, transmute([]u8)string(TERMINAL_ENTER))
	}
	raw := terminal_mode(saved_termios, .Raw_Signals if signals else .Raw)
	libc.signal(libc.SIGINT, signals ? cancel_turn : interrupt)
	// TCSANOW keeps keys typed ahead of the switch.
	return janet_wrap_boolean(posix.tcsetattr(0, .TCSANOW, &raw) == .OK ? 1 : 0)
}

native_terminal_size :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	Winsize :: struct {
		rows, columns, x, y: u16,
	}
	size: Winsize
	if linux.ioctl(1, linux.TIOCGWINSZ, uintptr(&size)) != 0 || size.columns == 0 || size.rows == 0 {
		return janet_wrap_nil()
	}
	pair := janet_array(2)
	janet_array_push(pair, janet_wrap_integer(i32(size.columns)))
	janet_array_push(pair, janet_wrap_integer(i32(size.rows)))
	return janet_wrap_array(pair)
}

native_terminal_read :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 0, 1)
	// With seconds, gives up then with :timeout (0 polls once), so a caller can keep its
	// event loop running.
	wait := -1
	if argc == 1 && jis(argv[0], .Number) do wait = int(max(janet_unwrap_number(argv[0]), 0) * 1000)
	start := time.now()
	buffer: [4096]u8
	for {
		// Polling in short slices notices a resize even if it lands just before poll.
		if sync.atomic_exchange(&terminal_resized, false) do return jkeyword("resize")
		fds := [1]linux.Poll_Fd{{fd = 0, events = {.IN}}}
		ready, poll_err := linux.poll(fds[:], 200 if wait < 0 else i32(min(wait, 200)))
		if wait >= 0 && ready <= 0 && time.duration_milliseconds(time.since(start)) >= f64(wait) do return jkeyword("timeout")
		if poll_err == .EINTR || (poll_err == .NONE && ready == 0) do continue
		if poll_err != .NONE do return janet_wrap_nil()
		n, err := linux.read(0, buffer[:])
		if err == .EINTR || err == .EAGAIN do continue
		if err != .NONE || n == 0 do return janet_wrap_nil()
		return jstring(string(buffer[:n]))
	}
}

// The one place terminal modes are made, from the terminal's own settings (saved): Raw
// reads every key as bytes; Raw_Signals is raw but Ctrl-C raises SIGINT; Line reads a
// line as typed, with echo and Ctrl-C; Line_Quiet without echo (a secret).
Terminal_Mode :: enum {
	Raw, Raw_Signals, Line, Line_Quiet,
}

terminal_mode :: proc(saved: posix.termios, mode: Terminal_Mode) -> posix.termios {
	t := saved
	switch mode {
	case .Raw, .Raw_Signals:
		t.c_iflag -= {.BRKINT, .ICRNL, .INPCK, .ISTRIP, .IXON}
		t.c_oflag -= {.OPOST}
		t.c_cflag += {.CS8}
		t.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
		if mode == .Raw_Signals {
			// Only Ctrl-C signals; suspending or quitting would strand the terminal raw.
			t.c_lflag += {.ISIG}
			t.c_cc[.VQUIT] = 0
			t.c_cc[.VSUSP] = 0
		}
		t.c_cc[.VMIN] = 1
		t.c_cc[.VTIME] = 0
	case .Line, .Line_Quiet:
		t.c_iflag += {.ICRNL}
		t.c_oflag += {.OPOST}
		t.c_lflag += {.ICANON, .ECHO, .ISIG}
		if mode == .Line_Quiet do t.c_lflag -= {.ECHO}
	}
	return t
}

// How reading a line ended.
Line_Status :: enum {
	No_Terminal, Answered, Timed_Out, Cancelled,
}

// One line read from fd (at most limit bytes, within wait when positive), trimmed. A
// terminal is put in mode (Line or Line_Quiet) until then, even if a full-screen client
// set it raw; with discard, keys typed ahead are dropped. Ctrl-C (SIGINT) cancels. Read a
// byte at a time, so input past the line stays unread.
read_line :: proc(fd: posix.FD, limit: int, wait: time.Duration, mode: Terminal_Mode, discard: bool) -> (string, Line_Status) {
	saved: posix.termios
	terminal := posix.tcgetattr(fd, &saved) == .OK
	if terminal {
		line := terminal_mode(saved, mode)
		posix.tcsetattr(fd, .TCSAFLUSH if discard else .TCSANOW, &line)
	}
	defer if terminal {
		posix.tcsetattr(fd, .TCSANOW, &saved)
		// The newline typed was not echoed.
		if mode == .Line_Quiet do posix.write(2, raw_data(string("\n")), 1)
	}
	line := make([dynamic]u8, 0, 256, context.temp_allocator)
	started := time.now()
	for len(line) < limit {
		if interrupted() do return "", .Cancelled
		if wait > 0 && time.since(started) >= wait do return "", .Timed_Out
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		ch: u8
		if posix.read(fd, &ch, 1) <= 0 || ch == '\n' do break
		append(&line, ch)
	}
	return strings.trim_space(string(line[:])), .Answered
}
