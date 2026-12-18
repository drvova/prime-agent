package main

// Precompiled worker images. A session or isolate worker compiled every trusted module
// from source before its first cell (~50 ms); now the host keeps, per list of trusted
// files, an image of the bindings those files produce in a worker, and a worker
// unmarshals it (~2 ms) where it would have evaluated the files, before janet_sandbox.
//
// Where an image comes from: only from `omp --image kind file...`, a child the host
// starts natively (empty environment, no input, the worker's rlimits, no descriptor but
// its output), whose VM is built exactly as a worker's (host natives refusing): it
// evaluates the files and marshals the bindings they added. No cell, model output or
// runtime state of host Janet reaches it; host Janet names only the file list, as it does
// for workers. The bytes come back over a private pipe into a sealed memfd (no write, no
// resize) that workers receive as descriptor 3 together with its SHA-256 as an argument,
// and check before unmarshaling. They are never on disk or visible to Janet.
// Freshness: the builder reports a fingerprint of the files it evaluated (device, inode,
// size, mtime and ctime of each, unchanged across its read; ctime cannot be set by a
// process). An image is handed out only while the files still have that fingerprint; on
// a change it is rebuilt and workers load the sources meanwhile. Whoever can change the
// trusted files decides what workers run either way.
// An executable with the agent embedded (agent_image.odin) carries these images for the
// module list too; its workers load them from their own executable instead.
// Images hold no debug information (strip_debug_info): stack traces name functions but
// not lines; OMP_ROOT's sources, loaded without an image, keep them.
import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

MAX_IMAGE :: 64 * 1024 * 1024
// The longest a worker start waits for an image being built before using the sources.
IMAGE_WAIT :: time.Second

Worker_Image :: struct {
	state:       enum {Building, Ready, Failed},
	fingerprint: [32]u8, // of the files: as the builder read them once Ready, else at the build's start
	memfd:       linux.Fd, // sealed; never closed (an image replaced by a rebuild may still be passed on); -1: embedded
	hash:        string, // hex SHA-256 of the image
	kind:        string,
	files:       []string,
}

@(private = "file")
images: map[string]^Worker_Image
@(private = "file")
images_lock: sync.Mutex
@(private = "file")
images_built: sync.Cond

// The worker kinds and the natives their VM defines beyond the refusing host natives.
worker_extras :: proc(kind: string) -> (extra: []Native, ok: bool) {
	switch kind {
	case "session": return SESSION_NATIVES[:], true
	case "isolate": return nil, true
	}
	return nil, false
}

@(private = "file")
fingerprint_file :: proc(ctx: ^sha2.Context_256, path: string, st: linux.Stat) {
	fields := [?]u64{u64(st.dev), u64(st.ino), u64(st.size), u64(st.mtime.time_sec), u64(st.mtime.time_nsec),
		u64(st.ctime.time_sec), u64(st.ctime.time_nsec), u64(len(path))}
	sha2.update(ctx, transmute([]u8)path)
	sha2.update(ctx, ([^]u8)(&fields[0])[:size_of(fields)])
}

@(private = "file")
fingerprint :: proc(files: []string) -> (digest: [32]u8, ok: bool) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for path in files {
		st: linux.Stat
		if linux.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .NONE do return
		fingerprint_file(&ctx, path, st)
	}
	sha2.final(&ctx, digest[:])
	return digest, true
}

// The current image for these files, waiting up to `wait` for one already being built
// (giving up when the calling thread is interrupted); nil means: load the sources, unless
// building (one was already being built, e.g. since startup: worth waiting for). A
// missing or stale image starts a build for later workers. Any thread; an image returned
// stays valid for the process.
worker_image :: proc(kind: string, files: []string, wait: time.Duration = 0) -> (^Worker_Image, bool) {
	if image := embedded_worker_image(kind, files); image != nil do return image, false
	current, ok := fingerprint(files)
	if !ok do return nil, false
	key := strings.join({kind, strings.join(files, "\x00", context.temp_allocator)}, "\x00", context.temp_allocator)
	deadline := time.time_add(time.now(), wait)
	sync.mutex_lock(&images_lock)
	defer sync.mutex_unlock(&images_lock)
	for {
		image, found := images[key]
		if found && image.state == .Building {
			left := time.diff(time.now(), deadline)
			if left <= 0 || interrupted() do return nil, true
			sync.cond_wait_with_timeout(&images_built, &images_lock, min(left, 20 * time.Millisecond))
			continue
		}
		if found && image.fingerprint == current do return image.state == .Ready ? image : nil, false
		// Missing, stale, or failed with files that changed since: (re)build.
		h := runtime.heap_allocator()
		image = new(Worker_Image, h)
		image^ = {state = .Building, fingerprint = current, kind = strings.clone(kind, h), files = make([]string, len(files), h)}
		for f, i in files do image.files[i] = strings.clone(f, h)
		if !found do key = strings.clone(key, h)
		images[key] = image
		if thread.create_and_start_with_data(image, build_image, self_cleanup = true) == nil do image.state = .Failed
		return nil, false
	}
}

