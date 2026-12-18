package main

// Native host: owns process lifecycle, the Janet VM, transport and credential policy.
//   prime-odin file.janet...       evaluates the files in one environment (tests, scripts)
//   prime-odin <command> args...   loads the agent from the root and runs (cli-main args)
// The root holds agent/MODULES and agent/cli.janet: $PRIME_ROOT, else the executable's
// directory in command mode and the working directory in file mode. Janet sees it as
// prime/root.
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import curl "vendor:curl"

main :: proc() {
	// Workers keep only stdin, stdout and stderr of whatever the host held open.
	if len(os.args) > 1 && (os.args[1] == "--worker" || os.args[1] == "--session") {
		linux.close_range(3, max(linux.Fd), {})
	}
	if len(os.args) > 1 && os.args[1] == "--worker" do os.exit(worker_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--session" do os.exit(session_main(os.args[2:]))
	if len(os.args) < 2 {
		fmt.println("usage: prime-odin <command> [args...] | prime-odin <file.janet>...")
		return
	}
	file_mode := strings.has_suffix(os.args[1], ".janet")
	root := os.get_env("PRIME_ROOT", context.allocator)
	if root == "" {
		dir, dir_err := os.get_executable_directory(context.allocator)
		root = "." if file_mode || dir_err != nil else dir
	}
	load_approval_settings()
	questions_to_host = !file_mode && os.args[1] == "serve"
	questions_to_terminal = !file_mode && (os.args[1] == "run" || os.args[1] == "chat")
	load_web_settings()
	if !load_credential_bindings() {
		fmt.eprintln("invalid PRIME_CREDENTIAL_BINDINGS")
		os.exit(2)
	}
	if curl.global_init(curl.GLOBAL_DEFAULT) != .E_OK {
		fmt.eprintln("libcurl initialization failed")
		os.exit(1)
	}
	libc.signal(libc.SIGINT, interrupt)
	// A dead worker's pipe must fail the write, not kill the host.
	libc.signal(13 /* SIGPIPE */, transmute(proc "c" (i32))libc.SIG_IGN)
	// A native crash leaves the terminal as it found it (terminal.odin).
	install_crash_restore()

	if janet_init() != 0 {
		fmt.eprintln("Janet initialization failed")
		os.exit(1)
	}
	env := janet_core_env(nil)
	snapshot_cell_core(env)
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	guard_key_files(env)
	janet_def(env, "prime/root", jstring(root), "Directory holding agent/.")

	status := run_files(env) if file_mode else run_cli(env, root)
	libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
	terminal_restore()
	janet_deinit()
	curl.global_cleanup()
	os.exit(status)
}

run_files :: proc(env: ^Janet_Table) -> int {
	for path in os.args[1:] do if !evaluate_file(env, path) do return 1
	janet_loop()
	return 0
}

run_cli :: proc(env: ^Janet_Table, root: string) -> int {
	modules, modules_err := os.read_entire_file(strings.concatenate({root, "/agent/MODULES"}), context.allocator)
	if modules_err != nil {
		fmt.eprintln("cannot read agent/MODULES under", root, "(set PRIME_ROOT)")
		return 2
	}
	for line in strings.split_lines(strings.trim_space(string(modules)), context.allocator) {
		if !evaluate_file(env, strings.concatenate({root, "/", line})) do return 1
	}
	if !evaluate_file(env, strings.concatenate({root, "/agent/cli.janet"})) do return 1
	args := janet_array(i32(len(os.args) - 1))
	for arg in os.args[1:] do janet_array_push(args, jstring(arg))
	janet_def(env, "prime/args", janet_wrap_array(args), nil)
	// cli-main runs on the event loop; its result is the exit status.
	if janet_dostring(env, "(def prime/status @[1]) (ev/call (fn [] (put prime/status 0 (cli-main prime/args))))", "main", nil) != 0 do return 1
	janet_loop()
	status: Janet
	janet_dostring(env, "(get prime/status 0)", "main", &status)
	return int(janet_unwrap_number(status)) if janet_type(status) == .Number else 1
}

Native :: struct {
	name:     cstring,
	function: Janet_CFunction,
	doc:      cstring,
}

// The whole native ABI offered to Janet. Workers bind every name to a refusal.
NATIVES :: [?]Native {
	{"native/http-open", native_http_open, "(native/http-open request)\n\nStarts one HTTP transfer; secrets are injected natively."},
	{"native/http-read", native_http_read, "(native/http-read id)\n\nAdvances a transfer without blocking: {:status :data :done :error? :cancelled?}."},
	{"native/turn-start", native_turn_start, "(native/turn-start)\n\nStarts a turn: an interrupt aimed at earlier work no longer applies."},
	{"native/http-close", native_http_close, "(native/http-close id)\n\nAborts and releases a transfer."},
	{"native/credential-bound?", native_credential_bound, "(native/credential-bound? name url)\n\nWhether native policy sends credential name to url."},
	{"native/isolate", native_isolate, "(native/isolate files source limits)\n\nEvaluates untrusted source in a sandboxed worker process."},
	{"native/session-open", native_session_open, "(native/session-open files limits)\n\nStarts a persistent sandboxed evaluation session."},
	{"native/session-eval", native_session_eval, "(native/session-eval id source seconds &opt untrusted)\n\nEvaluates one cell in a session; an untrusted one passes the trust gate."},
	{"native/session-answer", native_session_answer, "(native/session-answer id ok text)\n\nAnswers a hosted request of the running cell."},
	{"native/session-cancel", native_session_cancel, "(native/session-cancel id on)\n\nWhile on, the session's cells stop as on Ctrl-C (one session's cancel)."},
	{"native/session-close", native_session_close, "(native/session-close id)\n\nEnds a session."},
	{"native/process-open", native_process_open, "(native/process-open argv env cwd)\n\nStarts a helper process (e.g. an MCP server) with piped stdin and stdout."},
	{"native/process-send", native_process_send, "(native/process-send id bytes)"},
	{"native/process-line", native_process_line, "(native/process-line id seconds)\n\nNext output line, or :timeout, :closed or :cancelled."},
	{"native/process-close", native_process_close, "(native/process-close id)\n\nKills the helper's process group."},
	{"native/sha256", native_sha256, "(native/sha256 bytes)"},
	{"native/write-atomic", native_write_atomic, "(native/write-atomic path bytes)\n\nDurably replaces path."},
	{"native/append", native_append, "(native/append path bytes)\n\nDurably appends to path (created 0600)."},
	{"native/confirm", native_confirm, "(native/confirm summary hash)\n\nAsks the human on the terminal; returns an approval token or nil."},
	{"native/cell-env", native_cell_env, "(native/cell-env macros extras)\n\nA fresh capability environment for an activated cell (cell_env.odin)."},
	{"native/approved?", native_approved, "(native/approved? hash token)\n\nWhether token approves hash."},
	{"native/terminal", native_terminal, "(native/terminal :raw|:signals|:restore)\n\nFull-screen raw mode (:signals lets Ctrl-C cancel); whether stdin and stdout are a terminal."},
	{"native/terminal-size", native_terminal_size, "(native/terminal-size)\n\n[columns rows], or nil without a terminal."},
	{"native/terminal-read", native_terminal_read, "(native/terminal-read &opt seconds)\n\nBytes from stdin, nil at end of input, :resize, or :timeout after seconds."},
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
