package main

// Processes the host starts. Commands with the user's authority (spawn_grouped) and the
// one loop that runs one to its end and captures its output (run_command: a cell's bash
// and run, models.yml commands); eval workers (spawn_worker); command output kept within a
// reply's budget (Capture).
//
// Long-lived helper processes for host Janet (MCP and LSP stdio servers): started in their own
// process group with the host environment (provider secrets were removed at startup)
// plus the given variables, stdin and stdout piped, stderr discarded. Sends and reads
// wait on their own thread (offload.odin), so the calling fiber is suspended and the
// event loop runs on; they wait at most their timeout and observe SIGINT. One send or
// read per process at a time; closing kills the whole group.
//   (native/process-open argv env cwd &opt {:expand true})   -> id
//     env: {"NAME" "value"}, cwd: string or nil. With :expand (MCP's stdio servers), OMP's
//     ${NAME} / ${NAME:-default} references in argv, the env values and cwd are expanded
//     here (credentials.odin expand_env_references), and an env value may be {:env NAME},
//     the value of this process's NAME (unset: refused); Janet holds only the templates.
//   (native/process-send id bytes)       -> true | :timeout (not reading) | :closed | :cancelled
//   (native/process-line id seconds)     -> line | :timeout | :closed | :cancelled
//   (native/process-frame id seconds)    -> body | :timeout | :closed | :cancelled
//     one message framed by a "Content-Length: N" header block (LSP, DAP); a stream
//     whose header block has no length, or a body beyond MAX_PROCESS_LINE, is :closed.
//   (native/process-close id)            -> nil
import "base:runtime"
import c "core:c"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

// A pipe whose ends no other child inherits (dup2 onto 0-2 clears the flag in a child).
cloexec_pipe :: proc(fds: ^[2]posix.FD) -> bool {
	raw: [2]linux.Fd
	if linux.pipe2(&raw, {.CLOEXEC}) != .NONE do return false
	fds^ = {posix.FD(raw[0]), posix.FD(raw[1])}
	return true
}

// Every process group spawn_grouped started and end_group has not reaped yet: what the host
// kills when it exits (end_all_groups), so no command, job or helper outlives it. Slots
// are claimed and released atomically (commands start on several threads), and the exit
// path reads them in a signal handler.
@(private = "file")
MAX_GROUPS :: 4096
@(private = "file")
live_groups: [MAX_GROUPS]posix.pid_t // 0 free, -1 claimed while spawning

// Kills every live group. Async-signal-safe: the host's exits call it, normal (main), by
// SIGINT, SIGTERM or SIGHUP (transport.odin interrupt, terminal.odin terminate) and by a
// crash.
end_all_groups :: proc "contextless" () {
	for i in 0 ..< MAX_GROUPS {
		if pid := sync.atomic_load(&live_groups[i]); pid > 0 do posix.kill(-pid, .SIGKILL)
	}
}

// Kills pid's group and reaps its leader, the one way a group ends: whatever the leader
// left in the group ends with it. The group leaves the live set before it is reaped, so
// end_all_groups never signals a reused id. Its wait status.
end_group :: proc(pid: posix.pid_t) -> (status: c.int) {
	posix.kill(-pid, .SIGKILL)
	for i in 0 ..< MAX_GROUPS {
		if sync.atomic_load(&live_groups[i]) == pid {
			sync.atomic_store(&live_groups[i], 0)
			break
		}
	}
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return
}

// Whether the leader has exited, without reaping it (its group id stays the host's).
leader_exited :: proc(pid: posix.pid_t) -> bool {
	info: linux.Sig_Info
	err := linux.waitid(.PID, linux.Id(pid), &info, {.WEXITED, .WNOHANG, .WNOWAIT}, nil)
	return err == .NONE && info.pid != 0
}

