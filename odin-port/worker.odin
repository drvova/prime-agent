package main

// Isolated evaluation. (native/isolate files source limits) runs untrusted Janet source
// in a fresh worker process of this executable and returns
// {:exit n :signal n :output s :exceeded bool} (stdout and stderr, capped). The worker:
//   - inherits no environment (no credentials) and has no transport natives,
//   - is bounded by CPU, address-space, file-size and wall-clock limits,
//   - loads the given trusted files, then enables janet_sandbox for everything but
//     in-process compilation, then calls the trusted `worker-main` with the source.
// The limits and the sandbox are native; nothing evaluated can relax them.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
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
	t := janet_table(4)
	janet_table_put(t, jkeyword("exit"), janet_wrap_integer(i32(state.exit_code)))
	janet_table_put(t, jkeyword("signal"), janet_wrap_integer(i32(state.signal)))
	janet_table_put(t, jkeyword("output"), jstring(string(output[:])))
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

	source, err := os.read_entire_file_from_file(os.stdin, context.allocator)
	if err != nil do return 2
	env, ok := sandboxed_env(args[3:])
	if !ok do return 2
	janet_def(env, "worker/source", jstring(string(source)), "Untrusted source for worker-main.")
	status := janet_dostring(env, "(worker-main worker/source)", "worker", nil)
	libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
	return status == 0 ? 0 : 1
}

// A Janet VM with the trusted files loaded, every host native refusing, and the
// sandbox enabled for everything but in-process compilation. Lives until exit.
sandboxed_env :: proc(files: []string, extra: []Native = nil) -> (^Janet_Table, bool) {
	if janet_init() != 0 do return nil, false
	env := janet_core_env(nil)
	// Trusted modules may name host natives; in a worker each one refuses.
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(native_unavailable), "Unavailable in a worker.")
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
