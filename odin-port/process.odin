package main

// Starting and ending processes (spawn, wait_group, below: the one implementation every
// child of this process goes through but the browser's jail), and long-lived helper
// processes for host Janet (MCP stdio servers): started in their own process group with the host environment (provider secrets were removed at startup)
// plus the given variables, stdin and stdout piped, stderr discarded. Sends and reads
// wait on their own thread (offload.odin), so the calling fiber is suspended and the
// event loop runs on; they wait at most their timeout and observe SIGINT. One send or
// read per process at a time; closing kills the whole group.
//   (native/process-open argv env cwd)   -> id        env: {"NAME" "value"}, cwd: string or nil
//   (native/process-send id bytes)       -> true | :timeout (not reading) | :closed | :cancelled
//   (native/process-line id seconds)     -> line | :timeout | :closed | :cancelled
//   (native/process-close id)            -> nil
import "base:runtime"
import c "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

MAX_PROCESS_LINE :: 16 * 1024 * 1024
MAX_PROCESSES :: 64

@(private = "file")
Helper :: struct {
	pid:     posix.pid_t,
	to:      posix.FD,
	from:    posix.FD,
	pending: [dynamic]u8,
	busy:    bool, // a thread owns the helper until its result is delivered
	closed:  bool, // closed while busy: the thread stops and the result frees it
}

@(private = "file")
helpers: map[i32]^Helper
@(private = "file")
next_helper: i32

native_process_open :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	refusal: cstring
	id: i32
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 3)
		words: [^]Janet
		count: i32
		if janet_indexed_view(argv[0], &words, &count) == 0 || count < 1 do refusal = "native/process-open: expected (argv env cwd)"
		args := make([dynamic]cstring, context.temp_allocator)
		append(&args, "sh", "-c", `exec "$0" "$@"`)
		for i in 0 ..< count {
			word, ok := jbytes(words[i])
			if !ok || strings.index_byte(word, 0) >= 0 do refusal = "native/process-open: argv must be strings"
			append(&args, strings.clone_to_cstring(word, context.temp_allocator))
		}
		append(&args, nil)
		env := make([dynamic]cstring, context.temp_allocator)
		extra: [^]Janet_KV
		extra_count, extra_cap: i32
		names := make(map[string]bool, context.temp_allocator)
		if janet_type(argv[1]) != .Nil {
			if janet_dictionary_view(argv[1], &extra, &extra_count, &extra_cap) == 0 do refusal = "native/process-open: env must be a dictionary"
			for i in 0 ..< extra_cap {
				name, name_ok := jbytes(extra[i].key)
				value, value_ok := jbytes(extra[i].value)
				if janet_type(extra[i].key) == .Nil do continue
				if !name_ok || !value_ok || name == "" || strings.index_any(name, "=\x00") >= 0 || strings.index_byte(value, 0) >= 0 {
					refusal = "native/process-open: env names and values must be strings"
					continue
				}
				names[name] = true
				append(&env, strings.clone_to_cstring(strings.concatenate({name, "=", value}, context.temp_allocator), context.temp_allocator))
			}
		}
		host_env, _ := os.environ(context.temp_allocator)
		for entry in host_env {
			name := entry[:max(strings.index_byte(entry, '='), 0)]
			if !names[name] do append(&env, strings.clone_to_cstring(entry, context.temp_allocator))
		}
		append(&env, nil)
		dir: cstring
		if text, ok := jbytes(argv[2]); ok do dir = strings.clone_to_cstring(text, context.temp_allocator)
		if refusal == nil && len(helpers) >= MAX_PROCESSES do refusal = "native/process-open: too many processes"
		if refusal == nil {
			id, refusal = start_helper(raw_data(args[:]), raw_data(env[:]), dir)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_integer(id)
}

@(private = "file")
start_helper :: proc(argv, envp: [^]cstring, dir: cstring) -> (i32, cstring) {
	input, output: [2]posix.FD
	if !cloexec_pipe(&input) do return 0, "native/process-open: cannot create pipes"
	if !cloexec_pipe(&output) {
		posix.close(input[0])
		posix.close(input[1])
		return 0, "native/process-open: cannot create pipes"
	}
	count := 0
	for argv[count] != nil do count += 1
	pid := spawn({path = "/bin/sh", argv = argv[:count + 1], env = envp, stdio = {input[0], output[1], -1}, extra = -1, dir = dir, session = true})
	posix.close(input[0])
	posix.close(output[1])
	if pid < 0 {
		posix.close(input[1])
		posix.close(output[0])
		return 0, "native/process-open: cannot start process"
	}
	// Non-blocking, so a write never waits longer than the poll that preceded it.
	posix.fcntl(input[1], .SETFL, posix.fcntl(input[1], .GETFL) | c.int(posix.O_NONBLOCK))
	next_helper += 1
	h := new(Helper)
	h^ = {pid = pid, to = input[1], from = output[0], pending = make([dynamic]u8)}
	helpers[next_helper] = h
	return next_helper, nil
}

@(private = "file")
helper_of :: proc(x: Janet) -> ^Helper {
	if !jis(x, .Number) do return nil
	return helpers[i32(janet_unwrap_number(x))]
}