// The one way the host starts a command with the user's authority (a cell's commands and
// jobs, helper processes, git, models.yml commands): /bin/sh with argv and envp as the
// leader of a new session (process group) in dir, the given stdin (-1: /dev/null), stdout
// and stderr (-1: /dev/null), no other descriptor; dir "" keeps the host's working
// directory. The pid, or -1 (also when MAX_GROUPS run). The group is live until
// end_group reaps it.
// Spawned with posix_spawn (glibc: clone with CLONE_VM|CLONE_VFORK), not fork: the
// host's memory is not copied or made copy-on-write, so a large host (the daemon, with
// many sessions) spawns as cheaply as a small one, and concurrent cells do not
// serialize on copying its page tables.
spawn_grouped :: proc(argv, envp: [^]cstring, dir: string, stdin, stdout, stderr: posix.FD) -> posix.pid_t {
	slot := -1
	for i in 0 ..< MAX_GROUPS {
		if _, claimed := sync.atomic_compare_exchange_strong(&live_groups[i], 0, -1); claimed {
			slot = i
			break
		}
	}
	if slot < 0 do return -1
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	ready := posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID) == 0 &&
		(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", c.int(0) /* O_RDONLY */, 0) == 0 if stdin < 0 else posix_spawn_file_actions_adddup2(&actions, c.int(stdin), 0) == 0) &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stdout), 1) == 0 &&
		(posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", c.int(1) /* O_WRONLY */, 0) == 0 if stderr < 0 else posix_spawn_file_actions_adddup2(&actions, c.int(stderr), 2) == 0) &&
		posix_spawn_file_actions_addclosefrom_np(&actions, 3) == 0 &&
		(dir == "" || posix_spawn_file_actions_addchdir_np(&actions, strings.clone_to_cstring(dir, context.temp_allocator)) == 0)
	pid: posix.pid_t
	if !ready || posix.posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp) != .NONE do pid = 0
	sync.atomic_store(&live_groups[slot], pid)
	return pid if pid > 0 else -1
}

// A cell's background job (jobs.odin): /bin/sh -c command in root, stdin from /dev/null,
// stdout and stderr into the returned pipe.
spawn_shell :: proc(policy: Policy, command: string) -> (posix.pid_t, posix.FD) {
	fds: [2]posix.FD
	if !cloexec_pipe(&fds) do return -1, -1
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	pid := spawn_grouped(raw_data(argv[:]), posix.environ, policy.root, -1, fds[1], fds[1])
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return -1, -1
	}
	return pid, fds[0]
}

// Which of a command's streams run_command reads (into its sink) through a pipe: stdout,
// stdout and stderr merged (stream 0), or each through its own (streams 0 and 1).
Piped :: enum {
	None, Stdout, Both, Separate,
}

Run_End :: enum {
	Exited, Not_Started, Cancelled, Timed_Out, Output_Limit,
}

// What receives a command's output as it arrives; false stops the command (Output_Limit).
Sink :: #type proc(data: rawptr, stream: int, bytes: []u8) -> bool

// The one "start, wait, capture" loop (a cell's bash and run, models.yml "!command"):
// argv started by spawn_grouped, with what piped names handed to sink as it arrives (the
// other streams as given). It ends once the command has exited and its output is drained
// (a writer that left the group and keeps the pipe open is not waited for), on
// cancellation (SIGINT), at deadline, or when the sink takes no more, when the group is
// killed. Whatever the command left in its group ends with it. code: the exit status,
// or -signal.
run_command :: proc(argv, envp: [^]cstring, dir: string, stdin, stdout, stderr: posix.FD, piped: Piped, deadline: time.Time, sink: Sink = nil, data: rawptr = nil) -> (code: int, end: Run_End) {
	stdout, stderr := stdout, stderr
	outputs := [2]posix.FD{-1, -1}
	for i in 0 ..< (2 if piped == .Separate else 1 if piped != .None else 0) {
		fds: [2]posix.FD
		if !cloexec_pipe(&fds) {
			for fd in outputs do if fd >= 0 do posix.close(fd)
			if i > 0 do posix.close(stdout)
			return 0, .Not_Started
		}
		outputs[i] = fds[0]
		if i == 0 do stdout = fds[1]
		else do stderr = fds[1]
	}
	if piped == .Both do stderr = stdout
	pid := spawn_grouped(argv, envp, dir, stdin, stdout, stderr)
	if outputs[0] >= 0 do posix.close(stdout)
	if outputs[1] >= 0 do posix.close(stderr)
	defer for fd in outputs do if fd >= 0 do posix.close(fd)
	if pid < 0 do return 0, .Not_Started
	exited := false
	chunk: [16 * 1024]u8
	for {
		if !exited && leader_exited(pid) {
			exited = true
			posix.kill(-pid, .SIGKILL) // the leader is a zombie: its group id is still ours
		}
		if exited && outputs == {-1, -1} do break
		if interrupted() do end = .Cancelled
		else if time.diff(time.now(), deadline) <= 0 do end = .Timed_Out
		if end != .Exited do break
		if outputs == {-1, -1} {
			time.sleep(2 * time.Millisecond)
			continue
		}
		pfds: [2]posix.pollfd
		for fd, i in outputs do pfds[i] = {fd = fd, events = {.IN}} // a negative fd is ignored
		if posix.poll(&pfds[0], 2, 50) <= 0 {
			if exited do break
			continue
		}
		for &fd, i in outputs {
			if fd < 0 || pfds[i].revents == {} do continue
			n := posix.read(fd, &chunk[0], len(chunk))
			if n > 0 {
				if !sink(data, i, chunk[:n]) do end = .Output_Limit
			} else if n == 0 || posix.errno() != .EINTR {
				posix.close(fd)
				fd = -1
			}
		}
		if end != .Exited do break
	}
	status := end_group(pid)
	return int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -int(posix.WTERMSIG(status)), end
}

