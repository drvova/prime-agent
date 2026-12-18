package main

// Workspace checkpoints (Rust: pa-core session_engine/checkpoint_host.rs over the
// runtime's KernelCheckpoints): a cell snapshots the session root, lists this
// session's snapshots, and restores one after the human confirms.
//
//   checkpoint-create label -> {"id","label","created_at"}           (:write)
//   checkpoint-list         -> [{"id","label","created_at"}...]      (:read), oldest first
//   checkpoint-restore id   -> {"status":"restored"|"declined"|"no_user","restored":n} (:write)
//
// The store is a directory the host names at session open ({:checkpoints dir}), outside
// the root: objects/<sha256> holds file contents, trees/<id> one snapshot's files, and
// checkpoints.jsonl one row per snapshot. Rows name the root they were taken of, so a
// session sees only its own root's checkpoints. Without a store every request is refused
// (Rust: unsaved sessions and subagents). A snapshot holds every regular file under the
// root except in .git and what .gitignore files and .git/info/exclude ignore
// (ignore.odin; Rust's shadow git store skips the same), read through the root
// descriptor without following symlinks (walk_tree, tools.odin), never the approval key
// or OMP's credential stores. Restoring is off unless the session was opened
// with {:restore-checkpoints true} (Rust's replCanRestoreCheckpoints), and then happens
// only after a human answers yes on the terminal, or under `serve` through the asking
// daemon client (questions_to_host, store.odin); restore writes and removes only
// beneath the root descriptor. .gitignore files are always captured, and a path the
// checkpoint holds is restored even if ignored now; an ignored path the checkpoint lacks
// is never removed, and those changed since the checkpoint are named in the question.
// Ignore files are capped (MAX_IGNORE_*) and their matching bounded (ignore.odin).
// A capture has only these limits (files, bytes, the cell's deadline checked at every
// entry), not the listing walks' entry cap. A restore never writes back a guarded file's
// content (a copy a capture took before captures skipped them; store.odin guarded_digests).
//
// Rust's store grows without bound; this one keeps at most MAX_STORE_CHECKPOINTS
// checkpoints and MAX_STORE_BYTES of objects and trees, dropping the oldest (never the
// one just taken) and then deleting every tree and object no remaining row names. A
// create holds the store's lock exclusively and a restore shared. Each object and tree
// is synced before the log names it, and the log is replaced whole, so a crash at any
// point leaves only unreferenced files, which the next create collects.
import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

MAX_CHECKPOINT_FILES :: 20_000
MAX_CHECKPOINT_BYTES :: 256 * 1024 * 1024
MAX_CHECKPOINT_LABEL :: 500
MAX_STORE_CHECKPOINTS :: 100
MAX_STORE_BYTES :: 4 * MAX_CHECKPOINT_BYTES
// The most changed paths the restore question names.
QUESTION_PATHS :: 12
// Ignore files are untrusted input: one may hold this many bytes, and one capture reads at
// most this many bytes and patterns of them, and spends at most this many matcher steps.
MAX_IGNORE_FILE :: 256 * 1024
MAX_IGNORE_BYTES :: 1024 * 1024
MAX_IGNORE_PATTERNS :: 20_000
MAX_MATCH_STEPS :: 500_000_000

@(private = "file")
PRIVATE_DIR :: os.Permissions{.Read_User, .Write_User, .Execute_User}
@(private = "file")
TOO_LARGE :: "workspace is too large to checkpoint"
@(private = "file")
IGNORE_TOO_LARGE :: "the workspace's ignore files are too large to checkpoint"
@(private = "file")
IGNORE_TOO_SLOW :: "the workspace's ignore rules take too long to match"
NO_CHECKPOINT_STORE :: "workspace checkpoints need a saved session; this one (unsaved or a subagent) keeps none"
@(private = "file")
GUARDED_COPY :: "the checkpoint holds a copy of a guarded key file (the approval key or OMP's credential store); nothing was restored"
@(private = "file")
RESTORE_DISABLED :: "checkpoint restore is off: the user can allow it with --restore-checkpoints yes"

