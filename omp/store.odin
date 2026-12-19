package main

// Durable-storage and approval primitives for versioned behaviour (generations).
//   (native/digest algorithm bytes &opt seed) -> lowercase hex digest: :sha256, :sha1
//                                    (UUID v5, agent/protocols/openai-responses.janet), or
//                                    :xxh64 with a 64-bit seed given in hex (Claude Code's
//                                    billing attestation, agent/protocols/anthropic.janet)
//   (native/write-atomic path s)   -> true; temp file, fsync, rename, fsync directory
//   (native/append path bytes)     -> true; append-only write (created 0600), fsync in the
//                                    background (see Log_Sync)
//   (native/sync path)             -> true once everything appended to path is fsynced
//   (native/confirm summary hash)  -> approval token only if a human types "yes" on the
//                                    controlling terminal. Stdin and model output cannot
//                                    answer, and workers do not have this native.
//   (native/approved? hash token)  -> whether the token was minted for that hash
import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

native_digest :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 2, 3)
	algorithm, algorithm_ok := jbytes(argv[0])
	data, data_ok := jbytes(argv[1])
	if !algorithm_ok || !data_ok do janet_panic("native/digest: expected an algorithm and bytes")
	if algorithm != "sha256" && algorithm != "sha1" && algorithm != "xxh64" do janet_panic("native/digest: the algorithm is :sha256, :sha1 or :xxh64")
	seed: u64
	if argc > 2 {
		text, text_ok := jbytes(argv[2])
		value, value_ok := strconv.parse_u64_of_base(text, 16)
		if algorithm != "xxh64" || !text_ok || !value_ok || len(text) > 16 do janet_panic("native/digest: a seed is up to 16 hex digits, for :xxh64")
		seed = value
	}
	defer free_all(context.temp_allocator)
	digest: []u8
	switch algorithm {
	case "sha256": digest = hash.hash_string(.SHA256, data, context.temp_allocator)
	case "sha1": digest = hash.hash_string(.Insecure_SHA1, data, context.temp_allocator)
	case:
		value := u64(xxhash.XXH64(transmute([]u8)data, xxhash.XXH64_hash(seed)))
		digest = make([]u8, 8, context.temp_allocator)
		for i in 0 ..< 8 do digest[i] = u8(value >> uint(56 - 8 * i))
	}
	return jstring(string(hex.encode(digest, context.temp_allocator)))
}

// The name prefix of write_atomic's temporary files (checkpoints.odin sweeps stale ones,
// and the Prime-era LEGACY_WRITE_TEMP_PREFIX ones a crash of an older build left).
WRITE_TEMP_PREFIX :: ".omp-write-"
LEGACY_WRITE_TEMP_PREFIX :: ".prime-write-"

// Replaces path with data through a synced temporary file beside it; the rename is durable
// once the directory is synced (write_atomic does; checkpoints sync many at once).
replace_file :: proc(path, data: string) -> bool {
	temp, err := os.create_temp_file(filepath.dir(path), WRITE_TEMP_PREFIX + "*")
	if err != nil do return false
	temp_name := strings.clone(os.name(temp), context.temp_allocator)
	written, write_err := os.write_string(temp, data)
	synced := write_err == nil && written == len(data) && os.sync(temp) == nil
	os.close(temp)
	if !synced || os.rename(temp_name, path) != nil {
		os.remove(temp_name)
		return false
	}
	return true
}

write_atomic :: proc(path, data: string) -> bool {
	if !replace_file(path, data) do return false
	sync_dir(filepath.dir(path))
	return true
}

sync_dir :: proc(path: string) -> bool {
	fd, err := linux.open(strings.clone_to_cstring(path, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if err != .NONE do return false
	defer linux.close(fd)
	return linux.fsync(fd) == .NONE
}

native_write_atomic :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	failed: cstring
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 2)
		path, path_ok := jbytes(argv[0])
		data, data_ok := jbytes(argv[1])
		if !path_ok || !data_ok do failed = "native/write-atomic: expected (path bytes)"
		else if !write_atomic(path, data) do failed = "native/write-atomic: write failed"
	}
	if failed != nil do janet_panic(failed)
	return janet_wrap_boolean(1)
}

