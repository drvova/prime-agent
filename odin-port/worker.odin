package main

// Sandboxed workers: processes of this executable that evaluate untrusted Janet (the cells
// of eval sessions, session.odin, and the tests that validate a generation,
// agent/generations.janet, which run as sessions too). A worker:
//   - inherits no environment (no credentials) and has no transport natives (every host
//     native refuses, worker_vm),
//   - is bounded by CPU, address-space, file-size and core rlimits it sets on itself before
//     any untrusted code runs (session_main), and by the parent's wall clock,
//   - loads the given trusted files (from their image, image.odin, when the host has a
//     current one), then enables janet_sandbox for everything but in-process compilation.
// The limits and the sandbox are native; nothing evaluated can relax them.
import "core:os"
import "core:strings"
import "core:sys/posix"

JANET_SANDBOX_ALL :: max(u32)
JANET_SANDBOX_COMPILE :: 32768

cap_resource :: proc(resource: posix.Resource, value: u64, grace: u64 = 0) -> bool {
	r := posix.rlimit{rlim_cur = posix.rlim_t(value), rlim_max = posix.rlim_t(value + grace)}
	return posix.setrlimit(resource, &r) == .OK
}

// Starts this executable as a worker (or image builder): the given stdin, stdout and
// stderr, the image's sealed memfd as descriptor 3 when given, no other descriptor, and
// only PRIME_WORKER=1 in the environment (no credentials).
spawn_worker :: proc(command: []string, stdin, stdout, stderr: posix.FD, image: ^Worker_Image = nil) -> (os.Process, bool) {
	argv := make([]cstring, len(command) + 1, context.temp_allocator)
	for arg, i in command do argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
	env := [?]cstring{"PRIME_WORKER=1", nil}
	pid := spawn({path = "/proc/self/exe", argv = argv, env = raw_data(env[:]), stdio = {stdin, stdout, stderr},
		extra = posix.FD(image.memfd) if image != nil else -1})
	if pid < 0 do return {}, false
	process, _ := os.process_open(int(pid))
	return process, true
}

// The VM of a worker before its trusted files: the core, every host native refusing
// (but the pure native/cell-env, native/cell-inserted, native/error-kind, native/cell-resume,
// native/cell-value, native/cell-code and native/cell-retained) and the worker's own natives. nil if Janet cannot start.
worker_vm :: proc(extra: []Native) -> ^Janet_Table {
	if janet_init() != 0 do return nil
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	// Trusted modules may name host natives; in a worker each one refuses, except the pure
	// constructor of a cell's capability environment (validation loads candidates with it)
	// and the kind of a native error (agent/cell-api.janet branches on it).
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(native_unavailable), "Unavailable in a worker.")
	janet_def(env, "native/cell-env", janet_wrap_cfunction(native_cell_env), nil)
	janet_def(env, "native/cell-inserted", janet_wrap_cfunction(native_cell_inserted), nil)
	janet_def(env, "native/error-kind", janet_wrap_cfunction(native_error_kind), nil)
	janet_def(env, "native/cell-resume", janet_wrap_cfunction(native_cell_resume), nil)
	janet_def(env, "native/cell-value", janet_wrap_cfunction(native_cell_value), nil)
	janet_def(env, "native/cell-code", janet_wrap_cfunction(native_cell_code), nil)
	janet_def(env, "native/cell-retained", janet_wrap_cfunction(native_cell_retained), nil)
	for n in extra do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	return env
}

// A Janet VM with the trusted files loaded (from the image on descriptor 3 when
// image_hash is not "-"), and the sandbox enabled for everything but in-process
// compilation. Lives until exit. prime/worker-image tells whether the image was used.
sandboxed_env :: proc(files: []string, image_hash: string, extra: []Native = nil) -> (^Janet_Table, bool) {
	env := worker_vm(extra)
	if env == nil do return nil, false
	if image_hash != "-" {
		image, ok := read_image(image_hash)
		if !ok || !unmarshal_modules(env, image, extra) do return nil, false
		delete(image)
	} else {
		for path in files {
			if !evaluate_file(env, path) do return nil, false
		}
	}
	janet_def(env, "prime/worker-image", janet_wrap_boolean(image_hash != "-" ? 1 : 0), "Whether the trusted modules came from the host's image.")
	janet_sandbox(JANET_SANDBOX_ALL & ~u32(JANET_SANDBOX_COMPILE))
	return env, true
}

native_unavailable :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	janet_panic("host natives are unavailable in an isolated worker")
}
