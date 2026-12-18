package main

// Native host: owns process lifecycle, the Janet VM, transport and credential policy.
//   omp file.janet...       evaluates the files in one environment (tests, scripts)
//   omp <command> args...   loads the agent from the root and runs (cli-main args)
// The root holds agent/MODULES and agent/cli.janet: $OMP_ROOT, else the executable's
// directory in command mode and the working directory in file mode. Janet sees it as
// omp/root. In command mode without OMP_ROOT, an executable built with the agent's image
// (agent_image.odin, omp/build.sh) loads that instead of the sources under the root.
import libc "core:c/libc"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Switches for the tests only (run-tests.sh sets them), compiled in only with
// -define:OMP_TEST_SWITCHES=true (OMP_TEST=1 omp/build.sh); plain and release builds
// leave them out. Read at startup and removed from the environment, so
// evaluated code cannot set them.
//   OMP_APPROVE_WITHOUT_TTY=yes|no     answers confirmations without a terminal (store.odin)
//   OMP_WEB_ALLOW_LOOPBACK=yes         web reads may reach 127.0.0.0/8 and ::1 (web.odin)
//   OMP_OAUTH_ENDPOINTS=id=origin;...  moves a provider's OAuth endpoints to another
//                                      origin, HTTPS or loopback (oauth.odin)
TEST_SWITCHES :: #config(OMP_TEST_SWITCHES, false)

test_switches: struct {
	approve_without_tty: string,
	web_allow_loopback:  bool,
	oauth_endpoints:     string,
}

@(private = "file")
load_test_switches :: proc() {
	when TEST_SWITCHES {
		take :: proc(name: string) -> string {
			value := os.get_env(name, context.allocator)
			scrub_env(name)
			return value
		}
		test_switches.approve_without_tty = take("OMP_APPROVE_WITHOUT_TTY")
		test_switches.web_allow_loopback = take("OMP_WEB_ALLOW_LOOPBACK") == "yes"
		test_switches.oauth_endpoints = take("OMP_OAUTH_ENDPOINTS")
	}
}

