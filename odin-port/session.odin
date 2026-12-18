package main

// Persistent sandboxed evaluation sessions: one worker process per session keeps
// definitions across cells. The worker loads the trusted files (from their image when the
// host has a current one, image.odin; while one is being built, the worker starts with
// the first cell and waits for it), enables the sandbox,
// then serves cells over stdin/stdout with a native loop. Every reply frame starts
// with a nonce only native code knows, so cell code printing to stdout cannot forge a
// reply. The parent bounds each cell by wall clock and reply size; a cell that
// exceeds either, crashes the worker, breaks the framing or is cancelled ends the
// session, and the next evaluation starts a fresh one.
//
//   (native/session-open files limits)    -> session id
//        limits: {:memory-mb n :root dir :access :none|:read|:write|:shell}
//   (native/session-eval id source secs &opt untrusted)
//        -> {:reply s} | {:error s :reset true :cancelled bool}; an untrusted cell (its turn
//        was started by outside content) passes the trust gate (capabilities.odin)
//   (native/session-answer id ok text)    -> as session-eval; answers a hosted request,
//        or, after {:question text :kind k}, carries the human's answer (text; ok ignored)
//   (native/session-close id)             -> nil
//   (native/session-perform id secs cleanup op & args) -> reply text; performs one request
//        (bash, worktree-create/diff/remove) for a cell waiting on a hosted operation
//
// While a cell runs, the worker may send capability requests (`cap/call` in the
// worker); the host performs each under the session's policy (capabilities.odin)
// within the cell's wall clock and answers on the worker's stdin. Eval and answer run
// the cell, and the native requests it makes, on a thread of its own (offload.odin):
// the calling fiber waits while the event loop serves others. That thread alone touches
// the session until its outcome returns to the main thread; one cell per session.
//   worker -> host  "<nonce> <len>\n<reply>"  or  "<nonce> call <len>\n<request>"
//   host -> worker  "<len>\n<source>"         or  "ok|error <len>\n<result>"
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

MAX_CELL_SOURCE :: 4 * 1024 * 1024
MAX_REPLY :: 1024 * 1024
SESSION_CPU_SECONDS :: 3600 // per worker lifetime; cells are bounded by wall clock

@(private = "file")
Session :: struct {
	process: os.Process, // pid 0 until the worker starts
	to:      ^os.File,
	from:    ^os.File,
	worker_in, worker_out: ^os.File, // the worker's ends of to and from, until it starts
	command:  []string, // the worker's (heap), its image hash at [3]
	pending:  bool, // the worker starts with the first cell (its image is being built)
	nonce:    string,
	policy:   Policy,
	deadline: time.Time, // of the running cell
	awaiting: bool,      // a hosted request or a question waits for native/session-answer (counts as busy)
	running:  bool,      // a cell thread owns the session until its result is delivered
	closed:   bool,      // closed while running: the thread stops and the result frees it
	cancelled: bool,     // native/session-cancel: this session's cells stop as on SIGINT
	question: string,    // the request waiting for the human's answer, when awaiting one (heap)
	digest:   string,    // what its question showed (heap)
	asked_at: time.Time,
	questions: int,          // asked by the running cell (at most MAX_CELL_QUESTIONS)
	credited:  time.Duration, // asking time given back to the running cell's deadline
}

// A cell may ask the human this many questions, and the time they take to answer is given
// back to its wall clock up to this much: asking cannot keep a cell alive indefinitely.
MAX_CELL_QUESTIONS :: 16
MAX_QUESTION_CREDIT :: 15 * time.Minute

@(private = "file")
sessions: map[i32]^Session
@(private = "file")
next_session: i32

@(private = "file")
end_session :: proc(id: i32) {
	s, found := sessions[id]
	if !found do return
	delete_key(&sessions, id)
	if s.process.pid > 0 do _ = os.process_kill(s.process)
	if s.running {
		// The worker is gone, so the cell thread finishes promptly and frees the session.
		sync.atomic_store(&s.closed, true)
		return
	}
	free_session(s)
}

