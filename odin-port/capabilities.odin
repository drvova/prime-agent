package main

// Cell capabilities: what a sandboxed eval session may ask the host to do. The worker
// sends a request frame over its channel; the host performs it here under the
// session's policy, fixed natively when the session opened. Neither the cell nor host
// Janet can widen a policy afterwards.
//
//   access  :none   nothing (the default)
//           :read   read, find, grep under root
//           :write  also write and edit under root
//           :shell  also run shell commands (which are not confined to root)
//
// Paths are resolved against root, symlinks included, and must stay inside it.
// Request payload: fields as "<len>:<bytes>", the first being the operation.
import c "core:c"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:text/regex"
import "core:time"

Access :: enum u8 {
	None, Read, Write, Shell,
}

Policy :: struct {
	root:   string, // resolved, without trailing slash (except "/")
	access: Access,
}

MAX_READ_FILE :: 64 * 1024 * 1024
MAX_CAP_OUTPUT :: 256 * 1024
MAX_LISTED :: 2000
MAX_MATCHES :: 1000
MAX_WALK_DEPTH :: 32

// {:root path :access :read|:write|:shell}; no root means no capabilities.
parse_policy :: proc(limits: Janet) -> (policy: Policy, refusal: cstring) {
	root, has_root := jbytes(jfield(limits, "root"))
	access := jfield(limits, "access")
	if !has_root do return {access = .None}, nil
	resolved := posix.realpath(strings.clone_to_cstring(root, context.temp_allocator))
	if resolved == nil do return {}, "capability root does not exist"
	defer posix.free(rawptr(resolved))
	policy.root = strings.clone(string(resolved))
	switch {
	case janet_type(access) == .Nil: policy.access = .Read
	case janet_type(access) != .Keyword: return {}, "access must be :none, :read, :write or :shell"
	}
	if janet_type(access) == .Keyword {
		name, _ := jbytes(access)
		switch name {
		case "none": policy.access = .None
		case "read": policy.access = .Read
		case "write": policy.access = .Write
		case "shell": policy.access = .Shell
		case: return {}, "access must be :none, :read, :write or :shell"
		}
	}
	return policy, nil
}

@(private = "file")
inside :: proc(root, path: string) -> bool {
	return root == "/" || path == root || strings.has_prefix(path, root) && len(path) > len(root) && path[len(root)] == '/'
}

@(private = "file")
real :: proc(path: string) -> (string, bool) {
	resolved := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if resolved == nil do return "", false
	defer posix.free(rawptr(resolved))
	return strings.clone(string(resolved), context.temp_allocator), true
}

// The path as written, made absolute and cleaned; it must name a place inside root
// before anything about it is looked up, so nothing outside is even probed.
@(private = "file")
lexical :: proc(policy: Policy, path: string) -> (string, bool) {
	joined := path if filepath.is_abs(path) else strings.concatenate({policy.root, "/", path}, context.temp_allocator)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	return cleaned, inside(policy.root, cleaned)
}

// An existing path inside root, symlinks resolved.
@(private = "file")
existing :: proc(policy: Policy, path: string) -> (string, string) {
	joined, within := lexical(policy, path)
	if !within do return "", "path is outside the session root"
	resolved, ok := real(joined)
	if !ok do return "", "no such file or directory"
	if !inside(policy.root, resolved) do return "", "path is outside the session root"
	return resolved, ""
}

