package main

// Git worktrees of the session's repository, as Rust's kernel offers them to cells
// (pa-core kernel/scheme/native/worktree.rs, host_api/worktree.scm, the job verbs in
// jobs/api.scm): a private checkout of the repository at the session root, kept under
// the session's worktree store (<store>/<16 hex of sha256(repo path)>/<session>/<name>)
// with a record beside it (<name>.json: name, path, repo, base, baseline, merged?).
//   worktree-create name base carry      a detached checkout of base; carry "true" copies
//                                        the uncommitted changes (staged, unstaged, untracked)
//   worktree-list                        this session's worktrees of the repository
//   worktree-diff name                   its changes since creation (carried ones excluded)
//   worktree-merge name strategy dry     "patch": applied to the root checkout once `git
//                                        apply --check` passes, as is or three-way, else the
//                                        conflicts are listed; "branch": committed to
//                                        omp/worktree/<name> (a worktree whose changes
//                                        already went to the Prime-era
//                                        prime-agent/worktree/<name>, and not yet to the
//                                        new name, keeps updating that branch)
//   worktree-remove name force           unmerged changes refuse removal unless force
// git runs natively with the host's environment (GIT_TERMINAL_PROMPT=0), in its own
// process group, ended with the cell (deadline or cancellation). It runs the repository's
// own hooks and configuration, so every operation needs :shell access, as Rust refuses
// them to read-only workers and untrusted turns.
import c "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

MAX_GIT_OUTPUT :: 64 * 1024 * 1024

@(private = "file")
Tree :: struct {
	name, path, repo, base: string,
	exists:                 bool,
}

// The record both Rust kernels write; the port writes the same shape.
@(private = "file")
Record :: struct {
	name, path, repo, base, baseline: string,
	merged:                           string `json:"merged,omitempty"`,
}

@(private = "file")
Git_Run :: struct {
	code:        int,
	out, err:    string,
}

@(private = "file")
memfd :: proc(data: string = "") -> (linux.Fd, bool) {
	fd, err := linux.memfd_create("omp-git", {.CLOEXEC})
	if err != .NONE do return -1, false
	// pwrite: the offset stays at 0 for the reader.
	if !replace_content(fd, data) {
		linux.close(fd)
		return -1, false
	}
	return fd, true
}

@(private = "file")
memfd_text :: proc(fd: linux.Fd) -> (string, bool) {
	st, ok := file_stat(fd)
	if !ok || int(st.size) > MAX_GIT_OUTPUT do return "", false
	data := make([]u8, int(st.size), context.temp_allocator)
	return string(data), pread_all(fd, data)
}

// git args in dir, fed input; index names a scratch index (GIT_INDEX_FILE). A failure to
// run is an error; the exit status is the caller's to read.
@(private = "file")
git :: proc(dir: string, args: []string, deadline: time.Time, input := "", index := "") -> (run: Git_Run, failure: string) {
	shown := strings.join({"git", strings.join(args, " ", context.temp_allocator)}, " ", context.temp_allocator)
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "sh", "-c", `exec git "$@"`, "git")
	for a in args {
		if strings.index_byte(a, 0) >= 0 do return run, "arguments must not contain NUL bytes"
		append(&argv, strings.clone_to_cstring(a, context.temp_allocator))
	}
	append(&argv, nil)
	env := make([dynamic]cstring, context.temp_allocator)
	host_env, _ := os.environ(context.temp_allocator)
	for entry in host_env {
		name := entry[:max(strings.index_byte(entry, '='), 0)]
		if name != "GIT_INDEX_FILE" && name != "GIT_TERMINAL_PROMPT" do append(&env, strings.clone_to_cstring(entry, context.temp_allocator))
	}
	append(&env, "GIT_TERMINAL_PROMPT=0")
	if index != "" do append(&env, strings.clone_to_cstring(strings.concatenate({"GIT_INDEX_FILE=", index}, context.temp_allocator), context.temp_allocator))
	append(&env, nil)
	fds: [3]linux.Fd
	for i in 0 ..< 3 {
		ok: bool
		fds[i], ok = memfd(input if i == 0 else "")
		if !ok {
			for j in 0 ..< i do linux.close(fds[j])
			return run, "cannot create git's buffers"
		}
	}
	defer for fd in fds do linux.close(fd)
	pid := spawn_grouped("/bin/sh", raw_data(argv[:]), raw_data(env[:]), dir, posix.FD(fds[0]), posix.FD(fds[1]), posix.FD(fds[2]))
	if pid < 0 do return run, strings.concatenate({"could not start ", shown}, context.temp_allocator)
	status: c.int
	for {
		if posix.waitpid(pid, &status, {.NOHANG}) == pid do break
		stopped := interrupted() || time.diff(time.now(), deadline) <= 0
		if stopped {
			posix.kill(-pid, .SIGKILL)
			posix.waitpid(pid, &status, {})
			return run, strings.concatenate({shown, " was stopped with its cell"}, context.temp_allocator)
		}
		time.sleep(2 * time.Millisecond)
	}
	posix.kill(-pid, .SIGKILL) // whatever it left behind ends with it
	out_ok, err_ok: bool
	run.out, out_ok = memfd_text(fds[1])
	run.err, err_ok = memfd_text(fds[2])
	if !out_ok || !err_ok do return run, strings.concatenate({shown, ": output too large"}, context.temp_allocator)
	run.code = int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
	if run.code == 127 && strings.contains(run.err, "not found") do return run, "git is not installed"
	return run, ""
}

