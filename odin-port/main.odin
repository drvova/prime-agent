package main

// Native host: owns process lifecycle, the Janet VM, transport and credential policy.
// Evaluates the given Janet files in one environment, then runs the event loop.
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import curl "vendor:curl"

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "--worker" do os.exit(worker_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--session" do os.exit(session_main(os.args[2:]))
	if len(os.args) < 2 {
		fmt.println("usage: prime-odin <Janet source> [more source files...]")
		return
	}
	load_approval_settings()
	if !load_credential_bindings() {
		fmt.eprintln("invalid PRIME_CREDENTIAL_BINDINGS")
		os.exit(2)
	}
	if curl.global_init(curl.GLOBAL_DEFAULT) != .E_OK {
		fmt.eprintln("libcurl initialization failed")
		os.exit(1)
	}
	defer curl.global_cleanup()
	libc.signal(libc.SIGINT, interrupt)
	// A dead worker's pipe must fail the write, not kill the host.
	libc.signal(13 /* SIGPIPE */, transmute(proc "c" (i32))libc.SIG_IGN)

	if janet_init() != 0 {
		fmt.eprintln("Janet initialization failed")
		os.exit(1)
	}
	defer janet_deinit()
	env := janet_core_env(nil)
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)

	for path in os.args[1:] {
		if !evaluate_file(env, path) {
			libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
			os.exit(1)
		}
	}
	janet_loop()
}

Native :: struct {
	name:     cstring,
	function: Janet_CFunction,
	doc:      cstring,
}

// The whole native ABI offered to Janet. Workers bind every name to a refusal.
NATIVES :: [?]Native {
	{"native/http", native_http, "(native/http request on-chunk)\n\nStreams one HTTP request; secrets are injected natively."},
	{"native/credential-bound?", native_credential_bound, "(native/credential-bound? name url)\n\nWhether native policy sends credential name to url."},
	{"native/isolate", native_isolate, "(native/isolate files source limits)\n\nEvaluates untrusted source in a sandboxed worker process."},
	{"native/session-open", native_session_open, "(native/session-open files limits)\n\nStarts a persistent sandboxed evaluation session."},
	{"native/session-eval", native_session_eval, "(native/session-eval id source seconds)\n\nEvaluates one cell in a session."},
	{"native/session-close", native_session_close, "(native/session-close id)\n\nEnds a session."},
	{"native/sha256", native_sha256, "(native/sha256 bytes)"},
	{"native/write-atomic", native_write_atomic, "(native/write-atomic path bytes)\n\nDurably replaces path."},
	{"native/append", native_append, "(native/append path bytes)\n\nDurably appends to path (created 0600)."},
	{"native/confirm", native_confirm, "(native/confirm summary hash)\n\nAsks the human on the terminal; returns an approval token or nil."},
	{"native/approved?", native_approved, "(native/approved? hash token)\n\nWhether token approves hash."},
}

evaluate_file :: proc(env: ^Janet_Table, path: string) -> bool {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read:", path)
		return false
	}
	defer delete(bytes)
	source := strings.clone_to_cstring(string(bytes))
	defer delete(source)
	name := strings.clone_to_cstring(path)
	defer delete(name)
	// A null result pointer is supported by janet_dostring.
	return janet_dostring(env, source, name, nil) == 0
}
