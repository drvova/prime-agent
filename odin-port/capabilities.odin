package main

// Cell capabilities: what a sandboxed eval session may ask the host to do. The worker
// sends a request frame over its channel; the host performs it here under the
// session's policy, fixed natively when the session opened. Neither the cell nor host
// Janet can widen a policy afterwards.
//
//   access  :none   nothing (the default)
//           :read   read, find, grep under root
//           :write  also write and edit under root
//           :shell  also run shell commands; a command has the user's full authority
//                   and is not confined to root (as in the Rust release)
//   web     {:web true} also allows public web reads (web.odin) and the browser
//           (browser.odin; saving a capture also needs :write), independent of access
//   checkpoints {:checkpoints dir :restore-checkpoints bool}: snapshots of root kept in
//           dir (checkpoints.odin); taking and restoring need :write, listing :read.
//           {:checkpoint-count n :checkpoint-bytes n} lower the store's quota
//   worktrees {:worktrees dir :worktree-session name}: git worktrees of the root's repository
//           kept under dir/<repo key>/<name> (worktree.odin); every operation needs :shell
//   ask     a question or form for the user (question.odin), allowed at any access: answered through a daemon
//           client or the TUI (questions_to_host, store.odin), on the terminal under run/chat
//           (questions_to_terminal), otherwise {"status":"no_user"}
//   hosted  operations host Janet performs (e.g. subagents, MCP): a request for one
//           returns from native/session-eval as {:request [op args...]}, and only the
//           names granted at open are forwarded; every other name is refused here.
//
// Every file operation goes through a descriptor of the root: paths are first checked
// lexically, then opened with openat2(RESOLVE_BENEATH), so no symlink, `..` or race
// reaches outside it, and only regular files are read or written. Directory walks
// never follow symlinks and stop at the cell's deadline or on cancellation.
// Request payload: fields as "<len>:<bytes>", the first being the operation.
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:text/regex"
import "core:time"

Access :: enum u8 {
	None, Read, Write, Shell,
}

Policy :: struct {
	root:    string, // resolved, without trailing slash (except "/")
	root_fd: linux.Fd,
	access:  Access,
	hosted:  [dynamic]string,
	jobs:    [dynamic]^Job, // background commands (jobs.odin)
	web:     bool,          // {:web true}: public web reads (web.odin)
	checkpoints:         string, // {:checkpoints dir}: the checkpoint store (checkpoints.odin)
	no_checkpoints:      string, // why checkpoint requests are refused, when there is no store
	restore_checkpoints: bool,   // {:restore-checkpoints true}: restore after the human confirms
	checkpoint_count:    int,    // the store keeps at most this many checkpoints
	checkpoint_bytes:    i64,    // and this many bytes of them, pruning the oldest
	worktrees:           string, // {:worktrees dir}: the worktree store (worktree.odin)
	worktree_session:    string, // {:worktree-session name}: this session's part of it
	untrusted:           bool,   // the running cell's turn is untrusted (trust gate below)
	browser:             ^Browser, // the running cell's browser (browser.odin), closed when it ends
}

// One capability operation, declared once: the checks perform applies before it runs
// (its arity, the access it needs, the trust gate, the web) and whether host Janet may have
// it performed for a waiting cell (native/session-perform, session.odin) all derive from it.
// Every op runs with the cell's clock (its deadline; only a question to the user moves it,
// question.odin ask_user) and the cell's questions so far.
Op :: struct {
	name:      string,
	arity:     int,
	level:     Access, // what it needs of the session's access (.None: nothing)
	untrusted: bool,   // admitted for an untrusted turn (the trust gate below)
	web:       bool,   // needs {:web true}
	host:      bool,   // host Janet may perform it for a cell waiting on a hosted operation
	run:       proc(policy: ^Policy, args: []string, clock: ^time.Time, asking: ^Asking) -> (bool, string),
}