// Starts this executable as a worker (or image builder) the same way: posix_spawn, so a
// large host does not copy its page tables; the given stdin, stdout and stderr, the
// image's sealed memfd as descriptor 3 when given, no other descriptor, and only
// OMP_WORKER=1 in the environment (no credentials).
spawn_worker :: proc(command: []string, stdin, stdout, stderr: posix.FD, image: ^Worker_Image = nil) -> (os.Process, bool) {
	argv := make([]cstring, len(command) + 1, context.temp_allocator)
	for arg, i in command do argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
	env := [?]cstring{"OMP_WORKER=1", nil}
	// An embedded image (agent_image.odin) is not handed over: the worker has its own copy.
	image_fd := image != nil && image.memfd >= 0
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	ready := posix_spawn_file_actions_adddup2(&actions, c.int(stdin), 0) == 0 &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stdout), 1) == 0 &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stderr), 2) == 0 &&
		(!image_fd || posix_spawn_file_actions_adddup2(&actions, c.int(image.memfd), 3) == 0) &&
		posix_spawn_file_actions_addclosefrom_np(&actions, 4 if image_fd else 3) == 0
	pid: posix.pid_t
	if !ready || posix.posix_spawn(&pid, "/proc/self/exe", &actions, &attributes, raw_data(argv), raw_data(env[:])) != .NONE {
		return {}, false
	}
	process, _ := os.process_open(int(pid))
	return process, true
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

// Command output as a reply keeps it, within limit bytes: the one capture policy of
// commands. Eliding (a cell's bash, whose output is read): the first and the last limit/2
// bytes, what lies between replaced by "\n[output truncated: N bytes in L lines elided]\n",
// while the command runs on. Whole (run, whose output is data such as a patch): all of it,
// or, once the command writes more, nothing: capture_add is false, and run_command stops
// the command (Output_Limit). Temporary memory, unless made with another allocator (a
// background job's, jobs.odin: capture_free releases it); capture_text's result is
// always temporary.
Capture :: struct {
	limit:        int,
	whole:        bool,
	head:         strings.Builder,
	tail:         [dynamic]u8,
	elided_bytes: int,
	elided_lines: int,
}

capture_make :: proc(limit: int, whole := false, allocator := context.temp_allocator) -> Capture {
	return {limit = limit, whole = whole, head = strings.builder_make(allocator), tail = make([dynamic]u8, allocator)}
}

capture_free :: proc(capture: ^Capture) {
	strings.builder_destroy(&capture.head)
	delete(capture.tail)
}

capture_add :: proc(capture: ^Capture, data: []u8) -> bool {
	if capture.whole {
		if strings.builder_len(capture.head) + len(data) > capture.limit do return false
		strings.write_bytes(&capture.head, data)
		return true
	}
	take := min(len(data), capture.limit / 2 - strings.builder_len(capture.head))
	if take > 0 do strings.write_bytes(&capture.head, data[:take])
	append(&capture.tail, ..data[max(take, 0):])
	if len(capture.tail) > capture.limit do capture_trim(capture)
	return true
}

// Keeps at most half the budget of tail, dropping (and counting) the oldest bytes.
@(private = "file")
capture_trim :: proc(capture: ^Capture) {
	keep := capture.limit / 2
	if len(capture.tail) <= keep do return
	drop := len(capture.tail) - keep
	capture.elided_bytes += drop
	capture.elided_lines += strings.count(string(capture.tail[:drop]), "\n")
	remove_range(&capture.tail, 0, drop)
}