// On a thread of its own: runs the builder and publishes its image (or the failure).
@(private = "file")
build_image :: proc(data: rawptr) {
	// Temporary memory starts small (as on offload threads) and goes with the thread.
	runtime.default_temp_allocator_init(&runtime.global_default_temp_allocator_data, 64 * 1024, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
	image := (^Worker_Image)(data)
	state: type_of(image.state) = .Failed
	defer {
		sync.mutex_lock(&images_lock)
		image.state = state
		sync.cond_broadcast(&images_built)
		sync.mutex_unlock(&images_lock)
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, "/proc/self/exe", "--image", image.kind)
	append(&command, ..image.files)
	memfd, memfd_err := linux.memfd_create("prime-worker-image", {.CLOEXEC, .ALLOW_SEALING})
	if memfd_err != .NONE do return
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC}) != .NONE {
		linux.close(memfd)
		return
	}
	null := posix.open("/dev/null", {.RDWR, .CLOEXEC})
	process, started := spawn_worker(command[:], null, posix.FD(fds[1]), null)
	posix.close(null)
	linux.close(fds[1])
	// "<fingerprint hex> <length>\n<image>": the image goes straight into the memfd.
	header: [128]u8
	header_len, size, written := 0, -1, 0
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [64 * 1024]u8
	failed := !started
	for !failed {
		n, err := linux.read(fds[0], chunk[:])
		if err == .EINTR do continue
		if n <= 0 do break
		body := chunk[:n]
		if size < 0 {
			end := min(n, len(header) - header_len)
			copy(header[header_len:], body[:end])
			newline := strings.index_byte(string(header[:header_len + end]), '\n')
			if newline < 0 {
				header_len += end
				failed = header_len == len(header)
				continue
			}
			body = body[newline + 1 - header_len:]
			header_len = newline
			_, _, digits := strings.partition(string(header[:header_len]), " ")
			parsed, ok := strconv.parse_int(digits, 10)
			size = parsed if ok && parsed > 0 && parsed <= MAX_IMAGE else -1
			failed = size < 0
		}
		failed ||= written + len(body) > size
		if !failed do failed = !write_all(posix.FD(memfd), body)
		sha2.update(&ctx, body)
		written += len(body)
	}
	linux.close(fds[0])
	if started {
		if failed do _ = os.process_kill(process)
		exit, _ := os.process_wait(process)
		failed ||= !exit.success
	}
	digest, _, _ := strings.partition(string(header[:max(header_len, 0)]), " ")
	decoded, hex_err := hex.decode(transmute([]u8)digest, context.temp_allocator)
	if failed || written != size || hex_err != nil || len(decoded) != 32 ||
	   linux.fcntl_add_seals(memfd, linux.F_ADD_SEALS, {.SEAL, .SHRINK, .GROW, .WRITE}) != .NONE {
		linux.close(memfd)
		return
	}
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	sync.mutex_lock(&images_lock)
	copy(image.fingerprint[:], decoded)
	image.memfd = memfd
	image.hash = string(hex.encode(sum[:], runtime.heap_allocator()))
	sync.mutex_unlock(&images_lock)
	state = .Ready
}

