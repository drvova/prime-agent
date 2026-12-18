package main

// Isolated evaluation. (native/isolate files source limits) runs untrusted Janet source
// in a fresh worker process of this executable and returns
// {:exit n :signal n :reply s? :output s :exceeded bool}: the reply of the trusted
// `worker-main`, framed as "<nonce> <len>\n<reply>" with a random nonce only native code
// knows (as sessions frame theirs), so nothing the source prints can pose as the reply;
// output is whatever else reached stdout or stderr (capped). The worker:
//   - inherits no environment (no credentials) and has no transport natives,
//   - is bounded by CPU, address-space, file-size and wall-clock limits,
//   - loads the given trusted files (from their image, image.odin, when the host has a
//     current one), then enables janet_sandbox for everything but in-process
//     compilation, then calls the trusted `worker-main` with the source.
// The limits and the sandbox are native; nothing evaluated can relax them.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

JANET_SANDBOX_ALL :: max(u32)
JANET_SANDBOX_COMPILE :: 32768

Worker_Limits :: struct {
	cpu_seconds:  int,
	memory_mb:    int,
	wall_seconds: int,
}

DEFAULT_LIMITS :: Worker_Limits{cpu_seconds = 5, memory_mb = 512, wall_seconds = 10}
MAX_LIMITS :: Worker_Limits{cpu_seconds = 120, memory_mb = 4096, wall_seconds = 300}

@(private = "file")
limit :: proc(limits: Janet, name: cstring, default, ceiling: int) -> int {
	value := jfield(limits, name)
	if !jis(value, .Number) do return default
	n := int(janet_unwrap_number(value))
	return clamp(n, 1, ceiling)
}

cap_resource :: proc(resource: posix.Resource, value: u64, grace: u64 = 0) -> bool {
	r := posix.rlimit{rlim_cur = posix.rlim_t(value), rlim_max = posix.rlim_t(value + grace)}
	return posix.setrlimit(resource, &r) == .OK
}

native_isolate :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 3)
	files := argv[0]
	source, source_ok := jbytes(argv[1])
	limits := argv[2]
	entries: [^]Janet
	count: i32
	if !source_ok || janet_indexed_view(files, &entries, &count) == 0 {
		janet_panic("native/isolate: expected (files source limits)")
	}
	for i in 0 ..< count {
		if _, ok := jbytes(entries[i]); !ok do janet_panic("native/isolate: files must be strings")
	}
	// The worker runs on a thread (offload.odin) while the event loop serves other fibers;
	// everything it needs is copied to the heap first.
	h := runtime.heap_allocator()
	run := new(Isolate_Run, h)
	// argv: --worker cpu memory-mb wall image-hash file...; the image is chosen on the thread.
	run.command = make([]string, 6 + int(count), h)
	run.command[0] = strings.clone("/proc/self/exe", h)
	run.command[1] = strings.clone("--worker", h)
	run.command[2] = fmt.aprint(limit(limits, "cpu", DEFAULT_LIMITS.cpu_seconds, MAX_LIMITS.cpu_seconds), allocator = h)
	run.command[3] = fmt.aprint(limit(limits, "memory-mb", DEFAULT_LIMITS.memory_mb, MAX_LIMITS.memory_mb), allocator = h)
	run.command[4] = fmt.aprint(limit(limits, "wall", DEFAULT_LIMITS.wall_seconds, MAX_LIMITS.wall_seconds), allocator = h)
	run.command[5] = strings.clone("-", h)
	for i in 0 ..< count {
		path, _ := jbytes(entries[i])
		run.command[6 + i] = strings.clone(path, h)
	}
	run.source = strings.clone(source, h)
	run.output = make([dynamic]u8, h)
	await_thread(isolate_work, isolate_finish, run)
}

MAX_WORKER_OUTPUT :: 1024 * 1024

@(private = "file")
Isolate_Run :: struct {
	command:   []string,
	source:    string,
	output:    [dynamic]u8,
	exit_code: int,
	signal:    int,
	exceeded:  bool,
	framed:      bool, // output[reply_start:] is worker-main's framed reply
	reply_start: int,
	output_len:  int,  // output[:output_len] is everything else
	refusal:   cstring, // static text
}

