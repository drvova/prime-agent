package main

// Credential bindings are a native security boundary: a secret is only sent to
// the origins it is bound to, whatever URL Janet asks for. Bindings come from
// these defaults and OMP_CREDENTIAL_BINDINGS ("NAME=origin,origin;NAME=origin"),
// read once at startup so evaluated code cannot widen them.
// MCP servers add bindings from the same startup read, of OMP's MCP config files in
// OMP's precedence (agent/omp-config.janet omp-mcp-files: project .omp/mcp.json,
// .omp/.mcp.json, the agent dir's mcp.json and .mcp.json, then the project's standalone
// mcp.json and .mcp.json) and last $OMP_DATA/mcp.json (default ~/.omp/native/mcp.json);
// the first file defining a server name wins. An HTTP server ({"url": u}, ${VAR} in u
// expanded) naming "bearerTokenEnvVar": NAME (sent as "Authorization: Bearer <secret>",
// as in the Rust release), one header {"env": NAME, "prefix"?: p}, or one credential
// header (authorization, x-api-key, api-key, x-goog-api-key) written "<prefix>${NAME}"
// as OMP's files do, binds the credential "mcp:<server>" to the origin of u, and to that
// header only. A variable another binding already owns (a provider key) is never
// rebound, and plain-HTTP origins other than loopback are not bound. Janet reads the
// same files (the list is (native/mcp-config-files)), but only learns the credential's
// name.
// At startup each bound secret is copied from the environment variable of the same
// name into native memory and removed from the process environment, so Janet code
// (os/getenv, os/environ) and child processes never see it.
import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import curl "vendor:curl"

@(private = "file")
DEFAULT_BINDINGS := [?][2]string {
	{"OPENAI_API_KEY", "https://api.openai.com"},
	{"ANTHROPIC_API_KEY", "https://api.anthropic.com"},
	{"GEMINI_API_KEY", "https://generativelanguage.googleapis.com"},
	{"OPENROUTER_API_KEY", "https://openrouter.ai"},
	{"PRIME_API_KEY", "https://api.pinference.ai"},
	{"DEEPSEEK_API_KEY", "https://api.deepseek.com"},
	{"GROQ_API_KEY", "https://api.groq.com"},
	{"CEREBRAS_API_KEY", "https://api.cerebras.ai"},
	{"XAI_API_KEY", "https://api.x.ai"},
	{"TOGETHER_API_KEY", "https://api.together.ai"},
	{"MOONSHOT_API_KEY", "https://api.moonshot.ai"},
	{"MINIMAX_API_KEY", "https://api.minimax.io"},
	{"ZAI_API_KEY", "https://api.z.ai"},
}

// Header names a credential may be injected into.
AUTH_HEADERS :: [?]string{"authorization", "x-api-key", "x-goog-api-key", "api-key"}

@(private = "file")
bindings: map[string][dynamic]string
@(private = "file")
secrets: map[string]string
// The one header a credential may be injected into, when bound with one (MCP servers).
@(private = "file")
credential_headers: map[string]string

@(private = "file")
bind :: proc(name, url: string) -> bool {
	origin, ok := url_origin(url, context.allocator)
	if !ok || len(name) == 0 do return false
	if name not_in bindings do bindings[strings.clone(name)] = {}
	for known in bindings[name] do if known == origin do return true
	append(&bindings[name], origin)
	return true
}

load_credential_bindings :: proc() -> bool {
	for b in DEFAULT_BINDINGS do bind(b[0], b[1])
	// OMP's catalog providers' key variables (generated: catalog_bindings.odin).
	for b in CATALOG_BINDINGS do bind(b[0], b[1])
	// OMP's web search providers' keys (web_search.odin).
	load_search_bindings()
	// ANTHROPIC_BASE_URL reroutes Anthropic's models to a gateway (as OMP and the SDKs do):
	// the key goes there too. Read here, before any Janet runs, like every binding.
	if gateway := os.get_env("ANTHROPIC_BASE_URL", context.temp_allocator); gateway != "" do bind("ANTHROPIC_API_KEY", gateway)
	extra := os.get_env("OMP_CREDENTIAL_BINDINGS", context.temp_allocator)
	for entry in strings.split_iterator(&extra, ";") {
		if len(strings.trim_space(entry)) == 0 do continue
		name, _, origins := strings.partition(entry, "=")
		rest := origins
		for origin in strings.split_iterator(&rest, ",") {
			if !bind(strings.trim_space(name), strings.trim_space(origin)) do return false
		}
	}
	for name in bindings {
		if value, found := os.lookup_env(name, context.allocator); found && len(value) > 0 {
			secrets[name] = value
		}
		scrub_env(name)
	}
	scrub_env("OMP_CREDENTIAL_BINDINGS")
	if !load_oauth_settings() do return false
	// Children run as the same user: without this they could read the secrets from the
	// host's memory (/proc/<host>/mem) where ptrace is permitted. Reset by execve.
	linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
	return true
}

@(private = "file")
PR_SET_DUMPABLE :: 4

