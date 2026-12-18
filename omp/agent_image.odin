package main

// The precompiled agent. omp/build.sh builds twice: the first executable writes the image
// (`OMP_ROOT=omp omp --build-image FILE`), the second embeds it (-define:OMP_IMAGE=FILE).
// A host started without OMP_ROOT then unmarshals the image (a few ms) instead of compiling
// agent/ from source (~100 ms), and runs from any directory: everything it reads from its
// root at runtime is read while the modules load (agent/agents/*.md, lsp-defaults.json),
// so it is in the image as Janet data. OMP_ROOT, and file mode (tests, scripts), still
// load the sources; so does an executable built without an image.
//
// Image: "omp-agent-image\n", then sections "<name> <length>\n<bytes>":
//   abi      image_abi of the executable that wrote it; another one refuses the image
//   modules  agent/MODULES (the load order)
//   host     the bindings MODULES and agent/cli.janet add to the host's environment,
//            marshaled as image.odin marshals a worker's (core values, natives and the
//            environment by name), plus the guarded file functions (store.odin) by name
//   isolate, session  the worker images (image.odin) of MODULES, and of MODULES and
//            agent/cell-api.janet, made by `omp --image` children as at runtime
// A worker of an embedded host loads its kind's image from its own executable (hash
// argument "embedded"): the bytes are the executable's, which nothing at runtime writes,
// so there is no memfd to hand over or hash to check; the sandbox still follows.
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"

OMP_IMAGE_PATH :: #config(OMP_IMAGE, "")
when OMP_IMAGE_PATH != "" {
	@(rodata)
	embedded_image := #load(OMP_IMAGE_PATH)
} else {
	embedded_image: []u8
}

IMAGE_MAGIC :: "omp-agent-image\n"
EMBEDDED_IMAGE :: "embedded" // a worker's image hash argument: its own executable's copy
CELL_API_FILE :: "agent/cell-api.janet"

Agent_Image :: struct {
	abi, modules, host, isolate, session: string,
}

// Set when the host runs from the embedded image: worker_image hands out its worker images
// for exactly the file lists agent/isolation.janet names under the root.
@(private = "file")
embedded: struct {
	active:           bool,
	root:             string,
	modules:          []string,
	isolate, session: Worker_Image,
}

// What an image's marshaled values refer to by name: Janet's build and every native name.
// An executable that differs in either cannot use another's image.
image_abi :: proc(env: ^Janet_Table) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	add :: proc(ctx: ^sha2.Context_256, s: string) {
		sha2.update(ctx, transmute([]u8)s)
		sha2.update(ctx, []u8{0})
	}
	add(&ctx, IMAGE_MAGIC)
	for name in ([]cstring{"janet/version", "janet/build"}) {
		value, _ := jbytes(jfield(janet_get(janet_wrap_table(env), jsymbol(name)), "value"))
		add(&ctx, value)
	}
	for n in NATIVES do add(&ctx, string(n.name))
	for n in SESSION_NATIVES do add(&ctx, string(n.name))
	for name in GUARDED_CORE do add(&ctx, string(name))
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return string(hex.encode(digest[:], context.temp_allocator))
}

parse_image :: proc(image: []u8) -> (parsed: Agent_Image, ok: bool) {
	rest := string(image)
	if !strings.has_prefix(rest, IMAGE_MAGIC) do return
	rest = rest[len(IMAGE_MAGIC):]
	for len(rest) > 0 {
		newline := strings.index_byte(rest, '\n')
		if newline < 0 do return
		name, _, digits := strings.partition(rest[:newline], " ")
		size, size_ok := strconv.parse_int(digits, 10)
		rest = rest[newline + 1:]
		if !size_ok || size < 0 || size > len(rest) do return
		body := rest[:size]
		rest = rest[size:]
		switch name {
		case "abi": parsed.abi = body
		case "modules": parsed.modules = body
		case "host": parsed.host = body
		case "isolate": parsed.isolate = body
		case "session": parsed.session = body
		}
	}
	return parsed, parsed.abi != "" && parsed.modules != "" && parsed.host != "" && parsed.isolate != "" && parsed.session != ""
}

has_embedded_image :: proc() -> bool {
	return len(embedded_image) > 0
}

@(private = "file")
image_mismatch :: proc() {
	fmt.eprintln("omp: the agent image embedded in this executable cannot be loaded (it was built by another")
	fmt.eprintln("build of omp, or is damaged). Rebuild with omp/build.sh, or set OMP_ROOT to the directory")
	fmt.eprintln("holding agent/ to load the sources.")
}

