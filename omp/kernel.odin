package main

// The session's Python kernel (OMP's eval "py"): the user's Python running OMP's runner
// (python_runner.py, embedded) as one persistent child per session, owned by the session's
// policy like its background jobs: started by the first py cell, kept between cells (top-level
// state persists), killed with the session. It is a command with the user's authority, started
// as one (spawn_grouped: own process group, the host environment, the root as working
// directory), so py cells need :shell access and pass the trust gate exactly as bash does.
// The runner speaks NDJSON: a request line per cell in, typed frames out (stdout, stderr,
// image, error, done; view and status frames are not used here).
//   py-run code timeout-ms reset
//     -> "<status> <execution count> <restarted> <killed> <images>\n<output>"
//   status    ok | error (an exception) | timeout | cancelled | died (the kernel exited)
//   restarted 1 when this cell started a new kernel because the previous one was lost (killed
//             or died; not after a reset), so its state is gone
//   killed    1 when the interrupted cell did not settle within KERNEL_GRACE and the kernel was
//             killed (state gone); 0 means it was interrupted and its state kept
//   images    the cell's images as attachments (tools.odin), "1,2", or "-"
// The interpreter is the policy's {:python path}, fixed when the session opened (host Janet
// resolves it from the user's settings); reset "true" starts a new kernel. Output is the cell's stdout, stderr
// and traceback in arrival order, kept as bash output is (Capture). At timeout-ms (0: the
// cell's own deadline) or on cancellation the cell is interrupted (the runner's interrupt
// request: a KeyboardInterrupt in the cell); a kernel that does not settle within KERNEL_GRACE
// is killed. Every wait ends KERNEL_GRACE + KERNEL_MARGIN before the cell's deadline.
import "base:runtime"
import c "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

PYTHON_RUNNER :: #load("python_runner.py", string)

// Reads the runner (its length, a newline, its source) from stdin without reading ahead (the
// runner then reads requests from the same descriptor) and runs it as __main__ under the name
// its traceback filter expects; a failure to start is one "fatal" frame on stdout.
@(private = "file")
KERNEL_BOOTSTRAP :: `import os, sys, json
def _omp_fatal(message):
    os.write(_omp_out, (json.dumps({"type": "fatal", "message": message}) + "\n").encode())
    os._exit(4)
def _omp_read(n):
    data = b""
    while len(data) < n:
        chunk = os.read(0, n - len(data))
        if not chunk: os._exit(3)
        data += chunk
    return data
_omp_out = os.dup(1)
_omp_head = b""
while not _omp_head.endswith(b"\n"): _omp_head += _omp_read(1)
_omp_source = _omp_read(int(_omp_head)).decode()
if sys.version_info < (3, 9): _omp_fatal("Python %d.%d is too old; 3.9+ required" % sys.version_info[:2])
try:
    _omp_code = compile(_omp_source, "<omp-python-runner>", "exec")
except Exception as e:
    _omp_fatal("the Python runner does not compile: %r" % (e,))
exec(_omp_code, {"__name__": "__main__", "__file__": "<omp-python-runner>", "__builtins__": __builtins__})
`

KERNEL_GRACE :: 5 * time.Second  // OMP's INTERRUPT_ESCALATION_MS
@(private = "file")
KERNEL_MARGIN :: 2 * time.Second
@(private = "file")
MAX_KERNEL_FRAME :: 64 * 1024 * 1024

Kernel :: struct {
	pid:         posix.pid_t, // 0 while none runs
	to, from:    posix.FD,
	pending:     [dynamic]u8, // heap: frame bytes read but not yet taken
	lost:        bool,        // the last kernel was killed or died: the next one says so
	runs:        int,         // request ids
}