// The trimmed output of a git command that must succeed.
@(private = "file")
git_text :: proc(dir: string, args: []string, deadline: time.Time, input := "", index := "") -> (string, string) {
	run, failure := git(dir, args, deadline, input, index)
	if failure != "" do return "", failure
	if run.code != 0 {
		return "", strings.concatenate({"git ", strings.join(args, " ", context.temp_allocator), " failed: ", strings.trim_space(run.err)}, context.temp_allocator)
	}
	return strings.trim_space(run.out), ""
}

// 1 to 64 letters, digits, ".", "_" or "-", starting with a letter or digit.
@(private = "file")
valid_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 do return false
	for ch, i in name {
		alnum := ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9'
		if !alnum && (i == 0 || !(ch == '.' || ch == '_' || ch == '-')) do return false
	}
	return true
}

@(private = "file")
repository :: proc(policy: Policy, deadline: time.Time) -> (string, string) {
	top, failure := git_text(policy.root, {"rev-parse", "--show-toplevel"}, deadline)
	if failure != "" do return "", strings.concatenate({"worktree needs a git repository at the session root: ", failure}, context.temp_allocator)
	resolved := posix.realpath(strings.clone_to_cstring(top, context.temp_allocator))
	if resolved == nil do return "", strings.concatenate({"could not resolve ", top}, context.temp_allocator)
	defer posix.free(rawptr(resolved))
	return strings.clone(string(resolved), context.temp_allocator), ""
}

// <store>/<repo key>/<session>: the first 16 hex digits of the repository path's SHA-256.
@(private = "file")
store_dir :: proc(policy: Policy, repo: string) -> string {
	key := string(hex.encode(hash.hash_string(.SHA256, repo, context.temp_allocator), context.temp_allocator))[:16]
	return strings.join({policy.worktrees, key, policy.worktree_session}, "/", context.temp_allocator)
}

@(private = "file")
load :: proc(record_path: string) -> (Tree, Record, string) {
	data, err := os.read_entire_file(record_path, context.temp_allocator)
	if err != nil do return {}, {}, strings.concatenate({"could not read ", record_path}, context.temp_allocator)
	record: Record
	if json.unmarshal(data, &record, allocator = context.temp_allocator) != nil || record.path == "" {
		return {}, {}, strings.concatenate({record_path, " is not a worktree record"}, context.temp_allocator)
	}
	return {record.name, record.path, record.repo, record.base, os.is_dir(record.path)}, record, ""
}

@(private = "file")
save :: proc(record_path: string, record: Record) -> string {
	data, _ := json.marshal(record, allocator = context.temp_allocator)
	if !write_atomic(record_path, string(data)) do return strings.concatenate({"could not write ", record_path}, context.temp_allocator)
	return ""
}

