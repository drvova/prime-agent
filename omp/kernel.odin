package main

// The session's Python kernel (OMP's eval "py"): the user's Python running OMP's runner
// (python_runner.py, embedded) as one persistent child per session, owned by the session's
// policy like its background jobs: started by the first py cell, kept between cells (top-level
// state persists), killed with the session. It is a command with the user's authority, started
// as one (spawn_grouped: own process group, root as working directory), so py cells need
// :shell access and pass the trust gate exactly as bash does. Its environment is OMP's
// filterEnv of the host's: an allowlist (PATH, HOME, locale, temp and XDG directories, ...),
// LC_/XDG_/PI_ prefixes and the session's eval.envPassthrough names and prefixes
// ({:python-env {:names [..] :prefixes [..]}}), provider API keys never.
// A new kernel runs OMP's init (the root on sys.path), OMP's prelude (python_prelude.py,
// verbatim: read/write/sh/tool.*/agent/completion/wait/log/phase, ...) and KERNEL_BRIDGE,
// which carries the prelude's tool bridge over the runner's own channel instead of OMP's
// loopback HTTP server: a bridged call is a "bridge" frame out and a reply line in.
// The runner speaks NDJSON: a request line per cell in, typed frames out (stdout, stderr,
// image, error, status, bridge, done; view frames are not used here).
//   py-run code timeout-ms reset
//   py-reply call reply-json        (the cell's answer to a bridge call, below)
//     -> "<status> <execution count> <restarted> <killed> <images> <logged> <log bytes>\n<log><output>"
//     or "call <n>\n<request JSON {name, args, run, session}>": the cell asked for a tool or
//        helper; the caller (agent/omp-eval.janet) runs it in the session, through the same
//        functions and native policy as the model's tool call, and answers with py-reply,
//        which resumes the cell. Time spent on a bridge call does not count against the
//        cell's timeout (OMP pauses it), only against the cell's deadline.
//   status    ok | error (an exception) | timeout | cancelled | died (the kernel exited)
//   restarted 1 when this cell started a new kernel because the previous one was lost (killed
//             or died; not after a reset), so its state is gone
//   killed    1 when the interrupted cell did not settle within KERNEL_GRACE and the kernel was
//             killed (state gone); 0 means it was interrupted and its state kept
//   images    the cell's images as attachments (tools.odin), "1,2", or "-"
//   logged    how many log() lines the cell wrote; the newest MAX_KERNEL_LOGS of them follow,
//             newline-separated, in log bytes
// The interpreter is the policy's {:python path}, fixed when the session opened (host Janet
// resolves it from the user's settings); reset "true" starts a new kernel. Output is the cell's stdout, stderr
// and traceback in arrival order, kept as bash output is (Capture). At timeout-ms (0: the
// cell's own deadline) or on cancellation the cell is interrupted (the runner's interrupt
// request: a KeyboardInterrupt in the cell); a kernel that does not settle within KERNEL_GRACE
// is killed. After the interrupt a bridge call is refused at once ("eval cell was
// interrupted", as OMP). Every wait ends KERNEL_GRACE + KERNEL_MARGIN before the cell's deadline.
import "base:runtime"
import c "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

PYTHON_RUNNER :: #load("python_runner.py", string)
PYTHON_PRELUDE :: #load("python_prelude.py", string)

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

// OMP's buildInitScript: the root importable. Formatted with the root as a JSON string.
@(private = "file")
KERNEL_INIT :: "import os, sys\n__omp_cwd = %s\nif __omp_cwd not in sys.path:\n    sys.path.insert(0, __omp_cwd)\n"

