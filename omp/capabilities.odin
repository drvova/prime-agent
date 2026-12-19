package main

// Cell capabilities: what a sandboxed eval session may ask the host to do. The worker
// sends a request frame over its channel; the host performs it here under the
// session's policy, fixed natively when the session opened. Neither the cell nor host
// Janet can widen a policy afterwards. OPS below is the one declaration of the
// operations: each one's arguments, the access it needs (:none < :read < :write < :shell;
// a :shell command has the user's full authority and is not confined to root, as in the
// Rust release), whether it needs the web and whether an untrusted turn may ask for it.
// The policy ({:root :access ...}, parse_policy):
//   web         {:web true}: public web reads (web.odin) and web search provider requests
//               with their bound keys (credentials.odin CELL_KEYS), whatever the access
//   checkpoints {:checkpoints dir :restore-checkpoints bool}: snapshots of root kept in dir
//               (checkpoints.odin); {:checkpoint-count n :checkpoint-bytes n} lower its quota
//   hosted      {:hosted names :untrusted-hosted names :human-hosted names}: operations
//               host Janet performs (e.g. subagents, MCP, the cell's `ask`); a request for
//               one returns from native/session-eval as {:request [op args...]}. Only the
//               names granted at open are forwarded, for an untrusted turn only those also
//               in untrusted-hosted (the session's own state, such as todo); every other
//               name is refused here. Those in human-hosted wait for the human: they count
//               as the cell's questions, and their time is given back to it (session.odin).
//
// Every file operation goes through a descriptor of the root: paths are first checked
// lexically, then opened with openat2(RESOLVE_BENEATH), so no symlink, `..` or race
// reaches outside it, and only regular files are read or written. Directory walks
// (walk_tree, tools.odin) never follow symlinks and stop at the cell's deadline or on
// cancellation.
// Request payload: fields as "<len>:<bytes>", the first being the operation.
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

Access :: enum u8 {
	None, Read, Write, Shell,
}

Policy :: struct {
	root:    string, // resolved, without trailing slash (except "/")
	root_fd: linux.Fd,
	access:  Access,
	hosted:  [dynamic]Hosted,
	jobs:    [dynamic]^Job, // background commands (jobs.odin)
	web:     bool,          // {:web true}: public web reads (web.odin)
	checkpoints:         string, // {:checkpoints dir}: the checkpoint store (checkpoints.odin)
	no_checkpoints:      string, // why checkpoint requests are refused, when there is no store
	restore_checkpoints: bool,   // {:restore-checkpoints true}: restore after the human confirms
	checkpoint_count:    int,    // the store keeps at most this many checkpoints
	checkpoint_bytes:    i64,    // and this many bytes of them, pruning the oldest
	untrusted:           bool,   // the running cell's turn is untrusted (the trust gate, Op)
	attachments:         [dynamic]Attachment, // images the running cell read (tools.odin)
}

Hosted :: struct {
	name:      string,
	untrusted: bool, // admitted for an untrusted turn
	human:     bool, // waits for the human (a question of the cell's)
}

// A native operation. The trust gate (Rust pa-runtime trust/, classes.rs): a turn started
// by outside content (an untrusted event) is admitted only the operations marked untrusted,
// reads of the session's working directory, and the hosted ones its host marks (its own
// session state), whatever the session's access; everything else (writes, commands, jobs,
// the web, checkpoints, questions to the user, subagents, model queries, MCP) is refused
// with "refused for an untrusted turn: <call>". The trust is given per cell by
// native/session-eval; a cell cannot change it.
Op :: struct {
	name:      string,
	arity:     int,
	access:    Access, // the least access it needs
	web:       bool,   // needs {:web true}
	untrusted: bool,   // admitted for an untrusted turn
	perform:   Perform,
}

// args has the operation's arity. The cell's deadline is clock^; it moves only by the
// time a human spends answering a confirmation.
Perform :: #type proc(policy: ^Policy, args: []string, clock: ^time.Time, asking: ^Asking) -> (bool, string)

