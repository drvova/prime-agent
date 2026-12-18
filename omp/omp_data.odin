package main

// OMP's stored provider keys, bound natively at startup (credentials.odin) so Janet names
// them ("omp:<provider>") without ever holding them:
//   - agent.db (OMP's SQLite store, table auth_credentials): the first enabled plaintext
//     api_key or oauth row per provider. An oauth row (providers of oauth.odin's table:
//     anthropic, openai-codex) binds its access token, refreshed natively first when it
//     is due (oauth.odin). Rows sealed with OMP's OS-keychain key (salt not null),
//     disabled rows and OAuth rows of other providers are reported as gaps, never guessed at.
//   - models.yml: a provider's apiKey, as OMP resolves it (resolveConfigValue): a "!command"
//     runs natively (/bin/sh -c in the launch directory, 10 s, its trimmed output; a
//     failure is a gap), else an environment variable of that name, else the literal. A
//     name-shaped value whose variable is unset is a gap rather than sent as a key. A file
//     holding a literal key is guarded like agent.db (store.odin protect_credential_file).
// An agent.db key is bound to the provider's models.yml baseUrl origin when it has one,
// else to the origins of the provider's standard key variable (DEFAULT_BINDINGS); a
// models.yml key to its baseUrl's origin. Where OMP's files are comes from the same Janet
// that reads them for the agent (agent/omp-config.janet omp-startup-credentials, with
// agent/yaml.janet), evaluated in a scratch environment before any agent code runs.
// Janet sees only metadata: (native/omp-credentials), with {:kind "oauth" :expires ms} for
// a login, and models.yml without its keys: (native/omp-models path) reads the file here
// and has the scratch environment (kept for this) parse it with every apiKey replaced by
// its credential name (omp-models-redacted). The same startup read gives the MCP config
// files (credentials.odin).
import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private = "file")
OMP_PROVIDER_VARIABLES := [?][2]string {
	{"anthropic", "ANTHROPIC_API_KEY"},
	{"openai", "OPENAI_API_KEY"},
	{"google", "GEMINI_API_KEY"},
	{"openrouter", "OPENROUTER_API_KEY"},
	{"deepseek", "DEEPSEEK_API_KEY"},
	{"groq", "GROQ_API_KEY"},
	{"cerebras", "CEREBRAS_API_KEY"},
	{"xai", "XAI_API_KEY"},
	{"together", "TOGETHER_API_KEY"},
	{"moonshot", "MOONSHOT_API_KEY"},
	{"minimax", "MINIMAX_API_KEY"},
	{"zai", "ZAI_API_KEY"},
}

@(private = "file")
Omp_Credential :: struct {
	provider: string,
	source:   string, // "agent.db" or "models.yml"
	row:      i64, // agent.db row id, 0 for models.yml
	kind:     string, // "api_key" or "oauth"
}

@(private = "file")
Omp_Gap :: struct {
	provider: string,
	row:      i64,
	reason:   string,
}

// The native-only data directory: $OMP_DATA, else ~/.omp/native ("" without HOME). Not
// OMP's (its dirs come from agent/omp-config.janet omp-dirs, below); agent/client.janet
// data-dir applies the same rule.
omp_data_dir :: proc() -> string {
	data := os.get_env("OMP_DATA", context.temp_allocator)
	if data != "" do return data
	home := os.get_env("HOME", context.temp_allocator)
	return home == "" ? "" : strings.concatenate({home, "/.omp/native"}, context.temp_allocator)
}

@(private = "file")
omp_agent_db: string

// OMP's agent.db path (logins write it, oauth.odin); "" when OMP's dirs are unknown.
omp_agent_db_path :: proc() -> string {
	return omp_agent_db
}
@(private = "file")
omp_bound: [dynamic]Omp_Credential
@(private = "file")
omp_gaps: [dynamic]Omp_Gap

@(private = "file")
Model_Provider :: struct {
	id, base_url, api_key: string,
}

@(private = "file")
omp_gap :: proc(provider: string, row: i64, reason: string) {
	append(&omp_gaps, Omp_Gap{strings.clone(provider), row, strings.clone(reason)})
}