// The prelude's transport (native, not OMP's): _bridge_call POSTs through _BRIDGE_OPENER, which
// here writes the request as a "bridge" frame through the runner's own (locked) frame writer and
// waits for the host's reply line, which the runner's control reader passes to the tool-request
// starter (a "tool" request with op omp-bridge-reply, taken here). Calls from several threads
// queue; the host answers them one at a time. A __write__ outside the session root is written
// here with the kernel's own authority (what the prelude's own fallback does); inside it the
// host writes it through the session's native write. Formatted with the root as a JSON string.
@(private = "file")
KERNEL_BRIDGE :: `def __omp_native_bridge(root):
    import json as _json, os as _os, threading as _threading
    runner = __omp_emit_status.__globals__
    emit = runner["_emit"]
    start_tool_request = runner["_start_tool_request"]
    waiting = {}
    lock = _threading.Lock()
    calls = [0]

    def deliver(req):
        if req.get("op") != "omp-bridge-reply":
            return start_tool_request(req)
        slot = waiting.get(str(req.get("id")))
        if slot is not None:
            slot.append(req.get("reply"))
            slot[0].set()

    runner["_start_tool_request"] = deliver

    class Reply:
        def __init__(self, body):
            self._body = body
        def read(self):
            return self._body
        def __enter__(self):
            return self
        def __exit__(self, *exc):
            return False

    def outside(path):
        return path != root and not path.startswith(root.rstrip("/") + "/")

    class Opener:
        def open(self, request):
            payload = _json.loads(request.data)
            args = payload.get("args")
            if payload.get("name") == "__write__" and isinstance(args, dict) and isinstance(args.get("path"), str) \
                    and outside(_os.path.abspath(args["path"])):
                path = _os.path.abspath(args["path"])
                _os.makedirs(_os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8", newline="") as handle:
                    handle.write(args.get("content"))
                return Reply(_json.dumps({"ok": True, "value": path}).encode())
            with lock:
                calls[0] += 1
                call = str(calls[0])
                slot = [_threading.Event()]
                waiting[call] = slot
            try:
                emit({"type": "bridge", "id": str(payload.get("run") or ""), "call": call,
                      "request": request.data.decode("utf-8")})
                slot[0].wait()
            finally:
                with lock:
                    waiting.pop(call, None)
            return Reply(_json.dumps(slot[1]).encode())

    return Opener()

_BRIDGE_OPENER = __omp_native_bridge(%s)
del __omp_native_bridge
`

KERNEL_GRACE :: 5 * time.Second  // OMP's INTERRUPT_ESCALATION_MS
@(private = "file")
KERNEL_MARGIN :: 2 * time.Second
@(private = "file")
MAX_KERNEL_FRAME :: 64 * 1024 * 1024
// OMP's MAX_STATUS_EVENTS: the status log keeps this many events, dropping the oldest.
@(private = "file")
MAX_KERNEL_LOGS :: 200

// OMP's filterEnv (eval/py/runtime.ts): the variables a kernel inherits.
@(private = "file")
ENV_ALLOWED :: [?]string{
	"PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "TERM",
	"TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TMPDIR", "TEMP", "TMP", "XDG_CACHE_HOME", "XDG_CONFIG_HOME",
	"XDG_DATA_HOME", "XDG_RUNTIME_DIR", "SSH_AUTH_SOCK", "SSH_AGENT_PID", "CONDA_PREFIX", "CONDA_DEFAULT_ENV",
	"VIRTUAL_ENV", "PROTO_HOME", "PYTHONPATH", "LD_LIBRARY_PATH",
	// OMP's Windows allowlist joins it on every platform.
	"APPDATA", "COMPUTERNAME", "COMSPEC", "HOMEDRIVE", "HOMEPATH", "LOCALAPPDATA", "NUMBER_OF_PROCESSORS",
	"OS", "PATHEXT", "PROCESSOR_ARCHITECTURE", "PROCESSOR_IDENTIFIER", "PROGRAMDATA", "PROGRAMFILES",
	"PROGRAMFILES(X86)", "PROGRAMW6432", "SESSIONNAME", "SYSTEMDRIVE", "SYSTEMROOT", "USERDOMAIN",
	"USERDOMAIN_ROAMINGPROFILE", "USERPROFILE", "USERNAME", "WINDIR",
}
@(private = "file")
ENV_DENIED :: [?]string{
	"OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY",
	"PERPLEXITY_API_KEY", "PERPLEXITY_COOKIES", "EXA_API_KEY", "AZURE_OPENAI_API_KEY", "MISTRAL_API_KEY",
}
@(private = "file")
ENV_ALLOWED_PREFIXES :: [?]string{"LC_", "XDG_", "PI_"}
// Set for the kernel (OMP's kernel settings and the prelude's bridge variables), never inherited.
@(private = "file")
ENV_SET :: [?]string{
	"PYTHONUNBUFFERED=1", "PYTHONIOENCODING=utf-8", "PYTHONUTF8=1",
	"PI_TOOL_BRIDGE_URL=omp-native://kernel", "PI_TOOL_BRIDGE_TOKEN=native", "PI_TOOL_BRIDGE_SESSION=session",
}