// On the worker's thread: runs it with source on stdin; stdout and stderr share one pipe
// read with a byte cap, and a worker that exceeds it, or is interrupted (SIGINT), is killed.
@(private = "file")
isolate_work :: proc(data: rawptr) {
	run := (^Isolate_Run)(data)
	input, err := os.create_temp_file("", "prime-isolate-*")
	if err != nil {
		run.refusal = "native/isolate: cannot create input file"
		return
	}
	input_name := strings.clone(os.name(input), context.temp_allocator)
	defer os.remove(input_name)
	defer os.close(input)
	nonce_bytes: [16]u8
	crypto.rand_bytes(nonce_bytes[:])
	nonce := string(hex.encode(nonce_bytes[:], context.temp_allocator))
	// The worker reads the nonce line and the source, then loses its stdin before any
	// untrusted code runs.
	os.write_string(input, nonce)
	os.write_string(input, "\n")
	os.write_string(input, run.source)
	os.seek(input, 0, .Start)
	r, w, pipe_err := os.pipe()
	if pipe_err != nil {
		run.refusal = "native/isolate: cannot create pipe"
		return
	}
	defer os.close(r)
	image, _ := worker_image("isolate", run.command[6:], IMAGE_WAIT)
	command := slice.clone(run.command, context.temp_allocator)
	if image != nil do command[5] = image.hash
	process, started := spawn_worker(command, posix.FD(os.fd(input)), posix.FD(os.fd(w)), posix.FD(os.fd(w)), image)
	os.close(w)
	if !started {
		run.refusal = "native/isolate: cannot start worker"
		return
	}
	chunk: [64 * 1024]u8
	fd := posix.FD(os.fd(r))
	for {
		if interrupted() {
			_ = os.process_kill(process)
			break
		}
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.read(fd, &chunk[0], len(chunk))
		if n > 0 && len(run.output) + int(n) > MAX_WORKER_OUTPUT {
			run.exceeded = true
			_ = os.process_kill(process)
			break
		}
		if n <= 0 do break
		append(&run.output, ..chunk[:n])
	}
	state, _ := os.process_wait(process)
	run.exit_code, run.signal = state.exit_code, state.signal
	// The first nonce header is the frame (the source cannot know the nonce); its body must
	// end the output exactly. What precedes it is the output.
	text := string(run.output[:])
	run.output_len = len(text)
	if at := strings.index(text, strings.concatenate({nonce, " "}, context.temp_allocator)); at >= 0 && !run.exceeded {
		rest := text[at + len(nonce) + 1:]
		if newline := strings.index_byte(rest, '\n'); newline > 0 {
			if n, ok := strconv.parse_int(rest[:newline], 10); ok && n == len(rest) - newline - 1 {
				run.framed, run.reply_start, run.output_len = true, at + len(nonce) + 1 + newline + 1, at
			}
		}
	}
}

// On the main thread: the result table, or the refusal raised in the waiting fiber.
@(private = "file")
isolate_finish :: proc(data: rawptr, resumed: bool) -> Janet {
	run := (^Isolate_Run)(data)
	h := runtime.heap_allocator()
	defer {
		for part in run.command do delete(part, h)
		delete(run.command, h)
		delete(run.source, h)
		delete(run.output)
		free(run, h)
	}
	if run.refusal != nil {
		offload_raise = true
		return jstring(string(run.refusal))
	}
	text := string(run.output[:])
	t := janet_table(5)
	if run.framed do janet_table_put(t, jkeyword("reply"), jstring(text[run.reply_start:]))
	janet_table_put(t, jkeyword("exit"), janet_wrap_integer(i32(run.exit_code)))
	janet_table_put(t, jkeyword("signal"), janet_wrap_integer(i32(run.signal)))
	janet_table_put(t, jkeyword("output"), jstring(text[:run.output_len]))
	janet_table_put(t, jkeyword("exceeded"), janet_wrap_boolean(run.exceeded ? 1 : 0))
	return janet_wrap_table(t)
}