@(rodata)
OPS := [?]Op {
	{"lines", 3, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return read_snapshot(p^, a[0], a[1], a[2])}},
	{"walk", 6, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return walk_paths(p^, a[0], a[1], a[2], a[3], a[4], a[5], t^)}},
	{"search", 6, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return search_files(p^, a[0], a[1], a[2], a[3], a[4], a[5], t^)}},
	{"image", 1, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return read_image_file(p, a[0])}},
	{"ast", 7, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return ast_search(p^, a[0], a[1], a[2], a[3], a[4], a[5], a[6], t^)}},
	// Parses the given text; reads no file.
	{"syntax", 3, .Read, false, true, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return ast_syntax(a[0], a[1], a[2], t^)}},
	{"write", 2, .Write, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return write_file(p^, a[0], a[1])}},
	{"checkpoint-create", 1, .Write, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return checkpoint_create(p^, a[0], t^)}},
	{"checkpoint-list", 0, .Read, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return checkpoint_list(p^)}},
	{"checkpoint-restore", 1, .Write, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, q: ^Asking) -> (bool, string) {return checkpoint_restore(p^, a[0], t, q)}},
	{"bash", 2, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return run_shell(p^, a[0], a[1], t^)}},
	// A program with arguments (argv env dir input), as bash runs a command line.
	{"run", 4, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return run_program(p^, a[0], a[1], a[2], a[3], t^)}},
	{"job-start", 1, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return job_start(p, a[0])}},
	{"job-status", 2, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return job_status(p, a[0], a[1])}},
	{"job-wait", 2, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return job_wait(p, a[0], a[1], t^)}},
	{"job-cancel", 1, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return job_cancel(p, a[0])}},
	{"job-list", 0, .Shell, false, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return job_list(p)}},
	{"fetch", 2, .None, true, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return web_fetch(a[0], a[1], t^)}},
	// Web search providers (web.odin, credentials.odin CELL_KEYS): method url headers body credential
	// prefix max-bytes; and whether a search key is held.
	{"web-api", 7, .None, true, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return web_request(a[0], a[1], a[2], a[3], a[4], a[5], a[6], t^)}},
	{"web-key", 1, .None, true, false, proc(p: ^Policy, a: []string, t: ^time.Time, _: ^Asking) -> (bool, string) {return true, "yes" if cell_key_held(a[0]) else "no"}},
}

@(private = "file")
find_op :: proc(name: string) -> (Op, bool) {
	for op in OPS do if op.name == name do return op, true
	return {}, false
}

untrusted_refusal :: proc(policy: Policy, name: string) -> string {
	if !policy.untrusted do return ""
	if op, native := find_op(name); native && op.untrusted do return ""
	for h in policy.hosted do if h.name == name && h.untrusted do return ""
	return strings.concatenate({"refused for an untrusted turn: ", name}, context.temp_allocator)
}

MAX_READ_FILE :: 64 * 1024 * 1024
MAX_GREP_FILE :: 8 * 1024 * 1024
MAX_CAP_OUTPUT :: 256 * 1024
MAX_VISITED :: 200_000
MAX_RUN_OUTPUT :: 64 * 1024 * 1024
MAX_WALK_DEPTH :: 32