// Appends are written before native/append returns, so a record survives the process
// crashing at any later point. Its fsync (what survives an OS crash or power loss) runs on
// a thread and is complete before the next append to the same log starts, and before
// native/sync returns (agent/context.janet syncs at the end of every turn; the host syncs
// every log before it exits). So at most one record per log is ever unsynced: after an OS
// crash a log is a synced prefix plus at most its last record, lost or torn, which is the
// shape a crash in the middle of an append always had and replay already accepts. The
// only difference is that the effect of that last record (a cell started, a request
// sent) may have begun: as if the crash had come just before the record was appended.
// A failed fsync fails the next append or sync of that log.
@(private = "file")
Log_Sync :: struct {
	path:   string,
	file:   ^os.File,
	worker: ^thread.Thread,
	ok:     bool,
}

@(private = "file")
log_syncs: map[string]^Log_Sync

// Waits for the background fsync of path, if any; whether it succeeded.
@(private = "file")
settle_log :: proc(path: string) -> bool {
	p, pending := log_syncs[path]
	if !pending do return true
	delete_key(&log_syncs, path)
	thread.destroy(p.worker) // joins
	ok := p.ok
	delete(p.path)
	free(p)
	return ok
}

settle_all_logs :: proc() {
	for len(log_syncs) > 0 {
		for path in log_syncs {
			settle_log(path)
			break
		}
	}
}

append_durable :: proc(path, data: string) -> bool {
	if !settle_log(path) do return false
	f, err := os.open(path, {.Write, .Append, .Create}, {.Read_User, .Write_User})
	if err != nil do return false
	written, write_err := os.write_string(f, data)
	if write_err != nil || written != len(data) {
		os.close(f)
		return false
	}
	p := new(Log_Sync)
	p.path, p.file = strings.clone(path), f
	p.worker = thread.create_and_start_with_poly_data(p, proc(p: ^Log_Sync) {
		p.ok = os.sync(p.file) == nil
		os.close(p.file)
	})
	log_syncs[p.path] = p
	return true
}

native_append :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	failed: cstring
	{
		janet_fixarity(argc, 2)
		path, path_ok := jbytes(argv[0])
		data, data_ok := jbytes(argv[1])
		if !path_ok || !data_ok do failed = "native/append: expected (path bytes)"
		else if !append_durable(path, data) do failed = "native/append: write failed"
	}
	if failed != nil do janet_panic(failed)
	return janet_wrap_boolean(1)
}

native_sync :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	path, path_ok := jbytes(argv[0])
	if !path_ok do janet_panic("native/sync: expected a path")
	if !settle_log(path) do janet_panic("native/sync: an append was not made durable")
	return janet_wrap_boolean(1)
}

// Approval tokens: HMAC-SHA256 over the approved content hash, keyed by a native
// secret (OMP_APPROVAL_KEY_FILE, default ~/.config/omp/approval.key, created 0600).
// Only native/confirm mints a token, after the human answers. The key is read natively at
// startup, before any Janet runs, and kept only in this process's memory (the host is
// non-dumpable); afterwards no Janet path reaches the file: host Janet's file/open,
// os/open, slurp and spit refuse it (guard_key_files), and so do cells' file capabilities
// (key_file_fd: beneath and open_entry, capabilities.odin and tools.odin; so checkpoints
// never copy them), each by device and inode, so neither a symlink nor a
// hard link reaches it. What stays possible is documented in LEDGER.md: a process the user
// runs (a `:shell` cell's command, host Janet's os/spawn) can read it like any user file.
@(private = "file")
approval_key: [32]u8
@(private = "file")
approval_key_loaded: bool
@(private = "file")
Key_Identity :: struct {
	dev, ino: u64,
	known:    bool,
	path:     string, // a credential file's (guarded_digests reads it)
}
// Set once at startup, read-only afterwards (cell threads compare against it).
@(private = "file")
key_identity: Key_Identity
@(private = "file")
asking: sync.Mutex

load_approval_settings :: proc() {
	approval_key_loaded = load_approval_key()
}