Kernel :: struct {
	pid:         posix.pid_t, // 0 while none runs
	to, from:    posix.FD,
	pending:     [dynamic]u8, // heap: frame bytes read but not yet taken
	lost:        bool,        // the last kernel was killed or died: the next one says so
	runs:        int,         // request ids
	run:         Kernel_Run,  // the cell in progress (across its bridge calls)
}

// A cell between py-run and its result; everything here is heap memory.
Kernel_Run :: struct {
	id:          string,         // "" when no cell runs
	call:        string,         // the bridge call the session is answering, or ""
	asked:       time.Time,      // when that call went out
	stop, limit: time.Time,
	reason:      string,         // "timeout" | "cancelled" once interrupted (literals)
	restarted:   bool,
	capture:     Capture,
	images:      strings.Builder,
	logs:        [dynamic]string,
	logged:      int,
}

@(private = "file")
run_free :: proc(run: ^Kernel_Run) {
	if run.id == "" do return
	delete(run.id, runtime.heap_allocator())
	delete(run.call, runtime.heap_allocator())
	strings.builder_destroy(&run.capture.head)
	delete(run.capture.tail)
	strings.builder_destroy(&run.images)
	for line in run.logs do delete(line, runtime.heap_allocator())
	delete(run.logs)
	run^ = {}
}