// {:root path :access :read|:write|:shell}; no root means no capabilities.
parse_policy :: proc(limits: Janet) -> (policy: Policy, refusal: cstring) {
	policy.root_fd = -1
	policy.jobs = make([dynamic]^Job)
	policy.attachments = make([dynamic]Attachment)
	policy.web = janet_truthy(jfield(limits, "web")) != 0
	hosted, hosted_ok := operation_names(jfield(limits, "hosted"))
	admitted, admitted_ok := operation_names(jfield(limits, "untrusted-hosted"))
	human, human_ok := operation_names(jfield(limits, "human-hosted"))
	if !hosted_ok || !admitted_ok || !human_ok do return policy, "hosted operations are lists of names in lowercase letters and dashes"
	for name in hosted {
		if _, native := find_op(name); native do return policy, "a native operation cannot be hosted"
		append(&policy.hosted, Hosted{strings.clone(name), slice.contains(admitted, name), slice.contains(human, name)})
	}
	for name in admitted do if !slice.contains(hosted, name) do return policy, "untrusted-hosted names only hosted operations"
	for name in human do if !slice.contains(hosted, name) do return policy, "human-hosted names only hosted operations"
	root, has_root := jbytes(jfield(limits, "root"))
	access := jfield(limits, "access")
	if !has_root do return policy, nil
	policy.access = .Read
	if janet_type(access) != .Nil {
		name, _ := jbytes(access)
		switch {
		case janet_type(access) != .Keyword: return policy, "access must be :none, :read, :write or :shell"
		case name == "none": policy.access = .None
		case name == "read": policy.access = .Read
		case name == "write": policy.access = .Write
		case name == "shell": policy.access = .Shell
		case: return policy, "access must be :none, :read, :write or :shell"
		}
	}
	resolved := posix.realpath(strings.clone_to_cstring(root, context.temp_allocator))
	if resolved == nil do return policy, "capability root does not exist"
	defer posix.free(rawptr(resolved))
	fd, err := linux.openat(linux.AT_FDCWD, resolved, {.PATH, .DIRECTORY, .CLOEXEC})
	if err != .NONE do return policy, "capability root is not a directory"
	policy.root = strings.clone(string(resolved))
	policy.root_fd = fd
	policy.no_checkpoints = NO_CHECKPOINT_STORE
	if store, has_store := jbytes(jfield(limits, "checkpoints")); has_store {
		resolved_store, unusable := check_store(policy, store)
		if unusable == "" do policy.checkpoints = strings.clone(resolved_store)
		else do policy.no_checkpoints = unusable
		policy.restore_checkpoints = janet_truthy(jfield(limits, "restore-checkpoints")) != 0
		policy.checkpoint_count, policy.checkpoint_bytes = MAX_STORE_CHECKPOINTS, MAX_STORE_BYTES
		if n := jfield(limits, "checkpoint-count"); jis(n, .Number) do policy.checkpoint_count = int(clamp(janet_unwrap_number(n), 1, MAX_STORE_CHECKPOINTS))
		if n := jfield(limits, "checkpoint-bytes"); jis(n, .Number) do policy.checkpoint_bytes = i64(clamp(janet_unwrap_number(n), 1, MAX_STORE_BYTES))
	}
	return policy, nil
}

release_policy :: proc(policy: Policy) {
	end_jobs(policy.jobs)
	attached := policy
	clear_attachments(&attached)
	delete(attached.attachments)
	if policy.root_fd >= 0 do linux.close(policy.root_fd)
	delete(policy.root)
	delete(policy.checkpoints)
	for h in policy.hosted do delete(h.name)
	delete(policy.hosted)
}

// A list of operation names (none when nil), viewing Janet's strings.
@(private = "file")
operation_names :: proc(value: Janet) -> ([]string, bool) {
	if janet_type(value) == .Nil do return nil, true
	items: [^]Janet
	count: i32
	if janet_indexed_view(value, &items, &count) == 0 do return nil, false
	names := make([]string, count, context.temp_allocator)
	for i in 0 ..< count {
		name, ok := jbytes(items[i])
		if !ok || len(name) == 0 || len(name) > 64 do return nil, false
		for ch in name do if !(ch >= 'a' && ch <= 'z' || ch == '-') do return nil, false
		names[i] = name
	}
	return names, true
}

// The fields of a request whose operation host Janet performs (nil if none), and whether
// it waits for the human.
hosted_request :: proc(policy: Policy, payload: string) -> (fields: []string, human: bool) {
	decoded, valid := decode_fields(payload)
	if !valid || untrusted_refusal(policy, decoded[0]) != "" do return nil, false
	for h in policy.hosted do if h.name == decoded[0] do return decoded, h.human
	return nil, false
}

@(private = "file")
OUTSIDE :: "path is outside the session root"

inside :: proc(root, path: string) -> bool {
	return root == "/" || path == root || strings.has_prefix(path, root) && len(path) > len(root) && path[len(root)] == '/'
}

