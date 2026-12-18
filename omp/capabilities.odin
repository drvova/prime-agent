package main

// Cell capabilities: what a sandboxed eval session may ask the host to do. The worker
// sends a request frame over its channel; the host performs it here under the
// session's policy, fixed natively when the session opened. Neither the cell nor host
// Janet can widen a policy afterwards.
//
//   access  :none   nothing (the default)
//           :read   read, find, grep (and lines, walk, search, image: tools.odin; ast,
//                   syntax: treesitter.odin) under root; syntax reads no file
//           :write  also write and edit under root
//           :shell  also run shell commands; a command has the user's full authority
//                   and is not confined to root (as in the Rust release)
//   web     {:web true} also allows public web reads (web.odin) and web search provider
//           requests with their bound keys (web_search.odin), independent of access
//   checkpoints {:checkpoints dir :restore-checkpoints bool}: snapshots of root kept in
//           dir (checkpoints.odin); taking and restoring need :write, listing :read.
//           {:checkpoint-count n :checkpoint-bytes n} lower the store's quota
//   python  {:python interpreter}: the session's persistent Python kernel runs that absolute
//           path (kernel.odin, OMP's eval py); it needs :shell, as a command does, and has the
//           same authority. Without it py cells are refused. {:python-env {:names [..]
//           :prefixes [..]}} (OMP's eval.envPassthrough) adds variables the kernel inherits.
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
import "base:runtime"
import c "core:c"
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
	kernel:  Kernel,        // the Python kernel (kernel.odin)
	python:  string,        // {:python path}: its interpreter, or "" (no kernel)
	python_env_names:    [dynamic]string, // {:python-env {:names :prefixes}} (kernel.odin)
	python_env_prefixes: [dynamic]string,
	web:     bool,          // {:web true}: public web reads (web.odin)
	checkpoints:         string, // {:checkpoints dir}: the checkpoint store (checkpoints.odin)
	no_checkpoints:      string, // why checkpoint requests are refused, when there is no store
	restore_checkpoints: bool,   // {:restore-checkpoints true}: restore after the human confirms
	checkpoint_count:    int,    // the store keeps at most this many checkpoints
	checkpoint_bytes:    i64,    // and this many bytes of them, pruning the oldest
	worktrees:           string, // {:worktrees dir}: the worktree store (worktree.odin)
	worktree_session:    string, // {:worktree-session name}: this session's part of it
	untrusted:           bool,   // the running cell's turn is untrusted (trust gate below)
	attachments:         [dynamic]Attachment, // images the running cell read (tools.odin)
}

// The trust gate (Rust pa-runtime trust/, classes.rs): a turn started by outside content
// (an untrusted event) is admitted only reads of the session's working directory and its
// own session state (todo), whatever the session's access; everything else (writes,
// commands, jobs, the web, checkpoints, questions to the user, subagents, model queries,
// MCP) is refused with "refused for an untrusted turn: <call>". The trust is given per cell
// by native/session-eval; a cell cannot change it.
UNTRUSTED_ADMITTED :: [?]string{"read", "find", "grep", "lines", "walk", "search", "image", "ast", "syntax", "todo"}

untrusted_refusal :: proc(policy: Policy, op: string) -> string {
	if !policy.untrusted do return ""
	for admitted in UNTRUSTED_ADMITTED do if op == admitted do return ""
	return strings.concatenate({"refused for an untrusted turn: ", op}, context.temp_allocator)
}