@(private = "file")
SEND_TIMEOUT :: 30 * time.Second

native_process_send :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	h := helper_of(argv[0])
	data, ok := jbytes(argv[1])
	if h == nil || !ok do janet_panic("native/process-send: expected (id bytes) of an open process")
	if h.busy do janet_panic("native/process-send: the process is in use")
	// A process that stops reading cannot hold the session: writes wait at most
	// SEND_TIMEOUT and end on SIGINT.
	io := new(Helper_IO, runtime.heap_allocator())
	io^ = {helper = h, send = true, deadline = time.time_add(time.now(), SEND_TIMEOUT)}
	io.data = make([]u8, len(data), runtime.heap_allocator())
	copy(io.data, data)
	h.busy = true
	await_thread(helper_io, helper_result, io)
}

native_process_line :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	h := helper_of(argv[0])
	if h == nil || !jis(argv[1], .Number) do janet_panic("native/process-line: expected (id seconds) of an open process")
	if h.busy do janet_panic("native/process-line: the process is in use")
	io := new(Helper_IO, runtime.heap_allocator())
	io^ = {helper = h, deadline = time.time_add(time.now(), time.Duration(clamp(janet_unwrap_number(argv[1]), 0, 3600) * f64(time.Second)))}
	h.busy = true
	await_thread(helper_io, helper_result, io)
}

// One send or line read, done on its own thread; data is what to send, then the line.
@(private = "file")
Helper_IO :: struct {
	helper:   ^Helper,
	send:     bool,
	deadline: time.Time,
	data:     []u8,
	outcome:  string, // "" (sent, or a line in data) or timeout, closed, cancelled
}

@(private = "file")
helper_io :: proc(raw: rawptr) {
	io := (^Helper_IO)(raw)
	h := io.helper
	work_abort = &h.closed
	defer work_abort = nil
	if io.send {
		rest := io.data
		for len(rest) > 0 {
			if interrupted() do io.outcome = "cancelled"
			else if time.diff(time.now(), io.deadline) <= 0 do io.outcome = "timeout"
			if io.outcome != "" do return
			pfd := posix.pollfd{fd = h.to, events = {.OUT}}
			if posix.poll(&pfd, 1, 100) <= 0 do continue
			n := posix.write(h.to, raw_data(rest), c.size_t(len(rest)))
			if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
			if n <= 0 {
				io.outcome = "closed"
				return
			}
			rest = rest[n:]
		}
		return
	}
	chunk: [64 * 1024]u8
	for {
		if newline := strings.index_byte(string(h.pending[:]), '\n'); newline >= 0 {
			io.data = make([]u8, newline, runtime.heap_allocator())
			copy(io.data, h.pending[:newline])
			remove_range(&h.pending, 0, newline + 1)
			return
		}
		switch {
		case len(h.pending) > MAX_PROCESS_LINE: io.outcome = "closed"
		case interrupted(): io.outcome = "cancelled"
		case time.diff(time.now(), io.deadline) <= 0: io.outcome = "timeout"
		}
		if io.outcome != "" do return
		remaining := time.diff(time.now(), io.deadline)
		pfd := posix.pollfd{fd = h.from, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100))) <= 0 do continue
		n := posix.read(h.from, &chunk[0], len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 {
			io.outcome = "closed"
			return
		}
		append(&h.pending, ..chunk[:n])
	}
}

@(private = "file")
helper_result :: proc(raw: rawptr, resumed: bool) -> Janet {
	io := (^Helper_IO)(raw)
	h := io.helper
	defer {
		delete(io.data, runtime.heap_allocator())
		free(io, runtime.heap_allocator())
	}
	h.busy = false
	if sync.atomic_load(&h.closed) {
		free_helper(h)
		return jkeyword("closed")
	}
	switch {
	case io.outcome != "": return jkeyword(strings.clone_to_cstring(io.outcome, context.temp_allocator))
	case io.send: return janet_wrap_boolean(1)
	}
	return jstring(string(io.data))
}

native_process_close :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	if h := helper_of(argv[0]); h != nil {
		delete_key(&helpers, i32(janet_unwrap_number(argv[0])))
		posix.kill(-h.pid, .SIGKILL)
		// A busy helper is freed when its thread's result arrives.
		if h.busy do sync.atomic_store(&h.closed, true)
		else do free_helper(h)
	}
	return janet_wrap_nil()
}

