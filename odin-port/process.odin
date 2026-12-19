package main

// Starting and ending processes (spawn, wait_group, below: the one implementation every
// child of this process goes through but the browser's jail), and long-lived helper
// processes for host Janet (MCP stdio servers): started contained (spawn) with the host environment (provider secrets were removed at startup)
// plus the given variables, stdin and stdout piped, stderr discarded. Sends and reads
// wait on their own thread (offload.odin), so the calling fiber is suspended and the
// event loop runs on; they wait at most their timeout and observe SIGINT. One send or
// read per process at a time; closing ends the process and everything it started.
//   (native/process-open argv env cwd)   -> id        env: {"NAME" "value"}, cwd: string or nil
//   (native/process-send id bytes)       -> true | :timeout (not reading) | :closed | :cancelled
//   (native/process-line id seconds)     -> line | :timeout | :closed | :cancelled
//   (native/process-close id)            -> nil
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strconv"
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
	pid := spawn({path = "/bin/sh", argv = argv[:count + 1], env = envp, stdio = {input[0], output[1], -1}, extra = -1, dir = dir, contained = true})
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
		end_group(h.pid)
		// A busy helper is freed when its thread's result arrives.
		if h.busy do sync.atomic_store(&h.closed, true)
		else do free_helper(h)
	}
	return janet_wrap_nil()
}

@(private = "file")
free_helper :: proc(h: ^Helper) {
	end_group(h.pid)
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
// working directory when given. A contained child (shell commands, jobs, git, MCP helpers)
// runs under a reaper (reap_main below), which spawn starts in its place: the pid returned
// is the reaper's, the leader of a new session, and every process the child leaves behind,
// detached (setsid, a double fork) or not, ends with it. end_group ends one early. A
// contained child takes no extra descriptor.
Spawn :: struct {
	path:      cstring,
	argv:      []cstring,
	env:       [^]cstring,
	stdio:     [3]posix.FD,
	extra:     posix.FD,
	dir:       cstring,
	contained: bool,
}

// The one way this process starts another (shell commands, jobs, git, MCP helpers,
// workers): posix_spawn (glibc: clone with CLONE_VM|CLONE_VFORK), not fork, so the host's
// memory is not copied or made copy-on-write: a large host (the daemon, with many
// sessions) spawns as cheaply as a small one, and concurrent spawns do not serialize on
// copying its page tables. The child's pid, or -1. (The browser's jail forks on its own,
// browser.odin: it needs PDEATHSIG and descriptor moves posix_spawn cannot express.)
spawn :: proc(s: Spawn) -> posix.pid_t {
	if !s.contained do return launch(s.path, s.argv, s.env, s.stdio, {s.extra}, s.dir, {})
	if s.extra >= 0 do return -1
	// The reaper's lifeline: the host holds the write end for its whole life, so the read
	// end hangs up when the host exits, however it ends.
	@(static) lifeline: [2]posix.FD
	@(static) once: sync.Once
	sync.once_do(&once, proc() {if !cloexec_pipe(&lifeline) do lifeline = {-1, -1}})
	if lifeline[0] < 0 do return -1
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "prime-odin", "--reap", s.path)
	append(&argv, ..s.argv)
	return launch("/proc/self/exe", argv[:], s.env, s.stdio, {lifeline[0]}, s.dir, {.Session})
}

// The terminal signal of a contained child (spawn): its reaper ends everything it holds,
// then exits. pid must not have been reaped yet.
end_group :: proc(pid: posix.pid_t) {
	posix.kill(pid, .SIGTERM)
}

@(private = "file")
Launch_Flag :: enum {
	Session, // a new session (and process group) led by the child
	Group,   // a new process group led by the child
	Inherit, // stdio given as -1 is inherited rather than /dev/null
}

// posix_spawn of path: stdio onto 0-2, keep onto 3, 4, ... in order, every other descriptor
// closed; the child starts with no signal blocked and default dispositions for the ones a
// reaper handles.
@(private = "file")
launch :: proc(path: cstring, argv: []cstring, env: [^]cstring, stdio: [3]posix.FD, keep: []posix.FD, dir: cstring, flags: bit_set[Launch_Flag]) -> posix.pid_t {
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	mode := POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
	if .Session in flags do mode |= POSIX_SPAWN_SETSID
	if .Group in flags do mode |= POSIX_SPAWN_SETPGROUP
	none, defaults: posix.sigset_t
	posix.sigemptyset(&none)
	posix.sigemptyset(&defaults)
	for sig in REAPER_SIGNALS do posix.sigaddset(&defaults, sig)
	ready := posix_spawnattr_setflags(&attributes, mode) == 0 &&
		posix_spawnattr_setsigmask(&attributes, &none) == 0 && posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
	for fd, i in stdio {
		if fd < 0 && .Inherit not_in flags do ready = ready && posix_spawn_file_actions_addopen(&actions, c.int(i), "/dev/null", c.int(2) /* O_RDWR */, 0) == 0
		else if fd >= 0 && int(fd) != i do ready = ready && posix_spawn_file_actions_adddup2(&actions, c.int(fd), c.int(i)) == 0
	}
	for fd, i in keep {
		if fd >= 0 do ready = ready && posix_spawn_file_actions_adddup2(&actions, c.int(fd), c.int(3 + i)) == 0
	}
	ready = ready && posix_spawn_file_actions_addclosefrom_np(&actions, c.int(3 + len(keep))) == 0
	if dir != nil do ready = ready && posix_spawn_file_actions_addchdir_np(&actions, dir) == 0
	pid: posix.pid_t
	argv_nil := make([]cstring, len(argv) + 1, context.temp_allocator)
	copy(argv_nil, argv)
	if !ready || posix.posix_spawn(&pid, path, &actions, &attributes, raw_data(argv_nil), env) != .NONE do return -1
	return pid
}

