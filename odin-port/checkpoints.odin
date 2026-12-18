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
// root except in .git, read through the root descriptor without following symlinks
// (Rust uses a shadow git store, which also skips .gitignored paths). Restoring is off
// unless the session was opened with {:restore-checkpoints true} (Rust's
// replCanRestoreCheckpoints), and then happens only after a human answers yes on the
// terminal; restore writes and removes only beneath the root descriptor.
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
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

MAX_CHECKPOINT_FILES :: 20_000
MAX_CHECKPOINT_BYTES :: 256 * 1024 * 1024
MAX_CHECKPOINT_LABEL :: 500
// The most changed paths the restore question names.
QUESTION_PATHS :: 12

@(private = "file")
PRIVATE_DIR :: os.Permissions{.Read_User, .Write_User, .Execute_User}
@(private = "file")
TOO_LARGE :: "workspace is too large to checkpoint"
NO_CHECKPOINT_STORE :: "workspace checkpoints need a saved session; this one (unsaved or a subagent) keeps none"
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
	store:    string, // objects are stored here when set; otherwise files are only hashed
	deadline: time.Time,
	files:    map[string]File_Entry,
	bytes:    int,
	failed:   string,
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

@(private = "file")
store_object :: proc(store, digest: string, data: []u8) -> bool {
	path := strings.concatenate({store, "/objects/", digest}, context.temp_allocator)
	if os.exists(path) do return true
	temp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(temp, data) != nil do return false
	return os.rename(temp, path) == nil
}

