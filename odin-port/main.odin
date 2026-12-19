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
import "core:slice"
import "core:strings"
import curl "vendor:curl"

main :: proc() {
	// The browser's jail (browser.odin) keeps the descriptors it was given.
	if len(os.args) > 1 && os.args[1] == "--browser-jail" do os.exit(browser_jail_main(os.args[2:]))
	// A contained child's reaper (process.odin) keeps the descriptors it was given.
	if len(os.args) > 1 && os.args[1] == "--reap" do os.exit(reap_main(os.args[2:]))
	// Workers keep only stdin, stdout, stderr and their image (descriptor 3, if given).
	if len(os.args) > 1 && os.args[1] == "--session" do os.exit(session_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--image" do os.exit(image_main(os.args[2:]))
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
	if !file_mode && slice.contains(SESSION_COMMANDS, os.args[1]) do worker_image("session", session_files(root))
	load_approval_settings()
	// Every command whose turns run cells serves them through the daemon (serve's socket, or
	// in process for run, chat and tui), whose client answers questions.
	questions_to_host = !file_mode && slice.contains(SESSION_COMMANDS, os.args[1])
	// run, chat and tui: the client is this process, answering on its own stdin.
	answers_on_stdin = questions_to_host && os.args[1] != "serve"
	load_web_settings()
	load_settings()
	if !load_credential_bindings() {
		fmt.eprintln("invalid PRIME_CREDENTIAL_BINDINGS")
		os.exit(2)
	}
	// A daemon client makes no HTTP requests: it skips libcurl and its TLS libraries.
	client := !file_mode && is_client_command(os.args[1])
	if !client && curl.global_init(curl.GLOBAL_DEFAULT) != .E_OK {
		fmt.eprintln("libcurl initialization failed")
		os.exit(1)
	}
	libc.signal(libc.SIGINT, interrupt)
	libc.signal(libc.SIGTERM, terminate)
	libc.signal(1 /* SIGHUP */, terminate)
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
	guard_protected_files(env)
	janet_def(env, "prime/root", jstring(root), "Directory holding agent/.")
	files := janet_array(0)
	for f in session_files(root) do janet_array_push(files, jstring(f))
	janet_def(env, "prime/session-files", janet_wrap_array(files), "The files a session worker loads (main.odin session_files).")

	status := run_files(env) if file_mode else run_cli(env, root)
	settle_all_logs()
	libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
	terminal_restore()
	janet_deinit()
	if !client do curl.global_cleanup()
	os.exit(status)
}

run_files :: proc(env: ^Janet_Table) -> int {
	for path in os.args[1:] do if !evaluate_file(env, path) do return 1
	janet_loop()
	return 0
}

// Commands that only relay one request to a running daemon: they load just the client
// (agent/client.janet), not the agent.
CLIENT_COMMANDS :: [?]string{"ask", "sessions"}
CLIENT_FILES :: [?]string{"agent/json.janet", "agent/client.janet"}

// Commands whose turns run cells in a session worker: its image (image.odin) is built
// while the host loads the agent.
SESSION_COMMANDS := []string{"run", "chat", "serve", "tui"}

// The trusted modules under root in load order (agent/MODULES, the one declaration of it),
// or false when it cannot be read.
agent_files :: proc(root: string) -> ([]string, bool) {
	modules, err := os.read_entire_file(strings.concatenate({root, "/agent/MODULES"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return nil, false
	files := make([dynamic]string)
	for line in strings.split_lines(strings.trim_space(string(modules)), context.temp_allocator) {
		append(&files, strings.concatenate({root, "/", line}))
	}
	return files[:], true
}

// What a session worker loads: the trusted modules and the cells' API. Defined once here
// (Janet reads it as prime/session-files, agent/isolation.janet), so the image prebuilt for
// SESSION_COMMANDS is the one their sessions ask for.
session_files :: proc(root: string) -> []string {
	modules, _ := agent_files(root)
	files := make([dynamic]string)
	append(&files, ..modules)
	append(&files, strings.concatenate({root, "/agent/cell-api.janet"}))
	return files[:]
}

is_client_command :: proc(command: string) -> bool {
	for c in CLIENT_COMMANDS do if c == command do return true
	return false
}

run_cli :: proc(env: ^Janet_Table, root: string) -> int {
	client := is_client_command(os.args[1])
	entry: cstring = "(def prime/status @[1]) (ev/call (fn [] (put prime/status 0 (cli-main prime/args))))"
	if client {
		for file in CLIENT_FILES do if !evaluate_file(env, strings.concatenate({root, "/", file})) do return 1
		entry = "(def prime/status @[1]) (ev/call (fn [] (put prime/status 0 (client-main prime/args))))"
	} else {
		modules, modules_ok := agent_files(root)
		if !modules_ok {
			fmt.eprintln("cannot read agent/MODULES under", root, "(set PRIME_ROOT)")
			return 2
		}
		for file in modules do if !evaluate_file(env, file) do return 1
		if !evaluate_file(env, strings.concatenate({root, "/agent/cli.janet"})) do return 1
	}
	args := janet_array(i32(len(os.args) - 1))
	for arg in os.args[1:] do janet_array_push(args, jstring(arg))
	janet_def(env, "prime/args", janet_wrap_array(args), nil)
	// The entry runs on the event loop; its result is the exit status.
	if janet_dostring(env, entry, "main", nil) != 0 do return 1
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
	{"native/http-wait", native_http_wait, "(native/http-wait id)\n\nSuspends the fiber until the transfer's sockets have activity (at most a short slice)."},
	{"native/turn-start", native_turn_start, "(native/turn-start)\n\nStarts a turn: an interrupt aimed at earlier work no longer applies."},
	{"native/http-close", native_http_close, "(native/http-close id)\n\nAborts and releases a transfer."},
	{"native/settings", native_settings, "(native/settings)\n\nRust's global settings.json as read at startup: {:dir agent-dir :text json? :error s?} (settings.odin)."},
	{"native/mcp-servers", native_mcp_servers, "(native/mcp-servers)\n\nThe MCP servers bound at startup: {:servers json :credentials {server binding} :error s?}, settings.json's merged with mcp.json's."},
	{"native/models-config", native_models_config, "(native/models-config)\n\nRust's models.json as read at startup, without its secrets: {:path p :text json? :error s? :dropped [header] :credentials {provider {:credential c :error why?}}} (settings.odin)."},
	{"native/credential-scope", native_credential_scope, "(native/credential-scope name team)\n\nRust's Prime Inference cache scope for the Prime Inference credential (PRIME_API_KEY, or PRIME_INFERENCE_CREDENTIAL at startup) and a team (HMAC-SHA256, keyed by the secret), or nil when it is unset or name is another credential."},
	{"native/credential-bound?", native_credential_bound, "(native/credential-bound? name url)\n\nWhether native policy sends credential name to url."},
	{"native/oauth-redirect-uris", native_oauth_redirect_uris, "(native/oauth-redirect-uris &opt port)\n\nThe redirect URIs an MCP OAuth client registration offers."},
	{"native/oauth-begin", native_oauth_begin, "(native/oauth-begin request)\n\nStarts an MCP OAuth login (PKCE, state, loopback listener); returns its handle."},
	{"native/oauth-login-terminal", native_oauth_login_terminal, "(native/oauth-login-terminal handle)\n\nFinishes a login on the terminal: {:status :message}."},
	{"native/oauth-status", native_oauth_status, "(native/oauth-status credential)\n\n:none, :valid or :expiring."},
	{"native/oauth-refresh", native_oauth_refresh, "(native/oauth-refresh credential facts force)\n\nRefreshes a stored MCP login (facts: the current discovery); raises why not."},
	{"native/oauth-logout", native_oauth_logout, "(native/oauth-logout credential)\n\nForgets a stored MCP login."},
	{"native/session-open", native_session_open, "(native/session-open files limits)\n\nStarts a persistent sandboxed evaluation session."},
	{"native/session-eval", native_session_eval, "(native/session-eval id source seconds &opt untrusted)\n\nEvaluates one cell in a session; an untrusted one passes the trust gate."},
	{"native/session-answer", native_session_answer, "(native/session-answer id ok text)\n\nAnswers a hosted request of the running cell."},
	{"native/session-perform", native_session_perform, "(native/session-perform id seconds cleanup op & args)\n\nPerforms a request (bash, worktree-create/diff/remove) under a session's policy for its cell, which waits on a hosted operation."},
	{"native/session-cancel", native_session_cancel, "(native/session-cancel id on)\n\nWhile on, the session's cells stop as on Ctrl-C (one session's cancel)."},
	{"native/session-close", native_session_close, "(native/session-close id)\n\nEnds a session."},
	{"native/process-open", native_process_open, "(native/process-open argv env cwd)\n\nStarts a helper process (e.g. an MCP server) with piped stdin and stdout."},
	{"native/process-send", native_process_send, "(native/process-send id bytes)"},
	{"native/process-line", native_process_line, "(native/process-line id seconds)\n\nNext output line, or :timeout, :closed or :cancelled."},
	{"native/process-close", native_process_close, "(native/process-close id)\n\nKills the helper's process group."},
	{"native/sha256", native_sha256, "(native/sha256 bytes)"},
	{"native/write-atomic", native_write_atomic, "(native/write-atomic path bytes)\n\nDurably replaces path."},
	{"native/append", native_append, "(native/append path bytes)\n\nAppends to path (created 0600); fsynced in the background before the next append."},
	{"native/sqlite-read", native_sqlite_read, "(native/sqlite-read path sql & params)\n\nRows of one query on the SQLite database at path, opened read-only (sqlite.odin)."},
	{"native/sync", native_sync, "(native/sync path)\n\nWaits until everything appended to path is fsynced."},
	{"native/ask-parse", native_ask_parse, "(native/ask-parse question index line)\n\nOne typed line as the answer to a question of an ask: {:answer [..] :note s?} or {:error s}."},
	{"native/ask-check", native_ask_check, "(native/ask-check question reply)\n\nnil when a client's reply fits the ask's question, else why not."},
	{"native/confirm", native_confirm, "(native/confirm summary hash)\n\nAsks the human on the terminal; true, and hash approved in this process, only on yes."},
	{"native/cell-env", native_cell_env, "(native/cell-env macros extras)\n\nA fresh capability environment for an activated cell (cell_env.odin)."},
	{"native/cell-resume", native_cell_resume, "(native/cell-resume fiber value raise? seconds bytes &opt charged-since)\n\nResumes an activated cell's fiber for at most seconds of running and bytes of allocation (cell_env.odin): @[signal value spent at allocated]."},
	{"native/cell-inserted", native_cell_inserted, "(native/cell-inserted)\n\nThe core values an allowed macro may insert into an activated cell's code, each with what the cell calls instead (cell_env.odin)."},
	{"native/cell-value", native_cell_value, "(native/cell-value x)\n\nx, unless it (or an element of the array x) is a tuple or struct larger than an activated cell may build (cell_env.odin): then the running cell call is stopped."},
	{"native/cell-code", native_cell_code, "(native/cell-code thunk)\n\nthunk, a cell's compiled form, unless its code could build a tuple or struct unchecked (cell_env.odin)."},
	{"native/cell-retained", native_cell_retained, "(native/cell-retained roots thunks limit)\n\nThe bytes an activated cell holds between calls, from its roots and its compiled forms, counted until past limit (cell_env.odin)."},
	{"native/error-kind", native_error_kind, "(native/error-kind err)\n\nThe kind of a native error Janet branches on (errors.odin): :refused, :cancelled, :timeout, :browser, :url-refused, :credential-unbound, :credential-unset, :address-refused or :other."},
	{"native/approved?", native_approved, "(native/approved? hash)\n\nWhether a human approved hash in this process (native/confirm)."},
	{"native/terminal", native_terminal, "(native/terminal :raw|:signals|:line|:confirm|:restore)\n\nFull-screen raw mode (:signals lets Ctrl-C cancel); whether stdin and stdout are a terminal."},
	{"native/terminal-size", native_terminal_size, "(native/terminal-size)\n\n[columns rows], or nil without a terminal."},
	{"native/terminal-wait", native_terminal_wait, "(native/terminal-wait)\n\nWaits (without polling) until stdin has input, the window is resized or the terminal is restored."},
	{"native/terminal-read", native_terminal_read, "(native/terminal-read &opt seconds)\n\nBytes from stdin, nil at end of input, :resize, or :timeout after seconds."},
}

evaluate_file :: proc(env: ^Janet_Table, path: string) -> bool {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read:", path)
		return false
	}
	defer delete(bytes)
	return evaluate_source(env, bytes, path)
}

evaluate_source :: proc(env: ^Janet_Table, bytes: []u8, path: string) -> bool {
	source := strings.clone_to_cstring(string(bytes))
	defer delete(source)
	name := strings.clone_to_cstring(path)
	defer delete(name)
	// A null result pointer is supported by janet_dostring.
	return janet_dostring(env, source, name, nil) == 0
}