@(private = "file")
load_approval_key :: proc() -> bool {
	file := os.get_env("OMP_APPROVAL_KEY_FILE", context.temp_allocator)
	if file == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return false
		dir := strings.concatenate({home, "/.config/omp"}, context.temp_allocator)
		os.make_directory_all(dir)
		file = strings.concatenate({dir, "/approval.key"}, context.temp_allocator)
	}
	name := strings.clone_to_cstring(file, context.temp_allocator)
	fd := posix.open(name, {.CLOEXEC})
	got := -1
	if fd >= 0 {
		got = int(posix.read(fd, &approval_key[0], len(approval_key)))
		extra: [1]u8
		if got == len(approval_key) && posix.read(fd, &extra[0], 1) != 0 do got = -1
	}
	if got != len(approval_key) {
		if fd >= 0 {
			posix.close(fd)
			return false // an existing key file of the wrong size is not replaced
		}
		crypto.rand_bytes(approval_key[:])
		fd = posix.open(name, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 do return false
		if !write_all(fd, approval_key[:]) || posix.fsync(fd) != .OK {
			posix.close(fd)
			return false
		}
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) == .OK do key_identity = {dev = u64(st.st_dev), ino = u64(st.st_ino), known = true}
	posix.close(fd)
	return key_identity.known
}

// OMP's credential store (agent.db and the WAL/journal beside it, omp_data.odin): its
// plaintext api_key rows are bound natively and never handed to Janet, so they are
// guarded exactly as the approval key is; so is a models.yml holding a literal apiKey
// (the fourth slot; Janet reads it redacted through native/read-models). Set at startup,
// read-only afterwards.
@(private = "file")
credential_identities: [4]Key_Identity

// Guards a file holding keys written literally (OMP's models.yml), by identity.
protect_credential_file :: proc(path: string) {
	st: posix.stat_t
	name := strings.clone_to_cstring(path, context.temp_allocator)
	if path != "" && posix.stat(name, &st) == .OK do credential_identities[3] = {u64(st.st_dev), u64(st.st_ino), true, strings.clone(path)}
}

// Guards the credential store at path (and its -wal/-journal when they exist), by identity.
protect_credential_store :: proc(path: string) {
	for suffix, i in ([?]string{"", "-wal", "-journal"}) {
		st: posix.stat_t
		file := strings.concatenate({path, suffix})
		if posix.stat(strings.clone_to_cstring(file, context.temp_allocator), &st) == .OK {
			credential_identities[i] = {u64(st.st_dev), u64(st.st_ino), true, file}
		} else do delete(file)
	}
}

@(private = "file")
guarded_identity :: proc "contextless" (st: posix.stat_t) -> bool {
	if key_identity.known && u64(st.st_dev) == key_identity.dev && u64(st.st_ino) == key_identity.ino do return true
	for id in credential_identities {
		if id.known && u64(st.st_dev) == id.dev && u64(st.st_ino) == id.ino do return true
	}
	return false
}

// The sha256 digests (lowercase hex, temporary) of the guarded files' current contents:
// the approval key (from memory) and each credential file still at its path. Checkpoint
// stores written before captures skipped guarded files may hold copies of them, and a
// restore refuses an object with one of these digests (checkpoints.odin). Only the host
// compares them; they are never handed to Janet.
guarded_digests :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	digest :: proc(data: []u8) -> string {
		return string(hex.encode(hash.hash_bytes(.SHA256, data, context.temp_allocator), context.temp_allocator))
	}
	if approval_key_loaded do append(&out, digest(approval_key[:]))
	for id in credential_identities {
		if !id.known do continue
		fd, err := linux.open(strings.clone_to_cstring(id.path, context.temp_allocator), {.CLOEXEC, .NONBLOCK})
		if err != .NONE do continue
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK && u64(st.st_dev) == id.dev && u64(st.st_ino) == id.ino {
			// A larger file was never captured whole (MAX_READ_FILE), so it has no copy.
			if data, read_err := read_regular(fd, MAX_READ_FILE, runtime.heap_allocator()); read_err == "" {
				append(&out, digest(data))
				delete(data, runtime.heap_allocator())
			}
		}
		linux.close(fd)
	}
	return out[:]
}

// Whether fd is the approval key file or OMP's credential store (any name or link to it).
key_file_fd :: proc "contextless" (fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && guarded_identity(st)
}

@(private = "file")
key_file_path :: proc(path: string) -> bool {
	st: posix.stat_t
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return posix.stat(name, &st) == .OK && guarded_identity(st)
}

@(private = "file")
original: struct {
	file_open, file_read, file_write, file_close, os_open, stream_close: Janet_CFunction,
}