// A cell waiting for host Janet's answer is work in flight: SIGINT cancels it rather
// than exiting while, say, its subagents run.
@(private = "file")
set_awaiting :: proc(s: ^Session, awaiting: bool) {
	if s.awaiting != awaiting do sync.atomic_add(&natives_busy, 1 if awaiting else -1)
	s.awaiting = awaiting
}

@(private = "file")
free_session :: proc(s: ^Session) {
	set_awaiting(s, false)
	if s.process.pid > 0 do _ = os.process_kill(s.process)
	if s.to != nil do os.close(s.to)
	if s.from != nil do os.close(s.from)
	if s.worker_in != nil do os.close(s.worker_in)
	if s.worker_out != nil do os.close(s.worker_out)
	if s.process.pid > 0 do _, _ = os.process_wait(s.process)
	for part in s.command do delete(part, runtime.heap_allocator())
	delete(s.command, runtime.heap_allocator())
	delete(s.nonce)
	delete(s.question, runtime.heap_allocator())
	delete(s.digest, runtime.heap_allocator())
	release_policy(s.policy)
	free(s)
}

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
		policy, policy_refusal := parse_policy(argv[1])
		refusal = policy_refusal
		nonce_bytes: [16]u8
		crypto.rand_bytes(nonce_bytes[:])
		nonce := string(hex.encode(nonce_bytes[:], context.allocator))
		h := runtime.heap_allocator()
		command := make([]string, 4 + int(count), h)
		command[0] = strings.clone("/proc/self/exe", h)
		command[1] = strings.clone("--session", h)
		command[2] = strconv.write_int(make([]u8, 24, h), i64(memory), 10)
		command[3] = strings.clone("-", h)
		for i in 0 ..< count {
			path, ok := jbytes(entries[i])
			if !ok do refusal = "native/session-open: files must be strings"
			command[4 + i] = strings.clone(path, h)
		}
		in_r, in_w, err1 := os.pipe()
		out_r, out_w, err2 := os.pipe()
		if refusal == nil && (err1 != nil || err2 != nil) do refusal = "native/session-open: cannot create pipes"
		s := new(Session)
		s^ = {to = in_w, from = out_r, worker_in = in_r, worker_out = out_w, command = command, nonce = nonce, policy = policy}
		if refusal == nil {
			image, building := worker_image("session", command[4:])
			if image != nil || !building {
				if !start_worker(s, image) do refusal = "native/session-open: cannot start worker"
			} else {
				s.pending = true
			}
		}
		if refusal == nil {
			next_session += 1
			id = next_session
			sessions[id] = s
		} else {
			free_session(s)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_integer(id)
}

// Starts the session's worker (with the image when given) and sends it the nonce. Any
// thread that owns the session.
@(private = "file")
start_worker :: proc(s: ^Session, image: ^Worker_Image) -> bool {
	if image != nil {
		delete(s.command[3], runtime.heap_allocator())
		s.command[3] = strings.clone(image.hash, runtime.heap_allocator())
	}
	// Cell stderr is discarded: it must neither corrupt frames nor reach the terminal.
	null := posix.open("/dev/null", {.WRONLY, .CLOEXEC})
	process, started := spawn_worker(s.command, posix.FD(os.fd(s.worker_in)), posix.FD(os.fd(s.worker_out)), null, image)
	posix.close(null)
	os.close(s.worker_in)
	os.close(s.worker_out)
	s.worker_in, s.worker_out = nil, nil
	if !started do return false
	s.process = process
	line := strings.concatenate({s.nonce, "\n"}, context.temp_allocator)
	return write_all(posix.FD(os.fd(s.to)), transmute([]u8)line)
}

@(private = "file")
Eval_Failure :: enum {
	None, Timeout, Cancelled, Closed, Protocol, Too_Large,
}

MAX_REQUEST :: 2 * MAX_CELL_SOURCE