NATIVE_OPS :: [?]string{"read", "write", "edit", "find", "grep", "lines", "walk", "search", "image", "ast", "syntax", "bash", "job-start", "job-status", "job-wait", "job-cancel", "job-list", "py-run", "py-reply", "fetch", "web-api", "web-key", "checkpoint-create", "checkpoint-list", "checkpoint-restore", "ask", "worktree-create", "worktree-list", "worktree-diff", "worktree-merge", "worktree-remove"}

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
	policy.attachments = make([dynamic]Attachment)
	policy.web = janet_truthy(jfield(limits, "web")) != 0
	hosted := jfield(limits, "hosted")
	if janet_type(hosted) != .Nil {
		names: [^]Janet
		count: i32
		if janet_indexed_view(hosted, &names, &count) == 0 do return policy, "hosted must list operation names"
		for i in 0 ..< count {
			name, ok := jbytes(names[i])
			if !ok || !operation_name(name) do return policy, "hosted operation names use lowercase letters and dashes"
			for native in NATIVE_OPS do if name == native do return policy, "a native operation cannot be hosted"
			append(&policy.hosted, strings.clone(name))
		}
	}
	if python, has_python := jbytes(jfield(limits, "python")); has_python && python != "" {
		if !strings.has_prefix(python, "/") || strings.index_byte(python, 0) >= 0 do return policy, "the Python interpreter must be an absolute path"
		policy.python = strings.clone(python)
	}
	if passthrough := jfield(limits, "python-env"); janet_type(passthrough) == .Struct || janet_type(passthrough) == .Table {
		fields := [2]cstring{"names", "prefixes"}
		for field, i in fields {
			target := &policy.python_env_names if i == 0 else &policy.python_env_prefixes
			entries: [^]Janet
			count: i32
			if janet_indexed_view(jfield(passthrough, field), &entries, &count) == 0 do continue
			for j in 0 ..< count {
				name, ok := jbytes(entries[j])
				name = strings.trim_space(name)
				if !ok || name == "" do continue
				append(target, strings.clone(name))
			}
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
	end_jobs(policy.jobs)
	attached := policy
	kernel_end(&attached.kernel, false)
	clear_attachments(&attached)
	delete(attached.attachments)
	if policy.root_fd >= 0 do linux.close(policy.root_fd)
	delete(policy.root)
	delete(policy.checkpoints)
	delete(policy.worktrees)
	delete(policy.worktree_session)
	delete(policy.python)
	for name in policy.python_env_names do delete(name)
	delete(policy.python_env_names)
	for prefix in policy.python_env_prefixes do delete(prefix)
	delete(policy.python_env_prefixes)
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
// The cell's deadline moves only by the time a human spends answering a question. A
// request that must ask the human through the host fills asking.question instead
// (questions_to_host) and is performed again with the answer.
perform :: proc(policy: ^Policy, payload: string, clock: ^time.Time, asking: ^Asking) -> (ok: bool, reply: string) {
	context.allocator = context.temp_allocator
	deadline := clock^
	fields, valid := decode_fields(payload)
	if !valid do return false, "malformed capability request"
	op, args := fields[0], fields[1:]
	if refusal := untrusted_refusal(policy^, op); refusal != "" do return false, refusal
	want := -1
	switch op {
	case "job-list", "checkpoint-list", "worktree-list": want = 0
	case "job-start", "job-cancel", "checkpoint-create", "checkpoint-restore", "ask", "worktree-diff", "image", "web-key": want = 1
	case "write", "find", "bash", "job-status", "job-wait", "fetch", "worktree-remove", "py-reply": want = 2
	case "read", "edit", "grep", "worktree-create", "worktree-merge", "lines", "syntax": want = 3
	case "py-run": want = 3
	case "walk", "search": want = 6
	case "ast", "web-api": want = 7
	}
	if want != len(args) do return false, "unknown capability request"
	level: Access = .Read
	switch op {
	case "write", "edit", "checkpoint-create", "checkpoint-restore": level = .Write
	case "bash", "job-start", "job-status", "job-wait", "job-cancel", "job-list", "py-run", "py-reply": level = .Shell
	case "worktree-create", "worktree-list", "worktree-diff", "worktree-merge", "worktree-remove": level = .Shell
	}
	// A question to the user (Rust's kernel `ask`) needs no access: a daemon client answers
	// it, or under `run`/`chat` the terminal (the time spent asking does not count against
	// the cell); elsewhere nobody can. The answer is the cell's result.
	// The question is checked here wherever it is asked (question.odin); an answer through
	// the host is checked against this question, the one the cell asked.
	if op == "ask" {
		q, failure := parse_question(args[0])
		if failure != "" do return false, failure
		if !questions_to_host && questions_to_terminal {
			if asking.asked >= MAX_CELL_QUESTIONS do return false, "too many questions to the user in one cell"
			asked := time.now()
			answer := ask_terminal(q)
			asking.on_terminal = true
			asking.credited = clamp(time.diff(asked, time.now()), 0, asking.credit_left)
			clock^ = time.time_add(clock^, asking.credited)
			return true, answer
		}
		if !questions_to_host do return true, no_user_reply(q)
		if answer, given := asking.answer.?; given do return true, settle_ask(q, answer)
		asking.kind, asking.question = "ask", question_json(q)
		return true, ""
	}
	if op == "fetch" {
		if !policy.web do return false, "refused: this session may not use the web"
		return web_fetch(args[0], args[1], deadline)
	}
	// Web search providers (web.odin, web_search.odin): method url headers body credential
	// prefix max-bytes; and whether a search key is held.
	if op == "web-api" || op == "web-key" {
		if !policy.web do return false, "refused: this session may not use the web"
		if op == "web-key" do return true, "yes" if search_key_set(args[0]) else "no"
		return web_request(args[0], args[1], args[2], args[3], args[4], args[5], args[6], deadline)
	}
	if refusal := needs(policy^, level); refusal != "" do return false, refusal
	switch op {
	case "read": return read_lines(policy^, args[0], args[1], args[2])
	case "write": return write_file(policy^, args[0], args[1])
	case "edit": return edit_file(policy^, args[0], args[1], args[2])
	case "find": return find_files(policy^, args[0], args[1], deadline)
	case "grep": return grep_files(policy^, args[0], args[1], args[2], deadline)
	case "lines": return read_snapshot(policy^, args[0], args[1], args[2])
	case "walk": return walk_paths(policy^, args[0], args[1], args[2], args[3], args[4], args[5], deadline)
	case "search": return search_files(policy^, args[0], args[1], args[2], args[3], args[4], args[5], deadline)
	case "image": return read_image_file(policy, args[0])
	case "ast": return ast_search(policy^, args[0], args[1], args[2], args[3], args[4], args[5], args[6], deadline)
	case "syntax": return ast_syntax(args[0], args[1], args[2], deadline)
	case "bash": return run_shell(policy^, args[0], args[1], deadline)
	case "job-start": return job_start(policy, args[0])
	case "job-status": return job_status(policy, args[0], args[1])
	case "job-wait": return job_wait(policy, args[0], args[1], deadline)
	case "job-cancel": return job_cancel(policy, args[0])
	case "job-list": return job_list(policy)
	case "py-run": return kernel_run(policy, args[0], args[1], args[2] == "true", deadline)
	case "py-reply": return kernel_reply(policy, args[0], args[1])
	case "checkpoint-create": return checkpoint_create(policy^, args[0], deadline)
	case "checkpoint-list": return checkpoint_list(policy^)
	case "checkpoint-restore": return checkpoint_restore(policy^, args[0], clock, asking)
	case "worktree-create", "worktree-list", "worktree-diff", "worktree-merge", "worktree-remove":
		return worktree_perform(policy^, op, args, deadline)
	}
	return false, "unknown capability request"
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
	// Released after the file (the temporary allocator cannot free one allocation).
	data, err := read_regular(fd, MAX_GREP_FILE, runtime.heap_allocator())
	if err != "" do return
	defer delete(data, runtime.heap_allocator())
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
	compiled, regex_ok := regex_compile(pattern, {})
	if !regex_ok do return false, "invalid pattern"
	s := Search{glob = glob, pattern = compiled, grep = true, deadline = deadline, out = strings.builder_make(context.temp_allocator)}
	return search(policy, &s, path)
}

// Starts /bin/sh -c command in root as the leader of a new process group, stdin from
// /dev/null, stdout and stderr into the returned pipe, no host descriptors.
// A pipe whose ends no other child inherits (dup2 onto 0-2 clears the flag in a child).
cloexec_pipe :: proc(fds: ^[2]posix.FD) -> bool {
	raw: [2]linux.Fd
	if linux.pipe2(&raw, {.CLOEXEC}) != .NONE do return false
	fds^ = {posix.FD(raw[0]), posix.FD(raw[1])}
	return true
}

// Spawned with posix_spawn (glibc: clone with CLONE_VM|CLONE_VFORK), not fork: the
// host's memory is not copied or made copy-on-write, so a large host (the daemon, with
// many sessions) spawns as cheaply as a small one, and concurrent cells do not
// serialize on copying its page tables. The child's setup is the same as before: a new
// session (process group), stdin from /dev/null, stdout and stderr into the pipe, no
// descriptor above 2, the root as working directory.
spawn_shell :: proc(policy: Policy, command: string) -> (posix.pid_t, posix.FD) {
	fds: [2]posix.FD
	if !cloexec_pipe(&fds) do return -1, -1
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	pid := spawn_grouped("/bin/sh", raw_data(argv[:]), posix.environ, policy.root, -1, fds[1], fds[1])
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return -1, -1
	}
	return pid, fds[0]
}

// The one way the host starts a command with the user's authority (commands, jobs, the
// Python kernel, helper processes, git): path with argv and envp as the leader of a new session (process group)
// in dir, the given stdin (-1: /dev/null), stdout and stderr (-1: /dev/null), no other
// descriptor; dir "" keeps the host's working directory. The pid, or -1.
spawn_grouped :: proc(path: cstring, argv, envp: [^]cstring, dir: string, stdin, stdout, stderr: posix.FD) -> posix.pid_t {
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	ready := posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID) == 0 &&
		(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", c.int(0) /* O_RDONLY */, 0) == 0 if stdin < 0 else posix_spawn_file_actions_adddup2(&actions, c.int(stdin), 0) == 0) &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stdout), 1) == 0 &&
		(posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", c.int(1) /* O_WRONLY */, 0) == 0 if stderr < 0 else posix_spawn_file_actions_adddup2(&actions, c.int(stderr), 2) == 0) &&
		posix_spawn_file_actions_addclosefrom_np(&actions, 3) == 0 &&
		(dir == "" || posix_spawn_file_actions_addchdir_np(&actions, strings.clone_to_cstring(dir, context.temp_allocator)) == 0)
	pid: posix.pid_t
	if !ready || posix.posix_spawn(&pid, path, &actions, &attributes, argv, envp) != .NONE do return -1
	return pid
}

// Starts this executable as a worker (or image builder) the same way: posix_spawn, so a
// large host does not copy its page tables; the given stdin, stdout and stderr, the
// image's sealed memfd as descriptor 3 when given, no other descriptor, and only
// OMP_WORKER=1 in the environment (no credentials).
spawn_worker :: proc(command: []string, stdin, stdout, stderr: posix.FD, image: ^Worker_Image = nil) -> (os.Process, bool) {
	argv := make([]cstring, len(command) + 1, context.temp_allocator)
	for arg, i in command do argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
	env := [?]cstring{"OMP_WORKER=1", nil}
	// An embedded image (agent_image.odin) is not handed over: the worker has its own copy.
	image_fd := image != nil && image.memfd >= 0
	actions: Spawn_Actions
	attributes: Spawn_Attributes
	posix_spawn_file_actions_init(&actions)
	posix_spawnattr_init(&attributes)
	defer {
		posix_spawn_file_actions_destroy(&actions)
		posix_spawnattr_destroy(&attributes)
	}
	ready := posix_spawn_file_actions_adddup2(&actions, c.int(stdin), 0) == 0 &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stdout), 1) == 0 &&
		posix_spawn_file_actions_adddup2(&actions, c.int(stderr), 2) == 0 &&
		(!image_fd || posix_spawn_file_actions_adddup2(&actions, c.int(image.memfd), 3) == 0) &&
		posix_spawn_file_actions_addclosefrom_np(&actions, 4 if image_fd else 3) == 0
	pid: posix.pid_t
	if !ready || posix.posix_spawn(&pid, "/proc/self/exe", &actions, &attributes, raw_data(argv), raw_data(env[:])) != .NONE {
		return {}, false
	}
	process, _ := os.process_open(int(pid))
	return process, true
}