// The path relative to root, decided lexically before anything is looked up.
relative :: proc(policy: Policy, path: string) -> (string, string) {
	joined := path if filepath.is_abs(path) else strings.concatenate({policy.root, "/", path}, context.temp_allocator)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	if !inside(policy.root, cleaned) do return "", OUTSIDE
	if cleaned == policy.root do return ".", ""
	return cleaned[len(policy.root) + (0 if policy.root == "/" else 1):], ""
}

@(private = "file")
Open_How :: struct {
	flags, mode, resolve: u64,
}
@(private = "file")
RESOLVE_NO_MAGICLINKS :: 0x02
@(private = "file")
RESOLVE_BENEATH :: 0x08

// Opens rel beneath the root descriptor; symlinks resolve only within it.
beneath :: proc(policy: Policy, rel: string, flags: linux.Open_Flags, mode: u64 = 0) -> (linux.Fd, string) {
	how := Open_How{flags = u64(transmute(u32)(flags + {.CLOEXEC})), mode = mode, resolve = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS}
	name := strings.clone_to_cstring(rel, context.temp_allocator)
	ret := linux.syscall(linux.SYS_openat2, policy.root_fd, rawptr(name), &how, size_of(how))
	// The approval key file and OMP's credential store (store.odin) are not reachable
	// through any name or link.
	if ret >= 0 && key_file_fd(posix.FD(ret)) {
		linux.close(linux.Fd(ret))
		return -1, "the approval key file (and OMP's credential store) is not reachable from cells"
	}
	if ret >= 0 do return linux.Fd(ret), ""
	#partial switch linux.Errno(-ret) {
	case .EXDEV: return -1, OUTSIDE
	case .ENOENT: return -1, "no such file or directory"
	case .EISDIR: return -1, "path is a directory"
	case .ENOTDIR: return -1, "a path component is not a directory"
	case .ENXIO: return -1, "not a regular file"
	case .EACCES, .EPERM: return -1, "permission denied"
	case .ENOSYS: return -1, "this kernel cannot confine paths (openat2 is required)"
	}
	return -1, "cannot open path"
}

file_stat :: proc(fd: linux.Fd) -> (linux.Stat, bool) {
	st: linux.Stat
	return st, linux.fstat(fd, &st) == .NONE
}

// The whole content of a regular file, at most limit bytes; the caller frees it.
read_regular :: proc(fd: linux.Fd, limit: int, allocator := context.allocator) -> ([]u8, string) {
	st, ok := file_stat(fd)
	if !ok || !linux.S_ISREG(st.mode) do return nil, "not a regular file"
	if int(st.size) > limit do return nil, "file is too large"
	data := make([dynamic]u8, 0, int(st.size) + 1, allocator)
	chunk: [64 * 1024]u8
	for {
		n, err := linux.read(fd, chunk[:])
		if err == .EINTR do continue
		if err != .NONE {
			delete(data)
			return nil, "cannot read file"
		}
		if n == 0 do break
		if len(data) + n > limit {
			delete(data)
			return nil, "file is too large"
		}
		append(&data, ..chunk[:n])
	}
	return data[:], ""
}

// Fills data from fd's start (a memfd or a regular file of at least that size).
pread_all :: proc(fd: linux.Fd, data: []u8) -> bool {
	got := 0
	for got < len(data) {
		n, err := linux.pread(fd, data[got:], i64(got))
		if err == .EINTR do continue
		if err != .NONE || n <= 0 do return false
		got += n
	}
	return true
}

replace_content :: proc(fd: linux.Fd, data: string) -> bool {
	if linux.ftruncate(fd, 0) != .NONE do return false
	rest := transmute([]u8)data
	offset: i64 = 0
	for len(rest) > 0 {
		n, err := linux.pwrite(fd, rest, offset)
		if err == .EINTR do continue
		if err != .NONE || n <= 0 do return false
		rest = rest[n:]
		offset += i64(n)
	}
	return true
}