// Reads one reply or capability request frame from the worker before the deadline.
@(private = "file")
read_frame :: proc(s: ^Session, deadline: time.Time) -> (body: string, request: bool, failure: Eval_Failure) {
	buffer := make([dynamic]u8, context.temp_allocator)
	fd := posix.FD(os.fd(s.from))
	chunk: [64 * 1024]u8
	want := -1
	start := 0
	for {
		if want < 0 {
			if newline := strings.index_byte(string(buffer[:]), '\n'); newline >= 0 {
				header := string(buffer[:newline])
				prefix := strings.concatenate({s.nonce, " "}, context.temp_allocator)
				if !strings.has_prefix(header, prefix) do return "", false, .Protocol
				size := header[len(prefix):]
				if strings.has_prefix(size, "call ") {
					request, size = true, size[len("call "):]
				}
				n, ok := strconv.parse_int(size, 10)
				if !ok || n < 0 do return "", false, .Protocol
				if n > (MAX_REQUEST if request else MAX_REPLY) do return "", false, .Too_Large
				want, start = n, newline + 1
			} else if len(buffer) > len(s.nonce) + 32 {
				return "", false, .Protocol
			}
		}
		if want >= 0 && len(buffer) - start >= want {
			if len(buffer) - start > want do return "", false, .Protocol
			return string(buffer[start:start + want]), request, .None
		}
		if interrupted() do return "", false, .Cancelled
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do return "", false, .Timeout
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		ready := posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100)))
		if ready <= 0 do continue
		n := posix.read(fd, &chunk[0], len(chunk))
		if n <= 0 do return "", false, .Closed
		append(&buffer, ..chunk[:n])
	}
}

native_session_eval :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 3, 4)
	id := i32(janet_unwrap_number(argv[0]))
	source, source_ok := jbytes(argv[1])
	untrusted := argc == 4 && janet_truthy(argv[3]) != 0
	seconds := jis(argv[2], .Number) ? clamp(janet_unwrap_number(argv[2]), 0.1, f64(MAX_LIMITS.wall_seconds)) : 10
	s, found := sessions[id]
	if !source_ok || !jis(argv[0], .Number) || len(source) > MAX_CELL_SOURCE do janet_panic("native/session-eval: expected (id source seconds)")
	if found && s.running do janet_panic("native/session-eval: a cell is already running in this session")
	if found && s.awaiting do janet_panic("native/session-eval: a hosted request is waiting for its answer")
	if !found do return not_running()
	s.deadline = time.time_add(time.now(), time.Duration(seconds * f64(time.Second)))
	s.questions, s.credited = 0, 0
	s.policy.untrusted = untrusted
	start_cell(id, s, "", source)
}

native_session_answer :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 3)
	id := i32(janet_unwrap_number(argv[0]))
	text, text_ok := jbytes(argv[2])
	s, found := sessions[id]
	if !text_ok || !jis(argv[0], .Number) do janet_panic("native/session-answer: expected (id ok text)")
	if !found do return not_running()
	if !s.awaiting do janet_panic("native/session-answer: no hosted request is waiting")
	if s.running do janet_panic("native/session-answer: the host is still performing a request for the cell")
	set_awaiting(s, false)
	if s.question != "" {
		// The waiting request is performed again, on the cell's thread, with the human's
		// answer; the time spent asking is not charged to the cell, up to its credit.
		credit := clamp(time.diff(s.asked_at, time.now()), 0, MAX_QUESTION_CREDIT - s.credited)
		s.credited += credit
		s.deadline = time.time_add(s.deadline, credit)
		start_cell(id, s, "", "", text if len(text) <= MAX_REQUEST else "")
	}
	// An oversized result becomes an error for the cell; the cell is waiting for an answer.
	ok := janet_truthy(argv[1]) != 0
	if len(text) > MAX_REQUEST do ok, text = false, "hosted result exceeds the size limit"
	start_cell(id, s, "ok " if ok else "error ", text)
}

// Requests host Janet may perform for a cell that waits on a hosted operation: the
// orchestration of `rlm-spawn :approaches` (agent/assembly.janet) makes worktrees, runs
// each checkout's check and removes them for the cell, so a stopped cell still has its
// worktrees removed (the worker cannot clean up after itself once it is ended).
@(private = "file")
HOST_PERFORMED :: [?]string{"bash", "worktree-create", "worktree-diff", "worktree-remove"}