// The files omp-startup-credentials needs, read from the root (OMP_ROOT, file mode), else
// these copies built into the executable.
@(private = "file")
STARTUP_SOURCES := [?][2]string {
	{"agent/json.janet", #load("agent/json.janet", string)},
	{"agent/paths.janet", #load("agent/paths.janet", string)},
	{"agent/yaml.janet", #load("agent/yaml.janet", string)},
	{"agent/omp-config.janet", #load("agent/omp-config.janet", string)},
}

// The startup reader's environment, kept (rooted) for native/omp-models; nothing else
// holds it, so agent code cannot reach the definitions or the values in it.
@(private = "file")
startup_scratch: ^Janet_Table

// The [agent-db models-path id base-url api-key ...] list of omp-startup-credentials, and
// OMP's MCP config files for the working directory (omp-startup-mcp-files).
@(private = "file")
startup_facts :: proc(root: string) -> (agent_db, models_path: string, providers: [dynamic]Model_Provider, mcp: [dynamic]string, ok: bool) {
	scratch := janet_core_env(nil)
	janet_gcroot(janet_wrap_table(scratch))
	startup_scratch = scratch
	// omp-config.janet's omp-models names it; the scratch environment never calls it.
	janet_def(scratch, "native/omp-models", janet_wrap_cfunction(native_omp_models), nil)
	for source in STARTUP_SOURCES {
		path := strings.concatenate({root, "/", source[0]}, context.temp_allocator)
		bytes, err := os.read_entire_file(path, context.temp_allocator)
		// An executable running from its embedded image has no sources under its root.
		if err != nil do bytes = transmute([]u8)source[1]
		if !evaluate_source(scratch, bytes, path) do return
	}
	mcp = make([dynamic]string)
	janet_def(scratch, "omp/startup-cwd", jstring(launch_cwd()), nil)
	files: Janet
	if janet_dostring(scratch, "(omp-startup-mcp-files omp/startup-cwd)", "omp-startup", &files) == 0 {
		paths: [^]Janet
		count: i32
		if janet_indexed_view(files, &paths, &count) != 0 {
			for i in 0 ..< count do if path, path_ok := jbytes(paths[i]); path_ok do append(&mcp, strings.clone(path))
		}
	}
	out: Janet
	if janet_dostring(scratch, "(omp-startup-credentials)", "omp-startup", &out) != 0 do return
	items: [^]Janet
	n: i32
	if janet_indexed_view(out, &items, &n) == 0 || n < 2 do return
	agent_db = strings.clone(jbytes(items[0]) or_else "")
	models_path = strings.clone(jbytes(items[1]) or_else "")
	providers = make([dynamic]Model_Provider)
	for i := i32(2); i + 2 < n; i += 3 {
		id, id_ok := jbytes(items[i])
		base, base_ok := jbytes(items[i + 1])
		key, key_ok := jbytes(items[i + 2])
		if !id_ok || !base_ok || !key_ok do continue
		append(&providers, Model_Provider{strings.clone(id), strings.clone(base), strings.clone(key)})
	}
	return agent_db, models_path, providers, mcp, true
}

// The working directory the session will run in: `--cwd DIR` of OMP's launch, else ours.
@(private = "file")
launch_cwd :: proc() -> string {
	cwd, err := os.get_working_directory(context.temp_allocator)
	if err != nil do cwd = "."
	for arg, i in os.args[:len(os.args) - 1] {
		if arg != "--cwd" do continue
		dir := os.args[i + 1]
		return dir if strings.has_prefix(dir, "/") else strings.concatenate({cwd, "/", dir}, context.temp_allocator)
	}
	return cwd
}

@(private = "file")
env_name_shaped :: proc(s: string) -> bool {
	if s == "" do return false
	for ch, i in transmute([]u8)s {
		if !(ch >= 'A' && ch <= 'Z' || ch == '_' || i > 0 && ch >= '0' && ch <= '9') do return false
	}
	return true
}

// Origins for a provider's key: its models.yml baseUrl, else its standard variable's.
// refused: the baseUrl is neither HTTPS nor loopback (or not a URL).
@(private = "file")
provider_origins :: proc(provider: string, providers: []Model_Provider, fallback: []string = nil) -> (origins: []string, refused: bool) {
	for p in providers {
		// A provider without a baseUrl (a built-in's key) keeps its standard origins.
		if p.id != provider || p.base_url == "" do continue
		origin, ok := url_origin(p.base_url, context.temp_allocator)
		if !ok || !origin_allowed(origin) do return nil, true
		out := make([]string, 1, context.temp_allocator)
		out[0] = origin
		return out, false
	}
	if fallback != nil do return fallback, false
	for pair in OMP_PROVIDER_VARIABLES do if pair[0] == provider do return credential_origins(pair[1]), false
	return nil, false
}

@(private = "file")
bind_omp :: proc(provider, source: string, row: i64, secret: string, providers: []Model_Provider, kind := "api_key", fallback: []string = nil) -> bool {
	origins, refused := provider_origins(provider, providers, fallback)
	if refused {
		omp_gap(provider, row, "its baseUrl is neither HTTPS nor loopback HTTP (not bound)")
		return false
	}
	if len(origins) == 0 {
		omp_gap(provider, row, "no endpoint known for this provider (set its baseUrl in models.yml)")
		return false
	}
	name := strings.concatenate({"omp:", provider}, context.temp_allocator)
	if !bind_native_credential(name, origins, secret) {
		omp_gap(provider, row, "could not be bound (the credential name is taken)")
		return false
	}
	append(&omp_bound, Omp_Credential{strings.clone(provider), source, row, kind})
	return true
}

// An oauth row of a provider oauth.odin knows: its access token (refreshed when due),
// bound to the provider's API origins (its models.yml baseUrl, else the table's).
@(private = "file")
bind_oauth_row :: proc(path, provider: string, row: i64, data: string, providers: []Model_Provider) -> bool {
	access, expires, warning, err := oauth_startup_token(provider, row, data, path)
	if err != "" {
		omp_gap(provider, row, err)
		return false
	}
	if warning != "" do omp_gap(provider, row, warning)
	if !bind_omp(provider, "agent.db", row, access, providers, "oauth", oauth_origins(provider)) do return false
	oauth_register(strings.concatenate({"omp:", provider}, context.temp_allocator), provider, path, row, expires, data)
	return true
}

@(private = "file")
load_agent_db :: proc(path: string, providers: []Model_Provider) -> map[string]bool {
	found := make(map[string]bool, context.temp_allocator)
	if path == "" || !os.exists(path) do return found
	// Its keys are bound natively: no cell or host Janet reads the file itself (store.odin).
	protect_credential_store(path)
	db, open_err := sqlite_open(path)
	if open_err != "" {
		omp_gap("", 0, strings.concatenate({"agent.db could not be opened: ", open_err}, context.temp_allocator))
		return found
	}
	defer sqlite_close(db)
	result, err := sqlite_query(
		db,
		"SELECT id, provider, credential_type, data, salt, disabled_cause FROM auth_credentials ORDER BY id",
		allocator = context.temp_allocator,
	)
	if err != "" {
		omp_gap("", 0, strings.concatenate({"agent.db has no readable auth_credentials table: ", err}, context.temp_allocator))
		return found
	}
	for row in result.rows {
		id := row[0].(i64) or_else 0
		provider := row[1].(string) or_else ""
		kind := row[2].(string) or_else ""
		data := row[3].(string) or_else ""
		if cause, disabled := row[5].(string); disabled {
			omp_gap(provider, id, strings.concatenate({"disabled: ", cause}, context.temp_allocator))
			continue
		}
		if row[4] != nil {
			omp_gap(provider, id, "sealed with OMP's OS-keychain key (cannot be opened natively)")
			continue
		}
		if kind == "oauth" && oauth_supported(provider) {
			if provider in found {
				omp_gap(provider, id, "another credential row of this provider is used (the first)")
				continue
			}
			if bind_oauth_row(path, provider, id, data, providers) do found[provider] = true
			continue
		}
		if kind != "api_key" {
			omp_gap(provider, id, strings.concatenate({kind, " credentials of this provider are not supported natively"}, context.temp_allocator))
			continue
		}
		if provider in found {
			omp_gap(provider, id, "another api_key row of this provider is used (the first)")
			continue
		}
		parsed, parse_err := json.parse_string(data, allocator = context.temp_allocator)
		key: string
		if object, is_object := parsed.(json.Object); parse_err == nil && is_object {
			key = object["key"].(json.String) or_else ""
		}
		if key == "" {
			omp_gap(provider, id, "api_key row without a key")
			continue
		}
		found[provider] = true
		bind_omp(provider, "agent.db", id, key, providers)
	}
	return found
}

// A models.yml "!command" value as OMP's resolveConfigValue runs it: /bin/sh -c in the
// launch directory, its own process group, stdin and stderr closed, at most
// CONFIG_COMMAND_TIMEOUT; the trimmed stdout of a successful run, else ok = false.
@(private = "file")
CONFIG_COMMAND_TIMEOUT :: 10 * time.Second
@(private = "file")
CONFIG_COMMAND_OUTPUT :: 64 * 1024

@(private = "file")
run_config_command :: proc(command: string) -> (output: string, ok: bool) {
	if strings.index_byte(command, 0) >= 0 do return
	fds: [2]posix.FD
	if !cloexec_pipe(&fds) do return
	argv := [?]cstring{"sh", "-c", strings.clone_to_cstring(command, context.temp_allocator), nil}
	pid := spawn_grouped("/bin/sh", raw_data(argv[:]), posix.environ, launch_cwd(), -1, fds[1], -1)
	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return
	}
	buf := make([dynamic]u8, context.temp_allocator)
	deadline := time.time_add(time.now(), CONFIG_COMMAND_TIMEOUT)
	timed_out := false
	chunk: [4096]u8
	for {
		left := time.diff(time.now(), deadline)
		if left <= 0 {
			timed_out = true
			break
		}
		poll := posix.pollfd{fd = fds[0], events = {.IN}}
		ready := posix.poll(&poll, 1, i32(time.duration_milliseconds(left)) + 1)
		if ready < 0 && posix.errno() == .EINTR do continue
		if ready <= 0 do continue
		got := posix.read(fds[0], &chunk[0], len(chunk))
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 do break
		if len(buf) < CONFIG_COMMAND_OUTPUT do append(&buf, ..chunk[:min(int(got), CONFIG_COMMAND_OUTPUT - len(buf))])
	}
	posix.close(fds[0])
	if timed_out do posix.kill(-pid, .SIGKILL)
	status: i32
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	if !timed_out do posix.kill(-pid, .SIGKILL) // descendants left behind do not outlive it
	trimmed := strings.trim_space(string(buf[:]))
	if timed_out || !posix.WIFEXITED(status) || posix.WEXITSTATUS(status) != 0 || trimmed == "" {
		mem.zero_slice(buf[:])
		return
	}
	output = strings.clone(trimmed, context.temp_allocator)
	mem.zero_slice(buf[:])
	return output, true
}

// Startup: reads OMP's agent.db and models.yml keys (see the top of this file), then the
// MCP config files' bindings (credentials.odin).
load_omp_credentials :: proc(root: string) {
	agent_db, models_path, providers, mcp, ok := startup_facts(root)
	append(&mcp, mcp_config_path())
	defer load_mcp_credentials(mcp[:])
	if !ok do return
	omp_agent_db = agent_db
	from_db := load_agent_db(agent_db, providers[:])
	literal := false
	for p in providers {
		if p.api_key == "" do continue
		secret := ""
		command := strings.has_prefix(p.api_key, "!")
		value, in_env := os.lookup_env(p.api_key, context.temp_allocator)
		in_env &&= value != ""
		if !command && !in_env && !env_name_shaped(p.api_key) {
			// Written in the file itself: the file is a credential store now.
			literal = true
		}
		if p.id in from_db do continue
		if command {
			output, ran := run_config_command(strings.trim_space(p.api_key[1:]))
			if !ran {
				omp_gap(p.id, 0, "models.yml apiKey command failed (no output within 10 s)")
				continue
			}
			secret = output
		} else if taken, has := credential_secret(p.api_key); has {
			// A variable a default binding already took from the environment.
			secret = taken
		} else if in_env {
			secret = value
			scrub_env(p.api_key)
		} else if env_name_shaped(p.api_key) {
			omp_gap(p.id, 0, strings.concatenate({"models.yml apiKey variable ", p.api_key, " is not set"}, context.temp_allocator))
			continue
		} else {
			secret = p.api_key
		}
		bind_omp(p.id, "models.yml", 0, secret, providers[:])
		if command do mem.zero_slice(transmute([]u8)secret)
	}
	if literal do protect_credential_file(models_path)
	for &p in providers do mem.zero_slice(transmute([]u8)p.api_key)
}

// The models file names native/omp-models reads (omp-config.janet models-path).
@(private = "file")
MODELS_FILES :: [?]string{"models.yml", "models.yaml", "models.json"}

// (native/omp-models path) -> omp-models-redacted's view of OMP's models file at path, or
// nil when there is none. path must name a models.yml, models.yaml or models.json. The
// bytes are read here and parsed in the startup scratch environment, so no agent code
// ever holds the keys written in it.
native_omp_models :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	refusal: cstring
	result := janet_wrap_nil()
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 1)
		path, path_ok := jbytes(argv[0])
		named := false
		if path_ok do for name in MODELS_FILES do named ||= strings.has_suffix(path, strings.concatenate({"/", name}, context.temp_allocator))
		switch {
		case !path_ok || !named || strings.index_byte(path, 0) >= 0:
			refusal = "native/omp-models: expected the path of a models.yml, models.yaml or models.json"
		case startup_scratch == nil:
			refusal = "native/omp-models: OMP's configuration was not read at startup"
		case os.is_file(path):
			bytes, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do break
			janet_def(startup_scratch, "omp/models-path", jstring(path), nil)
			janet_def(startup_scratch, "omp/models-text", jstring(string(bytes)), nil)
			mem.zero_slice(bytes)
			out: Janet
			if janet_dostring(startup_scratch, "(omp-models-redacted omp/models-path omp/models-text)", "omp-models", &out) == 0 {
				result = out
			} else {
				refusal = "native/omp-models: the models file could not be read"
			}
			janet_def(startup_scratch, "omp/models-text", janet_wrap_nil(), nil)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return result
}

// (native/omp-credentials): {:agent-db path :providers {id {:credential :source :kind
// :expires? :row? :origins}}
// :gaps [{:provider :row? :reason}]}. No secret is ever part of it.
native_omp_credentials :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 0)
	providers := janet_table(i32(len(omp_bound)))
	for b in omp_bound {
		name := strings.concatenate({"omp:", b.provider}, context.temp_allocator)
		entry := janet_table(4)
		janet_table_put(entry, jkeyword("credential"), jstring(name))
		janet_table_put(entry, jkeyword("source"), jstring(b.source))
		janet_table_put(entry, jkeyword("kind"), jstring(b.kind))
		if expires, is_oauth := oauth_expires(name); is_oauth do janet_table_put(entry, jkeyword("expires"), janet_wrap_number(f64(expires)))
		if b.row != 0 do janet_table_put(entry, jkeyword("row"), janet_wrap_number(f64(b.row)))
		origins := janet_array(1)
		for origin in credential_origins(name) do janet_array_push(origins, jstring(origin))
		janet_table_put(entry, jkeyword("origins"), janet_wrap_array(origins))
		janet_table_put(providers, jstring(b.provider), janet_wrap_table(entry))
	}
	gaps := janet_array(i32(len(omp_gaps)))
	for g in omp_gaps {
		entry := janet_table(3)
		if g.provider != "" do janet_table_put(entry, jkeyword("provider"), jstring(g.provider))
		if g.row != 0 do janet_table_put(entry, jkeyword("row"), janet_wrap_number(f64(g.row)))
		janet_table_put(entry, jkeyword("reason"), jstring(g.reason))
		janet_array_push(gaps, janet_wrap_table(entry))
	}
	out := janet_table(3)
	janet_table_put(out, jkeyword("agent-db"), jstring(omp_agent_db))
	janet_table_put(out, jkeyword("providers"), janet_wrap_table(providers))
	janet_table_put(out, jkeyword("gaps"), janet_wrap_array(gaps))
	return janet_wrap_table(out)
}