// Ends the kernel (lost: unexpectedly, so the next one reports a restart).
kernel_end :: proc(k: ^Kernel, lost: bool) {
	run_free(&k.run)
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
env_inherited :: proc(policy: ^Policy, name: string) -> bool {
	for setting in ENV_SET do if strings.has_prefix(setting, name) && setting[len(name)] == '=' do return false
	for denied in ENV_DENIED do if name == denied do return false
	for allowed in ENV_ALLOWED do if name == allowed do return true
	for allowed in policy.python_env_names do if name == allowed do return true
	for prefix in ENV_ALLOWED_PREFIXES do if strings.has_prefix(name, prefix) do return true
	for prefix in policy.python_env_prefixes do if prefix != "" && strings.has_prefix(name, prefix) do return true
	return false
}

@(private = "file")
kernel_start :: proc(k: ^Kernel, policy: ^Policy, deadline: time.Time) -> string {
	interpreter := policy.python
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
	env := make([dynamic]cstring, context.temp_allocator)
	for entry := posix.environ; entry[0] != nil; entry = entry[1:] {
		text := string(entry[0])
		equals := strings.index_byte(text, '=')
		if equals > 0 && env_inherited(policy, text[:equals]) do append(&env, entry[0])
	}
	for setting in ENV_SET do append(&env, strings.clone_to_cstring(setting, context.temp_allocator))
	append(&env, nil)
	pid := spawn_grouped(path, raw_data(argv[:]), raw_data(env[:]), policy.root, input[0], output[1], -1)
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
	// OMP's start: its init script, then its prelude; then the bridge's transport.
	root, _ := json.marshal(policy.root, allocator = context.temp_allocator)
	setup := [?]string{
		strings.to_string(fmt_one(KERNEL_INIT, string(root))),
		PYTHON_PRELUDE,
		strings.to_string(fmt_one(KERNEL_BRIDGE, string(root))),
	}
	stop := time.time_add(deadline, -(KERNEL_GRACE + KERNEL_MARGIN))
	for code in setup {
		if failure := kernel_setup(k, policy.root, code, stop); failure != "" {
			kernel_end(k, false)
			return strings.concatenate({"Python is unavailable: the kernel did not start (", failure, ")"}, context.temp_allocator)
		}
	}
	return ""
}

// template with its one %s replaced by value (temporary memory).
@(private = "file")
fmt_one :: proc(template, value: string) -> strings.Builder {
	b := strings.builder_make(context.temp_allocator)
	at := strings.index(template, "%s")
	strings.write_string(&b, template[:at])
	strings.write_string(&b, value)
	strings.write_string(&b, template[at + 2:])
	return b
}

// Runs one setup cell to its end; "" or what went wrong.
@(private = "file")
kernel_setup :: proc(k: ^Kernel, root, code: string, stop: time.Time) -> string {
	k.runs += 1
	digits: [24]u8
	id := strings.concatenate({"setup-", strconv.write_int(digits[:], i64(k.runs), 10)}, context.temp_allocator)
	Request :: struct {
		id, code, cwd: string,
	}
	request, _ := json.marshal(Request{id, code, root}, allocator = context.temp_allocator)
	if !kernel_send(k, string(request), stop) || !kernel_send(k, "\n", stop) do return "it stopped reading"
	failure := ""
	for {
		line, outcome := kernel_line(k, stop, true)
		switch outcome {
		case .Timeout: return "it did not settle in time"
		case .Cancelled: return "cancelled"
		case .Closed: return failure if failure != "" else "it exited"
		case .Line:
		}
		parsed, err := json.parse_string(line, .JSON, allocator = context.temp_allocator)
		frame, is_object := parsed.(json.Object)
		if err != nil || !is_object do continue
		kind := field_text(frame, "type")
		if kind == "fatal" do failure = field_text(frame, "message")
		if field_text(frame, "id") != id do continue
		if kind == "error" do failure = strings.concatenate({field_text(frame, "ename"), ": ", field_text(frame, "evalue")}, context.temp_allocator)
		if kind == "done" {
			if field_text(frame, "status") == "ok" do return ""
			return failure if failure != "" else "setup failed"
		}
	}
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
	// A cell left mid bridge call (its caller went away) still runs in the kernel: it goes.
	if k.run.id != "" do kernel_end(k, true)
	if reset do kernel_end(k, false)
	restarted := false
	if k.pid <= 0 {
		restarted = k.lost
		if failure := kernel_start(k, policy, deadline); failure != "" do return false, failure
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
	heap := runtime.heap_allocator()
	k.run = {
		id = strings.clone(strconv.write_int(digits[:], i64(k.runs), 10), heap),
		stop = stop, limit = limit, restarted = restarted,
		capture = {head = strings.builder_make(heap), tail = make([dynamic]u8, heap)},
		images = strings.builder_make(heap),
		logs = make([dynamic]string, heap),
	}
	Request :: struct {
		id, code, cwd: string,
	}
	request, _ := json.marshal(Request{k.run.id, code, policy.root}, allocator = context.temp_allocator)
	if !kernel_send(k, string(request), stop) || !kernel_send(k, "\n", stop) do return kernel_finish(k, "", 0, false)
	return kernel_wait(policy)
}

// The session's answer to the cell's bridge call: a JSON object {ok, value} or {ok: false,
// error}, as OMP's bridge answers. Then the cell goes on.
kernel_reply :: proc(policy: ^Policy, call, reply: string) -> (bool, string) {
	k := &policy.kernel
	if k.run.id == "" || k.run.call == "" || k.run.call != call do return false, "no Python bridge call is waiting for this reply"
	parsed, err := json.parse_string(reply, .JSON, allocator = context.temp_allocator)
	_, is_object := parsed.(json.Object)
	answer := reply
	if err != nil || !is_object || strings.index_byte(reply, '\n') >= 0 do answer = bridge_error("the bridge reply is not a JSON object")
	// Bridged work pauses the cell's own timeout (OMP's withBridgeTimeoutPause), within its deadline.
	if k.run.reason == "" {
		k.run.stop = time.time_add(k.run.stop, time.diff(k.run.asked, time.now()))
		if time.diff(k.run.stop, k.run.limit) < 0 do k.run.stop = k.run.limit
	}
	delete(k.run.call, runtime.heap_allocator())
	k.run.call = ""
	kernel_answer(k, call, answer)
	return kernel_wait(policy)
}

@(private = "file")
bridge_error :: proc(message: string) -> string {
	Failure :: struct {
		ok:    bool,
		error: string,
	}
	text, _ := json.marshal(Failure{false, message}, allocator = context.temp_allocator)
	return string(text)
}

@(private = "file")
kernel_answer :: proc(k: ^Kernel, call, answer: string) {
	id, _ := json.marshal(call, allocator = context.temp_allocator)
	line := strings.concatenate({`{"type":"tool","op":"omp-bridge-reply","id":`, string(id), `,"reply":`, answer, "}\n"}, context.temp_allocator)
	kernel_send(k, line, time.time_add(time.now(), KERNEL_GRACE))
}

// Reads the running cell's frames until it ends or asks for a bridge call.
@(private = "file")
kernel_wait :: proc(policy: ^Policy) -> (bool, string) {
	k := &policy.kernel
	run := &k.run
	count := 0
	for {
		line, outcome := kernel_line(k, run.stop, run.reason == "")
		if outcome == .Timeout || outcome == .Cancelled {
			if run.reason != "" {
				// The interrupted cell did not settle: the kernel and its state go.
				return kernel_finish(k, "", 0, true)
			}
			run.reason = "timeout" if outcome == .Timeout else "cancelled"
			interrupt := strings.concatenate({`{"type":"interrupt","id":"`, run.id, `"}`, "\n"}, context.temp_allocator)
			run.stop = time.time_add(time.now(), KERNEL_GRACE)
			kernel_send(k, interrupt, run.stop)
			continue
		}
		if outcome == .Closed do return kernel_finish(k, "", 0, false)
		parsed, err := json.parse_string(line, .JSON, allocator = context.temp_allocator)
		frame, is_object := parsed.(json.Object)
		if err != nil || !is_object do continue
		kind := field_text(frame, "type")
		if kind == "fatal" {
			capture_add(&run.capture, transmute([]u8)strings.concatenate({field_text(frame, "message"), "\n"}, context.temp_allocator))
			continue
		}
		if kind == "bridge" {
			call := field_text(frame, "call")
			request := field_text(frame, "request")
			switch {
			case field_text(frame, "id") != run.id:
				// A thread an earlier cell left running (OMP's registration is per run).
				kernel_answer(k, call, bridge_error(strings.concatenate({"No active Python tool bridge session: session:", field_text(frame, "id")}, context.temp_allocator)))
			case run.reason != "":
				kernel_answer(k, call, bridge_error("bridge call aborted: eval cell was interrupted"))
			case call == "" || request == "":
				kernel_answer(k, call, bridge_error("Missing session/run/name"))
			case:
				run.call = strings.clone(call, runtime.heap_allocator())
				run.asked = time.now()
				return true, strings.concatenate({"call ", call, "\n", request}, context.temp_allocator)
			}
			continue
		}
		if field_text(frame, "id") != run.id do continue
		switch kind {
		case "stdout", "stderr":
			capture_add(&run.capture, transmute([]u8)field_text(frame, "data"))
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
			capture_add(&run.capture, transmute([]u8)strings.to_string(b))
		case "image":
			image, _ := frame["image"].(json.Object)
			if note := kernel_image(policy, field_text(image, "data"), &run.images); note != "" do capture_add(&run.capture, transmute([]u8)note)
		case "status":
			// log() lines reach the result (OMP's log block); other status events are display only.
			event, _ := frame["event"].(json.Object)
			if field_text(event, "op") == "log" {
				run.logged += 1
				if len(run.logs) >= MAX_KERNEL_LOGS {
					delete(run.logs[0], runtime.heap_allocator())
					ordered_remove(&run.logs, 0)
				}
				append(&run.logs, strings.clone(field_text(event, "message"), runtime.heap_allocator()))
			}
		case "done":
			if n, is_number := frame["executionCount"].(json.Float); is_number do count = int(n)
			cancelled, _ := frame["cancelled"].(json.Boolean)
			return kernel_finish(k, "ok" if field_text(frame, "status") == "ok" && !cancelled else "error", count, false)
		}
	}
}

// The cell's result (settled "" when the kernel exited or stopped reading: its state is gone;
// killed when an interrupted cell did not settle).
@(private = "file")
kernel_finish :: proc(k: ^Kernel, settled: string, count: int, killed: bool) -> (bool, string) {
	run := &k.run
	status := settled
	if status == "" && !killed do status = "died"
	if run.reason != "" && status != "died" do status = run.reason
	out := kernel_reply_text(run, status, count, killed)
	if settled == "" do kernel_end(k, true)
	else do run_free(run)
	return true, out
}

@(private = "file")
kernel_reply_text :: proc(run: ^Kernel_Run, status: string, count: int, killed: bool) -> string {
	logs := strings.join(run.logs[:], "\n", context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, status)
	strings.write_byte(&b, ' ')
	strings.write_int(&b, count)
	strings.write_string(&b, " 1 " if run.restarted else " 0 ")
	strings.write_string(&b, "1 " if killed else "0 ")
	strings.write_string(&b, strings.to_string(run.images) if strings.builder_len(run.images) > 0 else "-")
	strings.write_byte(&b, ' ')
	strings.write_int(&b, run.logged)
	strings.write_byte(&b, ' ')
	strings.write_int(&b, len(logs))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, logs)
	strings.write_string(&b, capture_text(&run.capture))
	return strings.to_string(b)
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