// The longest one host-performed request may take, and a cleanup's own bound.
@(private = "file")
MAX_HOST_PERFORM_SECONDS :: 3600
@(private = "file")
MAX_CLEANUP_SECONDS :: 120

@(private = "file")
Host_Perform :: struct {
	session:  ^Session,
	payload:  string, // heap
	deadline: time.Time,
	cleanup:  bool,
	ok:       bool,
	reply:    string, // heap
}

// (native/session-perform id seconds cleanup op & args): performs one request of
// HOST_PERFORMED under session id's own policy (its root, access, trust and worktree
// store), as if its cell had asked, while that cell waits for a hosted answer. It runs on
// a thread; the calling fiber waits. Bounded by seconds and the cell's deadline; with
// cleanup, by seconds alone (at most MAX_CLEANUP_SECONDS) and not stopped by a cancel, as
// Rust removes a stopped run's worktrees under a fresh signal. The reply text, or raises.
native_session_perform :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 4, -1)
	id := i32(janet_unwrap_number(argv[0]))
	s, found := sessions[id]
	if !jis(argv[0], .Number) || !jis(argv[1], .Number) do janet_panic("native/session-perform: expected (id seconds cleanup op & args)")
	if !found do janet_panic("native/session-perform: session is not running")
	if !s.awaiting || s.running || s.question != "" do janet_panic("native/session-perform: the session's cell is not waiting for a hosted answer")
	op, op_ok := jbytes(argv[3])
	allowed := false
	for name in HOST_PERFORMED do if op_ok && op == name do allowed = true
	if !allowed do janet_panic("native/session-perform: not an operation host Janet performs")
	cleanup := janet_truthy(argv[2]) != 0
	seconds := clamp(janet_unwrap_number(argv[1]), 0, f64(MAX_CLEANUP_SECONDS if cleanup else MAX_HOST_PERFORM_SECONDS))
	deadline := time.time_add(time.now(), time.Duration(seconds * f64(time.Second)))
	if !cleanup && time.diff(s.deadline, deadline) > 0 do deadline = s.deadline
	for i in 3 ..< argc do if _, ok := jbytes(argv[i]); !ok do janet_panic("native/session-perform: arguments must be strings")
	payload: string
	{
		defer free_all(context.temp_allocator)
		fields := make([]string, argc - 3, context.temp_allocator)
		for i in 3 ..< argc do fields[i - 3], _ = jbytes(argv[i])
		payload = strings.clone(encode_fields(fields), runtime.heap_allocator())
	}
	run := new(Host_Perform, runtime.heap_allocator())
	run^ = {session = s, payload = payload, deadline = deadline, cleanup = cleanup}
	// The session is this thread's until it finishes: no cell starts or resumes meanwhile.
	s.running = true
	await_thread(host_perform, host_performed, run)
}

@(private = "file")
host_perform :: proc(data: rawptr) {
	run := (^Host_Perform)(data)
	s := run.session
	work_abort = &s.closed
	if !run.cleanup do work_cancel = &s.cancelled
	work_uncancellable = run.cleanup
	defer work_abort, work_cancel, work_uncancellable = nil, nil, false
	defer free_all(context.temp_allocator)
	asking: Asking
	ok, reply := perform(&s.policy, run.payload, &run.deadline, &asking)
	run.ok, run.reply = ok, strings.clone(reply, runtime.heap_allocator())
}

@(private = "file")
host_performed :: proc(data: rawptr, resumed: bool) -> Janet {
	run := (^Host_Perform)(data)
	s := run.session
	defer {
		delete(run.payload, runtime.heap_allocator())
		delete(run.reply, runtime.heap_allocator())
		free(run, runtime.heap_allocator())
	}
	s.running = false
	if sync.atomic_load(&s.closed) {
		free_session(s)
		offload_raise = true
		return jstring("session is not running")
	}
	if !resumed do return janet_wrap_nil()
	offload_raise = !run.ok
	return jstring(run.reply)
}