OPS := [?]Op {
	{name = "read", arity = 3, level = .Read, untrusted = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return read_lines(p^, a[0], a[1], a[2])}},
	{name = "find", arity = 2, level = .Read, untrusted = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return find_files(p^, a[0], a[1], clock^)}},
	{name = "grep", arity = 3, level = .Read, untrusted = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return grep_files(p^, a[0], a[1], a[2], clock^)}},
	{name = "write", arity = 2, level = .Write, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return write_file(p^, a[0], a[1])}},
	{name = "edit", arity = 3, level = .Write, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return edit_file(p^, a[0], a[1], a[2])}},
	{name = "bash", arity = 2, level = .Shell, host = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return run_shell(p^, a[0], a[1], clock^)}},
	{name = "job-start", arity = 1, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return job_start(p, a[0])}},
	{name = "job-status", arity = 2, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return job_status(p, a[0], a[1])}},
	{name = "job-wait", arity = 2, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return job_wait(p, a[0], a[1], clock^)}},
	{name = "job-cancel", arity = 1, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return job_cancel(p, a[0])}},
	{name = "job-list", arity = 0, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return job_list(p)}},
	// The web needs no file access (saving a capture checks :write itself, browser.odin).
	{name = "fetch", arity = 2, web = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return web_fetch(a[0], a[1], clock^)}},
	{name = "browse", arity = 1, web = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return browser_perform(p, a[0], clock^)}},
	{name = "checkpoint-create", arity = 1, level = .Write, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return checkpoint_create(p^, a[0], clock^)}},
	{name = "checkpoint-list", arity = 0, level = .Read, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return checkpoint_list(p^)}},
	{name = "checkpoint-restore", arity = 1, level = .Write, run = proc(p: ^Policy, a: []string, clock: ^time.Time, asking: ^Asking) -> (bool, string) {return checkpoint_restore(p^, a[0], clock, asking)}},
	// A question to the user (Rust's kernel `ask`) needs no access (question.odin).
	{name = "ask", arity = 1, run = proc(p: ^Policy, a: []string, clock: ^time.Time, asking: ^Asking) -> (bool, string) {return ask_perform(a[0], clock, asking)}},
	// The second half of a cell's MCP login (oauth.odin): the host began it, the user answers.
	{name = "mcp-login", arity = 1, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, asking: ^Asking) -> (bool, string) {return oauth_login_perform(a[0], clock, asking)}},
	{name = "worktree-create", arity = 3, level = .Shell, host = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return worktree_create(p^, a[0], a[1], a[2], clock^)}},
	{name = "worktree-list", arity = 0, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return worktree_list(p^, clock^)}},
	{name = "worktree-diff", arity = 1, level = .Shell, host = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return worktree_diff(p^, a[0], clock^)}},
	{name = "worktree-merge", arity = 3, level = .Shell, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return worktree_merge(p^, a[0], a[1], a[2], clock^)}},
	{name = "worktree-remove", arity = 2, level = .Shell, host = true, run = proc(p: ^Policy, a: []string, clock: ^time.Time, _: ^Asking) -> (bool, string) {return worktree_remove(p^, a[0], a[1], clock^)}},
}

op_named :: proc(name: string) -> ^Op {
	for &op in OPS do if op.name == name do return &op
	return nil
}

// The trust gate (Rust pa-runtime trust/, classes.rs): a turn started by outside content
// (an untrusted event) is admitted only reads of the session's working directory (the ops
// declared untrusted) and its own session state (the hosted todo), whatever the session's
// access; everything else (writes, commands, jobs, the web, checkpoints, questions to the
// user, subagents, model queries, MCP) is refused with "refused for an untrusted turn:
// <call>". The trust is given per cell by native/session-eval; a cell cannot change it.
UNTRUSTED_HOSTED :: "todo"

untrusted_refusal :: proc(policy: Policy, name: string) -> string {
	if !policy.untrusted || name == UNTRUSTED_HOSTED do return ""
	if op := op_named(name); op != nil && op.untrusted do return ""
	return strings.concatenate({"refused for an untrusted turn: ", name}, context.temp_allocator)
}

MAX_READ_FILE :: 64 * 1024 * 1024
MAX_GREP_FILE :: 8 * 1024 * 1024
MAX_CAP_OUTPUT :: 256 * 1024
MAX_LISTED :: 2000
MAX_MATCHES :: 1000
MAX_VISITED :: 200_000
MAX_WALK_DEPTH :: 32

