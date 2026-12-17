package main

// Persistent sandboxed evaluation sessions: one worker process per session keeps
// definitions across cells. The worker loads the trusted files, enables the sandbox,
// then serves cells over stdin/stdout with a native loop. Every reply frame starts
// with a nonce only native code knows, so cell code printing to stdout cannot forge a
// reply. The parent bounds each cell by wall clock and reply size; a cell that
// exceeds either, crashes the worker, breaks the framing or is cancelled ends the
// session, and the next evaluation starts a fresh one.
//
//   (native/session-open files limits)    -> session id   limits: {:memory-mb n}
//   (native/session-eval id source secs)  -> {:reply s} | {:error s :reset true :cancelled bool}
//   (native/session-close id)             -> nil
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

MAX_CELL_SOURCE :: 4 * 1024 * 1024
MAX_REPLY :: 1024 * 1024
SESSION_CPU_SECONDS :: 3600 // per worker lifetime; cells are bounded by wall clock

@(private = "file")
Session :: struct {
	process: os.Process,
	to:      ^os.File,
	from:    ^os.File,
	nonce:   string,
}

@(private = "file")
sessions: map[i32]^Session
@(private = "file")
next_session: i32
cell_active: bool

@(private = "file")
end_session :: proc(id: i32) {
	s, found := sessions[id]
	if !found do return
	delete_key(&sessions, id)
	_ = os.process_kill(s.process)
	os.close(s.to)
	os.close(s.from)
	_, _ = os.process_wait(s.process)
	delete(s.nonce)
	free(s)
}

@(private = "file")
write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	rest := data
	for len(rest) > 0 {
		n := posix.write(fd, raw_data(rest), c.size_t(len(rest)))
		if n <= 0 do return false
		rest = rest[n:]
	}
	return true
}

native_session_open :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	entries: [^]Janet
	count: i32
	if janet_indexed_view(argv[0], &entries, &count) == 0 do janet_panic("native/session-open: expected (files limits)")
	memory := 512
	if m := jfield(argv[1], "memory-mb"); jis(m, .Number) do memory = clamp(int(janet_unwrap_number(m)), 16, MAX_LIMITS.memory_mb)

	refusal: cstring
	id: i32
	{
		defer free_all(context.temp_allocator)
		nonce_bytes: [16]u8
		crypto.rand_bytes(nonce_bytes[:])
		nonce := string(hex.encode(nonce_bytes[:], context.allocator))
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "/proc/self/exe", "--session", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(memory), 10))
		for i in 0 ..< count {
			path, ok := jbytes(entries[i])
			if !ok do refusal = "native/session-open: files must be strings"
			append(&command, strings.clone(path, context.temp_allocator))
		}
		in_r, in_w, err1 := os.pipe()
		out_r, out_w, err2 := os.pipe()
		if refusal == nil && (err1 != nil || err2 != nil) do refusal = "native/session-open: cannot create pipes"
		process: os.Process
		if refusal == nil {
			// Cell stderr is discarded: it must neither corrupt frames nor reach the terminal.
			null, null_err := os.open("/dev/null", {.Write})
			start_err: os.Error = null_err
			if null_err == nil {
				process, start_err = os.process_start({command = command[:], env = {"PRIME_WORKER=1"},
					stdin = in_r, stdout = out_w, stderr = null})
				os.close(null)
			}
			if start_err != nil do refusal = "native/session-open: cannot start worker"
		}
		os.close(in_r)
		os.close(out_w)
		if refusal == nil {
			line := strings.concatenate({nonce, "\n"}, context.temp_allocator)
			write_all(posix.FD(os.fd(in_w)), transmute([]u8)line)
			next_session += 1
			id = next_session
			s := new(Session)
			s^ = {process = process, to = in_w, from = out_r, nonce = nonce}
			sessions[id] = s
		} else {
			os.close(in_w)
			os.close(out_r)
			delete(nonce)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_integer(id)
}

@(private = "file")
Eval_Failure :: enum {
	None, Timeout, Cancelled, Closed, Protocol, Too_Large,
}

// Reads one "<nonce> <len>\n<reply>" frame before the deadline.
@(private = "file")
read_reply :: proc(s: ^Session, deadline: time.Time) -> (reply: string, failure: Eval_Failure) {
	buffer := make([dynamic]u8, context.temp_allocator)
	fd := posix.FD(os.fd(s.from))
	chunk: [64 * 1024]u8
	want := -1
	body := 0
	for {
		if want < 0 {
			if newline := strings.index_byte(string(buffer[:]), '\n'); newline >= 0 {
				header := string(buffer[:newline])
				prefix := strings.concatenate({s.nonce, " "}, context.temp_allocator)
				if !strings.has_prefix(header, prefix) do return "", .Protocol
				n, ok := strconv.parse_int(header[len(prefix):], 10)
				if !ok || n < 0 do return "", .Protocol
				if n > MAX_REPLY do return "", .Too_Large
				want, body = n, newline + 1
			} else if len(buffer) > len(s.nonce) + 32 {
				return "", .Protocol
			}
		}
		if want >= 0 && len(buffer) - body >= want {
			if len(buffer) - body > want do return "", .Protocol
			return string(buffer[body:body + want]), .None
		}
		if sync.atomic_load(&cancel_requested) do return "", .Cancelled
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do return "", .Timeout
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		ready := posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100)))
		if ready <= 0 do continue
		n := posix.read(fd, &chunk[0], len(chunk))
		if n <= 0 do return "", .Closed
		append(&buffer, ..chunk[:n])
	}
}