@(private = "file")
Row :: struct {
	id:            string `json:"id"`,
	label:         string `json:"label"`,
	root:          string `json:"root"`,
	created_at_ms: i64 `json:"created_at_ms"`,
}

@(private = "file")
Shown :: struct {
	id:         string `json:"id"`,
	label:      string `json:"label"`,
	created_at: string `json:"created_at"`,
}

@(private = "file")
File_Entry :: struct {
	hash: string,
	mode: u32,
}

@(private = "file")
Capture :: struct {
	using tree: Tree_Walk,
	store:   string, // objects are stored here when set; otherwise files are only hashed
	files:   map[string]File_Entry,
	ignored: map[string]i64, // paths skipped as ignored (a directory stands for its tree): their ctime, ms
	bytes:   int,
}

// The store, resolved, or why the root cannot be checkpointed: like Rust, never the
// filesystem root or a top-level directory, and never a root holding its own store.
check_store :: proc(policy: Policy, store: string) -> (string, string) {
	if strings.count(policy.root, "/") < 2 do return "", "the session root is not a project workspace"
	for dir in ([]string{store, "/objects", "/trees"}) {
		path := dir if dir == store else strings.concatenate({store, dir}, context.temp_allocator)
		if err := os.make_directory_all(path, PRIVATE_DIR); err != nil && err != .Exist do return "", "cannot create the checkpoint store"
	}
	resolved := posix.realpath(strings.clone_to_cstring(store, context.temp_allocator))
	if resolved == nil do return "", "cannot resolve the checkpoint store"
	defer posix.free(rawptr(resolved))
	path := strings.clone(string(resolved), context.temp_allocator)
	if inside(policy.root, path) do return "", "the session root holds the checkpoint store, so it is not checkpointed"
	return path, ""
}

// Writes an object unless it is there whole (a crash may have left it short); durable once
// the objects directory is synced (checkpoint_create, after the capture).
@(private = "file")
store_object :: proc(store, digest: string, data: []u8) -> bool {
	path := strings.concatenate({store, "/objects/", digest}, context.temp_allocator)
	if info, err := os.lstat(path, context.temp_allocator); err == nil && info.size == i64(len(data)) do return true
	return replace_file(path, string(data))
}

// One entry of a capture (walk_tree, tools.odin): an ignored one is named, a regular
// file hashed and stored.
@(private = "file")
capture_entry :: proc(tree: ^Tree_Walk, dir: linux.Fd, e: ^Tree_Entry) -> bool {
	c := (^Capture)(tree)
	// .gitignore files themselves are always kept: a snapshot holds the rules it was
	// taken under, and a restore puts them back.
	if e.ignored && e.name != ".gitignore" {
		c.ignored[e.path] = i64(e.st.ctime.time_sec) * 1000 + i64(e.st.ctime.time_nsec) / 1_000_000
		return false
	}
	if e.is_dir do return true
	if len(c.files) == MAX_CHECKPOINT_FILES || c.bytes + int(e.st.size) > MAX_CHECKPOINT_BYTES {
		c.stopped = TOO_LARGE
		return false
	}
	// Unreadable files are skipped, as git add --ignore-errors does, and so are the guarded
	// ones (open_entry): no copy of a key leaves its guarded inode.
	file := open_entry(dir, e.cname)
	if file < 0 do return false
	// File contents are released one by one; the rest of the request is temporary.
	data, read_err := read_regular(file, MAX_READ_FILE, runtime.heap_allocator())
	linux.close(file)
	if read_err == "file is too large" do c.stopped = TOO_LARGE
	if read_err != "" do return false
	defer delete(data, runtime.heap_allocator())
	digest := string(hex.encode(hash.hash_bytes(.SHA256, data, context.temp_allocator), context.temp_allocator))
	if c.store != "" && !store_object(c.store, digest, data) do c.stopped = "cannot write the checkpoint store"
	c.files[e.path] = {digest, transmute(u32)e.st.mode & 0o777}
	c.bytes += int(e.st.size)
	return false
}