@(private = "file")
resolve :: proc(policy: Policy, name: string, deadline: time.Time) -> (tree: Tree, record: Record, record_path: string, failure: string) {
	if !valid_name(name) do return tree, record, "", strings.concatenate({"unknown worktree: ", name}, context.temp_allocator)
	repo: string
	repo, failure = repository(policy, deadline)
	if failure != "" do return
	record_path = strings.concatenate({store_dir(policy, repo), "/", name, ".json"}, context.temp_allocator)
	if !os.is_file(record_path) do return tree, record, "", strings.concatenate({"no worktree named '", name, "' in this session"}, context.temp_allocator)
	tree, record, failure = load(record_path)
	return
}

// The checkout's whole content (tracked and untracked, ignores honored) as a tree object,
// written through a throwaway index so the checkout's own index never changes.
@(private = "file")
snapshot :: proc(path: string, deadline: time.Time) -> (string, string) {
	temp := os.get_env("TMPDIR", context.temp_allocator)
	template := strings.concatenate({temp if temp != "" else "/tmp", "/omp-worktree-index-XXXXXX\x00"}, context.temp_allocator)
	scratch := posix.mkdtemp(raw_data(transmute([]u8)template))
	if scratch == nil do return "", "could not make a scratch index"
	dir := strings.clone(string(scratch), context.temp_allocator)
	defer {
		os.remove(strings.concatenate({dir, "/index"}, context.temp_allocator))
		os.remove(strings.concatenate({dir, "/index.lock"}, context.temp_allocator))
		os.remove(dir)
	}
	index := strings.concatenate({dir, "/index"}, context.temp_allocator)
	if _, failure := git_text(path, {"read-tree", "HEAD"}, deadline, "", index); failure != "" do return "", failure
	if _, failure := git_text(path, {"add", "-A", "."}, deadline, "", index); failure != "" do return "", failure
	return git_text(path, {"write-tree"}, deadline, "", index)
}

// Copies an untracked file (or symlink) of the repository into the new checkout.
@(private = "file")
carry_file :: proc(repo, path, rel: string) -> string {
	for part in strings.split(rel, "/", context.temp_allocator) do if part == ".." || part == "" do return strings.concatenate({"refusing to carry ", rel}, context.temp_allocator)
	from := strings.concatenate({repo, "/", rel}, context.temp_allocator)
	to := strings.concatenate({path, "/", rel}, context.temp_allocator)
	os.make_directory_all(filepath.dir(to))
	info, err := os.lstat(from, context.temp_allocator)
	if err != nil do return strings.concatenate({"could not carry ", rel}, context.temp_allocator)
	#partial switch info.type {
	case .Symlink:
		target, link_err := os.read_link(from, context.temp_allocator)
		if link_err != nil || os.symlink(target, to) != nil do return strings.concatenate({"could not carry ", rel}, context.temp_allocator)
	case .Regular:
		if os.copy_file(to, from) != nil do return strings.concatenate({"could not carry ", rel}, context.temp_allocator)
	}
	return ""
}

@(private = "file")
tree_json :: proc(tree: Tree) -> string {
	data, _ := json.marshal(tree, allocator = context.temp_allocator)
	return string(data)
}