@(private = "file")
free_helper :: proc(h: ^Helper) {
	posix.kill(-h.pid, .SIGKILL)
	posix.close(h.to)
	posix.close(h.from)
	status: c.int
	for posix.waitpid(h.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	delete(h.pending)
	free(h)
}

// --- starting and ending processes: the one implementation -------------------------------

// A pipe whose ends no other child inherits (dup2 onto 0-2 clears the flag in a child).
cloexec_pipe :: proc(fds: ^[2]posix.FD) -> bool {
	raw: [2]linux.Fd
	if linux.pipe2(&raw, {.CLOEXEC}) != .NONE do return false
	fds^ = {posix.FD(raw[0]), posix.FD(raw[1])}
	return true
}

// What a child starts with: path run with argv (nil-terminated) and env; stdio as its
// descriptors 0-2 (-1: /dev/null), extra as 3 when not -1, no other descriptor; dir as its
// working directory when given; with session, a new session (process group) of its own,
// so its whole group can be killed with it.
Spawn :: struct {
	path:    cstring,
	argv:    []cstring,
	env:     [^]cstring,
	stdio:   [3]posix.FD,
	extra:   posix.FD,
	dir:     cstring,
	session: bool,
}

// The one way this process starts another (shell commands, jobs, git, MCP helpers,
// workers): posix_spawn (glibc: clone with CLONE_VM|CLONE_VFORK), not fork, so the host's
// memory is not copied or made copy-on-write: a large host (the daemon, with many
// sessions) spawns as cheaply as a small one, and concurrent spawns do not serialize on
// copying its page tables. The child's pid, or -1. (The browser's jail forks on its own,
// browser.odin: it needs PDEATHSIG and descriptor moves posix_spawn cannot express.)
spawn :: proc(s: Spawn) -> posix.pid_t {
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	ready := !s.session || posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID) == 0
	for fd, i in s.stdio {
		if fd < 0 do ready = ready && posix_spawn_file_actions_addopen(&actions, c.int(i), "/dev/null", c.int(2) /* O_RDWR */, 0) == 0
		else do ready = ready && posix_spawn_file_actions_adddup2(&actions, c.int(fd), c.int(i)) == 0
	}
	if s.extra >= 0 do ready = ready && posix_spawn_file_actions_adddup2(&actions, c.int(s.extra), 3) == 0
	ready = ready && posix_spawn_file_actions_addclosefrom_np(&actions, 3 if s.extra < 0 else 4) == 0
	if s.dir != nil do ready = ready && posix_spawn_file_actions_addchdir_np(&actions, s.dir) == 0
	pid: posix.pid_t
	if !ready || posix.posix_spawn(&pid, s.path, &actions, &attributes, raw_data(s.argv), s.env) != .NONE do return -1
	return pid
}

Stopped :: enum {
	No, Timed_Out, Cancelled,
}

// Waits for pid, the leader of its own process group, until it exits, the deadline passes
// or the work is cancelled (interrupted()), reading output meanwhile when given (into sink,
// at most limit bytes; cut says more came) until it is drained or quiet after the exit. The
// group is killed in every case (what the leader left behind ends with it) and the leader
// reaped; output is closed.
wait_group :: proc(pid: posix.pid_t, deadline: time.Time, output: posix.FD = -1, sink: ^strings.Builder = nil, limit := 0) -> (status: c.int, stopped: Stopped, cut: bool) {
	exited := false
	chunk: [16 * 1024]u8
	for {
		if !exited && posix.waitpid(pid, &status, {.NOHANG}) == pid {
			exited = true
			posix.kill(-pid, .SIGKILL) // background processes end with their leader
		}
		if exited && output < 0 do break
		if interrupted() do stopped = .Cancelled
		else if time.diff(time.now(), deadline) <= 0 do stopped = .Timed_Out
		if stopped != .No do break
		if output < 0 {
			time.sleep(2 * time.Millisecond)
			continue
		}
		pfd := posix.pollfd{fd = output, events = {.IN}}
		if posix.poll(&pfd, 1, 50) <= 0 {
			if exited do break // a writer that left the group keeps the pipe open
			continue
		}
		n := posix.read(output, &chunk[0], len(chunk))
		if n <= 0 {
			if exited do break
			continue
		}
		keep := min(int(n), limit - strings.builder_len(sink^))
		if keep < int(n) do cut = true
		if keep > 0 do strings.write_bytes(sink, chunk[:keep])
	}
	if output >= 0 do posix.close(output)
	if !exited {
		posix.kill(-pid, .SIGKILL)
		posix.waitpid(pid, &status, {})
	}
	return
}

// glibc's opaque spawn types (80 and 336 bytes on x86-64 and arm64), with room to spare.
@(private = "file")
Spawn_Actions :: struct {
	_: [32]u64,
}
@(private = "file")
Spawn_Attributes :: struct {
	_: [64]u64,
}
@(private = "file")
POSIX_SPAWN_SETSID :: c.short(0x80)

foreign import spawn_libc "system:c"

@(private = "file", default_calling_convention = "c")
foreign spawn_libc {
	posix_spawn_file_actions_init :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_addopen :: proc(actions: ^Spawn_Actions, fd: c.int, path: cstring, flags: c.int, mode: c.uint) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(actions: ^Spawn_Actions, fd, new_fd: c.int) -> c.int ---
	posix_spawn_file_actions_addclosefrom_np :: proc(actions: ^Spawn_Actions, from: c.int) -> c.int ---
	posix_spawn_file_actions_addchdir_np :: proc(actions: ^Spawn_Actions, path: cstring) -> c.int ---
	posix_spawnattr_init :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_destroy :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_setflags :: proc(attributes: ^Spawn_Attributes, flags: c.short) -> c.int ---
}