// A writable path inside root: an existing regular file, or a new one whose nearest
// existing ancestor is inside root (missing directories are created).
@(private = "file")
writable :: proc(policy: Policy, path: string) -> (string, string) {
	cleaned, within := lexical(policy, path)
	if !within do return "", "path is outside the session root"
	if resolved, ok := real(cleaned); ok {
		if !inside(policy.root, resolved) do return "", "path is outside the session root"
		if os.is_dir(resolved) do return "", "path is a directory"
		return resolved, ""
	}
	ancestor := cleaned
	missing := make([dynamic]string, context.temp_allocator)
	for {
		parent := filepath.dir(ancestor)
		append(&missing, filepath.base(ancestor))
		if parent == ancestor do return "", "no existing parent directory"
		ancestor = parent
		if os.exists(ancestor) do break
	}
	base, ok := real(ancestor)
	if !ok || !inside(policy.root, base) do return "", "path is outside the session root"
	target := base
	#reverse for part, i in missing {
		if part == ".." || part == "." do return "", "invalid path"
		target = strings.concatenate({target, "/" if target != "/" else "", part}, context.temp_allocator)
		if i > 0 && os.make_directory(target) != nil do return "", "cannot create directory"
	}
	return target, ""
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
perform :: proc(policy: Policy, payload: string, deadline: time.Time) -> (ok: bool, reply: string) {
	context.allocator = context.temp_allocator
	fields, valid := decode_fields(payload)
	if !valid do return false, "malformed capability request"
	op, args := fields[0], fields[1:]
	want := -1
	switch op {
	case "write", "find", "bash": want = 2
	case "read", "edit", "grep": want = 3
	}
	if want != len(args) do return false, "unknown capability request"
	level: Access = .Read
	switch op {
	case "write", "edit": level = .Write
	case "bash": level = .Shell
	}
	if refusal := needs(policy, level); refusal != "" do return false, refusal
	switch op {
	case "read": return read_lines(policy, args[0], args[1], args[2])
	case "write": return write_file(policy, args[0], args[1])
	case "edit": return edit_file(policy, args[0], args[1], args[2])
	case "find": return find_files(policy, args[0], args[1])
	case "grep": return grep_files(policy, args[0], args[1], args[2])
	case "bash": return run_shell(policy, args[0], args[1], deadline)
	}
	return false, "unknown capability request"
}

@(private = "file")
read_lines :: proc(policy: Policy, path, start_text, end_text: string) -> (bool, string) {
	resolved, err := existing(policy, path)
	if err != "" do return false, err
	if os.is_dir(resolved) do return false, "path is a directory"
	info, stat_err := os.stat(resolved, context.temp_allocator)
	if stat_err != nil || info.size > MAX_READ_FILE do return false, "file is unreadable or too large"
	data, read_err := os.read_entire_file(resolved, context.temp_allocator)
	if read_err != nil do return false, "cannot read file"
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

@(private = "file")
write_file :: proc(policy: Policy, path, text: string) -> (bool, string) {
	target, err := writable(policy, path)
	if err != "" do return false, err
	if os.write_entire_file(target, text) != nil do return false, "cannot write file"
	return true, target
}

@(private = "file")
edit_file :: proc(policy: Policy, path, old, new: string) -> (bool, string) {
	resolved, err := existing(policy, path)
	if err != "" do return false, err
	if old == "" do return false, "the text to replace is empty"
	data, read_err := os.read_entire_file(resolved, context.temp_allocator)
	if read_err != nil do return false, "cannot read file"
	count := strings.count(string(data), old)
	if count != 1 do return false, "the text to replace must occur exactly once" if count > 1 else "the text to replace was not found"
	edited, _ := strings.replace(string(data), old, new, 1, context.temp_allocator)
	// Rewritten in place, so the file keeps its mode and identity.
	if os.write_entire_file(resolved, edited) != nil do return false, "cannot write file"
	return true, resolved
}

// Walks regular files under a directory without following symlinked directories,
// skipping .git; visit returns false to stop.
@(private = "file")
walk :: proc(dir: string, depth: int, visit: proc(path: string, data: rawptr) -> bool, data: rawptr) -> bool {
	if depth > MAX_WALK_DEPTH do return true
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return true
	for entry in entries {
		path := strings.concatenate({dir, "/" if dir != "/" else "", entry.name}, context.temp_allocator)
		#partial switch entry.type {
		case .Directory:
			if entry.name == ".git" do continue
			if !walk(path, depth + 1, visit, data) do return false
		case .Regular:
			if !visit(path, data) do return false
		}
	}
	return true
}

@(private = "file")
Search :: struct {
	policy:  Policy,
	glob:    string,
	pattern: regex.Regular_Expression,
	out:     strings.Builder,
	count:   int,
	full:    bool,
}

