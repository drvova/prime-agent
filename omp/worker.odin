package main

// The VM of a sandboxed worker (session.odin, and the image builder, image.odin): the
// Janet core, every host native refusing, the trusted files loaded (from their image when
// the host has a current one), then janet_sandbox for everything but in-process
// compilation. The sandbox and the worker's rlimits are native; nothing evaluated can
// relax them.
import "core:sys/posix"

JANET_SANDBOX_ALL :: max(u32)
JANET_SANDBOX_COMPILE :: 32768

cap_resource :: proc(resource: posix.Resource, value: u64, grace: u64 = 0) -> bool {
	r := posix.rlimit{rlim_cur = posix.rlim_t(value), rlim_max = posix.rlim_t(value + grace)}
	return posix.setrlimit(resource, &r) == .OK
}

// The VM of a worker before its trusted files: the core, every host native refusing
// (but the pure ones: native/cell-env and the tools' text natives, tools.odin) and the
// worker's own natives. nil if Janet cannot start.
worker_vm :: proc() -> ^Janet_Table {
	if janet_init() != 0 do return nil
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	// Trusted modules may name host natives; in a worker each one refuses, except the pure
	// constructor of a cell's capability environment (validation loads candidates with it).
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(native_unavailable), "Unavailable in a worker.")
	janet_def(env, "native/cell-env", janet_wrap_cfunction(native_cell_env), nil)
	janet_def(env, "native/hashline-tag", janet_wrap_cfunction(native_hashline_tag), nil)
	janet_def(env, "native/similarity", janet_wrap_cfunction(native_similarity), nil)
	for n in SESSION_NATIVES do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	return env
}

// Whether a worker's image hash argument names an image on descriptor 3 ("-": none,
// EMBEDDED_IMAGE: its own executable's, agent_image.odin).
image_on_fd3 :: proc(image_hash: string) -> bool {
	return image_hash != "-" && image_hash != EMBEDDED_IMAGE
}

// A worker's Janet VM with the trusted files loaded (from the image on
// descriptor 3, or the embedded one, unless image_hash is "-"), and the sandbox enabled
// for everything but in-process compilation. Lives until exit. omp/worker-image tells
// whether an image was used.
sandboxed_env :: proc(files: []string, image_hash: string) -> (^Janet_Table, bool) {
	env := worker_vm()
	if env == nil do return nil, false
	if image_hash == EMBEDDED_IMAGE {
		image, ok := embedded_worker_blob(env)
		if !ok || !unmarshal_modules(env, image, image_registry(env, env, false)) do return nil, false
	} else if image_hash != "-" {
		image, ok := read_image(image_hash)
		if !ok || !unmarshal_modules(env, image, image_registry(env, env, false)) do return nil, false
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
	janet_panic("host natives are unavailable in a worker")
}