// glibc's opaque spawn types (80 and 336 bytes on x86-64 and arm64), with room to spare.
@(private = "file")
Spawn_Actions :: struct {
	_: [32]u64,
}
@(private = "file")
Spawn_Attributes :: struct {
	_: [64]u64,
}
@(private = "file")
POSIX_SPAWN_SETSID :: c.short(0x80)

foreign import spawn_libc "system:c"

@(private = "file", default_calling_convention = "c")
foreign spawn_libc {
	posix_spawn_file_actions_init :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(actions: ^Spawn_Actions) -> c.int ---
	posix_spawn_file_actions_addopen :: proc(actions: ^Spawn_Actions, fd: c.int, path: cstring, flags: c.int, mode: c.uint) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(actions: ^Spawn_Actions, fd, new_fd: c.int) -> c.int ---
	posix_spawn_file_actions_addclosefrom_np :: proc(actions: ^Spawn_Actions, from: c.int) -> c.int ---
	posix_spawn_file_actions_addchdir_np :: proc(actions: ^Spawn_Actions, path: cstring) -> c.int ---
	posix_spawnattr_init :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_destroy :: proc(attributes: ^Spawn_Attributes) -> c.int ---
	posix_spawnattr_setflags :: proc(attributes: ^Spawn_Attributes, flags: c.short) -> c.int ---
}