// {:root path :access :read|:write|:shell}; no root means no capabilities.
parse_policy :: proc(limits: Janet) -> (policy: Policy, refusal: cstring) {
	policy.root_fd = -1
	policy.jobs = make([dynamic]^Job)
	policy.web = janet_truthy(jfield(limits, "web")) != 0
	hosted := jfield(limits, "hosted")
	if janet_type(hosted) != .Nil {
		names: [^]Janet
		count: i32
		if janet_indexed_view(hosted, &names, &count) == 0 do return policy, "hosted must list operation names"
		for i in 0 ..< count {
			name, ok := jbytes(names[i])
			if !ok || !operation_name(name) do return policy, "hosted operation names use lowercase letters and dashes"
			if op_named(name) != nil do return policy, "a native operation cannot be hosted"
			append(&policy.hosted, strings.clone(name))
		}
	}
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
	if store, has_store := jbytes(jfield(limits, "worktrees")); has_store && store != "" {
		if !filepath.is_abs(store) do return policy, "the worktree store must be an absolute path"
		session, has_session := jbytes(jfield(limits, "worktree-session"))
		if !has_session do session = "no-session"
		if session == "" || session == "." || session == ".." || strings.contains_any(session, "/\x00") do return policy, "the worktree session must be one path component"
		policy.worktrees = strings.clone(store)
		policy.worktree_session = strings.clone(session)
	}
	return policy, nil
}

release_policy :: proc(policy: Policy) {
	close_browser(policy.browser)
	end_jobs(policy.jobs)
	if policy.root_fd >= 0 do linux.close(policy.root_fd)
	delete(policy.root)
	delete(policy.checkpoints)
	delete(policy.worktrees)
	delete(policy.worktree_session)
	for name in policy.hosted do delete(name)
	delete(policy.hosted)
}

@(private = "file")
operation_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 do return false
	for ch in name do if !(ch >= 'a' && ch <= 'z' || ch == '-') do return false
	return true
}

// The fields of a request whose operation host Janet performs, or nil.
hosted_request :: proc(policy: Policy, payload: string) -> []string {
	fields, valid := decode_fields(payload)
	if !valid || untrusted_refusal(policy, fields[0]) != "" do return nil
	for name in policy.hosted do if name == fields[0] do return fields
	return nil
}

@(private = "file")
OUTSIDE :: "path is outside the session root"

inside :: proc(root, path: string) -> bool {
	return root == "/" || path == root || strings.has_prefix(path, root) && len(path) > len(root) && path[len(root)] == '/'
}