@(private = "file")
worktree_create :: proc(policy: Policy, name, base, carry: string, deadline: time.Time) -> (bool, string) {
	if !valid_name(name) do return false, "name must be 1-64 letters, digits, '.', '_' or '-', starting alphanumeric"
	if base == "" || base[0] == '-' do return false, "base must name a commit"
	repo, repo_failure := repository(policy, deadline)
	if repo_failure != "" do return false, repo_failure
	root := store_dir(policy, repo)
	path := strings.concatenate({root, "/", name}, context.temp_allocator)
	record_path := strings.concatenate({path, ".json"}, context.temp_allocator)
	if os.exists(record_path) || os.exists(path) do return false, strings.concatenate({"a worktree named '", name, "' already exists in this session"}, context.temp_allocator)
	commit, commit_failure := git_text(repo, {"rev-parse", "--verify", strings.concatenate({base, "^{commit}"}, context.temp_allocator)}, deadline)
	if commit_failure != "" do return false, commit_failure
	if os.make_directory_all(root) != nil && !os.is_dir(root) do return false, strings.concatenate({"could not create ", root}, context.temp_allocator)
	if _, added := git_text(repo, {"worktree", "add", "--detach", path, commit}, deadline); added != "" do return false, added
	baseline, failure := fill(repo, path, carry == "true", deadline)
	if failure != "" {
		// The half-made checkout goes even when the cell was stopped.
		git(repo, {"worktree", "remove", "--force", path}, time.time_add(time.now(), 30 * time.Second))
		return false, failure
	}
	if saved := save(record_path, {name, path, repo, commit, baseline, ""}); saved != "" do return false, saved
	return true, tree_json({name, path, repo, commit, true})
}

@(private = "file")
fill :: proc(repo, path: string, carry: bool, deadline: time.Time) -> (string, string) {
	if carry {
		changes, failure := git(repo, {"diff", "--binary", "HEAD"}, deadline)
		if failure != "" do return "", failure
		if changes.code != 0 do return "", strings.concatenate({"git diff --binary HEAD failed: ", strings.trim_space(changes.err)}, context.temp_allocator)
		if changes.out != "" {
			if _, applied := git_text(path, {"apply", "--binary"}, deadline, changes.out); applied != "" do return "", applied
		}
		untracked, listed := git(repo, {"ls-files", "--others", "--exclude-standard", "-z"}, deadline)
		if listed != "" do return "", listed
		for rel in strings.split(untracked.out, "\x00", context.temp_allocator) {
			if rel == "" do continue
			if carried := carry_file(repo, path, rel); carried != "" do return "", carried
		}
	}
	return snapshot(path, deadline)
}

@(private = "file")
worktree_list :: proc(policy: Policy, deadline: time.Time) -> (bool, string) {
	repo, failure := repository(policy, deadline)
	if failure != "" do return false, failure
	root := store_dir(policy, repo)
	trees := make([dynamic]Tree, context.temp_allocator)
	if os.is_dir(root) {
		entries, err := os.read_all_directory_by_path(root, context.temp_allocator)
		if err != nil do return false, strings.concatenate({"could not list ", root}, context.temp_allocator)
		names := make([dynamic]string, context.temp_allocator)
		for e in entries do if strings.has_suffix(e.name, ".json") do append(&names, e.name)
		slice.sort(names[:])
		for n in names {
			tree, _, load_failure := load(strings.concatenate({root, "/", n}, context.temp_allocator))
			if load_failure != "" do return false, load_failure
			append(&trees, tree)
		}
	}
	data, _ := json.marshal(trees[:], allocator = context.temp_allocator)
	return true, string(data)
}

// The worktree's changes since it was made (the carried ones excluded) and the tree they end at.
@(private = "file")
delta :: proc(tree: Tree, baseline: string, deadline: time.Time) -> (patch: string, current: string, failure: string) {
	if !tree.exists do return "", "", strings.concatenate({"worktree '", tree.name, "' no longer exists at ", tree.path}, context.temp_allocator)
	current, failure = snapshot(tree.path, deadline)
	if failure != "" do return
	run: Git_Run
	run, failure = git(tree.path, {"diff", "--binary", baseline, current}, deadline)
	if failure != "" do return
	if run.code != 0 do return "", "", strings.concatenate({"git diff failed: ", strings.trim_space(run.err)}, context.temp_allocator)
	return run.out, current, ""
}

@(private = "file")
worktree_diff :: proc(policy: Policy, name: string, deadline: time.Time) -> (bool, string) {
	tree, record, _, failure := resolve(policy, name, deadline)
	if failure != "" do return false, failure
	patch, _, delta_failure := delta(tree, record.baseline, deadline)
	if delta_failure != "" do return false, delta_failure
	data, _ := json.marshal(patch, allocator = context.temp_allocator)
	return true, string(data)
}