// The host's environment from the embedded image (instead of evaluating MODULES and
// agent/cli.janet), after main has bound the natives and guarded the file functions.
load_embedded_agent :: proc(env: ^Janet_Table, root: string) -> bool {
	image, ok := parse_image(embedded_image)
	if !ok || image.abi != image_abi(env) {
		image_mismatch()
		return false
	}
	if !unmarshal_modules(env, transmute([]u8)image.host, host_registry(env, env, false)) {
		image_mismatch()
		return false
	}
	modules := strings.split_lines(image.modules)
	define_modules(env, modules)
	embedded = {active = true, root = root, modules = modules}
	embedded.isolate = {state = .Ready, memfd = -1, hash = EMBEDDED_IMAGE, kind = "isolate"}
	embedded.session = {state = .Ready, memfd = -1, hash = EMBEDDED_IMAGE, kind = "session"}
	return true
}

// omp/modules: MODULES's lines, which agent/isolation.janet gives workers (under omp/root).
define_modules :: proc(env: ^Janet_Table, modules: []string) {
	list := janet_array(i32(len(modules)))
	for m in modules do janet_array_push(list, jstring(m))
	janet_def(env, "omp/modules", janet_wrap_array(list), "agent/MODULES: the agent's modules in load order.")
}

// The embedded worker image for these files, if they are exactly the module list (and
// agent/cell-api.janet for a session) under the root.
embedded_worker_image :: proc(kind: string, files: []string) -> ^Worker_Image {
	if !embedded.active do return nil
	image := &embedded.isolate
	expected := len(embedded.modules)
	if kind == "session" {
		image = &embedded.session
		expected += 1
		if len(files) != expected || files[expected - 1] != root_path(embedded.root, CELL_API_FILE) do return nil
	} else if kind != "isolate" {
		return nil
	}
	if len(files) != expected do return nil
	for m, i in embedded.modules do if files[i] != root_path(embedded.root, m) do return nil
	return image
}

@(private = "file")
root_path :: proc(root, file: string) -> string {
	return strings.concatenate({root, "/", file}, context.temp_allocator)
}

// In a worker: its kind's image from its own executable.
embedded_worker_blob :: proc(env: ^Janet_Table, kind: string) -> ([]u8, bool) {
	image, ok := parse_image(embedded_image)
	if !ok || image.abi != image_abi(env) do return nil, false
	switch kind {
	case "isolate": return transmute([]u8)image.isolate, true
	case "session": return transmute([]u8)image.session, true
	}
	return nil, false
}

// The host's registry: image_registry's names and the guarded file functions, which
// every module binds instead of core's (guard_key_files).
@(private = "file")
host_registry :: proc(pristine, env: ^Janet_Table, reverse: bool) -> ^Janet_Table {
	registry := image_registry(pristine, env, nil, reverse)
	if registry == nil do return nil
	for name in GUARDED_CORE {
		key := jsymbol(strings.clone_to_cstring(fmt.tprintf("omp/guarded/%s", name), context.temp_allocator))
		value := jfield(janet_get(janet_wrap_table(pristine), jsymbol(name)), "value")
		if reverse do janet_table_put(registry, value, key)
		else do janet_table_put(registry, key, value)
	}
	return registry
}

// Entry point of `omp --build-image FILE` (OMP_ROOT: the directory holding agent/). The
// sources are evaluated from the root by relative paths ("agent/json.janet", the root
// "."), so the image does not depend on where they were built: the same sources and
// executable give the same bytes.
build_image_main :: proc(args: []string) -> int {
	source_root := os.get_env("OMP_ROOT", context.allocator)
	if len(args) != 1 || source_root == "" {
		fmt.eprintln("usage: OMP_ROOT=DIR omp --build-image FILE")
		return 2
	}
	out_path := args[0]
	if !strings.has_prefix(out_path, "/") {
		cwd, cwd_err := os.get_working_directory(context.allocator)
		if cwd_err != nil do return 2
		out_path = strings.concatenate({cwd, "/", out_path})
	}
	if os.change_directory(source_root) != nil {
		fmt.eprintln("cannot use", source_root, "or", args[0])
		return 2
	}
	root := "."
	listing, err := os.read_entire_file(root_path(root, "agent/MODULES"), context.allocator)
	if err != nil {
		fmt.eprintln("cannot read agent/MODULES under", source_root)
		return 2
	}
	modules := strings.split_lines(strings.trim_space(string(listing)))
	files := make([dynamic]string)
	for m in modules do append(&files, m)

	// The host's bindings, in a VM built as main builds the host's.
	if janet_init() != 0 do return 1
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	guard_key_files(env)
	janet_def(env, "omp/root", jstring(root), "Directory holding agent/.")
	snapshot := janet_table_clone(env)
	janet_gcroot(janet_wrap_table(snapshot))
	for path in files do if !evaluate_file(env, path) do return 1
	if !evaluate_file(env, "agent/cli.janet") do return 1
	host, host_ok := marshal_modules(env, snapshot, host_registry(snapshot, env, true))
	if !host_ok {
		fmt.eprintln("cannot marshal the host's environment")
		return 1
	}

	out := strings.builder_make()
	strings.write_string(&out, IMAGE_MAGIC)
	section :: proc(out: ^strings.Builder, name: string, body: []u8) {
		fmt.sbprintf(out, "%s %d\n", name, len(body))
		strings.write_bytes(out, body)
	}
	section(&out, "abi", transmute([]u8)image_abi(env))
	section(&out, "modules", transmute([]u8)strings.join(modules, "\n"))
	section(&out, "host", host)
	session_files := make([dynamic]string)
	append(&session_files, ..files[:])
	append(&session_files, CELL_API_FILE)
	for kind in ([]string{"isolate", "session"}) {
		blob, ok := build_worker_blob(kind, files[:] if kind == "isolate" else session_files[:])
		if !ok {
			fmt.eprintln("cannot build the", kind, "worker image")
			return 1
		}
		section(&out, kind, blob)
	}
	if write_err := os.write_entire_file(out_path, out.buf[:]); write_err != nil {
		fmt.eprintln("cannot write", out_path)
		return 1
	}
	return 0
}