// The path relative to root, decided lexically before anything is looked up.
@(private = "file")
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
	// The approval key file (store.odin) is not reachable through any name or link.
	if ret >= 0 && key_file_fd(posix.FD(ret)) {
		linux.close(linux.Fd(ret))
		return -1, "the approval key file (or the MCP login store) is not reachable from cells"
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
read_regular :: proc(fd: linux.Fd, limit: int) -> ([]u8, string) {
	st, ok := file_stat(fd)
	if !ok || !linux.S_ISREG(st.mode) do return nil, "not a regular file"
	if int(st.size) > limit do return nil, "file is too large"
	data := make([dynamic]u8, 0, int(st.size) + 1)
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
// The cell's deadline moves only by the time a human spends answering a question
// (question.odin ask_user). A request that must ask the human through the host fills
// asking.question instead (questions_to_host) and is performed again with the answer.
perform :: proc(policy: ^Policy, payload: string, clock: ^time.Time, asking: ^Asking) -> (ok: bool, reply: string) {
	context.allocator = context.temp_allocator
	fields, valid := decode_fields(payload)
	if !valid do return false, "malformed capability request"
	name, args := fields[0], fields[1:]
	if refusal := untrusted_refusal(policy^, name); refusal != "" do return false, refusal
	op := op_named(name)
	if op == nil || op.arity != len(args) do return false, "unknown capability request"
	if op.web && !policy.web do return false, "refused: this session may not use the web"
	if refusal := needs(policy^, op.level); refusal != "" do return false, refusal
	return op.run(policy, args, clock, asking)
}

@(private = "file")
read_lines :: proc(policy: Policy, path, start_text, end_text: string) -> (bool, string) {
	rel, err := relative(policy, path)
	if err != "" do return false, err
	fd, open_err := beneath(policy, rel, {.NONBLOCK})
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	data, read_err := read_regular(fd, MAX_READ_FILE)
	if read_err != "" do return false, read_err
	start := max(strconv.parse_int(start_text, 10) or_else 1, 1)
	end := strconv.parse_int(end_text, 10) or_else max(int)
	out := strings.builder_make(context.temp_allocator)
	line := 1
	text := string(data)
	for piece in strings.split_lines_iterator(&text) {
		if line > end do break
		if line >= start {
			if strings.builder_len(out) + len(piece) + 1 > MAX_CAP_OUTPUT {
				strings.write_string(&out, "[truncated; read from line ")
				strings.write_int(&out, line)
				strings.write_string(&out, "]\n")
				break
			}
			strings.write_string(&out, piece)
			strings.write_byte(&out, '\n')
		}
		line += 1
	}
	return true, strings.to_string(out)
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

@(private = "file")
edit_file :: proc(policy: Policy, path, old, new: string) -> (bool, string) {
	if old == "" do return false, "the text to replace is empty"
	rel, err := relative(policy, path)
	if err != "" do return false, err
	fd, open_err := beneath(policy, rel, {.RDWR, .NONBLOCK})
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	data, read_err := read_regular(fd, MAX_READ_FILE)
	if read_err != "" do return false, read_err
	count := strings.count(string(data), old)
	if count != 1 do return false, "the text to replace must occur exactly once" if count > 1 else "the text to replace was not found"
	edited, _ := strings.replace(string(data), old, new, 1, context.temp_allocator)
	// Rewritten in place, so the file keeps its mode and identity.
	if !replace_content(fd, edited) do return false, "cannot write file"
	return true, rel
}

@(private = "file")
Search :: struct {
	glob:     string,
	pattern:  regex.Regular_Expression,
	grep:     bool,
	deadline: time.Time,
	out:      strings.Builder,
	count:    int,
	visited:  int,
	stopped:  string,
}

@(private = "file")
glob_matches :: proc(glob, path: string) -> bool {
	if glob == "" do return true
	matched, _ := os.match(glob, filepath.base(path))
	if matched do return true
	matched, _ = os.match(glob, path)
	return matched
}

@(private = "file")
should_stop :: proc(s: ^Search) -> bool {
	s.visited += 1
	switch {
	case s.stopped != "":
	case interrupted(): s.stopped = "[stopped: cancelled]\n"
	case s.visited > MAX_VISITED: s.stopped = "[stopped: too many entries; narrow the path]\n"
	case s.visited % 256 == 0 && time.diff(time.now(), s.deadline) <= 0: s.stopped = "[stopped: the cell's time ran out]\n"
	}
	return s.stopped != ""
}

@(private = "file")
grep_file :: proc(s: ^Search, fd: linux.Fd, shown: string) {
	if !glob_matches(s.glob, shown) do return
	context.allocator = context.temp_allocator
	data, err := read_regular(fd, MAX_GREP_FILE)
	if err != "" do return
	defer delete(data, context.temp_allocator)
	if strings.index_byte(string(data[:min(len(data), 8192)]), 0) >= 0 do return
	text := string(data)
	line := 0
	for piece in strings.split_lines_iterator(&text) {
		line += 1
		_, matched := regex.match(s.pattern, piece, context.temp_allocator, context.temp_allocator)
		if !matched do continue
		if s.count == MAX_MATCHES || strings.builder_len(s.out) > MAX_CAP_OUTPUT {
			s.stopped = "[more matches; narrow the search]\n"
			return
		}
		strings.write_string(&s.out, shown)
		strings.write_byte(&s.out, ':')
		strings.write_int(&s.out, line)
		strings.write_byte(&s.out, ':')
		strings.write_string(&s.out, piece[:min(len(piece), 500)])
		strings.write_byte(&s.out, '\n')
		s.count += 1
	}
}

// Visits regular files under an open directory without following symlinks.
@(private = "file")
walk :: proc(s: ^Search, dir: linux.Fd, prefix: string, depth: int) {
	if depth > MAX_WALK_DEPTH do return
	buffer: [32 * 1024]u8
	for s.stopped == "" {
		n, err := linux.getdents(dir, buffer[:])
		if err != .NONE || n <= 0 do return
		offset := 0
		for entry in linux.dirent_iterate_buf(buffer[:n], &offset) {
			name := linux.dirent_name(entry)
			if name == "." || name == ".." || name == ".git" do continue
			if should_stop(s) do return
			shown := name if prefix == "" else strings.concatenate({prefix, "/", name}, context.temp_allocator)
			cname := strings.clone_to_cstring(name, context.temp_allocator)
			st: linux.Stat
			if linux.fstatat(dir, cname, &st, {.SYMLINK_NOFOLLOW}) != .NONE do continue
			if linux.S_ISDIR(st.mode) {
				child, open_err := linux.openat(dir, cname, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
				if open_err != .NONE do continue
				walk(s, child, shown, depth + 1)
				linux.close(child)
			} else if linux.S_ISREG(st.mode) {
				if s.grep {
					file, open_err := linux.openat(dir, cname, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
					if open_err != .NONE do continue
					// The approval key is never searched (store.odin).
					if !key_file_fd(posix.FD(file)) do grep_file(s, file, shown)
					linux.close(file)
				} else if glob_matches(s.glob, shown) {
					if s.count == MAX_LISTED {
						s.stopped = "[more results; narrow the search]\n"
						return
					}
					strings.write_string(&s.out, shown)
					strings.write_byte(&s.out, '\n')
					s.count += 1
				}
			}
			if s.stopped != "" do return
		}
	}
}

// Walks or greps the path; a single regular file is searched directly.
@(private = "file")
search :: proc(policy: Policy, s: ^Search, path: string) -> (bool, string) {
	rel, err := relative(policy, path if path != "" else ".")
	if err != "" do return false, err
	fd, open_err := beneath(policy, rel, {.NONBLOCK})
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	st, ok := file_stat(fd)
	if !ok do return false, "cannot open path"
	prefix := "" if rel == "." else rel
	switch {
	case linux.S_ISDIR(st.mode): walk(s, fd, prefix, 0)
	case s.grep && linux.S_ISREG(st.mode): grep_file(s, fd, prefix)
	case linux.S_ISREG(st.mode) && glob_matches(s.glob, prefix):
		strings.write_string(&s.out, prefix)
		strings.write_byte(&s.out, '\n')
	}
	if s.stopped != "" do strings.write_string(&s.out, s.stopped)
	return true, strings.to_string(s.out)
}

@(private = "file")
find_files :: proc(policy: Policy, path, glob: string, deadline: time.Time) -> (bool, string) {
	s := Search{glob = glob, deadline = deadline, out = strings.builder_make(context.temp_allocator)}
	return search(policy, &s, path)
}

@(private = "file")
grep_files :: proc(policy: Policy, pattern, path, glob: string, deadline: time.Time) -> (bool, string) {
	compiled, regex_err := regex.create(pattern, {}, context.temp_allocator, context.temp_allocator)
	if regex_err != nil do return false, "invalid pattern"
	s := Search{glob = glob, pattern = compiled, grep = true, deadline = deadline, out = strings.builder_make(context.temp_allocator)}
	return search(policy, &s, path)
}

// Starts /bin/sh -c command in root as the leader of a new process group (process.odin
// spawn), stdin from /dev/null, stdout and stderr into the returned pipe, no host
// descriptors.
spawn_shell :: proc(policy: Policy, command: string) -> (posix.pid_t, posix.FD) {
	fds: [2]posix.FD
	if !cloexec_pipe(&fds) do return -1, -1
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	pid := spawn({path = "/bin/sh", argv = argv[:], env = posix.environ, stdio = {-1, fds[1], fds[1]}, extra = -1,
		dir = strings.clone_to_cstring(policy.root, context.temp_allocator), session = true})
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return -1, -1
	}
	return pid, fds[0]
}

// /bin/sh -c command in root, in its own process group, stdin from /dev/null and
// stdout+stderr captured (first MAX_CAP_OUTPUT bytes kept). The group is killed when
// the shell exits, at the timeout, the cell's deadline, or on cancellation.
// Reply: "<exit status or -signal>\n<output>".
@(private = "file")
run_shell :: proc(policy: Policy, command, timeout_ms_text: string, deadline: time.Time) -> (bool, string) {
	timeout_ms := clamp(strconv.parse_int(timeout_ms_text, 10) or_else 120_000, 1, 3_600_000)
	stop := time.time_add(time.now(), time.Duration(timeout_ms) * time.Millisecond)
	if time.diff(deadline, stop) > 0 do stop = deadline
	pid, output := spawn_shell(policy, command)
	if pid < 0 do return false, "cannot start shell"
	out := strings.builder_make(context.temp_allocator)
	status, stopped, truncated := wait_group(pid, stop, output, &out, MAX_CAP_OUTPUT)
	if truncated do strings.write_string(&out, "\n[output truncated]")
	switch stopped {
	case .Cancelled: return false, strings.concatenate({"command cancelled:\n", strings.to_string(out)}, context.temp_allocator)
	case .Timed_Out: return false, strings.concatenate({"command timed out:\n", strings.to_string(out)}, context.temp_allocator)
	case .No:
	}
	code := int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -int(posix.WTERMSIG(status))
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, code)
	strings.write_byte(&b, '\n')
	strings.write_string(&b, strings.to_string(out))
	return true, strings.to_string(b)
}
