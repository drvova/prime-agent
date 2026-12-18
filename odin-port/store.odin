package main

// Durable-storage and approval primitives for versioned behaviour (generations).
//   (native/sha256 bytes)          -> lowercase hex digest
//   (native/write-atomic path s)   -> true; temp file, fsync, rename, fsync directory
//   (native/append path bytes)     -> true; append-only write (created 0600), fsync in the
//                                    background (see Log_Sync)
//   (native/sync path)             -> true once everything appended to path is fsynced
//   (native/confirm summary hash)  -> approval token only if a human types "yes" on the
//                                    controlling terminal. Stdin and model output cannot
//                                    answer, and isolated workers do not have this native.
//   (native/approved? hash token)  -> whether the token was minted for that hash
import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

native_sha256 :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	data, ok := jbytes(argv[0])
	if !ok do janet_panic("native/sha256: expected bytes")
	digest := hash.hash_string(.SHA256, data, context.temp_allocator)
	return jstring(string(hex.encode(digest, context.temp_allocator)))
}

write_atomic :: proc(path, data: string) -> bool {
	dir := filepath.dir(path)
	temp, err := os.create_temp_file(dir, ".prime-write-*")
	if err != nil do return false
	temp_name := strings.clone(os.name(temp), context.temp_allocator)
	written, write_err := os.write_string(temp, data)
	synced := write_err == nil && written == len(data) && os.sync(temp) == nil
	os.close(temp)
	if !synced || os.rename(temp_name, path) != nil {
		os.remove(temp_name)
		return false
	}
	if d, dir_err := os.open(dir); dir_err == nil {
		os.sync(d)
		os.close(d)
	}
	return true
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
// native/sync returns (agent/context.janet syncs at the end of every turn). The host
// settles every log before a normal exit; an exit by SIGINT, SIGTERM or SIGHUP (transport.
// odin, terminal.odin) fsyncs the logs still pending from the handler (sync_pending_logs:
// fsync only, async-signal-safe), and a crash does not (the written record survives the
// process; only an OS crash right after could lose it). So at most one record per log is
// ever unsynced: after an OS crash a log is a synced prefix plus at most its last record,
// lost or torn, which is the shape a crash in the middle of an append always had and
// replay already accepts. The only difference is that the effect of that last record (a
// cell started, a request sent) may have begun: as if the crash had come just before it.
// When no thread can be started, or every pending slot is taken, the fsync runs inline.
// A failed write or fsync is sticky: every later append and sync of that log fails, so
// nothing is appended after a record that may be torn or lost.
@(private = "file")
Log_Sync :: struct {
	path:   string,
	file:   ^os.File,
	worker: ^thread.Thread,
	slot:   int, // index in pending_log_fds, or -1
	ok:     bool,
}

@(private = "file")
log_syncs: map[string]^Log_Sync
@(private = "file")
failed_logs: map[string]bool

// The descriptors (plus one; 0 is free) of appends whose fsync is still running, for a
// signal handler to fsync without touching the map or any lock.
@(private = "file")
pending_log_fds: [64]i32

// Async-signal-safe: fsyncs every log whose background fsync has not finished.
sync_pending_logs :: proc "contextless" () {
	for i in 0 ..< len(pending_log_fds) {
		if fd := sync.atomic_load(&pending_log_fds[i]); fd > 0 do posix.fsync(posix.FD(fd - 1))
	}
}

// Waits for the background fsync of path, if any; whether everything appended to path
// so far is durable.
@(private = "file")
settle_log :: proc(path: string) -> bool {
	if path in failed_logs do return false
	p, pending := log_syncs[path]
	if !pending do return true
	delete_key(&log_syncs, path)
	thread.destroy(p.worker) // joins
	ok := p.ok
	if !ok do failed_logs[strings.clone(path)] = true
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

@(private = "file")
log_fsync :: proc(p: ^Log_Sync) {
	p.ok = os.sync(p.file) == nil
	if p.slot >= 0 do sync.atomic_store(&pending_log_fds[p.slot], 0)
	os.close(p.file)
}

append_durable :: proc(path, data: string) -> bool {
	if !settle_log(path) do return false
	f, err := os.open(path, {.Write, .Append, .Create}, {.Read_User, .Write_User})
	if err != nil do return false
	written, write_err := os.write_string(f, data)
	if write_err != nil || written != len(data) {
		os.close(f)
		failed_logs[strings.clone(path)] = true
		return false
	}
	p := new(Log_Sync)
	p.path, p.file, p.slot = strings.clone(path), f, -1
	fd := i32(os.fd(f)) + 1
	for i in 0 ..< len(pending_log_fds) {
		if _, swapped := sync.atomic_compare_exchange_strong(&pending_log_fds[i], 0, fd); swapped {
			p.slot = i
			break
		}
	}
	if p.slot >= 0 do p.worker = thread.create_and_start_with_poly_data(p, log_fsync)
	if p.worker == nil {
		// No slot or no thread: the fsync runs here.
		log_fsync(p)
		ok := p.ok
		if !ok do failed_logs[strings.clone(path)] = true
		delete(p.path)
		free(p)
		return ok
	}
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
// secret (PRIME_APPROVAL_KEY_FILE, default ~/.config/prime/approval.key, created 0600).
// Only native/confirm mints a token, after the human answers. The key is read natively at
// startup, before any Janet runs, and kept only in this process's memory (the host is
// non-dumpable); afterwards no Janet path reaches the file: host Janet's file/open,
// os/open, slurp, spit, dofile and the module loaders refuse it (guard_key_files), and so
// do cells' file capabilities (key_file_fd, capabilities.odin) and checkpoint capture
// (checkpoints.odin), each by device and inode, so neither a symlink nor a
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
}
// Set once at startup, read-only afterwards (cell threads compare against it).
@(private = "file")
key_identity: Key_Identity
// The other file guarded the same way: the MCP login store (oauth.odin), set at startup.
@(private = "file")
login_store_identity: Key_Identity

// Guards one more native secret file like the approval key; startup only, before Janet runs.
protect_file :: proc(dev, ino: u64) {
	login_store_identity = {dev, ino, true}
}

@(private = "file")
protected :: proc "contextless" (st: posix.stat_t) -> bool {
	for id in ([2]Key_Identity{key_identity, login_store_identity}) {
		if id.known && u64(st.st_dev) == id.dev && u64(st.st_ino) == id.ino do return true
	}
	return false
}
// Test-only: PRIME_APPROVE_WITHOUT_TTY=yes|no answers confirmations when there is no
// terminal. Snapshotted at startup, so evaluated code cannot set it.
@(private = "file")
unattended_answer: string
@(private = "file")
asking: sync.Mutex

load_approval_settings :: proc() {
	unattended_answer = os.get_env("PRIME_APPROVE_WITHOUT_TTY", context.allocator)
	posix.unsetenv("PRIME_APPROVE_WITHOUT_TTY")
	approval_key_loaded = load_approval_key()
}

@(private = "file")
load_approval_key :: proc() -> bool {
	file := os.get_env("PRIME_APPROVAL_KEY_FILE", context.temp_allocator)
	if file == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return false
		dir := strings.concatenate({home, "/.config/prime"}, context.temp_allocator)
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
	if posix.fstat(fd, &st) == .OK do key_identity = {u64(st.st_dev), u64(st.st_ino), true}
	posix.close(fd)
	return key_identity.known
}

// Whether fd is the approval key file or the MCP login store (any name or link to it).
key_file_fd :: proc "contextless" (fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && protected(st)
}

@(private = "file")
key_file_path :: proc(path: string) -> bool {
	st: posix.stat_t
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return posix.stat(name, &st) == .OK && protected(st)
}

@(private = "file")
original: struct {
	file_open, file_read, file_write, file_close, os_open, stream_close: Janet_CFunction,
}

@(private = "file")
KEY_REFUSED :: "the approval key file (or the MCP login store) is not readable from Janet"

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
	// The boot image's own file readers hold the original file/open: dofile (and through it
	// require/import's :source loader), the :image loader's slurp, and bundle/* copying
	// files by name. Each is replaced by one that opens through the guarded file/open above
	// (so by descriptor, device and inode), or refuses.
	assert(janet_dostring(env, GUARDED_LOADERS, "guard", nil) == 0, "guarding module loaders failed")
}

@(private = "file")
GUARDED_LOADERS :: `
(def dofile
  "(dofile path & args)\n\ndofile, opening path through the guarded file/open (never the approval key file)."
  (let [unguarded dofile]
    (fn dofile [path & args]
      (if (bytes? path)
        (let [f (file/open path :rb)]
          (unless f (errorf "could not open file %s" path))
          (defer (file/close f) (unguarded f :source path ;args)))
        (unguarded path ;args)))))
(put module/loaders :source
     (fn guarded-source-loader [path args]
       (put module/loading path true)
       (defer (put module/loading path nil) (dofile path ;args))))
(put module/loaders :image (fn guarded-image-loader [path &] (load-image (slurp path))))
(each name (filter |(and (symbol? $) (string/has-prefix? "bundle/" $)) (keys (curenv)))
  (put (curenv) name @{:value (fn [&] (error "bundle/* is unavailable in prime (it could copy the approval key file)"))
                       :doc "Unavailable."}))
# The root environment and the image dictionaries still name the originals: rebind them
# to the guarded values, so no table reachable from host Janet hands out an unguarded one.
(each name (filter |(or (index-of $ '[file/open os/open slurp spit dofile])
                        (and (symbol? $) (string/has-prefix? "bundle/" $)))
                   (keys load-image-dict))
  (def guarded ((curenv) name))
  (def original (get load-image-dict name))
  (put make-image-dict original nil)
  (put make-image-dict (guarded :value) name)
  (put load-image-dict name (guarded :value))
  (unless (= root-env (curenv)) (put root-env name guarded)))
`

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

// Set at startup for `prime-odin serve`: the human is a daemon client, not this process's
// terminal, so a cell's question returns to host Janet (native/session-eval yields
// {:question text :kind k}) and only native/session-answer, a host native no worker has,
// carries the human's answer back. Host Janet takes that answer from the prompting client's
// connection. Evaluated code cannot change the mode.
questions_to_host: bool

// A question a cell's request needs answered through the host (questions_to_host). The
// request is performed again with the answer; digest pins what the question showed.
Asking :: struct {
	answer:   Maybe(string), // in: the human's answer, on the second performance
	digest:   string,        // in: the digest asked about; out: the digest to ask about
	kind:     string,        // out: "confirm" (native decides: only "yes" approves) or "ask"
	question: string,        // out: set when the human must be asked
	// For a question asked on the terminal (questions_to_terminal): the cell's questions so
	// far and the asking time it may still be credited (in), what this one used (out).
	asked:       int,
	credit_left: time.Duration,
	credited:    time.Duration,
	on_terminal: bool,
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

// How a question on the terminal ended.
Line_Status :: enum {
	No_Terminal, Answered, Timed_Out, Cancelled,
}

// Shows prompt on the controlling terminal and reads one line typed after it (at most
// limit bytes, within wait when positive). Keys typed ahead are discarded and the terminal
// is in line mode with echo even if a full-screen client set it raw; Ctrl-C (SIGINT)
// cancels. One question at a time: cells run on their own threads. When stop (atomic)
// turns true first, the question ends as answered with an empty line (an MCP login's
// browser redirect arrived, oauth.odin).
terminal_line :: proc(prompt: string, limit: int, wait: time.Duration = 0, stop: ^bool = nil) -> (string, Line_Status) {
	sync.mutex_lock(&asking)
	defer sync.mutex_unlock(&asking)
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil do return "", .No_Terminal
	defer os.close(tty)
	fd := posix.FD(os.fd(tty))
	saved: posix.termios
	cooked := posix.tcgetattr(fd, &saved) == .OK
	if cooked {
		line := saved
		line.c_iflag += {.ICRNL}
		line.c_oflag += {.OPOST}
		line.c_lflag += {.ICANON, .ECHO, .ISIG}
		posix.tcsetattr(fd, .TCSAFLUSH, &line)
	} else do posix.tcflush(fd, .TCIFLUSH)
	defer if cooked do posix.tcsetattr(fd, .TCSANOW, &saved)
	fmt.fprint(tty, prompt)
	answer := make([dynamic]u8, 0, 256, context.temp_allocator)
	chunk: [256]u8
	started := time.now()
	for len(answer) < limit {
		if interrupted() {
			fmt.fprintln(tty)
			return "", .Cancelled
		}
		if stop != nil && sync.atomic_load(stop) {
			fmt.fprintln(tty)
			return "", .Answered
		}
		if wait > 0 && time.since(started) >= wait {
			fmt.fprintln(tty, "\n[no answer in time]")
			return "", .Timed_Out
		}
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		got := posix.read(fd, &chunk[0], len(chunk))
		if got <= 0 do break
		append(&answer, ..chunk[:got])
		if strings.contains_rune(string(answer[:]), '\n') do break
	}
	text := string(answer[:min(len(answer), limit)])
	if newline := strings.index_byte(text, '\n'); newline >= 0 do text = text[:newline]
	return strings.trim_space(text), .Answered
}

// Asks the human on the controlling terminal; without one, the test-only answer or nobody.
ask_human :: proc(summary: string) -> Answer {
	answer, status := terminal_line(fmt.tprintf("\n%s\nType yes to approve: ", printable(summary)), 256)
	if status == .No_Terminal {
		switch unattended_answer {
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