// Entry point of `omp --image kind file...`: writes the image to stdout.
image_main :: proc(args: []string) -> int {
	linux.close_range(3, max(linux.Fd), {})
	if len(args) < 2 do return 2
	extra, known := worker_extras(args[0])
	if !known do return 2
	if !cap_resource(.CPU, 60, 1) || !cap_resource(.AS, 2048 * 1024 * 1024) || !cap_resource(.FSIZE, 0) || !cap_resource(.CORE, 0) {
		return 2
	}
	posix.alarm(60)
	// A Ctrl-C meant for the host's turn would otherwise end the build for the process.
	posix.signal(.SIGINT, auto_cast posix.SIG_IGN)
	env := worker_vm(extra)
	if env == nil do return 2
	snapshot := janet_table_clone(env)
	janet_gcroot(janet_wrap_table(snapshot))
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for path in args[1:] {
		cpath := strings.clone_to_cstring(path)
		before, after: linux.Stat
		if linux.stat(cpath, &before) != .NONE do return 1
		source, err := os.read_entire_file(path, context.allocator)
		if err != nil || linux.stat(cpath, &after) != .NONE do return 1
		if before.ino != after.ino || before.dev != after.dev || before.size != after.size || before.mtime != after.mtime || before.ctime != after.ctime {
			return 1
		}
		fingerprint_file(&ctx, path, before)
		if !evaluate_source(env, source, path) do return 1
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	image, ok := marshal_modules(env, snapshot, image_registry(snapshot, env, extra, true))
	if !ok do return 1
	header := fmt.tprintf("%s %d\n", string(hex.encode(digest[:], context.temp_allocator)), len(image))
	if !write_all(1, transmute([]u8)header) || !write_all(1, image) do return 1
	return 0
}

// What marshaling may refer to rather than copy: core values (Janet's image dictionaries),
// the worker's natives by name, and the environment itself (closures over (curenv)).
// reverse: value -> name, for marshaling; else name -> value. Names are looked up in
// pristine, the environment as worker_vm made it (before any trusted file).
image_registry :: proc(pristine, env: ^Janet_Table, extra: []Native, reverse: bool) -> ^Janet_Table {
	dict := jfield(janet_get(janet_wrap_table(pristine), jsymbol("make-image-dict" if reverse else "load-image-dict")), "value")
	if !jis(dict, .Table) do return nil
	registry := janet_table_clone(janet_unwrap_table(dict))
	enter :: proc(registry: ^Janet_Table, name: cstring, value: Janet, reverse: bool) {
		if reverse do janet_table_put(registry, value, jsymbol(name))
		else do janet_table_put(registry, jsymbol(name), value)
	}
	for n in NATIVES do enter(registry, n.name, jfield(janet_get(janet_wrap_table(pristine), jsymbol(n.name)), "value"), reverse)
	for n in extra do enter(registry, n.name, jfield(janet_get(janet_wrap_table(pristine), jsymbol(n.name)), "value"), reverse)
	enter(registry, "omp/env", janet_wrap_table(env), reverse)
	return registry
}

// The bindings the trusted files added or replaced (compared with snapshot, the
// environment before them), marshaled with registry (image_registry's, reverse).
marshal_modules :: proc(env, snapshot, registry: ^Janet_Table) -> ([]u8, bool) {
	if registry == nil do return nil, false
	own := janet_table(256)
	entries: [^]Janet_KV
	count, capacity: i32
	janet_dictionary_view(janet_wrap_table(env), &entries, &count, &capacity)
	for kv in entries[:capacity] {
		if jis(kv.key, .Nil) do continue
		if janet_get(janet_wrap_table(snapshot), kv.key) != kv.value do janet_table_put(own, kv.key, kv.value)
	}
	strip_debug_info(janet_wrap_table(own))
	// marshal runs from a private environment holding only it and its arguments, so no
	// binding a trusted file made can stand in for it.
	scratch := janet_table(4)
	janet_table_put(scratch, jsymbol("marshal"), janet_get(janet_wrap_table(snapshot), jsymbol("marshal")))
	bind_value(scratch, "own", janet_wrap_table(own))
	bind_value(scratch, "registry", janet_wrap_table(registry))
	out: Janet
	if janet_dostring(scratch, "(marshal own registry)", "image", &out) != 0 do return nil, false
	bytes, ok := jbytes(out)
	if !ok do return nil, false
	return transmute([]u8)strings.clone(bytes), true
}

// The image's bindings into env: in a worker before the sandbox (env fresh from worker_vm,
// registry image_registry's), or the host's (agent_image.odin).
unmarshal_modules :: proc(env: ^Janet_Table, image: []u8, registry: ^Janet_Table) -> bool {
	if registry == nil do return false
	scratch := janet_table(4)
	janet_table_put(scratch, jsymbol("unmarshal"), janet_get(janet_wrap_table(env), jsymbol("unmarshal")))
	// A view of the bytes, not a copy (no hashing of a megabyte string): a buffer that
	// never owns or grows its memory, reachable only from scratch.
	bind_value(scratch, "image", janet_wrap_buffer(janet_pointer_buffer_unsafe(raw_data(image), i32(len(image)), i32(len(image)))))
	bind_value(scratch, "registry", janet_wrap_table(registry))
	own: Janet
	if janet_dostring(scratch, "(unmarshal image registry)", "image", &own) != 0 || !jis(own, .Table) do return false
	entries: [^]Janet_KV
	count, capacity: i32
	janet_dictionary_view(own, &entries, &count, &capacity)
	for kv in entries[:capacity] do if !jis(kv.key, .Nil) do janet_table_put(env, kv.key, kv.value)
	return true
}

@(private = "file")
bind_value :: proc(env: ^Janet_Table, name: cstring, value: Janet) {
	binding := janet_table(1)
	janet_table_put(binding, jkeyword("value"), value)
	janet_table_put(env, jsymbol(name), janet_wrap_table(binding))
}

// In a worker: the image on descriptor 3 (then closed), if its SHA-256 is hash.
read_image :: proc(hash: string) -> ([]u8, bool) {
	defer linux.close(3)
	st: linux.Stat
	if linux.fstat(3, &st) != .NONE || st.size == 0 || st.size > MAX_IMAGE do return nil, false
	image := make([]u8, int(st.size))
	got := 0
	for got < len(image) {
		n, err := linux.pread(3, image[got:], i64(got))
		if err == .EINTR do continue
		if err != .NONE || n <= 0 {
			delete(image)
			return nil, false
		}
		got += n
	}
	sum: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, image)
	sha2.final(&ctx, sum[:])
	if string(hex.encode(sum[:], context.temp_allocator)) != hash {
		delete(image)
		return nil, false
	}
	return image, true
}

