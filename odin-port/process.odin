package main

// Long-lived helper processes for host Janet (MCP stdio servers): started in their own
// process group with the host environment (provider secrets were removed at startup)
// plus the given variables, stdin and stdout piped, stderr discarded. Reads wait with
// a timeout and observe SIGINT; closing kills the whole group.
//   (native/process-open argv env cwd)   -> id        env: {"NAME" "value"}, cwd: string or nil
//   (native/process-send id bytes)       -> true      raises once the process is gone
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
	pid := posix.fork()
	if pid == 0 {
		posix.setsid()
		null := posix.open("/dev/null", {.WRONLY})
		posix.dup2(input[0], 0)
		posix.dup2(output[1], 1)
		posix.dup2(null, 2)
		linux.close_range(3, max(linux.Fd), {})
		if dir != nil && posix.chdir(dir) != .OK do posix._exit(126)
		posix.execve("/bin/sh", argv, envp)
		posix._exit(127)
	}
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
	// A process that stops reading cannot hold the host: writes wait at most
	// SEND_TIMEOUT and end on SIGINT.
	rest := transmute([]u8)data
	stop := time.time_add(time.now(), SEND_TIMEOUT)
	sync.atomic_store(&cancel_requested, false)
	sync.atomic_store(&cell_active, true)
	defer sync.atomic_store(&cell_active, false)
	for len(rest) > 0 {
		if sync.atomic_load(&cancel_requested) do janet_panic("native/process-send: cancelled")
		if time.diff(time.now(), stop) <= 0 do janet_panic("native/process-send: the process is not reading")
		pfd := posix.pollfd{fd = h.to, events = {.OUT}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.write(h.to, raw_data(rest), c.size_t(len(rest)))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if n <= 0 do janet_panic("native/process-send: the process is gone")
		rest = rest[n:]
	}
	return janet_wrap_boolean(1)
}

native_process_line :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	h := helper_of(argv[0])
	if h == nil || !jis(argv[1], .Number) do janet_panic("native/process-line: expected (id seconds) of an open process")
	deadline := time.time_add(time.now(), time.Duration(clamp(janet_unwrap_number(argv[1]), 0, 3600) * f64(time.Second)))
	sync.atomic_store(&cancel_requested, false)
	sync.atomic_store(&cell_active, true)
	defer sync.atomic_store(&cell_active, false)
	chunk: [64 * 1024]u8
	for {
		if newline := strings.index_byte(string(h.pending[:]), '\n'); newline >= 0 {
			line := jstring(string(h.pending[:newline]))
			remove_range(&h.pending, 0, newline + 1)
			return line
		}
		if len(h.pending) > MAX_PROCESS_LINE do return jkeyword("closed")
		if sync.atomic_load(&cancel_requested) do return jkeyword("cancelled")
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do return jkeyword("timeout")
		pfd := posix.pollfd{fd = h.from, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100))) <= 0 do continue
		n := posix.read(h.from, &chunk[0], len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return jkeyword("closed")
		append(&h.pending, ..chunk[:n])
	}
}

native_process_close :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	if h := helper_of(argv[0]); h != nil {
		delete_key(&helpers, i32(janet_unwrap_number(argv[0])))
		posix.kill(-h.pid, .SIGKILL)
		posix.close(h.to)
		posix.close(h.from)
		status: c.int
		for posix.waitpid(h.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
		delete(h.pending)
		free(h)
	}
	return janet_wrap_nil()
}