// $OMP_DATA/mcp.json, the native-only MCP config (read after OMP's own files).
mcp_config_path :: proc() -> string {
	data := omp_data_dir()
	if data == "" do return ""
	return strings.concatenate({data, "/mcp.json"}, context.temp_allocator)
}

// Header names a configuration may bind a credential to: a token, not one the transport owns.
@(private = "file")
bindable_header :: proc(name: string) -> bool {
	if name == "" || len(name) > 64 do return false
	for ch in transmute([]u8)name {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') do return false
	}
	for reserved in RESERVED_HEADERS do if name == reserved do return false
	return !strings.has_prefix(name, "proxy-") && name != "cookie"
}

// The MCP config files read at startup, in precedence order ((native/mcp-config-files)).
@(private = "file")
mcp_files: [dynamic]string

// Headers whose value may name a variable as "<prefix>${NAME}" (agent/mcp.janet's
// secret headers that can be bound).
@(private = "file")
REFERENCE_HEADERS :: [?]string{"authorization", "x-api-key", "api-key", "x-goog-api-key"}

// "<prefix>${NAME}" -> (NAME, prefix), the form OMP's mcp.json files carry credentials in.
mcp_variable_reference :: proc(value: string) -> (variable, prefix: string, ok: bool) {
	if !strings.has_suffix(value, "}") do return
	start := strings.last_index(value, "${")
	if start < 0 || strings.contains(value[:start], "${") do return
	name := value[start + 2:len(value) - 1]
	if name == "" do return
	for ch, i in transmute([]u8)name {
		if !(ch >= 'A' && ch <= 'Z' || ch >= 'a' && ch <= 'z' || ch == '_' || i > 0 && ch >= '0' && ch <= '9') do return
	}
	return name, value[:start], true
}

// OMP's expandEnvVars (discovery/helpers.ts, /\$\{([^}:]+)(?::-([^}]*))?\}/g): ${NAME}
// and ${NAME:-default}; the default applies when NAME is unset or empty; an unset ${NAME}
// stays as written. Janet never expands these (agent/mcp.janet hands over templates):
// the startup binding, helper processes (process.odin) and MCP requests (transport.odin)
// expand them here, so the values never reach Janet.
expand_env_references :: proc(text: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	i := 0
	for i < len(text) {
		start := strings.index(text[i:], "${")
		if start < 0 do break
		start += i
		strings.write_string(&b, text[i:start])
		// NAME: one or more bytes other than '}' and ':'.
		j := start + 2
		for j < len(text) && text[j] != '}' && text[j] != ':' do j += 1
		name := text[start + 2:j]
		has_default := false
		fallback := ""
		if j + 1 < len(text) && text[j] == ':' && text[j + 1] == '-' {
			k := j + 2
			for k < len(text) && text[k] != '}' do k += 1
			has_default, fallback, j = true, text[j + 2:k], k
		}
		if name == "" || j >= len(text) || text[j] != '}' {
			// Not a reference here: the '$' is literal and the scan goes on after it.
			strings.write_byte(&b, '$')
			i = start + 1
			continue
		}
		value, found := os.lookup_env(name, context.temp_allocator)
		switch {
		case found && (!has_default || value != ""): strings.write_string(&b, value)
		case has_default: strings.write_string(&b, fallback)
		case: strings.write_string(&b, text[start:j + 1])
		}
		i = j + 1
	}
	strings.write_string(&b, text[i:])
	return strings.to_string(b)
}

// Bindings for the HTTP MCP servers of the config files (see the top of this file). A
// malformed file or entry binds nothing; Janet then reports the credential as unbound.
load_mcp_credentials :: proc(paths: []string) {
	seen := make(map[string]bool, context.temp_allocator)
	scrub := make([dynamic]string, context.temp_allocator)
	for path in paths {
		if path == "" do continue
		append(&mcp_files, strings.clone(path))
		text, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do continue
		parsed, parse_err := json.parse(text, allocator = context.temp_allocator)
		if parse_err != nil do continue
		root, root_ok := parsed.(json.Object)
		if !root_ok do continue
		servers, servers_ok := root["mcpServers"].(json.Object)
		if !servers_ok do continue
		for server, entry in servers {
			// The first file defining a server wins, as OMP's discovery dedupes.
			if server in seen do continue
			seen[server] = true
			bind_mcp_server(server, entry, &scrub)
		}
	}
	for variable in scrub do scrub_env(variable)
}