// A worker image made as at runtime (image.odin), read back from its memfd.
@(private = "file")
build_worker_blob :: proc(kind: string, files: []string) -> ([]u8, bool) {
	image: ^Worker_Image
	for _ in 0 ..< 2 {
		image, _ = worker_image(kind, files, 120 * time.Second)
		if image != nil do break
	}
	if image == nil do return nil, false
	st: linux.Stat
	if linux.fstat(image.memfd, &st) != .NONE do return nil, false
	blob := make([]u8, int(st.size))
	got := 0
	for got < len(blob) {
		n, read_err := linux.pread(image.memfd, blob[got:], i64(got))
		if read_err == .EINTR do continue
		if read_err != .NONE || n <= 0 do return nil, false
		got += n
	}
	return blob, true
}

// Debug information (each instruction's source position, each local's name) is a quarter
// of an image and a sixth of a start (unmarshaling it): images drop it. Janet's FuncDef,
// Function and FuncEnv as janet.h v1.43.1 lays them out; only the build of an image
// writes through them.
@(private = "file")
Raw_GC_Object :: struct {
	flags: i32,
	data:  rawptr,
}
@(private = "file")
Raw_FuncDef :: struct {
	gc:                                         Raw_GC_Object,
	environments:                               rawptr,
	constants:                                  [^]Janet,
	defs:                                       [^]^Raw_FuncDef,
	bytecode, closure_bitset, sourcemap:        rawptr,
	source, name, symbolmap:                    rawptr,
	flags, slotcount, arity, min_arity:         i32,
	max_arity, constants_length:                i32,
	bytecode_length, environments_length:       i32,
	defs_length, symbolmap_length, named_args:  i32,
}
@(private = "file")
Raw_FuncEnv :: struct {
	gc:             Raw_GC_Object,
	values:         [^]Janet,
	length, offset: i32,
}
@(private = "file")
Raw_Function :: struct {
	gc:   Raw_GC_Object,
	def:  ^Raw_FuncDef,
	envs: [0]^Raw_FuncEnv,
}
@(private = "file")
FUNCDEF_FLAG_HASSYMBOLMAP :: 0x40000
@(private = "file")
FUNCDEF_FLAG_HASSOURCEMAP :: 0x800000

// Clears the debug information of every function reachable from root (through
// dictionaries, sequences, constants, nested definitions and closure environments).
strip_debug_info :: proc(root: Janet) {
	seen := make(map[u64]bool)
	defer delete(seen)
	strip_def :: proc(def: ^Raw_FuncDef, seen: ^map[u64]bool) {
		if def == nil || seen[u64(uintptr(def))] do return
		seen[u64(uintptr(def))] = true
		def.flags &~= FUNCDEF_FLAG_HASSOURCEMAP | FUNCDEF_FLAG_HASSYMBOLMAP
		def.symbolmap_length = 0 // marshal writes symbolmap_length entries whatever the flag says
		for i in 0 ..< def.constants_length do walk(def.constants[i], seen)
		for i in 0 ..< def.defs_length do strip_def(def.defs[i], seen)
	}
	walk :: proc(x: Janet, seen: ^map[u64]bool) {
		#partial switch janet_type(x) {
		case .Table, .Struct:
			if seen[u64(x)] do return
			seen[u64(x)] = true
			entries: [^]Janet_KV
			count, capacity: i32
			janet_dictionary_view(x, &entries, &count, &capacity)
			for kv in entries[:capacity] {
				walk(kv.key, seen)
				walk(kv.value, seen)
			}
		case .Array, .Tuple:
			if seen[u64(x)] do return
			seen[u64(x)] = true
			items: [^]Janet
			n: i32
			janet_indexed_view(x, &items, &n)
			for item in items[:n] do walk(item, seen)
		case .Function:
			if seen[u64(x)] do return
			seen[u64(x)] = true
			f := (^Raw_Function)(janet_unwrap_function(x))
			strip_def(f.def, seen)
			envs := ([^]^Raw_FuncEnv)(&f.envs)
			for i in 0 ..< f.def.environments_length {
				env := envs[i]
				if env != nil && env.offset <= 0 do for j in 0 ..< env.length do walk(env.values[j], seen)
			}
		}
	}
	walk(root, &seen)
}