@(private = "file")
shown_path :: proc(policy: Policy, path: string) -> string {
	if policy.root != "/" && strings.has_prefix(path, policy.root) && len(path) > len(policy.root) {
		return path[len(policy.root) + 1:]
	}
	return path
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
find_files :: proc(policy: Policy, path, glob: string) -> (bool, string) {
	resolved, err := existing(policy, path if path != "" else ".")
	if err != "" do return false, err
	search := Search{policy = policy, glob = glob, out = strings.builder_make(context.temp_allocator)}
	walk(resolved, 0, proc(path: string, data: rawptr) -> bool {
		s := (^Search)(data)
		if !glob_matches(s.glob, shown_path(s.policy, path)) do return true
		if s.count == MAX_LISTED {
			s.full = true
			return false
		}
		strings.write_string(&s.out, shown_path(s.policy, path))
		strings.write_byte(&s.out, '\n')
		s.count += 1
		return true
	}, &search)
	if search.full do strings.write_string(&search.out, "[more results; narrow the search]\n")
	return true, strings.to_string(search.out)
}

@(private = "file")
grep_files :: proc(policy: Policy, pattern, path, glob: string) -> (bool, string) {
	resolved, err := existing(policy, path if path != "" else ".")
	if err != "" do return false, err
	compiled, regex_err := regex.create(pattern, {}, context.temp_allocator, context.temp_allocator)
	if regex_err != nil do return false, "invalid pattern"
	search := Search{policy = policy, glob = glob, pattern = compiled, out = strings.builder_make(context.temp_allocator)}
	visit :: proc(path: string, data: rawptr) -> bool {
		s := (^Search)(data)
		if !glob_matches(s.glob, shown_path(s.policy, path)) do return true
		info, stat_err := os.stat(path, context.temp_allocator)
		if stat_err != nil || info.size > 8 * 1024 * 1024 do return true
		bytes, read_err := os.read_entire_file(path, context.temp_allocator)
		if read_err != nil || strings.index_byte(string(bytes[:min(len(bytes), 8192)]), 0) >= 0 do return true
		text := string(bytes)
		line := 0
		for piece in strings.split_lines_iterator(&text) {
			line += 1
			capture, matched := regex.match(s.pattern, piece, context.temp_allocator, context.temp_allocator)
			_ = capture
			if !matched do continue
			if s.count == MAX_MATCHES || strings.builder_len(s.out) > MAX_CAP_OUTPUT {
				s.full = true
				return false
			}
			strings.write_string(&s.out, shown_path(s.policy, path))
			strings.write_byte(&s.out, ':')
			strings.write_int(&s.out, line)
			strings.write_byte(&s.out, ':')
			strings.write_string(&s.out, piece[:min(len(piece), 500)])
			strings.write_byte(&s.out, '\n')
			s.count += 1
		}
		return true
	}
	if os.is_dir(resolved) do walk(resolved, 0, visit, &search)
	else do visit(resolved, &search)
	if search.full do strings.write_string(&search.out, "[more matches; narrow the search]\n")
	return true, strings.to_string(search.out)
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
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return false, "cannot create pipe"
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	dir := strings.clone_to_cstring(policy.root, context.temp_allocator)
	pid := posix.fork()
	if pid == 0 {
		// Child: async-signal-safe calls only.
		posix.setsid()
		null := posix.open("/dev/null", {})
		posix.dup2(null, 0)
		posix.dup2(fds[1], 1)
		posix.dup2(fds[1], 2)
		posix.close(fds[0])
		if posix.chdir(dir) != .OK do posix._exit(126)
		posix.execv("/bin/sh", raw_data(argv[:]))
		posix._exit(127)
	}
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return false, "cannot start shell"
	}
	out := strings.builder_make(context.temp_allocator)
	truncated := false
	status: c.int
	exited := false
	reason := ""
	chunk: [16 * 1024]u8
	for {
		if !exited && posix.waitpid(pid, &status, {.NOHANG}) == pid {
			exited = true
			posix.kill(-pid, .SIGKILL) // background jobs end with their command
		}
		if sync.atomic_load(&cancel_requested) do reason = "cancelled"
		else if time.diff(time.now(), stop) <= 0 do reason = "timed out"
		if reason != "" do break
		pfd := posix.pollfd{fd = fds[0], events = {.IN}}
		if posix.poll(&pfd, 1, 50) <= 0 {
			if exited do break // a writer that left the group keeps the pipe open
			continue
		}
		n := posix.read(fds[0], &chunk[0], len(chunk))
		if n <= 0 {
			if exited do break
			continue
		}
		keep := min(int(n), MAX_CAP_OUTPUT - strings.builder_len(out))
		if keep < int(n) do truncated = true
		if keep > 0 do strings.write_bytes(&out, chunk[:keep])
	}
	posix.close(fds[0])
	if !exited {
		posix.kill(-pid, .SIGKILL)
		posix.waitpid(pid, &status, {})
	}
	if truncated do strings.write_string(&out, "\n[output truncated]")
	if reason != "" do return false, strings.concatenate({"command ", reason, ":\n", strings.to_string(out)}, context.temp_allocator)
	code := int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -int(posix.WTERMSIG(status))
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, code)
	strings.write_byte(&b, '\n')
	strings.write_string(&b, strings.to_string(out))
	return true, strings.to_string(b)
}