@(private = "file")
bind_mcp_server :: proc(server: string, entry: json.Value, scrub: ^[dynamic]string) {
	config, config_ok := entry.(json.Object)
	if !config_ok do return
	raw_url, url_ok := config["url"].(json.String)
	if !url_ok do return
	url := expand_env_references(raw_url)
	if kind, has_kind := config["type"].(json.String); has_kind && kind != "http" do return
	variable, header := "", ""
	count := 0
	if bearer, ok := config["bearerTokenEnvVar"].(json.String); ok {
		variable, header = bearer, "authorization"
		count += 1
	}
	if headers, ok := config["headers"].(json.Object); ok {
		for name, value in headers {
			lower := strings.to_lower(name, context.temp_allocator)
			#partial switch v in value {
			case json.Object:
				env, env_ok := v["env"].(json.String)
				if !env_ok do continue
				variable, header = env, lower
				count += 1
			case json.String:
				is_reference := false
				for h in REFERENCE_HEADERS do is_reference ||= h == lower
				if !is_reference do continue
				// The prefix travels with the request (agent/mcp.janet); the header is bound.
				name_ref, _, ref_ok := mcp_variable_reference(v)
				if !ref_ok do continue
				variable, header = name_ref, lower
				count += 1
			}
		}
	}
	// One credential per server; an ambiguous entry binds none.
	if count != 1 || variable == "" || !bindable_header(header) do return
	name := strings.concatenate({"mcp:", server}, context.temp_allocator)
	origin, origin_ok := url_origin(url)
	if !origin_ok || !origin_allowed(origin) || name in bindings || variable in bindings do return
	append(scrub, variable)
	if !bind(name, url) do return
	credential_headers[strings.clone(name)] = strings.clone(header)
	// Bound even when unset, so a request is refused as "not set" rather than "not bound".
	if value, found := os.lookup_env(variable, context.allocator); found && len(value) > 0 {
		secrets[strings.clone(name)] = value
	}
}

// (native/mcp-config-files) -> the MCP config files the host read at startup, in
// precedence order (the first defining a server wins); Janet loads the same list.
native_mcp_config_files :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	out := janet_array(i32(len(mcp_files)))
	for path in mcp_files do janet_array_push(out, jstring(path))
	return janet_wrap_array(out)
}

// Replaces a bound credential's secret (an OAuth login renewed natively, oauth.odin).
replace_credential_secret :: proc(name, secret: string) {
	if old, found := secrets[name]; found {
		mem.zero_slice(transmute([]u8)old)
		delete(old)
	}
	secrets[name] = strings.clone(secret)
}

// Binds a credential to an origin and, when header is given and the name has none yet, to
// that one header (web_search.odin). Startup only.
bind_credential_header :: proc(name, url, header: string) -> bool {
	if !bind(name, url) do return false
	if header != "" && name not_in credential_headers do credential_headers[strings.clone(name)] = strings.clone(header)
	return true
}

// Binds a credential the host read itself at startup (omp_data.odin: OMP's agent.db and
// models.yml) to origins, with its secret. Refuses a name another binding owns and origins
// that are neither HTTPS nor loopback. Startup only, before any agent code runs.
bind_native_credential :: proc(name: string, origins: []string, secret: string) -> bool {
	if name in bindings || len(origins) == 0 || len(secret) == 0 do return false
	for origin in origins do if !origin_allowed(origin) do return false
	for origin in origins do if !bind(name, origin) do return false
	secrets[strings.clone(name)] = strings.clone(secret)
	return true
}

// The origins a credential is bound to (nil when unbound).
credential_origins :: proc(name: string) -> []string {
	return bindings[name][:] if name in bindings else nil
}

credential_header :: proc(name: string) -> (string, bool) {
	return credential_headers[name]
}

// Removes a variable from the environment and zeroes its value where it lives, since
// the kernel serves the original block to any same-user process (/proc/<pid>/environ).
scrub_env :: proc(name: string) {
	cname := strings.clone_to_cstring(name, context.temp_allocator)
	if value := posix.getenv(cname); value != nil {
		mem.zero(rawptr(value), len(value))
	}
	posix.unsetenv(cname)
}

credential_secret :: proc(name: string) -> (string, bool) {
	return secrets[name]
}

credential_bound :: proc(name, origin: string) -> bool {
	for allowed in bindings[name] do if allowed == origin do return true
	return false
}

// Normalized "scheme://host:port" with an explicit port; false for unusable URLs.
url_origin :: proc(url: string, allocator := context.temp_allocator) -> (string, bool) {
	handle := curl.url()
	defer curl.url_cleanup(handle)
	curl_url := strings.clone_to_cstring(url, context.temp_allocator)
	if curl.url_set(handle, .URL, curl_url, {}) != .E_OK do return "", false
	scheme, host, port: cstring
	if curl.url_get(handle, .SCHEME, &scheme, {}) != .E_OK do return "", false
	defer curl.free(rawptr(scheme))
	if curl.url_get(handle, .HOST, &host, {}) != .E_OK do return "", false
	defer curl.free(rawptr(host))
	if curl.url_get(handle, .PORT, &port, curl.U_DEFAULT_PORT) != .E_OK do return "", false
	defer curl.free(rawptr(port))
	origin := strings.concatenate({string(scheme), "://", string(host), ":", string(port)}, allocator)
	return strings.to_lower(origin, allocator), true
}

// Plain HTTP is only allowed to the local machine.
origin_allowed :: proc(origin: string) -> bool {
	if strings.has_prefix(origin, "https://") do return true
	for local in ([?]string{"http://localhost:", "http://127.0.0.1:", "http://[::1]:"}) {
		if strings.has_prefix(origin, local) do return true
	}
	return false
}