capture_text :: proc(capture: ^Capture) -> string {
	capture_trim(capture)
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, strings.to_string(capture.head))
	if capture.elided_bytes > 0 {
		strings.write_string(&out, "\n[output truncated: ")
		strings.write_int(&out, capture.elided_bytes)
		strings.write_string(&out, " bytes in ")
		strings.write_int(&out, capture.elided_lines)
		strings.write_string(&out, " lines elided]\n")
	}
	strings.write_bytes(&out, capture.tail[:])
	return strings.to_string(out)
}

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
	unavailable := janet_wrap_nil() // an {:env NAME} reference that is not set
	id: i32
	{
		defer free_all(context.temp_allocator)
		janet_arity(argc, 3, 4)
		expand := argc > 3 && janet_truthy(jfield(argv[3], "expand")) != 0
		words: [^]Janet
		count: i32
		if janet_indexed_view(argv[0], &words, &count) == 0 || count < 1 do refusal = "native/process-open: expected (argv env cwd)"
		args := make([dynamic]cstring, context.temp_allocator)
		append(&args, "sh", "-c", `exec "$0" "$@"`)
		for i in 0 ..< count {
			word, ok := jbytes(words[i])
			if !ok || strings.index_byte(word, 0) >= 0 do refusal = "native/process-open: argv must be strings"
			if expand do word = expand_env_references(word)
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
				if expand && value_ok {
					value = expand_env_references(value)
				} else if expand && (jis(extra[i].value, .Table) || jis(extra[i].value, .Struct)) {
					variable, variable_ok := jbytes(jfield(extra[i].value, "env"))
					found := false
					if variable_ok do value, found = os.lookup_env(variable, context.temp_allocator)
					value_ok = found
					if !found && name_ok && jis(unavailable, .Nil) {
						unavailable = jstring(strings.concatenate({"the MCP stdio environment reference for '", name, "' is unavailable"}, context.temp_allocator))
					}
				}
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
		dir, _ := jbytes(argv[2])
		if expand && dir != "" do dir = expand_env_references(dir)
		if refusal == nil && len(helpers) >= MAX_PROCESSES do refusal = "native/process-open: too many processes"
		if refusal == nil && jis(unavailable, .Nil) {
			id, refusal = start_helper(raw_data(args[:]), raw_data(env[:]), dir)
		}
	}
	if !jis(unavailable, .Nil) do janet_panicv(unavailable)
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_integer(id)
}

@(private = "file")
start_helper :: proc(argv, envp: [^]cstring, dir: string) -> (i32, cstring) {
	input, output: [2]posix.FD
	if !cloexec_pipe(&input) do return 0, "native/process-open: cannot create pipes"
	if !cloexec_pipe(&output) {
		posix.close(input[0])
		posix.close(input[1])
		return 0, "native/process-open: cannot create pipes"
	}
	pid := spawn_grouped(argv, envp, dir, input[0], output[1], -1)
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

native_process_frame :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	h := helper_of(argv[0])
	if h == nil || !jis(argv[1], .Number) do janet_panic("native/process-frame: expected (id seconds) of an open process")
	if h.busy do janet_panic("native/process-frame: the process is in use")
	io := new(Helper_IO, runtime.heap_allocator())
	io^ = {helper = h, framed = true, deadline = time.time_add(time.now(), time.Duration(clamp(janet_unwrap_number(argv[1]), 0, 3600) * f64(time.Second)))}
	h.busy = true
	await_thread(helper_io, helper_result, io)
}

// The body of the first complete Content-Length frame in pending: (body start, body
// length, true), or ok false while incomplete; malformed when the header block has no
// usable length.
@(private = "file")
pending_frame :: proc(pending: []u8) -> (start, size: int, ok, malformed: bool) {
	text := string(pending)
	end := strings.index(text, "\r\n\r\n")
	if end < 0 do return
	size = -1
	headers := text[:end]
	for line in strings.split_lines_iterator(&headers) {
		colon := strings.index_byte(line, ':')
		if colon < 0 || !strings.equal_fold(strings.trim_space(line[:colon]), "content-length") do continue
		value, parsed := strconv.parse_int(strings.trim_space(line[colon + 1:]), 10)
		if parsed && value >= 0 do size = value
	}
	if size < 0 || size > MAX_PROCESS_LINE do return 0, 0, false, true
	start = end + 4
	return start, size, len(pending) >= start + size, false
}

// One send or line read, done on its own thread; data is what to send, then the line.
@(private = "file")
Helper_IO :: struct {
	helper:   ^Helper,
	send:     bool,
	deadline: time.Time,
	data:     []u8,
	framed:   bool, // read one Content-Length frame instead of a line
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
		if io.framed {
			start, size, complete, malformed := pending_frame(h.pending[:])
			if malformed {
				io.outcome = "closed"
				return
			}
			if complete {
				io.data = make([]u8, size, runtime.heap_allocator())
				copy(io.data, h.pending[start:start + size])
				remove_range(&h.pending, 0, start + size)
				return
			}
		} else if newline := strings.index_byte(string(h.pending[:]), '\n'); newline >= 0 {
			io.data = make([]u8, newline, runtime.heap_allocator())
			copy(io.data, h.pending[:newline])
			remove_range(&h.pending, 0, newline + 1)
			return
		}
		switch {
		case len(h.pending) > MAX_PROCESS_LINE + 4096: io.outcome = "closed"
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
	posix.close(h.to)
	posix.close(h.from)
	end_group(h.pid)
	delete(h.pending)
	free(h)
}
