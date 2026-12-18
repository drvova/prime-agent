package main

// Credential bindings are a native security boundary: a secret is only sent to
// the origins it is bound to, whatever URL Janet asks for. Bindings come from
// these defaults and OMP_CREDENTIAL_BINDINGS ("NAME=origin,origin;NAME=origin"),
// read once at startup so evaluated code cannot widen them.
// MCP servers add bindings from the same startup read: in $OMP_DATA/mcp.json (default
// ~/.omp/native/mcp.json) an HTTP server ({"url": u}) naming
// "bearerTokenEnvVar": NAME (sent as "Authorization: Bearer <secret>", as in the Rust
// release) or one header {"env": NAME, "prefix"?: p} binds the credential "mcp:<server>"
// to the origin of u, and to that header only. A variable another binding already owns
// (a provider key) is never rebound, and plain-HTTP origins other than loopback are not
// bound. Janet reads mcp.json too, but only learns the credential's name.
// At startup each bound secret is copied from the environment variable of the same
// name into native memory and removed from the process environment, so Janet code
// (os/getenv, os/environ) and child processes never see it.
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
	load_mcp_credentials()
	// Children run as the same user: without this they could read the secrets from the
	// host's memory (/proc/<host>/mem) where ptrace is permitted. Reset by execve.
	linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
	return true
}

@(private = "file")
PR_SET_DUMPABLE :: 4

@(private = "file")
mcp_config_path :: proc() -> string {
	data := os.get_env("OMP_DATA", context.temp_allocator)
	if data == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return ""
		data = strings.concatenate({home, "/.omp/native"}, context.temp_allocator)
	}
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

// Bindings for the HTTP MCP servers of mcp.json (see the top of this file). A malformed
// file or entry binds nothing; Janet then reports the credential as unbound.
@(private = "file")
load_mcp_credentials :: proc() {
	path := mcp_config_path()
	if path == "" do return
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	parsed, parse_err := json.parse(text, allocator = context.temp_allocator)
	if parse_err != nil do return
	root, root_ok := parsed.(json.Object)
	if !root_ok do return
	servers, servers_ok := root["mcpServers"].(json.Object)
	if !servers_ok do return
	scrub := make([dynamic]string, context.temp_allocator)
	for server, entry in servers {
		config, config_ok := entry.(json.Object)
		if !config_ok do continue
		url, url_ok := config["url"].(json.String)
		if !url_ok do continue
		if kind, has_kind := config["type"].(json.String); has_kind && kind != "http" do continue
		variable, header := "", ""
		count := 0
		if bearer, ok := config["bearerTokenEnvVar"].(json.String); ok {
			variable, header = bearer, "authorization"
			count += 1
		}
		if headers, ok := config["headers"].(json.Object); ok {
			for name, value in headers {
				reference, is_reference := value.(json.Object)
				if !is_reference do continue
				env, env_ok := reference["env"].(json.String)
				if !env_ok do continue
				variable, header = env, strings.to_lower(name, context.temp_allocator)
				count += 1
			}
		}
		// One credential per server; an ambiguous entry binds none.
		if count != 1 || variable == "" || !bindable_header(header) do continue
		name := strings.concatenate({"mcp:", server}, context.temp_allocator)
		origin, origin_ok := url_origin(url)
		if !origin_ok || !origin_allowed(origin) || name in bindings || variable in bindings do continue
		append(&scrub, variable)
		if !bind(name, url) do continue
		credential_headers[strings.clone(name)] = strings.clone(header)
		// Bound even when unset, so a request is refused as "not set" rather than "not bound".
		if value, found := os.lookup_env(variable, context.allocator); found && len(value) > 0 {
			secrets[strings.clone(name)] = value
		}
	}
	for variable in scrub do scrub_env(variable)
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