native_session_eval :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 3)
	id := i32(janet_unwrap_number(argv[0]))
	source, source_ok := jbytes(argv[1])
	seconds := jis(argv[2], .Number) ? clamp(janet_unwrap_number(argv[2]), 0.1, f64(MAX_LIMITS.wall_seconds)) : 10
	s, found := sessions[id]
	if !source_ok || !jis(argv[0], .Number) || len(source) > MAX_CELL_SOURCE do janet_panic("native/session-eval: expected (id source seconds)")
	result := janet_table(3)
	if !found {
		janet_table_put(result, jkeyword("error"), jstring("session is not running"))
		janet_table_put(result, jkeyword("reset"), janet_wrap_boolean(1))
		return janet_wrap_table(result)
	}
	header := strings.concatenate({strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(source)), 10), "\n"}, context.temp_allocator)
	to := posix.FD(os.fd(s.to))
	failure := Eval_Failure.None
	reply: string
	sync.atomic_store(&cancel_requested, false)
	sync.atomic_store(&cell_active, true)
	if !write_all(to, transmute([]u8)header) || !write_all(to, transmute([]u8)source) {
		failure = .Closed
	} else {
		reply, failure = read_reply(s, time.time_add(time.now(), time.Duration(seconds * f64(time.Second))))
	}
	sync.atomic_store(&cell_active, false)
	if failure == .None {
		janet_table_put(result, jkeyword("reply"), jstring(reply))
		return janet_wrap_table(result)
	}
	end_session(id)
	message: string
	switch failure {
	case .None:
	case .Timeout: message = "cell exceeded its time limit"
	case .Cancelled: message = "cancelled"
	case .Closed: message = "session worker ended (crash or resource limit)"
	case .Protocol: message = "cell wrote to the session channel"
	case .Too_Large: message = "cell reply exceeds the size limit"
	}
	janet_table_put(result, jkeyword("error"), jstring(message))
	janet_table_put(result, jkeyword("reset"), janet_wrap_boolean(1))
	janet_table_put(result, jkeyword("cancelled"), janet_wrap_boolean(failure == .Cancelled ? 1 : 0))
	return janet_wrap_table(result)
}

native_session_close :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	if jis(argv[0], .Number) do end_session(i32(janet_unwrap_number(argv[0])))
	return janet_wrap_nil()
}

@(private = "file")
read_line :: proc(fd: posix.FD, limit: int) -> (string, bool) {
	line := make([dynamic]u8, context.temp_allocator)
	ch: u8
	for len(line) <= limit {
		if posix.read(fd, &ch, 1) != 1 do return "", false
		if ch == '\n' do return string(line[:]), true
		append(&line, ch)
	}
	return "", false
}

@(private = "file")
read_exact :: proc(fd: posix.FD, n: int) -> ([]u8, bool) {
	data := make([]u8, n)
	got := 0
	for got < n {
		r := posix.read(fd, &data[got], c.size_t(n - got))
		if r <= 0 {
			delete(data)
			return nil, false
		}
		got += int(r)
	}
	return data, true
}

// Entry point of `prime-odin --session memory-mb trusted-file...`; nonce then frames on stdin.
session_main :: proc(args: []string) -> int {
	if len(args) < 1 do return 2
	memory, ok := strconv.parse_int(args[0])
	if !ok || memory <= 0 do return 2
	if !cap_resource(.CPU, SESSION_CPU_SECONDS, 1) || !cap_resource(.AS, u64(memory) * 1024 * 1024) ||
	   !cap_resource(.FSIZE, 0) || !cap_resource(.CORE, 0) {
		return 2
	}
	nonce, nonce_ok := read_line(0, 64)
	if !nonce_ok do return 2
	nonce = strings.clone(nonce)
	env, env_ok := sandboxed_env(args[1:])
	if !env_ok do return 2
	for {
		defer free_all(context.temp_allocator)
		header, more := read_line(0, 32)
		if !more do return 0
		n, n_ok := strconv.parse_int(header, 10)
		if !n_ok || n < 0 || n > MAX_CELL_SOURCE do return 2
		source, source_ok := read_exact(0, n)
		if !source_ok do return 2
		janet_def(env, "session/source", jstring(string(source)), "Cell source for session-eval.")
		delete(source)
		out: Janet
		reply := `{"ok":false,"error":"session-eval failed"}`
		if janet_dostring(env, "(session-eval session/source)", "session", &out) == 0 {
			if text, is_text := jbytes(out); is_text do reply = strings.clone(text, context.temp_allocator)
		}
		// Stray C stdio output goes first, so the parent sees it as a protocol violation.
		libc.fflush(libc.stdout)
		frame := strings.concatenate({nonce, " ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(reply)), 10), "\n", reply}, context.temp_allocator)
		if !write_all(1, transmute([]u8)frame) do return 0
	}
}