// Entry point of `omp --worker cpu memory-mb wall image-hash trusted-file...`
// (source on stdin; the image, unless the hash is "-", on descriptor 3).
worker_main :: proc(args: []string) -> int {
	if len(args) < 4 do return 2
	linux.close_range(4 if image_on_fd3(args[3]) else 3, max(linux.Fd), {})
	cpu, _ := strconv.parse_int(args[0])
	memory, _ := strconv.parse_int(args[1])
	wall, _ := strconv.parse_int(args[2])
	if cpu <= 0 || memory <= 0 || wall <= 0 do return 2
	if !cap_resource(.CPU, u64(cpu), 1) /* SIGXCPU first, SIGKILL a second later */ || !cap_resource(.AS, u64(memory) * 1024 * 1024) ||
	   !cap_resource(.FSIZE, 0) || !cap_resource(.CORE, 0) {
		return 2
	}
	posix.alarm(c.uint(wall))

	input, err := os.read_entire_file_from_file(os.stdin, context.allocator)
	if err != nil do return 2
	newline := strings.index_byte(string(input), '\n')
	if newline <= 0 do return 2
	nonce, source := string(input[:newline]), string(input[newline + 1:])
	// The nonce must not stay readable (stdin could be rewound): stdin becomes /dev/null.
	null := posix.open("/dev/null", {})
	if null < 0 || posix.dup2(null, 0) < 0 do return 2
	posix.close(null)
	env, ok := sandboxed_env(args[4:], args[3], "isolate")
	if !ok do return 2
	janet_def(env, "worker/source", jstring(source), "Untrusted source for worker-main.")
	reply: Janet
	status := janet_dostring(env, "(worker-main worker/source)", "worker", &reply)
	libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
	text, is_text := jbytes(reply)
	if status != 0 || !is_text do return 1
	header := fmt.tprintf("%s %d\n", nonce, len(text))
	if !write_all(1, transmute([]u8)header) || !write_all(1, transmute([]u8)text) do return 1
	return 0
}

// The VM of a worker before its trusted files: the core, every host native refusing
// (but the pure ones: native/cell-env and the tools' text natives, tools.odin) and the
// worker's own natives. nil if Janet cannot start.
worker_vm :: proc(extra: []Native) -> ^Janet_Table {
	if janet_init() != 0 do return nil
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	// Trusted modules may name host natives; in a worker each one refuses, except the pure
	// constructor of a cell's capability environment (validation loads candidates with it).
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(native_unavailable), "Unavailable in a worker.")
	janet_def(env, "native/cell-env", janet_wrap_cfunction(native_cell_env), nil)
	janet_def(env, "native/hashline-tag", janet_wrap_cfunction(native_hashline_tag), nil)
	janet_def(env, "native/similarity", janet_wrap_cfunction(native_similarity), nil)
	for n in extra do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	return env
}

// Whether a worker's image hash argument names an image on descriptor 3 ("-": none,
// EMBEDDED_IMAGE: its own executable's, agent_image.odin).
image_on_fd3 :: proc(image_hash: string) -> bool {
	return image_hash != "-" && image_hash != EMBEDDED_IMAGE
}

// A Janet VM of this kind of worker with the trusted files loaded (from the image on
// descriptor 3, or the embedded one, unless image_hash is "-"), and the sandbox enabled
// for everything but in-process compilation. Lives until exit. omp/worker-image tells
// whether an image was used.
sandboxed_env :: proc(files: []string, image_hash: string, kind: string, extra: []Native = nil) -> (^Janet_Table, bool) {
	env := worker_vm(extra)
	if env == nil do return nil, false
	if image_hash == EMBEDDED_IMAGE {
		image, ok := embedded_worker_blob(env, kind)
		if !ok || !unmarshal_modules(env, image, image_registry(env, env, extra, false)) do return nil, false
	} else if image_hash != "-" {
		image, ok := read_image(image_hash)
		if !ok || !unmarshal_modules(env, image, image_registry(env, env, extra, false)) do return nil, false
		delete(image)
	} else {
		for path in files {
			if !evaluate_file(env, path) do return nil, false
		}
	}
	janet_def(env, "omp/worker-image", janet_wrap_boolean(image_hash != "-" ? 1 : 0), "Whether the trusted modules came from the host's image.")
	janet_sandbox(JANET_SANDBOX_ALL & ~u32(JANET_SANDBOX_COMPILE))
	return env, true
}

native_unavailable :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	janet_panic("host natives are unavailable in an isolated worker")
}