// Hashes (and with a store, stores) every regular file under the root that is not
// ignored, and names what was ignored.
@(private = "file")
capture :: proc(policy: Policy, store: string, deadline: time.Time) -> (files: map[string]File_Entry, skipped: map[string]i64, failed: string) {
	c := Capture{tree = {visit = capture_entry, deadline = deadline, hidden = true, gitignore = true, strict = true}, store = store}
	c.files = make(map[string]File_Entry, context.temp_allocator)
	c.ignored = make(map[string]i64, context.temp_allocator)
	fd, err := beneath(policy, ".", {.DIRECTORY, .NONBLOCK})
	if err != "" do return nil, nil, err
	defer linux.close(fd)
	walk_begin(&c, policy, "")
	if c.stopped == "" do walk_tree(&c, fd, "", 0)
	switch c.stopped {
	case WALK_IGNORE_LARGE: failed = IGNORE_TOO_LARGE
	case WALK_IGNORE_SLOW: failed = IGNORE_TOO_SLOW
	case WALK_UNREADABLE: failed = "cannot read a directory of the workspace"
	case WALK_TOO_MANY, WALK_TIMEOUT, WALK_TOO_DEEP: failed = TOO_LARGE
	case: failed = c.stopped // WALK_CANCELLED ("cancelled") or the capture's own
	}
	return c.files, c.ignored, failed
}

// Whether path or a directory above it was ignored by a capture.
@(private = "file")
under_ignored :: proc(skipped: map[string]i64, path: string) -> bool {
	for i := len(path); i > 0; i = strings.last_index_byte(path[:i], '/') {
		if path[:i] in skipped do return true
	}
	return false
}