// Ends the kernel (lost: unexpectedly, so the next one reports a restart).
kernel_end :: proc(k: ^Kernel, lost: bool) {
	if k.pid > 0 {
		posix.kill(-k.pid, .SIGKILL)
		posix.close(k.to)
		posix.close(k.from)
		status: c.int
		for posix.waitpid(k.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	}
	delete(k.pending)
	k^ = {lost = lost, runs = k.runs}
}

@(private = "file")
kernel_start :: proc(k: ^Kernel, root, interpreter: string, deadline: time.Time) -> string {
	unavailable := strings.concatenate({"Python is unavailable: cannot start ", interpreter}, context.temp_allocator)
	input, output: [2]posix.FD
	if !cloexec_pipe(&input) do return unavailable
	if !cloexec_pipe(&output) {
		posix.close(input[0])
		posix.close(input[1])
		return unavailable
	}
	path := strings.clone_to_cstring(interpreter, context.temp_allocator)
	argv := [?]cstring{path, "-u", "-c", KERNEL_BOOTSTRAP, nil}
	// The user's environment, as a command gets it, with OMP's kernel settings.
	settings := [?]string{"PYTHONUNBUFFERED=1", "PYTHONIOENCODING=utf-8", "PYTHONUTF8=1"}
	env := make([dynamic]cstring, context.temp_allocator)
	for entry := posix.environ; entry[0] != nil; entry = entry[1:] {
		text := string(entry[0])
		name := text[:max(strings.index_byte(text, '='), 0)]
		if name != "PYTHONUNBUFFERED" && name != "PYTHONIOENCODING" && name != "PYTHONUTF8" do append(&env, entry[0])
	}
	for setting in settings do append(&env, strings.clone_to_cstring(setting, context.temp_allocator))
	append(&env, nil)
	pid := spawn_grouped(path, raw_data(argv[:]), raw_data(env[:]), root, input[0], output[1], -1)
	posix.close(input[0])
	posix.close(output[1])
	if pid < 0 {
		posix.close(input[1])
		posix.close(output[0])
		return unavailable
	}
	posix.fcntl(input[1], .SETFL, posix.fcntl(input[1], .GETFL) | c.int(posix.O_NONBLOCK))
	k^ = {pid = pid, to = input[1], from = output[0], pending = make([dynamic]u8, runtime.heap_allocator()), runs = k.runs}
	digits: [24]u8
	header := strings.concatenate({strconv.write_int(digits[:], i64(len(PYTHON_RUNNER)), 10), "\n"}, context.temp_allocator)
	if !kernel_send(k, header, deadline) || !kernel_send(k, PYTHON_RUNNER, deadline) {
		kernel_end(k, false)
		return unavailable
	}
	return ""
}

// Writes data to the kernel before the deadline; false when it stopped reading.
@(private = "file")
kernel_send :: proc(k: ^Kernel, data: string, deadline: time.Time) -> bool {
	rest := transmute([]u8)data
	for len(rest) > 0 {
		if time.diff(time.now(), deadline) <= 0 do return false
		pfd := posix.pollfd{fd = k.to, events = {.OUT}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.write(k.to, raw_data(rest), c.size_t(len(rest)))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if n <= 0 do return false
		rest = rest[n:]
	}
	return true
}

@(private = "file")
Kernel_Wait :: enum {
	Line, Timeout, Cancelled, Closed,
}

// The next frame line (temporary memory), or why there is none before stop.
@(private = "file")
kernel_line :: proc(k: ^Kernel, stop: time.Time, cancellable: bool) -> (string, Kernel_Wait) {
	chunk: [64 * 1024]u8
	for {
		if newline := strings.index_byte(string(k.pending[:]), '\n'); newline >= 0 {
			line := strings.clone(string(k.pending[:newline]), context.temp_allocator)
			remove_range(&k.pending, 0, newline + 1)
			return line, .Line
		}
		if len(k.pending) > MAX_KERNEL_FRAME do return "", .Closed
		if cancellable && interrupted() do return "", .Cancelled
		remaining := time.diff(time.now(), stop)
		if remaining <= 0 do return "", .Timeout
		pfd := posix.pollfd{fd = k.from, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100))) <= 0 do continue
		n := posix.read(k.from, &chunk[0], len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return "", .Closed
		append(&k.pending, ..chunk[:n])
	}
}

@(private = "file")
field_text :: proc(frame: json.Object, name: string) -> string {
	text, _ := frame[name].(json.String)
	return text
}

kernel_run :: proc(policy: ^Policy, code, timeout_text: string, reset: bool, deadline: time.Time) -> (bool, string) {
	if policy.python == "" do return false, "refused: this session has no Python kernel"
	k := &policy.kernel
	if reset do kernel_end(k, false)
	restarted := false
	if k.pid <= 0 {
		restarted = k.lost
		if failure := kernel_start(k, policy.root, policy.python, deadline); failure != "" do return false, failure
	}
	limit := time.time_add(deadline, -(KERNEL_GRACE + KERNEL_MARGIN))
	if time.diff(time.now(), limit) <= 0 do return false, "the cell's deadline leaves no time for a Python cell"
	timeout_ms := clamp(strconv.parse_int(timeout_text, 10) or_else 30_000, 0, 3_600_000)
	stop := limit
	if timeout_ms > 0 {
		at := time.time_add(time.now(), time.Duration(timeout_ms) * time.Millisecond)
		if time.diff(at, limit) > 0 do stop = at
	}
	k.runs += 1
	digits: [24]u8
	id := strings.clone(strconv.write_int(digits[:], i64(k.runs), 10), context.temp_allocator)
	Request :: struct {
		id, code, cwd: string,
	}
	request, _ := json.marshal(Request{id, code, policy.root}, allocator = context.temp_allocator)
	capture := capture_make()
	images := strings.builder_make(context.temp_allocator)
	status, reason := "", ""
	count := 0
	killed := false
	sent := kernel_send(k, string(request), stop) && kernel_send(k, "\n", stop)
	for sent {
		line, outcome := kernel_line(k, stop, reason == "")
		if outcome == .Timeout || outcome == .Cancelled {
			if reason != "" {
				// The interrupted cell did not settle: the kernel and its state go.
				killed = true
				kernel_end(k, true)
				break
			}
			reason = "timeout" if outcome == .Timeout else "cancelled"
			interrupt := strings.concatenate({`{"type":"interrupt","id":"`, id, `"}`, "\n"}, context.temp_allocator)
			stop = time.time_add(time.now(), KERNEL_GRACE)
			kernel_send(k, interrupt, stop)
			continue
		}
		if outcome == .Closed do break
		parsed, err := json.parse_string(line, .JSON, allocator = context.temp_allocator)
		frame, is_object := parsed.(json.Object)
		if err != nil || !is_object do continue
		kind := field_text(frame, "type")
		if kind == "fatal" {
			capture_add(&capture, transmute([]u8)strings.concatenate({field_text(frame, "message"), "\n"}, context.temp_allocator))
			continue
		}
		if field_text(frame, "id") != id do continue
		switch kind {
		case "stdout", "stderr":
			capture_add(&capture, transmute([]u8)field_text(frame, "data"))
		case "error":
			// As OMP's kernel shows it: the traceback, else "name: value".
			lines, _ := frame["traceback"].(json.Array)
			b := strings.builder_make(context.temp_allocator)
			for item in lines {
				text, _ := item.(json.String)
				strings.write_string(&b, text)
				strings.write_byte(&b, '\n')
			}
			if len(lines) == 0 do strings.write_string(&b, strings.concatenate({field_text(frame, "ename"), ": ", field_text(frame, "evalue"), "\n"}, context.temp_allocator))
			capture_add(&capture, transmute([]u8)strings.to_string(b))
		case "image":
			image, _ := frame["image"].(json.Object)
			if note := kernel_image(policy, field_text(image, "data"), &images); note != "" do capture_add(&capture, transmute([]u8)note)
		case "done":
			if n, is_number := frame["executionCount"].(json.Float); is_number do count = int(n)
			cancelled, _ := frame["cancelled"].(json.Boolean)
			status = "ok" if field_text(frame, "status") == "ok" && !cancelled else "error"
		}
		if kind == "done" do break
	}
	if status == "" && !killed {
		// The kernel exited (or stopped reading): its state is gone.
		kernel_end(k, true)
		status = "died"
	}
	if reason != "" && status != "died" do status = reason
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, status)
	strings.write_byte(&b, ' ')
	strings.write_int(&b, count)
	strings.write_string(&b, " 1 " if restarted else " 0 ")
	strings.write_string(&b, "1 " if killed else "0 ")
	strings.write_string(&b, strings.to_string(images) if strings.builder_len(images) > 0 else "-")
	strings.write_byte(&b, '\n')
	strings.write_string(&b, capture_text(&capture))
	return true, strings.to_string(b)
}

// Keeps an image frame's picture as the cell's next attachment (tools.odin), listed in images;
// a note for the output when it cannot be kept.
@(private = "file")
kernel_image :: proc(policy: ^Policy, encoded: string, images: ^strings.Builder) -> string {
	if len(encoded) / 4 * 3 > MAX_IMAGE_BYTES do return "[image omitted: larger than 20 MB]\n"
	if len(policy.attachments) >= MAX_ATTACHMENTS do return "[image omitted: too many images in one cell]\n"
	data, err := base64.decode(encoded, allocator = runtime.heap_allocator())
	mime := ""
	if err == nil do mime = image_mime(data[:min(len(data), 16)])
	if mime == "" {
		delete(data, runtime.heap_allocator())
		return "[image omitted: not a PNG, JPEG, GIF or WebP image]\n"
	}
	append(&policy.attachments, Attachment{mime, data})
	if strings.builder_len(images^) > 0 do strings.write_byte(images, ',')
	strings.write_int(images, len(policy.attachments))
	return ""
}