// --- the reaper -----------------------------------------------------------------------------
// `prime-odin --reap path argv...`, started by spawn for a contained child with the lifeline
// as descriptor 3: it becomes a child subreaper (PR_SET_CHILD_SUBREAPER), so every orphaned
// descendant of the child is reparented to it rather than escaping, starts path with argv
// (stdio inherited, no other descriptor, in a process group of its own) and waits. When the
// child exits, the host sends SIGTERM (end_group, a stop or a close) or the host is gone
// (the lifeline hangs up; data written to it is ignored), it kills the child's group and
// then every process still under it, the whole tree at once (stopped, then killed), pass
// after pass while a pass finds one it had not signalled, and exits as the child did (its
// status, or its signal re-raised). A descendant only escapes by killing the reaper itself,
// by asking another service to run it (cron, systemd-run, at) or by gaining another user's
// identity: :shell has the user's authority (capabilities.odin).
@(private = "file")
REAPER_SIGNALS :: [?]posix.Signal{.SIGCHLD, .SIGTERM, .SIGHUP, .SIGINT}
@(private = "file")
reap_stop: bool
@(private = "file")
REAP_GRACE :: time.Second

reap_main :: proc(args: []string) -> int {
	if len(args) < 2 do return 127
	lifeline := posix.FD(3)
	blocked: posix.sigset_t
	posix.sigemptyset(&blocked)
	for sig in REAPER_SIGNALS do posix.sigaddset(&blocked, sig)
	posix.sigprocmask(.BLOCK, &blocked, nil)
	// Delivered only inside ppoll, which they interrupt.
	libc.signal(libc.SIGTERM, proc "c" (_: i32) {sync.atomic_store(&reap_stop, true)})
	libc.signal(1 /* SIGHUP */, proc "c" (_: i32) {sync.atomic_store(&reap_stop, true)})
	libc.signal(libc.SIGINT, proc "c" (_: i32) {sync.atomic_store(&reap_stop, true)})
	libc.signal(17 /* SIGCHLD */, proc "c" (_: i32) {})
	if linux.prctl(36 /* PR_SET_CHILD_SUBREAPER */, 1, 0, 0, 0) != .NONE do return 127
	argv := make([]cstring, len(args) - 1)
	for arg, i in args[1:] do argv[i] = strings.clone_to_cstring(arg)
	child := launch(strings.clone_to_cstring(args[0]), argv, posix.environ, {0, 1, 2}, {}, nil, {.Group, .Inherit})
	if child < 0 do return 127
	// The child's output pipe ends when the child and its descendants have closed it.
	null := posix.open("/dev/null", {.RDWR})
	for fd in 0 ..< 3 do posix.dup2(null, posix.FD(fd))
	posix.close(null)
	status: c.int
	exited := false
	unblocked: linux.Sig_Set
	for !exited {
		// Only a hang-up (always reported) wakes it: the host is gone.
		poll := [1]linux.Poll_Fd{{fd = linux.Fd(lifeline), events = {}}}
		if n, _ := linux.ppoll(poll[:], nil, &unblocked); n > 0 do break
		if sync.atomic_load(&reap_stop) do break
		exited, _ = reap_children(child, &status)
	}
	if !exited do posix.kill(-child, .SIGKILL) // not yet reaped: its group id is still its own
	// After its last kill it waits up to REAP_GRACE for what it killed to die and reach it, so
	// it reaps them all; what is left then cannot be signalled or is stuck in the kernel.
	signalled := make(map[posix.pid_t]bool)
	grace := time.time_add(time.now(), REAP_GRACE)
	for {
		found, left := reap_children(child, &status)
		if found do exited = true
		if !left do break
		if kill_descendants(&signalled) do grace = time.time_add(time.now(), REAP_GRACE)
		else if time.diff(time.now(), grace) <= 0 do break
		pause := linux.Time_Spec{time_nsec = 10 * 1000 * 1000}
		linux.ppoll(nil, &pause, &unblocked)
	}
	if exited && posix.WIFEXITED(status) do return int(posix.WEXITSTATUS(status))
	// Ended by a signal (or never reaped: killed): end the same way, so the host sees what
	// the child saw.
	sig := posix.WTERMSIG(status) if exited else .SIGKILL
	no_core := posix.rlimit{}
	posix.setrlimit(.CORE, &no_core)
	posix.signal(posix.Signal(sig), auto_cast posix.SIG_DFL)
	posix.sigprocmask(.UNBLOCK, &blocked, nil)
	posix.kill(posix.getpid(), posix.Signal(sig))
	return 128 + int(sig)
}