@(private = "file")
capture_dir :: proc(c: ^Capture, dir: linux.Fd, prefix: string, depth: int) {
	if depth > MAX_WALK_DEPTH {
		c.failed = TOO_LARGE
		return
	}
	buffer: [32 * 1024]u8
	for c.failed == "" {
		n, err := linux.getdents(dir, buffer[:])
		if err != .NONE {
			c.failed = "cannot read a directory of the workspace"
			return
		}
		if n <= 0 do return
		offset := 0
		for entry in linux.dirent_iterate_buf(buffer[:n], &offset) {
			name := linux.dirent_name(entry)
			if name == "." || name == ".." || name == ".git" do continue
			switch {
			case sync.atomic_load(&cancel_requested): c.failed = "cancelled"
			case time.diff(time.now(), c.deadline) <= 0: c.failed = TOO_LARGE
			}
			if c.failed != "" do return
			shown := name if prefix == "" else strings.concatenate({prefix, "/", name}, context.temp_allocator)
			cname := strings.clone_to_cstring(name, context.temp_allocator)
			st: linux.Stat
			if linux.fstatat(dir, cname, &st, {.SYMLINK_NOFOLLOW}) != .NONE do continue
			if linux.S_ISDIR(st.mode) {
				child, open_err := linux.openat(dir, cname, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
				if open_err != .NONE do continue
				capture_dir(c, child, shown, depth + 1)
				linux.close(child)
			} else if linux.S_ISREG(st.mode) {
				if len(c.files) == MAX_CHECKPOINT_FILES || c.bytes + int(st.size) > MAX_CHECKPOINT_BYTES {
					c.failed = TOO_LARGE
					return
				}
				file, open_err := linux.openat(dir, cname, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
				if open_err != .NONE do continue // unreadable files are skipped, as git add --ignore-errors does
				data: []u8
				read_err: string
				{
					// File contents are released one by one; the rest of the request is temporary.
					context.allocator = runtime.heap_allocator()
					data, read_err = read_regular(file, MAX_READ_FILE)
				}
				linux.close(file)
				if read_err == "file is too large" do c.failed = TOO_LARGE
				if read_err != "" do continue
				digest := string(hex.encode(hash.hash_bytes(.SHA256, data, context.temp_allocator), context.temp_allocator))
				if c.store != "" && !store_object(c.store, digest, data) do c.failed = "cannot write the checkpoint store"
				delete(data, runtime.heap_allocator())
				c.files[shown] = {digest, transmute(u32)st.mode & 0o777}
				c.bytes += int(st.size)
			}
			if c.failed != "" do return
		}
	}
}

// Hashes (and with a store, stores) every regular file under the root.
@(private = "file")
capture :: proc(policy: Policy, store: string, deadline: time.Time) -> (map[string]File_Entry, string) {
	c := Capture{store = store, deadline = deadline, files = make(map[string]File_Entry, context.temp_allocator)}
	fd, err := beneath(policy, ".", {.DIRECTORY, .NONBLOCK})
	if err != "" do return nil, err
	capture_dir(&c, fd, "", 0)
	linux.close(fd)
	return c.files, c.failed
}

@(private = "file")
rows :: proc(policy: Policy) -> []Row {
	out := make([dynamic]Row, context.temp_allocator)
	data, err := os.read_entire_file(strings.concatenate({policy.checkpoints, "/checkpoints.jsonl"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return out[:]
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		row: Row
		// A torn last line is skipped, as are other roots' rows.
		if json.unmarshal_string(line, &row, allocator = context.temp_allocator) == nil && row.root == policy.root {
			append(&out, row)
		}
	}
	return out[:]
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
	if label == "" do label = strings.concatenate({"checkpoint ", strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(rows(policy)) + 1), 10)}, context.temp_allocator)
	files, failed := capture(policy, policy.checkpoints, deadline)
	if failed != "" do return false, failed
	// Objects land before the tree that names them, and the tree before its row.
	if fd, err := linux.open(strings.clone_to_cstring(policy.checkpoints, context.temp_allocator), {.DIRECTORY, .CLOEXEC}); err == .NONE {
		linux.syscall(linux.SYS_syncfs, fd)
		linux.close(fd)
	}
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
	if !write_atomic(tree_path(policy, row.id), strings.to_string(tree)) ||
	   !append_durable(strings.concatenate({policy.checkpoints, "/checkpoints.jsonl"}, context.temp_allocator), strings.concatenate({reply_json(row), "\n"}, context.temp_allocator)) {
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

checkpoint_restore :: proc(policy: Policy, id: string, deadline: ^time.Time) -> (bool, string) {
	if policy.checkpoints == "" do return false, policy.no_checkpoints
	if !policy.restore_checkpoints do return false, RESTORE_DISABLED
	row: Row
	found := false
	for r in rows(policy) do if r.id == id {
		row, found = r, true
	}
	unknown := strings.concatenate({"this session has no checkpoint \"", id, "\""}, context.temp_allocator)
	if !found || !checkpoint_id(id) do return false, unknown
	data, err := os.read_entire_file(tree_path(policy, id), context.temp_allocator)
	if err != nil do return false, unknown
	target := make(map[string]File_Entry, context.temp_allocator)
	for record in strings.split(string(data), "\x00", context.temp_allocator) {
		parts := strings.split_n(record, " ", 3, context.temp_allocator)
		if len(parts) != 3 do continue
		mode, _ := strconv.parse_u64(parts[1], 8)
		target[parts[2]] = {parts[0], u32(mode) & 0o777}
	}
	current, failed := capture(policy, "", deadline^)
	if failed != "" do return false, failed
	changes := make([dynamic]Change, context.temp_allocator)
	for path, entry in target {
		if now, present := current[path]; !present || now != entry do append(&changes, Change{path, entry})
	}
	for path in current do if path not_in target {
		append(&changes, Change{path, nil})
	}
	slice.sort_by(changes[:], proc(a, b: Change) -> bool { return a.path < b.path })
	Reply :: struct {
		status:   string `json:"status"`,
		restored: int `json:"restored"`,
	}
	if len(changes) == 0 do return true, reply_json(Reply{"restored", 0})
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
	// The human's time to answer does not count against the cell.
	asked := time.now()
	answer := ask_human(strings.to_string(question))
	deadline^ = time.time_add(deadline^, time.diff(asked, time.now()))
	switch answer {
	case .No_User: return true, reply_json(Reply{"no_user", 0})
	case .No: return true, reply_json(Reply{"declined", 0})
	case .Yes:
	}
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
	return true, reply_json(Reply{"restored", len(changes)})
}

// Checkpoint ids are what checkpoint-create made: lowercase hex.
@(private = "file")
checkpoint_id :: proc(id: string) -> bool {
	if len(id) != 12 do return false
	for ch in id do if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') do return false
	return true
}