@(private = "file")
KEY_REFUSED :: "the approval key file (and OMP's credential stores: agent.db, a models.yml with literal keys) is not readable from Janet"

// Whether an opened file or stream value is the key file.
@(private = "file")
opened_key :: proc(value: Janet) -> bool {
	if !jis(value, .Abstract) do return false
	if janet_checkfile(value) != 0 {
		flags: i32
		f := janet_unwrapfile(value, &flags)
		return f != nil && key_file_fd(posix.fileno(f))
	}
	// A core/stream (os/open) starts with its handle.
	return key_file_fd(posix.FD((^i32)(janet_unwrap_abstract(value))^))
}

// Opens through the original, refusing the key by path first and by descriptor after (a
// path swapped between the two is caught by the second check, and the file closed).
@(private = "file")
open_guarded :: proc(open, close: Janet_CFunction, argc: i32, argv: [^]Janet) -> Janet {
	refused := false
	{
		defer free_all(context.temp_allocator)
		if path, ok := jbytes(argv[0]); argc >= 1 && ok do refused = key_file_path(path)
	}
	if refused do janet_panic(KEY_REFUSED)
	value := open(argc, argv)
	if opened_key(value) {
		close(1, &value)
		janet_panic(KEY_REFUSED)
	}
	return value
}

@(private = "file")
guarded_file_open :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 1, 3)
	return open_guarded(original.file_open, original.file_close, argc, argv)
}

@(private = "file")
guarded_os_open :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 1, 3)
	return open_guarded(original.os_open, original.stream_close, argc, argv)
}

// (slurp path) and (spit path contents &opt mode) over the guarded open.
@(private = "file")
guarded_slurp :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	args := [2]Janet{argv[0], jkeyword("rb")}
	f := open_guarded(original.file_open, original.file_close, 2, &args[0])
	if !jis(f, .Abstract) do janet_panic("slurp: cannot open file")
	read := [2]Janet{f, jkeyword("all")}
	contents := original.file_read(2, &read[0])
	original.file_close(1, &f)
	return contents
}

@(private = "file")
guarded_spit :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 2, 3)
	args := [2]Janet{argv[0], argv[2] if argc == 3 else jkeyword("wb")}
	f := open_guarded(original.file_open, original.file_close, 2, &args[0])
	if !jis(f, .Abstract) do janet_panic("spit: cannot open file")
	write := [2]Janet{f, argv[1]}
	original.file_write(2, &write[0])
	original.file_close(1, &f)
	return janet_wrap_nil()
}

// The core functions guard_key_files replaces (a precompiled image names them,
// agent_image.odin).
GUARDED_CORE :: [?]cstring{"file/open", "os/open", "slurp", "spit"}

// Replaces host Janet's ways of opening a file by name with guarded ones; run before any
// module is loaded, so every module binds the guarded versions.
guard_key_files :: proc(env: ^Janet_Table) {
	core :: proc(env: ^Janet_Table, name: cstring) -> Janet_CFunction {
		value := jfield(janet_get(janet_wrap_table(env), jsymbol(name)), "value")
		assert(jis(value, .CFunction), string(name))
		return janet_unwrap_cfunction(value)
	}
	original = {core(env, "file/open"), core(env, "file/read"), core(env, "file/write"),
		core(env, "file/close"), core(env, "os/open"), core(env, "ev/close")}
	janet_def(env, "file/open", janet_wrap_cfunction(guarded_file_open), "(file/open path &opt mode buffer-size)\n\nfile/open, refusing the approval key file.")
	janet_def(env, "os/open", janet_wrap_cfunction(guarded_os_open), "(os/open path &opt flags mode)\n\nos/open, refusing the approval key file.")
	janet_def(env, "slurp", janet_wrap_cfunction(guarded_slurp), "(slurp path)\n\nReads a whole file (never the approval key file).")
	janet_def(env, "spit", janet_wrap_cfunction(guarded_spit), "(spit path contents &opt mode)\n\nWrites a file (never the approval key file).")
}

@(private = "file")
approval_token :: proc(content_hash: string) -> string {
	tag: [32]u8
	hmac.sum(.SHA256, tag[:], transmute([]u8)content_hash, approval_key[:])
	return string(hex.encode(tag[:], context.temp_allocator))
}