@(private = "file")
decode_fields :: proc(payload: string) -> ([]string, bool) {
	fields := make([dynamic]string, context.temp_allocator)
	rest := payload
	for len(rest) > 0 {
		colon := strings.index_byte(rest, ':')
		if colon <= 0 do return nil, false
		n, ok := strconv.parse_int(rest[:colon], 10)
		if !ok || n < 0 || n > len(rest) - colon - 1 do return nil, false
		append(&fields, rest[colon + 1:colon + 1 + n])
		rest = rest[colon + 1 + n:]
	}
	return fields[:], len(fields) > 0
}

encode_fields :: proc(fields: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for f in fields {
		strings.write_int(&b, len(f))
		strings.write_byte(&b, ':')
		strings.write_string(&b, f)
	}
	return strings.to_string(b)
}

@(private = "file")
needs :: proc(policy: Policy, level: Access) -> string {
	if policy.access >= level do return ""
	switch level {
	case .None, .Read: return "refused: this session may not read files"
	case .Write: return "refused: this session may not write files"
	case .Shell: return "refused: this session may not run commands"
	}
	return "refused"
}

// Performs one request; the reply is the result text or an error message.
// Everything it allocates is temporary; the caller frees it after answering.
// A request that must have the human confirm through the host fills asking.question
// instead (questions_to_host) and is performed again with the answer.
perform :: proc(policy: ^Policy, payload: string, clock: ^time.Time, asking: ^Asking) -> (ok: bool, reply: string) {
	context.allocator = context.temp_allocator
	fields, valid := decode_fields(payload)
	if !valid do return false, "malformed capability request"
	name, args := fields[0], fields[1:]
	if refusal := untrusted_refusal(policy^, name); refusal != "" do return false, refusal
	op, found := find_op(name)
	if !found || op.arity != len(args) do return false, "unknown capability request"
	if op.web && !policy.web do return false, "refused: this session may not use the web"
	if refusal := needs(policy^, op.access); refusal != "" do return false, refusal
	return op.perform(policy, args, clock, asking)
}