// Reaps every child that has exited: whether child was one of them (its status then set),
// and whether any child is left.
@(private = "file")
reap_children :: proc(child: posix.pid_t, status: ^c.int) -> (found, left: bool) {
	for {
		st: c.int
		pid := posix.waitpid(-1, &st, {.NOHANG})
		if pid <= 0 do return found, pid == 0
		if pid == child {
			status^ = st
			found = true
		}
	}
}

// Stops, then kills, every descendant of this process (orphans included: it is their
// subreaper), the whole tree in one pass so that no chain of processes outruns it, skipping
// zombies; whether it signalled one it had not signalled before (signalled records them).
// A process forked during the pass is under one this pass stopped, so the next pass finds it.
@(private = "file")
kill_descendants :: proc(signalled: ^map[posix.pid_t]bool) -> (progress: bool) {
	defer free_all(context.temp_allocator)
	self := posix.getpid()
	parents := make(map[posix.pid_t]posix.pid_t, context.temp_allocator)
	dir := posix.opendir("/proc")
	if dir == nil do return false
	path_buf: [64]u8
	stat_buf: [512]u8
	for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
		name := string(cstring(&entry.d_name[0]))
		pid, is_pid := strconv.parse_int(name, 10)
		if !is_pid do continue
		path := fmt.bprintf(path_buf[:], "/proc/%s/stat\x00", name)
		fd := posix.open(cstring(raw_data(path)), {})
		if fd < 0 do continue
		n := posix.read(fd, &stat_buf[0], len(stat_buf))
		posix.close(fd)
		if n <= 0 do continue
		// pid (comm) state ppid ...: comm may hold spaces and parentheses, so after the last ')'.
		text := string(stat_buf[:n])
		close := strings.last_index_byte(text, ')')
		if close < 0 do continue
		fields := strings.fields(text[close + 1:], context.temp_allocator)
		if len(fields) < 2 || fields[0] == "Z" do continue
		if parent, parent_ok := strconv.parse_int(fields[1], 10); parent_ok do parents[posix.pid_t(pid)] = posix.pid_t(parent)
	}
	posix.closedir(dir)
	// A process is a descendant when its chain of parents reaches this process.
	under := make(map[posix.pid_t]bool, context.temp_allocator)
	descends :: proc(pid, self: posix.pid_t, parents: map[posix.pid_t]posix.pid_t, under: ^map[posix.pid_t]bool) -> bool {
		if known, seen := under[pid]; seen do return known
		under[pid] = false // a cycle (a reused pid mid-scan) ends here
		parent, has := parents[pid]
		result := has && (parent == self || descends(parent, self, parents, under))
		under[pid] = result
		return result
	}
	tree := make([dynamic]posix.pid_t, context.temp_allocator)
	for pid in parents do if descends(pid, self, parents, &under) do append(&tree, pid)
	for pid in tree do posix.kill(pid, .SIGSTOP)
	for pid in tree {
		if posix.kill(pid, .SIGKILL) != .OK || signalled[pid] do continue
		signalled[pid] = true
		progress = true
	}
	return
}

Stopped :: enum {
	No, Timed_Out, Cancelled,
}

// Waits for pid, a contained child (spawn), until it exits, the deadline passes or the
// work is cancelled (interrupted()), reading output meanwhile when given (into sink, at
// most limit bytes; cut says more came) until it is drained or quiet after the exit. What
// the child left behind ends with it in every case (its reaper) and it is reaped; output is
// closed.
wait_group :: proc(pid: posix.pid_t, deadline: time.Time, output: posix.FD = -1, sink: ^strings.Builder = nil, limit := 0) -> (status: c.int, stopped: Stopped, cut: bool) {
	exited := false
	chunk: [16 * 1024]u8
	for {
		if !exited && posix.waitpid(pid, &status, {.NOHANG}) == pid do exited = true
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
			if exited do break // a writer its reaper could not end keeps the pipe open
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
		end_group(pid)
		for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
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
POSIX_SPAWN_SETPGROUP :: c.short(0x02)
@(private = "file")
POSIX_SPAWN_SETSIGDEF :: c.short(0x04)
@(private = "file")
POSIX_SPAWN_SETSIGMASK :: c.short(0x08)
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
	posix_spawnattr_setsigmask :: proc(attributes: ^Spawn_Attributes, mask: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attributes: ^Spawn_Attributes, defaults: ^posix.sigset_t) -> c.int ---
}