// Everything that could act on a terminal is shown escaped so the reviewer sees exactly
// what is approved: C0/C1 controls (except the summary's own newlines), DEL, bidi
// controls and invalid UTF-8.
printable :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(text); {
		r, n := utf8.decode_rune_in_string(text[i:])
		switch {
		case r == utf8.RUNE_ERROR && n <= 1: fmt.sbprintf(&b, "\\x%02x", text[i])
		case r == '\n': strings.write_byte(&b, '\n')
		case r < 0x20 || r == 0x7f: fmt.sbprintf(&b, "\\x%02x", r)
		case 0x80 <= r && r <= 0x9f, 0x202a <= r && r <= 0x202e, 0x2066 <= r && r <= 0x2069, r == 0x200e, r == 0x200f:
			fmt.sbprintf(&b, "\\u%04x", r)
		case: strings.write_string(&b, text[i:i + n])
		}
		i += n
	}
	return strings.to_string(b)
}

// One line of untrusted text inside a summary: its newlines are shown, not followed.
one_line :: proc(text: string) -> string {
	s, _ := strings.replace_all(text, "\n", "\\n", context.temp_allocator)
	s, _ = strings.replace_all(s, "\r", "\\r", context.temp_allocator)
	return s
}

Answer :: enum {
	No_User, No, Yes,
}

// Set at startup for `omp serve`: the human is a daemon client, not this process's
// terminal, so a cell's confirmation returns to host Janet (native/session-eval yields
// {:question text}) and only native/session-answer, a host native no worker has, carries
// the human's answer back. Host Janet takes that answer from the prompting client's
// connection. Evaluated code cannot change the mode.
questions_to_host: bool

// A confirmation a cell's request needs answered through the host (questions_to_host).
// The request is performed again with the answer, and decides natively (only "yes"
// approves); digest pins what the question showed.
Asking :: struct {
	answer:   Maybe(string), // in: the human's answer, on the second performance
	digest:   string,        // in: the digest asked about; out: the digest to ask about
	question: string,        // out: set when the human must be asked
}

// How a confirmation's host answer reads: only "yes" approves; "no_user" is nobody to ask;
// anything else (no, timed_out, cancelled) declines.
host_answer :: proc(text: string) -> Answer {
	switch text {
	case "yes": return .Yes
	case "no_user": return .No_User
	}
	return .No
}

// Shows prompt on the controlling terminal and reads one line typed after it (read_line,
// terminal.odin: at most limit bytes, within wait when positive). Keys typed ahead are
// discarded. One question at a time: cells run on their own threads.
terminal_line :: proc(prompt: string, limit: int, wait: time.Duration = 0) -> (string, Line_Status) {
	sync.mutex_lock(&asking)
	defer sync.mutex_unlock(&asking)
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return "", .No_Terminal
	defer os.close(tty)
	fmt.fprint(tty, prompt)
	text, status := read_line(posix.FD(os.fd(tty)), limit, wait, .Line, true)
	#partial switch status {
	case .Cancelled: fmt.fprintln(tty)
	case .Timed_Out: fmt.fprintln(tty, "\n[no answer in time]")
	}
	return text, status
}

// Asks the human on the controlling terminal; without one, nobody (or a test's answer:
// OMP_APPROVE_WITHOUT_TTY, main.odin).
ask_human :: proc(summary: string) -> Answer {
	answer, status := terminal_line(fmt.tprintf("\n%s\nType yes to approve: ", printable(summary)), 256)
	if status == .No_Terminal {
		switch test_switches.approve_without_tty {
		case "yes": return .Yes
		case "no": return .No
		}
		return .No_User
	}
	return .Yes if status == .Answered && answer == "yes" else .No
}

// (native/confirm summary content-hash) -> approval token, or nil when declined.
native_confirm :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	summary, summary_ok := jbytes(argv[0])
	content_hash, hash_ok := jbytes(argv[1])
	if !summary_ok || !hash_ok || !approval_key_loaded || ask_human(summary) != .Yes do return janet_wrap_nil()
	return jstring(approval_token(content_hash))
}

// (native/approved? content-hash token) -> whether token was minted for content-hash.
native_approved :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	content_hash, hash_ok := jbytes(argv[0])
	token, token_ok := jbytes(argv[1])
	valid := hash_ok && token_ok && approval_key_loaded && approval_token(content_hash) == token
	return janet_wrap_boolean(valid ? 1 : 0)
}