// Command output as a reply keeps it: the first and the last MAX_CAP_OUTPUT/2 bytes, and what
// lies between is replaced by "\n[output truncated: N bytes in L lines elided]\n" (bash,
// and the Python kernel's cell output, kernel.odin). Temporary memory.
Capture :: struct {
	head:         strings.Builder,
	tail:         [dynamic]u8,
	elided_bytes: int,
	elided_lines: int,
}

capture_make :: proc() -> Capture {
	return {head = strings.builder_make(context.temp_allocator), tail = make([dynamic]u8, context.temp_allocator)}
}

capture_add :: proc(capture: ^Capture, data: []u8) {
	take := min(len(data), MAX_CAP_OUTPUT / 2 - strings.builder_len(capture.head))
	if take > 0 do strings.write_bytes(&capture.head, data[:take])
	append(&capture.tail, ..data[max(take, 0):])
	if len(capture.tail) > MAX_CAP_OUTPUT do capture_trim(capture)
}

// Keeps at most half the budget of tail, dropping (and counting) the oldest bytes.
@(private = "file")
capture_trim :: proc(capture: ^Capture) {
	keep := MAX_CAP_OUTPUT / 2
	if len(capture.tail) <= keep do return
	drop := len(capture.tail) - keep
	capture.elided_bytes += drop
	capture.elided_lines += strings.count(string(capture.tail[:drop]), "\n")
	remove_range(&capture.tail, 0, drop)
}