main :: proc() {
	// Workers keep only stdin, stdout, stderr and their image (descriptor 3, if given).
	if len(os.args) > 1 && os.args[1] == "--worker" do os.exit(worker_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--session" do os.exit(session_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--image" do os.exit(image_main(os.args[2:]))
	if len(os.args) > 1 && os.args[1] == "--build-image" do os.exit(build_image_main(os.args[2:]))
	// `omp` alone is OMP's interactive launch (agent/cli.janet).
	command := os.args[1] if len(os.args) > 1 else ""
	file_mode := strings.has_suffix(command, ".janet")
	root := os.get_env("OMP_ROOT", context.allocator)
	from_image := root == "" && !file_mode && has_embedded_image()
	if root == "" {
		dir, dir_err := os.get_executable_directory(context.allocator)
		root = "." if file_mode || dir_err != nil else dir
	}
	// Everything but the listed commands opens sessions: run and chat on the terminal, the
	// rest (serve, tui and OMP's launch, `omp [flags] [prompt]`) through the daemon.
	session := !file_mode && !slice.contains(NON_SESSION_COMMANDS, command) && !is_client_command(command)
	if session && !from_image do prebuild_session_image(root)
	load_test_switches()
	load_approval_settings()
	// The daemon's and the TUI's (in-process daemon) clients answer questions themselves.
	questions_to_terminal = session && (command == "run" || command == "chat")
	questions_to_host = session && !questions_to_terminal
	if !load_credential_bindings() {
		fmt.eprintln("invalid OMP_CREDENTIAL_BINDINGS")
		os.exit(2)
	}
	// libcurl is initialized by the first transfer (curl_init); a daemon client makes none.
	client := !file_mode && is_client_command(command)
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
	// OMP's stored keys are bound before any agent code runs (omp_data.odin).
	if !client do load_omp_credentials(root)
	snapshot_cell_core(env)
	for n in NATIVES do janet_def(env, n.name, janet_wrap_cfunction(n.function), n.doc)
	guard_key_files(env)
	janet_def(env, "omp/root", jstring(root), "Directory holding agent/.")

	status := run_files(env) if file_mode else run_cli(env, root, from_image)
	settle_all_logs()
	libc.fflush(libc.stdout) // os.exit does not flush C stdio, which Janet writes through
	terminal_restore()
	janet_deinit()
	curl_cleanup()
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

// Commands that run no session. Every other command's turns run cells in a session worker,
// whose image (image.odin) is built while the host loads the agent, for the files
// agent/isolation.janet gives session workers (any other list just misses).
NON_SESSION_COMMANDS := []string{"models", "import", "generations", "config", "sessions-list", "login", "logout", "--version", "-v", "--help", "-h"}

prebuild_session_image :: proc(root: string) {
	modules, err := os.read_entire_file(strings.concatenate({root, "/agent/MODULES"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return
	files := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(strings.trim_space(string(modules)), context.temp_allocator) {
		append(&files, strings.concatenate({root, "/", line}, context.temp_allocator))
	}
	append(&files, strings.concatenate({root, "/agent/cell-api.janet"}, context.temp_allocator))
	worker_image("session", files[:])
}

is_client_command :: proc(command: string) -> bool {
	for c in CLIENT_COMMANDS do if c == command do return true
	return false
}

run_cli :: proc(env: ^Janet_Table, root: string, from_image: bool) -> int {
	client := len(os.args) > 1 && is_client_command(os.args[1])
	entry: cstring = "(def omp/status @[1]) (ev/call (fn [] (put omp/status 0 (cli-main omp/args))))"
	if client do entry = "(def omp/status @[1]) (ev/call (fn [] (put omp/status 0 (client-main omp/args))))"
	if from_image {
		// The image holds the whole agent, the client's files included.
		if !load_embedded_agent(env, root) do return 2
	} else if client {
		for file in CLIENT_FILES do if !evaluate_file(env, strings.concatenate({root, "/", file})) do return 1
	} else {
		modules, modules_err := os.read_entire_file(strings.concatenate({root, "/agent/MODULES"}), context.allocator)
		if modules_err != nil {
			fmt.eprintln("cannot read agent/MODULES under", root, "(set OMP_ROOT)")
			return 2
		}
		lines := strings.split_lines(strings.trim_space(string(modules)), context.allocator)
		for line in lines do if !evaluate_file(env, strings.concatenate({root, "/", line})) do return 1
		define_modules(env, lines)
		if !evaluate_file(env, strings.concatenate({root, "/agent/cli.janet"})) do return 1
	}
	args := janet_array(i32(len(os.args) - 1))
	for arg in os.args[1:] do janet_array_push(args, jstring(arg))
	janet_def(env, "omp/args", janet_wrap_array(args), nil)
	// The entry runs on the event loop; its result is the exit status.
	if janet_dostring(env, entry, "main", nil) != 0 do return 1
	janet_loop()
	status: Janet
	janet_dostring(env, "(get omp/status 0)", "main", &status)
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
	{"native/daemon-listen", native_daemon_listen, "(native/daemon-listen path)\n\nThe daemon's listening Unix socket at path, created user-only (0600); a stale socket of this user is replaced, anything else refused (daemon_socket.odin)."},
	{"native/daemon-connect", native_daemon_connect, "(native/daemon-connect path)\n\nA stream connected to the daemon's socket at path: only a socket this user owns, served by a process of this user."},
	{"native/daemon-peer-ok?", native_daemon_peer_ok, "(native/daemon-peer-ok? stream)\n\nWhether the process at the other end of an accepted daemon connection runs as this user."},
	{"native/omp-models", native_omp_models, "(native/omp-models path)\n\nOMP's models.yml (or models.yaml, models.json) at path, read natively and parsed with every apiKey replaced by its credential name (\"omp:<id>\"); nil when absent."},
	{"native/omp-credentials", native_omp_credentials, "(native/omp-credentials)\n\nWhich OMP providers have a natively bound key (agent.db, models.yml) and what could not be used; never a secret."},
	{"native/credential-bound?", native_credential_bound, "(native/credential-bound? name url)\n\nWhether native policy sends credential name to url."},
	{"native/claude-code-user-id", native_claude_code_user_id, "(native/claude-code-user-id name install-id session-id)\n\nClaude Code's metadata.user_id JSON for an Anthropic OAuth request; the account is the bound login's (oauth.odin)."},
	{"native/credential-fresh", native_credential_fresh, "(native/credential-fresh name &opt refused)\n\nRenews an OAuth login's token natively when it is due (oauth.odin): nil, or why an expired one could not be renewed. refused: the provider answered 401, renew now (nil: retry)."},
	{"native/oauth-login-start", native_oauth_login_start, "(native/oauth-login-start provider)\n\nStarts OMP's PKCE login: {:provider :name :url :redirect-uri :listening :instructions}."},
	{"native/oauth-login-finish", native_oauth_login_finish, "(native/oauth-login-finish)\n\nWaits for the code (loopback callback or stdin), exchanges and stores it in agent.db: {:provider :row :expires :email? ...}."},
	{"native/login-api-key", native_login_api_key, "(native/login-api-key provider)\n\nReads an API key from stdin into an agent.db api_key row: {:provider :row :agent-db}."},
	{"native/oauth-logout", native_oauth_logout, "(native/oauth-logout provider)\n\nRetires the provider's agent.db rows (deleted by user): the number retired."},
	{"native/mcp-config-files", native_mcp_config_files, "(native/mcp-config-files)\n\nThe MCP config files the host read at startup, in precedence order."},
	{"native/credential-available?", native_credential_available, "(native/credential-available? name)\n\nWhether the host holds a secret for credential name; never the secret."},
	{"native/isolate", native_isolate, "(native/isolate files source limits)\n\nEvaluates untrusted source in a sandboxed worker process."},
	{"native/session-open", native_session_open, "(native/session-open files limits)\n\nStarts a persistent sandboxed evaluation session."},
	{"native/session-eval", native_session_eval, "(native/session-eval id source seconds &opt untrusted)\n\nEvaluates one cell in a session; an untrusted one passes the trust gate."},
	{"native/session-answer", native_session_answer, "(native/session-answer id ok text)\n\nAnswers a hosted request of the running cell."},
	{"native/session-cancel", native_session_cancel, "(native/session-cancel id on)\n\nWhile on, the session's cells stop as on Ctrl-C (one session's cancel)."},
	{"native/session-close", native_session_close, "(native/session-close id)\n\nEnds a session."},
	{"native/session-attachment", native_session_attachment, "(native/session-attachment id n)\n\nImage n the session's last cell read, {:mime :data base64}, or nil (tools.odin)."},
	{"native/ast-languages", native_ast_languages, "(native/ast-languages)\n\nThe languages whose tree-sitter grammar is available (treesitter.odin)."},
	{"native/ast-syntax", native_ast_syntax, "(native/ast-syntax path text request)\n\nThe \"syntax\" capability's answer (block spans, block boundaries) in the host (treesitter.odin)."},
	{"native/process-open", native_process_open, "(native/process-open argv env cwd)\n\nStarts a helper process (e.g. an MCP server) with piped stdin and stdout."},
	{"native/process-send", native_process_send, "(native/process-send id bytes)"},
	{"native/process-line", native_process_line, "(native/process-line id seconds)\n\nNext output line, or :timeout, :closed or :cancelled."},
	{"native/process-frame", native_process_frame, "(native/process-frame id seconds)\n\nNext Content-Length framed message body (LSP), or :timeout, :closed or :cancelled."},
	{"native/process-close", native_process_close, "(native/process-close id)\n\nKills the helper's process group."},
	{"native/sha256", native_sha256, "(native/sha256 bytes)"},
	{"native/uuid-v5", native_uuid_v5, "(native/uuid-v5 namespace name)\n\nName-based (SHA-1) UUID as Bun.randomUUIDv5; namespace dns, url, oid, x500 or a UUID."},
	{"native/hashline-tag", native_hashline_tag, "(native/hashline-tag text)\n\nOMP's 4-hex snapshot tag of text (XXH32 of its lines without trailing blanks); pure, also in workers."},
	{"native/similarity", native_similarity, "(native/similarity a b)\n\n1 - Levenshtein distance / longer length, over code points; pure, also in workers."},
	{"native/regex-find", native_regex_find, "(native/regex-find pattern text &opt flags)\n\n[start end] of the first match, or nil; flags \"i\" (regex.odin)."},
	{"native/write-atomic", native_write_atomic, "(native/write-atomic path bytes)\n\nDurably replaces path."},
	{"native/append", native_append, "(native/append path bytes)\n\nAppends to path (created 0600); fsynced in the background before the next append."},
	{"native/sync", native_sync, "(native/sync path)\n\nWaits until everything appended to path is fsynced."},
	{"native/ask-parse", native_ask_parse, "(native/ask-parse question index line)\n\nOne typed line as the answer to a question of an ask: {:answer [..] :note s?} or {:error s}."},
	{"native/ask-check", native_ask_check, "(native/ask-check question reply)\n\nnil when a client's reply fits the ask's question, else why not."},
	{"native/confirm", native_confirm, "(native/confirm summary hash)\n\nAsks the human on the terminal; returns an approval token or nil."},
	{"native/cell-env", native_cell_env, "(native/cell-env macros extras)\n\nA fresh capability environment for an activated cell (cell_env.odin)."},
	{"native/approved?", native_approved, "(native/approved? hash token)\n\nWhether token approves hash."},
	{"native/terminal", native_terminal, "(native/terminal :raw|:signals|:restore)\n\nFull-screen raw mode (:signals lets Ctrl-C cancel); whether stdin and stdout are a terminal."},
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