// The paths a patch touches, in its order.
@(private = "file")
patch_files :: proc(patch: string) -> []string {
	files := make([dynamic]string, context.temp_allocator)
	text := patch
	for line in strings.split_lines_iterator(&text) {
		rest := strings.trim_prefix(line, "diff --git a/")
		if len(rest) == len(line) do continue
		if end := strings.index(rest, " b/"); end >= 0 do append(&files, rest[:end])
	}
	return files[:]
}

// The paths `git apply --check` refused, read from its messages as Rust reads them.
@(private = "file")
refused_paths :: proc(said: string) -> []string {
	Shape :: struct {
		before, after: string,
		line_number:   bool, // a colon and a line number follow the path
	}
	shapes := [?]Shape{
		{"error: patch failed: ", "", true},
		{"Applied patch to '", "' with conflicts", false},
		{"error: ", ": does not match index", false},
		{"error: ", ": does not exist in index", false},
		{"error: ", ": already exists in working directory", false},
		{"error: ", ": patch does not apply", false},
		{"conflict in ", "", false},
		{"conflicts in ", "", false},
	}
	refused := make([dynamic]string, context.temp_allocator)
	for shape in shapes {
		text := said
		for line in strings.split_lines_iterator(&text) {
			at := strings.index(line, shape.before)
			if at < 0 do continue
			rest := line[at + len(shape.before):]
			named := ""
			switch {
			case shape.line_number:
				for i in 0 ..< len(rest) {
					if rest[i] == ':' && i + 1 < len(rest) && rest[i + 1] >= '0' && rest[i + 1] <= '9' {
						named = rest[:i]
						break
					}
				}
			case shape.after == "": named = rest
			case: if end := strings.index(rest, shape.after); end >= 0 do named = rest[:end]
			}
			named = strings.trim_space(named)
			if named != "" && !slice.contains(refused[:], named) do append(&refused, named)
		}
	}
	if len(refused) == 0 do append(&refused, "(git apply refused the patch)")
	return refused[:]
}

@(private = "file")
Merge_Result :: struct {
	status:    string,
	files:     []string,
	conflicts: []string,
	branch:    union {bool, string}, // false unless the changes went to a branch
	ok:        bool,
}

@(private = "file")
merge_json :: proc(status: string, files, conflicts: []string, branch: string = "") -> string {
	result := Merge_Result{status = status, files = files, conflicts = conflicts, ok = status != "conflicts"}
	if branch == "" do result.branch = false
	else do result.branch = branch
	data, _ := json.marshal(result, allocator = context.temp_allocator)
	return string(data)
}

WORKTREE_BRANCH_PREFIX :: "omp/worktree/"
// The Prime-era branch prefix, still honored for branches made before the rename.
LEGACY_WORKTREE_BRANCH_PREFIX :: "prime-agent/worktree/"

// The branch a "branch" merge commits to: omp/worktree/<name>, unless only the legacy
// prime-agent/worktree/<name> exists (a worktree merged before the rename), which is kept
// so its earlier merges and anything built on them stay on one branch.
@(private = "file")
merge_branch :: proc(tree: Tree, deadline: time.Time) -> string {
	branch := strings.concatenate({WORKTREE_BRANCH_PREFIX, tree.name}, context.temp_allocator)
	legacy := strings.concatenate({LEGACY_WORKTREE_BRANCH_PREFIX, tree.name}, context.temp_allocator)
	exists :: proc(repo, name: string, deadline: time.Time) -> bool {
		run, failure := git(repo, {"rev-parse", "--verify", "--quiet", strings.concatenate({"refs/heads/", name}, context.temp_allocator)}, deadline)
		return failure == "" && run.code == 0
	}
	if !exists(tree.repo, branch, deadline) && exists(tree.repo, legacy, deadline) do return legacy
	return branch
}