capture_text :: proc(capture: ^Capture) -> string {
	capture_trim(capture)
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, strings.to_string(capture.head))
	if capture.elided_bytes > 0 {
		strings.write_string(&out, "\n[output truncated: ")
		strings.write_int(&out, capture.elided_bytes)
		strings.write_string(&out, " bytes in ")
		strings.write_int(&out, capture.elided_lines)
		strings.write_string(&out, " lines elided]\n")
	}
	strings.write_bytes(&out, capture.tail[:])
	return strings.to_string(out)
}

// /bin/sh -c command in root, in its own process group, stdin from /dev/null and
// stdout+stderr captured (Capture). The group is killed when the shell exits, at the timeout,
// the cell's deadline, or on cancellation.
// Reply: "<exit status or -signal> <elapsed ms>\n<output>".
@(private = "file")
run_shell :: proc(policy: Policy, command, timeout_ms_text: string, deadline: time.Time) -> (bool, string) {
	timeout_ms := clamp(strconv.parse_int(timeout_ms_text, 10) or_else 120_000, 1, 3_600_000)
	started := time.now()
	stop := time.time_add(started, time.Duration(timeout_ms) * time.Millisecond)
	if time.diff(deadline, stop) > 0 do stop = deadline
	pid, output := spawn_shell(policy, command)
	if pid < 0 do return false, "cannot start shell"
	capture := capture_make()
	status: c.int
	exited := false
	reason := ""
	chunk: [16 * 1024]u8
	for {
		if !exited && posix.waitpid(pid, &status, {.NOHANG}) == pid {
			exited = true
			posix.kill(-pid, .SIGKILL) // background jobs end with their command
		}
		if interrupted() do reason = "cancelled"
		else if time.diff(time.now(), stop) <= 0 do reason = "timed out"
		if reason != "" do break
		pfd := posix.pollfd{fd = output, events = {.IN}}
		if posix.poll(&pfd, 1, 50) <= 0 {
			if exited do break // a writer that left the group keeps the pipe open
			continue
		}
		n := posix.read(output, &chunk[0], len(chunk))
		if n <= 0 {
			if exited do break
			continue
		}
		capture_add(&capture, chunk[:n])
	}
	posix.close(output)
	if !exited {
		posix.kill(-pid, .SIGKILL)
		posix.waitpid(pid, &status, {})
	}
	text := capture_text(&capture)
	if reason != "" do return false, strings.concatenate({"command ", reason, ":\n", text}, context.temp_allocator)
	code := int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -int(posix.WTERMSIG(status))
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, code)
	strings.write_byte(&b, ' ')
	strings.write_i64(&b, i64(time.duration_milliseconds(time.diff(started, time.now()))))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, text)
	return true, strings.to_string(b)
}