// Creates the missing directories of rel's parent, each beneath root.
make_parents :: proc(policy: Policy, rel: string) -> string {
	parts := strings.split(rel, "/", context.temp_allocator)
	prefix := "."
	for part in parts[:len(parts) - 1] {
		parent, err := beneath(policy, prefix, {.PATH, .DIRECTORY})
		if err != "" do return err
		made := linux.mkdirat(parent, strings.clone_to_cstring(part, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
		linux.close(parent)
		if made != .NONE && made != .EEXIST do return "cannot create directory"
		prefix = strings.concatenate({prefix, "/", part}, context.temp_allocator)
	}
	return ""
}

@(private = "file")
write_file :: proc(policy: Policy, path, text: string) -> (bool, string) {
	rel, err := relative(policy, path)
	if err != "" do return false, err
	if rel == "." do return false, "path is a directory"
	fd, open_err := beneath(policy, rel, {.WRONLY, .CREAT, .NONBLOCK}, 0o644)
	if open_err == "no such file or directory" {
		if made := make_parents(policy, rel); made != "" do return false, made
		fd, open_err = beneath(policy, rel, {.WRONLY, .CREAT, .NONBLOCK}, 0o644)
	}
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	st, ok := file_stat(fd)
	if !ok || !linux.S_ISREG(st.mode) do return false, "not a regular file"
	if !replace_content(fd, text) do return false, "cannot write file"
	return true, rel
}

// /bin/sh -c command in root (run_command, process.odin), stdin from /dev/null and
// stdout+stderr captured (Capture), until it exits, at the timeout, the cell's deadline,
// or on cancellation.
// Reply: "<exit status or -signal> <elapsed ms>\n<output>".
@(private = "file")
run_shell :: proc(policy: Policy, command, timeout_ms_text: string, deadline: time.Time) -> (bool, string) {
	timeout_ms := clamp(strconv.parse_int(timeout_ms_text, 10) or_else 120_000, 1, 3_600_000)
	started := time.now()
	stop := time.time_add(started, time.Duration(timeout_ms) * time.Millisecond)
	if time.diff(deadline, stop) > 0 do stop = deadline
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	capture := capture_make()
	add :: proc(data: rawptr, bytes: []u8) {capture_add((^Capture)(data), bytes)}
	code, end := run_command(raw_data(argv[:]), posix.environ, policy.root, -1, -1, -1, .Both, stop, add, &capture)
	if end == .Not_Started do return false, "cannot start shell"
	text := capture_text(&capture)
	if end != .Exited do return false, strings.concatenate({"command ", "cancelled" if end == .Cancelled else "timed out", ":\n", text}, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, code)
	strings.write_byte(&b, ' ')
	strings.write_i64(&b, i64(time.duration_milliseconds(time.diff(started, time.now()))))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, text)
	return true, strings.to_string(b)
}

// argv (its words NUL-separated) in dir (relative to root; "": root), with env's changes
// (NUL-separated: "NAME=value" sets, "NAME" unsets) to the host's environment and input
// on stdin, until it exits, at the cell's deadline or on cancellation (run_command). Like
// bash it has the user's authority: neither dir nor the program is confined to root.
// Reply: "<exit status or -signal> <stdout bytes>\n<stdout><stderr>", each stream at most
// MAX_RUN_OUTPUT.
@(private = "file")
run_program :: proc(policy: Policy, words, changes, dir, input: string, deadline: time.Time) -> (bool, string) {
	if words == "" do return false, "run: no program"
	args := strings.split(words, "\x00", context.temp_allocator)
	shown := strings.join(args, " ", context.temp_allocator)
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "sh", "-c", `exec "$@"`, "sh")
	for a in args do append(&argv, strings.clone_to_cstring(a, context.temp_allocator))
	append(&argv, nil)
	changed := strings.split(changes, "\x00", context.temp_allocator) if changes != "" else nil
	env := make([dynamic]cstring, context.temp_allocator)
	host_env, _ := os.environ(context.temp_allocator)
	outer: for entry in host_env {
		for c in changed do if c[:strings.index_byte(c, '=') if strings.contains_rune(c, '=') else len(c)] == entry[:max(strings.index_byte(entry, '='), 0)] do continue outer
		append(&env, strings.clone_to_cstring(entry, context.temp_allocator))
	}
	for c in changed do if strings.contains_rune(c, '=') do append(&env, strings.clone_to_cstring(c, context.temp_allocator))
	append(&env, nil)
	cwd := policy.root if dir == "" else dir if filepath.is_abs(dir) else strings.concatenate({policy.root, "/", dir}, context.temp_allocator)
	fds: [3]linux.Fd
	for i in 0 ..< 3 {
		fd, err := linux.memfd_create("omp-run", {.CLOEXEC})
		if err != .NONE || !replace_content(fd, input if i == 0 else "") {
			if err == .NONE do linux.close(fd)
			for j in 0 ..< i do linux.close(fds[j])
			return false, "cannot create the command's buffers"
		}
		fds[i] = fd
	}
	defer for fd in fds do linux.close(fd)
	code, end := run_command(raw_data(argv[:]), raw_data(env[:]), cwd, posix.FD(fds[0]), posix.FD(fds[1]), posix.FD(fds[2]), .None, deadline)
	switch end {
	case .Exited:
	case .Not_Started: return false, strings.concatenate({"could not start ", shown}, context.temp_allocator)
	case .Cancelled, .Timed_Out: return false, strings.concatenate({shown, " was stopped with its cell"}, context.temp_allocator)
	}
	streams: [2]string
	for &text, i in streams {
		st, ok := file_stat(fds[i + 1])
		if !ok || int(st.size) > MAX_RUN_OUTPUT do return false, strings.concatenate({shown, ": output too large"}, context.temp_allocator)
		data := make([]u8, int(st.size), context.temp_allocator)
		if !pread_all(fds[i + 1], data) do return false, strings.concatenate({"cannot read the output of ", shown}, context.temp_allocator)
		text = string(data)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, code)
	strings.write_byte(&b, ' ')
	strings.write_int(&b, len(streams[0]))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, streams[0])
	strings.write_string(&b, streams[1])
	return true, strings.to_string(b)
}