@(private = "file")
answer :: proc(s: ^Session, ok: bool, text: string) -> bool {
	to := posix.FD(os.fd(s.to))
	head := strings.concatenate({"ok " if ok else "error ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(text)), 10), "\n"}, context.temp_allocator)
	return write_all(to, transmute([]u8)head) && write_all(to, transmute([]u8)text)
}

@(private = "file")
not_running :: proc() -> Janet {
	result := janet_table(2)
	janet_table_put(result, jkeyword("error"), jstring("session is not running"))
	janet_table_put(result, jkeyword("reset"), janet_wrap_boolean(1))
	return janet_wrap_table(result)
}

// One stretch of a running cell, handed to its own thread: the frame to send (a cell's
// source or a hosted answer), then the outcome. Strings are on the heap.
@(private = "file")
Cell_Run :: struct {
	id:       i32,
	session:  ^Session,
	frame:    []u8,
	failure:  Eval_Failure,
	replied:  bool,
	reply:    string,
	request:  []string,
	answer:   Maybe(string), // the human's answer to the session's waiting question
	kind:     string,        // a question for the human: "confirm" or "ask"
	question: string,
}

// Sends "<kind><len>\n<body>" and serves the cell on a thread; the calling fiber resumes
// with the reply, a failure or a hosted request (see continue_cell).
@(private = "file")
// With an answer, the session's waiting question is answered instead of sending a frame.
start_cell :: proc(id: i32, s: ^Session, kind, body: string, human: Maybe(string) = nil) -> ! {
	run := new(Cell_Run, runtime.heap_allocator())
	run.id, run.session = id, s
	if text, given := human.?; given {
		run.answer = strings.clone(text, runtime.heap_allocator())
	} else {
		digits: [24]u8
		size := strconv.write_int(digits[:], i64(len(body)), 10)
		run.frame = make([]u8, len(kind) + len(size) + 1 + len(body), runtime.heap_allocator())
		copy(run.frame, kind)
		copy(run.frame[len(kind):], size)
		run.frame[len(kind) + len(size)] = '\n'
		copy(run.frame[len(kind) + len(size) + 1:], body)
	}
	s.running = true
	await_thread(continue_cell, cell_result, run)
}

// On the cell's thread: serves its native requests until its reply, a failure, or a
// hosted request. Only this thread touches the session until cell_result runs.
@(private = "file")
continue_cell :: proc(data: rawptr) {
	run := (^Cell_Run)(data)
	s := run.session
	work_abort, work_cancel = &s.closed, &s.cancelled
	defer work_abort, work_cancel = nil, nil
	// A browser lives as long as its cell: it ends with the cell's reply or failure (a
	// hosted request or a question leaves it open for the rest of the cell).
	defer if run.replied || run.failure != .None do end_policy_browser(&s.policy)
	if text, given := run.answer.?; given {
		// The answer is interpreted here, natively, by the request that asked; a restore
		// applies only to the change set the human was shown (s.digest).
		asking := Asking{answer = text, digest = s.digest}
		ok, reply := perform(&s.policy, s.question, &s.deadline, &asking)
		delete(s.question, runtime.heap_allocator())
		delete(s.digest, runtime.heap_allocator())
		s.question, s.digest = "", ""
		if !answer(s, ok, reply) {
			run.failure = .Closed
			return
		}
	} else {
		if s.pending {
			s.pending = false
			image, _ := worker_image("session", s.command[4:], IMAGE_WAIT)
			if !start_worker(s, image) {
				run.failure = .Closed
				return
			}
		}
		if !write_all(posix.FD(os.fd(s.to)), run.frame) {
			run.failure = .Closed
			return
		}
	}
	for {
		// Each request's memory is released once it is answered.
		scope := runtime.default_temp_allocator_temp_begin()
		defer runtime.default_temp_allocator_temp_end(scope)
		body, request, failure := read_frame(s, s.deadline)
		if failure != .None {
			run.failure = failure
			return
		}
		if !request {
			run.replied, run.reply = true, strings.clone(body, runtime.heap_allocator())
			return
		}
		if fields := hosted_request(s.policy, body); fields != nil {
			run.request = make([]string, len(fields), runtime.heap_allocator())
			for f, i in fields do run.request[i] = strings.clone(f, runtime.heap_allocator())
			return
		}
		asking := Asking{asked = s.questions, credit_left = MAX_QUESTION_CREDIT - s.credited}
		ok, text := perform(&s.policy, body, &s.deadline, &asking)
		if asking.on_terminal {
			s.questions += 1
			s.credited += asking.credited
		}
		if asking.kind != "" && s.questions >= MAX_CELL_QUESTIONS {
			ok, text = false, "too many questions to the user in one cell"
		} else if asking.kind != "" {
			s.questions += 1
			// The human answers through the host (questions_to_host): the request waits in
			// the session and the question returns to the main thread.
			run.kind, run.question = asking.kind, strings.clone(asking.question, runtime.heap_allocator())
			s.question = strings.clone(body, runtime.heap_allocator())
			s.digest = strings.clone(asking.digest, runtime.heap_allocator())
			return
		}
		if !answer(s, ok, text) {
			run.failure = .Closed
			return
		}
	}
}

// On the main thread: the outcome as native/session-eval's value; a hosted request
// returns with the cell's remaining seconds.
@(private = "file")
cell_result :: proc(data: rawptr, resumed: bool) -> Janet {
	run := (^Cell_Run)(data)
	s := run.session
	defer {
		delete(run.frame, runtime.heap_allocator())
		delete(run.reply, runtime.heap_allocator())
		if text, given := run.answer.?; given do delete(text, runtime.heap_allocator())
		delete(run.question, runtime.heap_allocator())
		for f in run.request do delete(f, runtime.heap_allocator())
		delete(run.request, runtime.heap_allocator())
		free(run, runtime.heap_allocator())
	}
	s.running = false
	if sync.atomic_load(&s.closed) {
		free_session(s)
		return not_running()
	}
	// Nobody waits for this cell any more (its fiber was cancelled): the session ends.
	if !resumed do return failed(run.id, .Cancelled)
	if run.failure != .None do return failed(run.id, run.failure)
	result := janet_table(2)
	if run.replied {
		janet_table_put(result, jkeyword("reply"), jstring(run.reply))
		return janet_wrap_table(result)
	}
	if run.kind != "" {
		janet_table_put(result, jkeyword("question"), jstring(run.question))
		janet_table_put(result, jkeyword("kind"), jkeyword("confirm" if run.kind == "confirm" else "ask"))
		s.asked_at = time.now()
		set_awaiting(s, true)
		return janet_wrap_table(result)
	}
	items := janet_array(i32(len(run.request)))
	for f in run.request do janet_array_push(items, jstring(f))
	janet_table_put(result, jkeyword("request"), janet_wrap_array(items))
	janet_table_put(result, jkeyword("seconds"), janet_wrap_number(time.duration_seconds(time.diff(time.now(), s.deadline))))
	set_awaiting(s, true)
	return janet_wrap_table(result)
}

@(private = "file")
failed :: proc(id: i32, failure: Eval_Failure) -> Janet {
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
	result := janet_table(3)
	janet_table_put(result, jkeyword("error"), jstring(message))
	janet_table_put(result, jkeyword("reset"), janet_wrap_boolean(1))
	janet_table_put(result, jkeyword("cancelled"), janet_wrap_boolean(failure == .Cancelled ? 1 : 0))
	return janet_wrap_table(result)
}

// (native/session-cancel id on): while on, the session's cells stop as on SIGINT (the
// daemon's per-session cancel); a turn turns it off again.
native_session_cancel :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	if s, found := sessions[i32(janet_unwrap_number(argv[0]))]; found && jis(argv[0], .Number) {
		sync.atomic_store(&s.cancelled, janet_truthy(argv[1]) != 0)
	}
	return janet_wrap_nil()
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

// The natives of a session worker beyond those of any worker.
SESSION_NATIVES := [?]Native{{"cap/call", native_cap_call, "(cap/call op & args)\n\nAsks the host to perform a capability under the session policy."}}

@(private = "file")
channel_nonce: string

// Worker side of a capability request: one frame out, one answer in. Raises the
// host's refusal or failure as the cell's error.
native_cap_call :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	failure: Janet
	result: Janet
	{
		defer free_all(context.temp_allocator)
		fields := make([]string, argc, context.temp_allocator)
		for i in 0 ..< argc {
			text, ok := jbytes(argv[i])
			if !ok {
				failure = jstring("cap/call: arguments must be strings")
				break
			}
			fields[i] = text
		}
		if failure == 0 && argc > 0 {
			payload := encode_fields(fields)
			header := strings.concatenate({channel_nonce, " call ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(payload)), 10), "\n"}, context.temp_allocator)
			libc.fflush(libc.stdout)
			answer, size: string
			answered := write_all(1, transmute([]u8)header) && write_all(1, transmute([]u8)payload)
			if answered do answer, answered = read_line(0, 40)
			ok := strings.has_prefix(answer, "ok ")
			if answered do size = answer[3:] if ok else strings.trim_prefix(answer, "error ")
			n, n_ok := strconv.parse_int(size, 10)
			body: []u8
			if answered && n_ok && n >= 0 do body, answered = read_exact(0, n)
			if !answered || !n_ok do posix._exit(3) // the channel is gone; the host resets the session
			if ok do result = jstring(string(body))
			else do failure = jstring(string(body))
			delete(body)
		} else if failure == 0 {
			failure = jstring("cap/call: expected an operation")
		}
	}
	if failure != 0 do janet_panicv(failure)
	return result
}

// Entry point of `prime-odin --session memory-mb trusted-file...`; nonce then frames on stdin.
// Entry point of `prime-odin --session memory-mb image-hash trusted-file...` (the image,
// unless the hash is "-", on descriptor 3).
session_main :: proc(args: []string) -> int {
	if len(args) < 2 do return 2
	linux.close_range(3 if args[1] == "-" else 4, max(linux.Fd), {})
	memory, ok := strconv.parse_int(args[0])
	if !ok || memory <= 0 do return 2
	if !cap_resource(.CPU, SESSION_CPU_SECONDS, 1) || !cap_resource(.AS, u64(memory) * 1024 * 1024) ||
	   !cap_resource(.FSIZE, 0) || !cap_resource(.CORE, 0) {
		return 2
	}
	nonce, nonce_ok := read_line(0, 64)
	if !nonce_ok do return 2
	channel_nonce = strings.clone(nonce)
	env, env_ok := sandboxed_env(args[2:], args[1], SESSION_NATIVES[:])
	if !env_ok do return 2
	// Resolved once, before any cell runs: a cell may rebind names in its environment
	// but cannot replace the function that frames its replies.
	evaluate: Janet
	if janet_dostring(env, "session-eval", "session", &evaluate) != 0 || !jis(evaluate, .Function) do return 2
	janet_gcroot(evaluate)
	for {
		defer free_all(context.temp_allocator)
		header, more := read_line(0, 32)
		if !more do return 0
		n, n_ok := strconv.parse_int(header, 10)
		if !n_ok || n < 0 || n > MAX_CELL_SOURCE do return 2
		source, source_ok := read_exact(0, n)
		if !source_ok do return 2
		arg := jstring(string(source))
		delete(source)
		out: Janet
		reply := `{"ok":false,"error":"session-eval failed"}`
		if janet_pcall(janet_unwrap_function(evaluate), 1, &arg, &out, nil) == 0 {
			if text, is_text := jbytes(out); is_text do reply = strings.clone(text, context.temp_allocator)
		}
		// Stray C stdio output goes first, so the parent sees it as a protocol violation.
		libc.fflush(libc.stdout)
		frame := strings.concatenate({channel_nonce, " ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(reply)), 10), "\n", reply}, context.temp_allocator)
		if !write_all(1, transmute([]u8)frame) do return 0
	}
}
