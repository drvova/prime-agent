package main

// Isolated evaluation. (native/isolate files source limits) runs untrusted Janet source
// in a fresh worker process of this executable and returns
// {:exit n :signal n :reply s? :output s :exceeded bool}: the reply of the trusted
// `worker-main`, framed as "<nonce> <len>\n<reply>" with a random nonce only native code
// knows (as sessions frame theirs), so nothing the source prints can pose as the reply;
// output is whatever else reached stdout or stderr (capped). The worker:
//   - inherits no environment (no credentials) and has no transport natives,
//   - is bounded by CPU, address-space, file-size and wall-clock limits,
//   - loads the given trusted files, then enables janet_sandbox for everything but
//     in-process compilation, then calls the trusted `worker-main` with the source.
// The limits and the sandbox are native; nothing evaluated can relax them.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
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

	refusal: cstring
	result: Janet
	{
		defer free_all(context.temp_allocator)
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "/proc/self/exe", "--worker",
			fmt.tprint(limit(limits, "cpu", DEFAULT_LIMITS.cpu_seconds, MAX_LIMITS.cpu_seconds)),
			fmt.tprint(limit(limits, "memory-mb", DEFAULT_LIMITS.memory_mb, MAX_LIMITS.memory_mb)),
			fmt.tprint(limit(limits, "wall", DEFAULT_LIMITS.wall_seconds, MAX_LIMITS.wall_seconds)))
		for i in 0 ..< count {
			path, ok := jbytes(entries[i])
			if !ok do refusal = "native/isolate: files must be strings"
			append(&command, strings.clone(path, context.temp_allocator))
		}
		if refusal == nil do result, refusal = run_worker(command[:], source)
	}
	if refusal != nil do janet_panic(refusal)
	return result
}

MAX_WORKER_OUTPUT :: 1024 * 1024

// Runs the worker with source on stdin; stdout and stderr share one pipe read with a
// byte cap, and a worker that exceeds it is killed.
@(private = "file")
run_worker :: proc(command: []string, source: string) -> (result: Janet, refusal: cstring) {
	input, err := os.create_temp_file("", "prime-isolate-*")
	if err != nil do return result, "native/isolate: cannot create input file"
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
	os.write_string(input, source)
	os.seek(input, 0, .Start)
	r, w, pipe_err := os.pipe()
	if pipe_err != nil do return result, "native/isolate: cannot create pipe"
	defer os.close(r)
	process, start_err := os.process_start(
		{command = command, env = {"PRIME_WORKER=1"}, stdin = input, stdout = w, stderr = w})
	os.close(w)
	if start_err != nil do return result, "native/isolate: cannot start worker"
	output := make([dynamic]u8, context.temp_allocator)
	chunk: [64 * 1024]u8
	exceeded := false
	for {
		n, read_err := os.read(r, chunk[:])
		if n > 0 && len(output) + n > MAX_WORKER_OUTPUT {
			exceeded = true
			_ = os.process_kill(process)
			break
		}
		append(&output, ..chunk[:n])
		if read_err != nil || n == 0 do break
	}
	state, _ := os.process_wait(process)
	text := string(output[:])
	reply: Maybe(string)
	// The first nonce header is the frame (the source cannot know the nonce); its body must
	// end the output exactly.
	if at := strings.index(text, strings.concatenate({nonce, " "}, context.temp_allocator)); at >= 0 && !exceeded {
		rest := text[at + len(nonce) + 1:]
		if newline := strings.index_byte(rest, '\n'); newline > 0 {
			if n, ok := strconv.parse_int(rest[:newline], 10); ok && n == len(rest) - newline - 1 {
				reply = rest[newline + 1:]
				text = text[:at]
			}
		}
	}
	t := janet_table(5)
	if r, framed := reply.?; framed do janet_table_put(t, jkeyword("reply"), jstring(r))
	janet_table_put(t, jkeyword("exit"), janet_wrap_integer(i32(state.exit_code)))
	janet_table_put(t, jkeyword("signal"), janet_wrap_integer(i32(state.signal)))
	janet_table_put(t, jkeyword("output"), jstring(text))
	janet_table_put(t, jkeyword("exceeded"), janet_wrap_boolean(exceeded ? 1 : 0))
	return janet_wrap_table(t), nil
}

// Entry point of `prime-odin --worker cpu memory-mb wall trusted-file...` (source on stdin).
worker_main :: proc(args: []string) -> int {
	if len(args) < 3 do return 2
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
	env, ok := sandboxed_env(args[3:])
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

// A Janet VM with the trusted files loaded, every host native refusing, and the
// sandbox enabled for everything but in-process compilation. Lives until exit.
sandboxed_env :: proc(files: []string, extra: []Native = nil) -> (^Janet_Table, bool) {
	if janet_init() != 0 do return nil, false
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	// Trusted modules may name host natives; in a worker each one refuses, except the pure
	// constructor of a cell's capability environment (validation loads candidates with it).
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(native_unavailable), "Unavailable in a worker.")
	janet_def(env, "native/cell-env", janet_wrap_cfunction(native_cell_env), nil)
	for n in extra do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	for path in files {
		if !evaluate_file(env, path) do return nil, false
	}
	janet_sandbox(JANET_SANDBOX_ALL & ~u32(JANET_SANDBOX_COMPILE))
	return env, true
}

native_unavailable :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	janet_panic("host natives are unavailable in an isolated worker")
}
