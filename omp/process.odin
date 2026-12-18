package main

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
	pid := spawn_grouped("/bin/sh", argv, envp, dir, input[0], output[1], -1)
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
	posix.kill(-h.pid, .SIGKILL)
	posix.close(h.to)
	posix.close(h.from)
	status: c.int
	for posix.waitpid(h.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	delete(h.pending)
	free(h)
}