@(private = "file")
worktree_merge :: proc(policy: Policy, name, strategy, dry_run: string, deadline: time.Time) -> (bool, string) {
	if strategy != "patch" && strategy != "branch" do return false, `strategy must be "patch" or "branch"`
	dry := dry_run == "true"
	tree, record, record_path, failure := resolve(policy, name, deadline)
	if failure != "" do return false, failure
	patch, current, delta_failure := delta(tree, record.baseline, deadline)
	if delta_failure != "" do return false, delta_failure
	files := patch_files(patch)
	if patch == "" do return true, merge_json("empty", {}, {})
	if strategy == "branch" {
		branch := merge_branch(tree, deadline)
		if dry do return true, merge_json("clean", files, {}, branch)
		// The commits carry the repository's own configured identity.
		start, start_failure := git_text(tree.path, {"commit-tree", record.baseline, "-p", tree.base, "-m", strings.concatenate({"worktree ", tree.name, ": baseline"}, context.temp_allocator)}, deadline)
		if start_failure != "" do return false, start_failure
		commit, commit_failure := git_text(tree.path, {"commit-tree", current, "-p", start, "-m", strings.concatenate({"worktree ", tree.name, ": changes"}, context.temp_allocator)}, deadline)
		if commit_failure != "" do return false, commit_failure
		if _, branched := git_text(tree.repo, {"branch", "--force", branch, commit}, deadline); branched != "" do return false, branched
		record.merged = current
		if saved := save(record_path, record); saved != "" do return false, saved
		return true, merge_json("branch", files, {}, branch)
	}
	// A patch that applies as is lands in the working tree only; one that does not is
	// tried three-way, which git stages. Some git versions exit 0 from that check while
	// saying the patch would apply "with conflicts", so both are read.
	plain, plain_failure := git(tree.repo, {"apply", "--check"}, deadline, patch)
	if plain_failure != "" do return false, plain_failure
	three_way := plain.code != 0
	if three_way {
		check, check_failure := git(tree.repo, {"apply", "--3way", "--check"}, deadline, patch)
		if check_failure != "" do return false, check_failure
		if check.code != 0 || strings.contains(check.err, "with conflicts") {
			return true, merge_json("conflicts", files, refused_paths(check.err))
		}
	}
	if dry do return true, merge_json("clean", files, {})
	apply_plain := []string{"apply"}
	apply_three_way := []string{"apply", "--3way"}
	_, applied := git_text(tree.repo, apply_three_way if three_way else apply_plain, deadline, patch)
	if applied != "" do return false, applied
	record.merged = current
	if saved := save(record_path, record); saved != "" do return false, saved
	return true, merge_json("applied", files, {})
}

@(private = "file")
worktree_remove :: proc(policy: Policy, name, force: string, deadline: time.Time) -> (bool, string) {
	tree, record, record_path, failure := resolve(policy, name, deadline)
	if failure != "" do return false, failure
	if tree.exists && force != "true" {
		patch, current, delta_failure := delta(tree, record.baseline, deadline)
		if delta_failure != "" do return false, delta_failure
		if patch != "" && record.merged != current {
			return false, strings.concatenate({"worktree '", tree.name, "' has changes that were not merged; merge it first or pass :force true"}, context.temp_allocator)
		}
	}
	if tree.exists {
		if _, removed := git_text(tree.repo, {"worktree", "remove", "--force", tree.path}, deadline); removed != "" do return false, removed
	}
	git(tree.repo, {"worktree", "prune"}, deadline)
	if os.exists(record_path) && os.remove(record_path) != nil do return false, strings.concatenate({"could not remove ", record_path}, context.temp_allocator)
	return true, "true"
}

// One worktree operation; perform has checked the arity and :shell access.
worktree_perform :: proc(policy: Policy, op: string, args: []string, deadline: time.Time) -> (bool, string) {
	if policy.worktrees == "" do return false, "refused: this session has no worktree store"
	switch op {
	case "worktree-create": return worktree_create(policy, args[0], args[1], args[2], deadline)
	case "worktree-list": return worktree_list(policy, deadline)
	case "worktree-diff": return worktree_diff(policy, args[0], deadline)
	case "worktree-merge": return worktree_merge(policy, args[0], args[1], args[2], deadline)
	case "worktree-remove": return worktree_remove(policy, args[0], args[1], deadline)
	}
	return false, "unknown capability request"
}
