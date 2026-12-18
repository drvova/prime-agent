package main

// Durable-storage and approval primitives for versioned behaviour (generations).
//   (native/sha256 bytes)          -> lowercase hex digest
//   (native/write-atomic path s)   -> true; temp file, fsync, rename, fsync directory
//   (native/append path bytes)     -> true; append-only write then fsync (created 0600)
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

append_durable :: proc(path, data: string) -> bool {
	f, err := os.open(path, {.Write, .Append, .Create}, {.Read_User, .Write_User})
	if err != nil do return false
	defer os.close(f)
	written, write_err := os.write_string(f, data)
	return write_err == nil && written == len(data) && os.sync(f) == nil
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

// Approval tokens: HMAC-SHA256 over the approved content hash, keyed by a native
// secret (PRIME_APPROVAL_KEY_FILE, default ~/.config/prime/approval.key, created 0600).
// Only native/confirm mints a token, after the human answers; Janet can store and
// present a token but not produce one without reading the key file.
@(private = "file")
approval_key: [32]u8
@(private = "file")
approval_key_loaded: bool
// Test-only: PRIME_APPROVE_WITHOUT_TTY=yes|no answers confirmations when there is no
// terminal. Snapshotted at startup, so evaluated code cannot set it.
@(private = "file")
unattended_answer: string
@(private = "file")
asking: sync.Mutex

load_approval_settings :: proc() {
	unattended_answer = os.get_env("PRIME_APPROVE_WITHOUT_TTY", context.allocator)
	posix.unsetenv("PRIME_APPROVE_WITHOUT_TTY")
}

@(private = "file")
load_approval_key :: proc() -> bool {
	if approval_key_loaded do return true
	file := os.get_env("PRIME_APPROVAL_KEY_FILE", context.temp_allocator)
	if file == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return false
		dir := strings.concatenate({home, "/.config/prime"}, context.temp_allocator)
		os.make_directory_all(dir)
		file = strings.concatenate({dir, "/approval.key"}, context.temp_allocator)
	}
	if data, err := os.read_entire_file(file, context.temp_allocator); err == nil && len(data) == len(approval_key) {
		copy(approval_key[:], data)
	} else {
		crypto.rand_bytes(approval_key[:])
		f, create_err := os.open(file, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
		if create_err != nil do return false
		written, write_err := os.write(f, approval_key[:])
		os.close(f)
		if write_err != nil || written != len(approval_key) do return false
	}
	approval_key_loaded = true
	return true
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
@(private = "file")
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

// Asks the human on the controlling terminal; without one, the test-only answer or nobody.
ask_human :: proc(summary: string) -> Answer {
	// Cells run on their own threads: one question at a time.
	sync.mutex_lock(&asking)
	defer sync.mutex_unlock(&asking)
	tty, err := os.open("/dev/tty", {.Read, .Write})
	if err != nil {
		switch unattended_answer {
		case "yes": return .Yes
		case "no": return .No
		}
		return .No_User
	}
	defer os.close(tty)
	// The answer is a whole line typed after the question: keys typed ahead are discarded
	// and the terminal is in line mode (with echo) even if a full-screen client set it raw.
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
	fmt.fprintf(tty, "\n%s\nType yes to approve: ", printable(summary))
	answer: [256]u8
	n := 0
	for n < len(answer) {
		got, read_err := os.read(tty, answer[n:])
		if read_err != nil || got <= 0 do break
		n += got
		if strings.contains_rune(string(answer[:n]), '\n') do break
	}
	if cooked do posix.tcsetattr(fd, .TCSANOW, &saved)
	return .Yes if strings.trim_space(string(answer[:n])) == "yes" else .No
}

// (native/confirm summary content-hash) -> approval token, or nil when declined.
native_confirm :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	summary, summary_ok := jbytes(argv[0])
	content_hash, hash_ok := jbytes(argv[1])
	if !summary_ok || !hash_ok || !load_approval_key() || ask_human(summary) != .Yes do return janet_wrap_nil()
	return jstring(approval_token(content_hash))
}

// (native/approved? content-hash token) -> whether token was minted for content-hash.
native_approved :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	content_hash, hash_ok := jbytes(argv[0])
	token, token_ok := jbytes(argv[1])
	valid := hash_ok && token_ok && load_approval_key() && approval_token(content_hash) == token
	return janet_wrap_boolean(valid ? 1 : 0)
}