// Every row of the store's log, oldest first; a torn line is skipped.
@(private = "file")
all_rows :: proc(store: string) -> [dynamic]Row {
	out := make([dynamic]Row, context.temp_allocator)
	data, err := os.read_entire_file(strings.concatenate({store, "/checkpoints.jsonl"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return out
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		row: Row
		if json.unmarshal_string(line, &row, allocator = context.temp_allocator) == nil && checkpoint_id(row.id) do append(&out, row)
	}
	return out
}

// This root's rows.
@(private = "file")
rows :: proc(policy: Policy) -> []Row {
	out := make([dynamic]Row, context.temp_allocator)
	for row in all_rows(policy.checkpoints) do if row.root == policy.root {
		append(&out, row)
	}
	return out[:]
}

// One snapshot's files by path.
@(private = "file")
read_tree :: proc(policy: Policy, id: string) -> (map[string]File_Entry, os.Error) {
	data, err := os.read_entire_file(tree_path(policy, id), context.temp_allocator)
	if err != nil do return nil, err
	tree := make(map[string]File_Entry, context.temp_allocator)
	for record in strings.split(string(data), "\x00", context.temp_allocator) {
		parts := strings.split_n(record, " ", 3, context.temp_allocator)
		if len(parts) != 3 do continue
		mode, _ := strconv.parse_u64(parts[1], 8)
		tree[parts[2]] = {parts[0], u32(mode) & 0o777}
	}
	return tree, nil
}

@(private = "file")
LOCK_SH :: 1
@(private = "file")
LOCK_EX :: 2

// The store's lock, held until the descriptor is closed, or -1.
@(private = "file")
lock_store :: proc(store: string, exclusive: bool) -> linux.Fd {
	path := strings.clone_to_cstring(strings.concatenate({store, "/lock"}, context.temp_allocator), context.temp_allocator)
	fd, err := linux.open(path, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if err != .NONE do return -1
	for {
		ret := linux.syscall(linux.SYS_flock, fd, LOCK_EX if exclusive else LOCK_SH)
		if ret == 0 do return fd
		if linux.Errno(-ret) != .EINTR do break
	}
	linux.close(fd)
	return -1
}

// Replaces the log with rows less the oldest the quota drops, then deletes every tree
// and object (and leftover temporary file) that no kept row names. Under the lock.
@(private = "file")
commit_log :: proc(policy: Policy, rows: []Row) -> bool {
	store := policy.checkpoints
	sizes := make(map[string]i64, context.temp_allocator)
	if infos, err := os.read_all_directory_by_path(strings.concatenate({store, "/objects"}, context.temp_allocator), context.temp_allocator); err == nil {
		for info in infos do sizes[info.name] = info.size
	}
	trees := make([]map[string]File_Entry, len(rows), context.temp_allocator)
	tree_bytes := make([]i64, len(rows), context.temp_allocator)
	uses := make(map[string]int, context.temp_allocator)
	total: i64
	readable := true // false: some tree's objects are unknown, so none are collected
	for row, i in rows {
		tree, err := read_tree(policy, row.id)
		if err != nil && err != .Not_Exist do readable = false
		trees[i] = tree
		if info, info_err := os.lstat(tree_path(policy, row.id), context.temp_allocator); info_err == nil do tree_bytes[i] = info.size
		total += tree_bytes[i]
		for _, entry in tree {
			if uses[entry.hash] == 0 do total += sizes[entry.hash]
			uses[entry.hash] += 1
		}
	}
	first := 0
	for first < len(rows) - 1 && (len(rows) - first > policy.checkpoint_count || total > policy.checkpoint_bytes) {
		for _, entry in trees[first] {
			uses[entry.hash] -= 1
			if uses[entry.hash] == 0 do total -= sizes[entry.hash]
		}
		total -= tree_bytes[first]
		first += 1
	}
	log := strings.builder_make(context.temp_allocator)
	for row in rows[first:] {
		strings.write_string(&log, reply_json(row))
		strings.write_byte(&log, '\n')
	}
	if !write_atomic(strings.concatenate({store, "/checkpoints.jsonl"}, context.temp_allocator), strings.to_string(log)) do return false
	kept := make(map[string]bool, context.temp_allocator)
	for row in rows[first:] do kept[row.id] = true
	for dir in ([]string{"", "/trees", "/objects"}) {
		if dir == "/objects" && !readable do break
		infos, err := os.read_all_directory_by_path(strings.concatenate({store, dir}, context.temp_allocator), context.temp_allocator)
		if err != nil do continue
		for info in infos {
			switch {
			case dir == "": if !strings.has_prefix(info.name, WRITE_TEMP_PREFIX) && !strings.has_prefix(info.name, LEGACY_WRITE_TEMP_PREFIX) do continue
			case dir == "/trees": if info.name in kept do continue
			case: if uses[info.name] > 0 do continue
			}
			os.remove(strings.concatenate({store, dir, "/", info.name}, context.temp_allocator))
		}
	}
	return true
}

@(private = "file")
shown :: proc(row: Row) -> Shown {
	t := time.unix(row.created_at_ms / 1000, (row.created_at_ms % 1000) * 1_000_000)
	iso, _ := time.time_to_rfc3339(t, 0, false, context.temp_allocator)
	millis := strconv.write_int(make([]u8, 8, context.temp_allocator), 1000 + row.created_at_ms % 1000, 10)
	// RFC 3339 with milliseconds, as Rust's format_iso (2026-12-17T16:30:11.123Z).
	return {row.id, row.label, strings.concatenate({strings.trim_suffix(iso, "Z"), ".", millis[1:], "Z"}, context.temp_allocator)}
}

@(private = "file")
reply_json :: proc(value: any) -> string {
	data, _ := json.marshal(value, allocator = context.temp_allocator)
	return string(data)
}

@(private = "file")
tree_path :: proc(policy: Policy, id: string) -> string {
	return strings.concatenate({policy.checkpoints, "/trees/", id}, context.temp_allocator)
}

checkpoint_create :: proc(policy: Policy, label_text: string, deadline: time.Time) -> (bool, string) {
	if policy.checkpoints == "" do return false, policy.no_checkpoints
	label := strings.trim_space(label_text)
	if len(label) > MAX_CHECKPOINT_LABEL do return false, "checkpoint label is too long"
	lock := lock_store(policy.checkpoints, true)
	if lock < 0 do return false, "cannot lock the checkpoint store"
	defer linux.close(lock)
	if label == "" do label = strings.concatenate({"checkpoint ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(rows(policy)) + 1), 10)}, context.temp_allocator)
	files, _, failed := capture(policy, policy.checkpoints, deadline)
	if failed != "" do return false, failed
	// Objects are durable before the tree that names them, and the tree before its row.
	if !sync_dir(strings.concatenate({policy.checkpoints, "/objects"}, context.temp_allocator)) do return false, "cannot write the checkpoint store"
	paths := make([dynamic]string, context.temp_allocator)
	for path in files do append(&paths, path)
	slice.sort(paths[:])
	tree := strings.builder_make(context.temp_allocator)
	for path in paths {
		entry := files[path]
		strings.write_string(&tree, entry.hash)
		strings.write_byte(&tree, ' ')
		strings.write_u64(&tree, u64(entry.mode), 8)
		strings.write_byte(&tree, ' ')
		strings.write_string(&tree, path)
		strings.write_byte(&tree, 0)
	}
	id_bytes: [6]u8
	crypto.rand_bytes(id_bytes[:])
	row := Row{string(hex.encode(id_bytes[:], context.temp_allocator)), label, policy.root, time.time_to_unix_nano(time.now()) / 1_000_000}
	log := all_rows(policy.checkpoints)
	append(&log, row)
	if !write_atomic(tree_path(policy, row.id), strings.to_string(tree)) || !commit_log(policy, log[:]) {
		return false, "cannot write the checkpoint store"
	}
	return true, reply_json(shown(row))
}

checkpoint_list :: proc(policy: Policy) -> (bool, string) {
	if policy.checkpoints == "" do return false, policy.no_checkpoints
	listed := make([dynamic]Shown, context.temp_allocator)
	for row in rows(policy) do append(&listed, shown(row))
	return true, reply_json(listed[:])
}

@(private = "file")
Change :: struct {
	path:   string,
	target: Maybe(File_Entry), // nil: the path is removed
}

// Puts one path back: its stored content and mode, or its removal (with the
// directories the removal emptied), always beneath the root descriptor.
@(private = "file")
restore_path :: proc(policy: Policy, change: Change) -> string {
	if entry, write := change.target.?; write {
		data, err := os.read_entire_file(strings.concatenate({policy.checkpoints, "/objects/", entry.hash}, context.temp_allocator), runtime.heap_allocator())
		if err != nil do return "a checkpoint object is missing"
		defer delete(data, runtime.heap_allocator())
		fd, open_err := beneath(policy, change.path, {.WRONLY, .CREAT, .NONBLOCK}, u64(entry.mode))
		if open_err == "no such file or directory" {
			if made := make_parents(policy, change.path); made != "" do return made
			fd, open_err = beneath(policy, change.path, {.WRONLY, .CREAT, .NONBLOCK}, u64(entry.mode))
		}
		if open_err != "" do return open_err
		defer linux.close(fd)
		st, ok := file_stat(fd)
		if !ok || !linux.S_ISREG(st.mode) do return "not a regular file"
		if !replace_content(fd, string(data)) || linux.fchmod(fd, transmute(linux.Mode)entry.mode) != .NONE do return "cannot write file"
		return ""
	}
	path := change.path
	for {
		dir, name := filepath.split(path)
		dir = strings.trim_suffix(dir, "/")
		parent, err := beneath(policy, dir if dir != "" else ".", {.PATH, .DIRECTORY})
		if err != "" do return err
		removed := linux.unlinkat(parent, strings.clone_to_cstring(name, context.temp_allocator), {} if path == change.path else {.REMOVEDIR})
		linux.close(parent)
		if path == change.path && removed != .NONE && removed != .ENOENT do return "cannot remove file"
		// Drop the directories the removal emptied; a non-empty one ends the walk.
		if path != change.path && removed != .NONE || dir == "" do return ""
		path = dir
	}
}

checkpoint_restore :: proc(policy: Policy, id: string, deadline: ^time.Time, asking: ^Asking) -> (bool, string) {
	if policy.checkpoints == "" do return false, policy.no_checkpoints
	if !policy.restore_checkpoints do return false, RESTORE_DISABLED
	row: Row
	found := false
	for r in rows(policy) do if r.id == id {
		row, found = r, true
	}
	unknown := strings.concatenate({"this session has no checkpoint \"", id, "\""}, context.temp_allocator)
	if !found || !checkpoint_id(id) do return false, unknown
	target, err := read_tree(policy, id)
	if err != nil do return false, unknown
	current, skipped, failed := capture(policy, "", deadline^)
	if failed != "" do return false, failed
	changes := make([dynamic]Change, context.temp_allocator)
	for path, entry in target {
		now, present := current[path]
		if !present && under_ignored(skipped, path) {
			// Ignored now, but the checkpoint holds it: an ignore rule never hides a path
			// from its restore, so it is compared as it is.
			if interrupted() do return false, "cancelled"
			if time.diff(time.now(), deadline^) <= 0 do return false, TOO_LARGE
			now, present = entry_at(policy, path)
		}
		if !present || now != entry do append(&changes, Change{path, entry})
	}
	for path in current do if path not_in target {
		append(&changes, Change{path, nil})
	}
	slice.sort_by(changes[:], proc(a, b: Change) -> bool { return a.path < b.path })
	// A store written before captures skipped the guarded files may hold a copy of one:
	// its content is never written back (the one-time cleanup is in LEDGER.md).
	guarded := guarded_digests()
	for change in changes do if entry, write := change.target.?; write && slice.contains(guarded, entry.hash) {
		return false, strings.concatenate({"cannot restore ", change.path, ": ", GUARDED_COPY}, context.temp_allocator)
	}
	// What is ignored now and absent from the checkpoint stays, as git would leave it; what of
	// it changed since the checkpoint was taken is named to the human, never passed over.
	left := make([dynamic]string, context.temp_allocator)
	for path, changed_ms in skipped do if path not_in target && changed_ms >= row.created_at_ms {
		append(&left, path)
	}
	slice.sort(left[:])
	Reply :: struct {
		status:   string `json:"status"`,
		restored: int `json:"restored"`,
		left:     Maybe(int) `json:"left,omitempty"`, // ignored paths left in place, when any
	}
	if len(changes) == 0 && len(left) == 0 do return true, reply_json(Reply{"restored", 0, nil})
	question := strings.builder_make(context.temp_allocator)
	strings.write_string(&question, "The agent wants to restore workspace checkpoint \"")
	strings.write_string(&question, one_line(row.label))
	strings.write_string(&question, "\", which rewrites or removes ")
	strings.write_int(&question, len(changes))
	strings.write_string(&question, " path(s):")
	for change in changes[:min(len(changes), QUESTION_PATHS)] {
		strings.write_string(&question, "\n  ")
		strings.write_string(&question, one_line(change.path))
	}
	if len(changes) > QUESTION_PATHS {
		strings.write_string(&question, "\n  ... and ")
		strings.write_int(&question, len(changes) - QUESTION_PATHS)
		strings.write_string(&question, " more")
	}
	if len(left) > 0 {
		strings.write_string(&question, "\nand leaves in place ")
		strings.write_int(&question, len(left))
		strings.write_string(&question, " path(s) ignored now that changed since the checkpoint:")
		for path in left[:min(len(left), QUESTION_PATHS)] {
			strings.write_string(&question, "\n  ")
			strings.write_string(&question, one_line(path))
		}
		if len(left) > QUESTION_PATHS {
			strings.write_string(&question, "\n  ... and ")
			strings.write_int(&question, len(left) - QUESTION_PATHS)
			strings.write_string(&question, " more")
		}
	}
	answer: Answer
	if questions_to_host {
		// Asked through the host (a daemon client); performed again with the answer, which
		// applies only to the change set the human was shown.
		lines := make([dynamic]string, context.temp_allocator)
		append(&lines, ..change_lines(changes[:]))
		for path in left do append(&lines, strings.concatenate({path, "\x00left"}, context.temp_allocator))
		digest := hash.hash_string(.SHA256, strings.join(lines[:], "\n", context.temp_allocator), context.temp_allocator)
		shown := string(hex.encode(digest, context.temp_allocator))
		given, answered := asking.answer.?
		if !answered {
			asking.kind, asking.question, asking.digest = "confirm", strings.to_string(question), shown
			return true, ""
		}
		if asking.digest != shown do return false, "the workspace changed while the user was asked; nothing was restored"
		answer = host_answer(given)
	} else {
		// The human's time to answer does not count against the cell.
		asked := time.now()
		answer = ask_human(strings.to_string(question))
		deadline^ = time.time_add(deadline^, time.diff(asked, time.now()))
	}
	switch answer {
	case .No_User: return true, reply_json(Reply{"no_user", 0, nil})
	case .No: return true, reply_json(Reply{"declined", 0, nil})
	case .Yes:
	}
	// A concurrent create may prune and collect, but not while this restore reads.
	lock := lock_store(policy.checkpoints, false)
	if lock < 0 do return false, "cannot lock the checkpoint store"
	defer linux.close(lock)
	// Validate every object needed for this restore before touching the workspace.
	for change in changes {
		if entry, write := change.target.?; write {
			if len(entry.hash) != 64 do return false, "invalid checkpoint object digest"
			for ch in entry.hash do if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') do return false, "invalid checkpoint object digest"
			object_data, object_err := os.read_entire_file(strings.concatenate({policy.checkpoints, "/objects/", entry.hash}, context.temp_allocator), runtime.heap_allocator())
			if object_err != nil do return false, "a checkpoint object is missing"
			digest := string(hex.encode(hash.hash_bytes(.SHA256, object_data, context.temp_allocator), context.temp_allocator))
			delete(object_data, runtime.heap_allocator())
			if digest != entry.hash do return false, "a checkpoint object is corrupted"
		}
	}
	// Remove obsolete regular files before writing targets: a file may have
	// become a directory (or vice versa) since the snapshot.
	for phase in 0..<2 {
		for change in changes {
			_, write := change.target.?
			if write != (phase == 1) do continue
			if failure := restore_path(policy, change); failure != "" {
				return false, strings.concatenate({"cannot restore ", change.path, ": ", failure}, context.temp_allocator)
			}
		}
	}
	return true, reply_json(Reply{"restored", len(changes), len(left) if len(left) > 0 else nil})
}

// The entry of a regular file at path beneath the root, read now (not following a final
// symlink), or false.
@(private = "file")
entry_at :: proc(policy: Policy, path: string) -> (File_Entry, bool) {
	fd, err := beneath(policy, path, {.NOFOLLOW, .NONBLOCK})
	if err != "" do return {}, false
	defer linux.close(fd)
	st, ok := file_stat(fd)
	if !ok || !linux.S_ISREG(st.mode) do return {}, false
	data, read_err := read_heap(fd)
	if read_err != "" do return {}, false
	defer delete(data, runtime.heap_allocator())
	digest := string(hex.encode(hash.hash_bytes(.SHA256, data, context.temp_allocator), context.temp_allocator))
	return {digest, transmute(u32)st.mode & 0o777}, true
}

@(private = "file")
read_heap :: proc(fd: linux.Fd) -> ([]u8, string) {
	context.allocator = runtime.heap_allocator()
	return read_regular(fd, MAX_READ_FILE)
}

// One line per change (path, then the target's digest and mode, or "-" for a removal).
@(private = "file")
change_lines :: proc(changes: []Change) -> []string {
	lines := make([]string, len(changes), context.temp_allocator)
	for change, i in changes {
		entry, write := change.target.?
		lines[i] = strings.concatenate({change.path, "\x00", entry.hash if write else "-", "\x00", strconv.write_uint(make([]u8, 24, context.temp_allocator), u64(entry.mode), 8)}, context.temp_allocator)
	}
	return lines
}

// Checkpoint ids are what checkpoint-create made: lowercase hex.
@(private = "file")
checkpoint_id :: proc(id: string) -> bool {
	if len(id) != 12 do return false
	for ch in id do if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') do return false
	return true
}
