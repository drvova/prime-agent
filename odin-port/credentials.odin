package main

// Credential bindings are a native security boundary: a secret is only sent to
// the origins it is bound to, whatever URL Janet asks for. Bindings come from
// these defaults and PRIME_CREDENTIAL_BINDINGS ("NAME=origin,origin;NAME=origin"),
// read once at startup so evaluated code cannot widen them.
// MCP servers add bindings from the same startup read: in $PRIME_DATA/mcp.json (default
// ~/.local/share/prime/mcp.json) or the mcpServers of Rust's global settings.json, merged
// once (settings.odin), an HTTP server ({"url": u}) naming
// "bearerTokenEnvVar": NAME (sent as "Authorization: Bearer <secret>", as in the Rust
// release) or one header {"env": NAME, "prefix"?: p} binds the credential "mcp:<server>"
// to the origin of u, and to that header only. A variable another binding already owns
// (a provider key) is never rebound, and plain-HTTP origins other than loopback are not
// bound. Janet reads the same merged servers, but only learns the credential's name. An entry with
// "oauth": true and neither binds "mcp:<server>" the same way to a token a login stores
// (oauth.odin).
// The providers of Rust's models.json (settings.odin) add bindings from the same startup read:
// a provider's "apiKey" binds the credential "models:<provider>" to the origins of the base
// URLs that file names for that provider (its "baseUrl" and its models'), and to nothing else
// (load_models_credentials). The key is the value of the environment variable it names (then
// removed from the environment), else the text itself, as Rust resolves it. A key naming a
// variable another binding owns (a built-in provider's key, an MCP server's token) is refused:
// a models.json entry never sends an existing credential to a new origin.
// At startup each bound secret is copied from the environment variable of the same
// name into native memory and removed from the process environment, so Janet code
// (os/getenv, os/environ) and child processes never see it.
import "base:runtime"
import "core:crypto/hmac"
import "core:encoding/hex"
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
// Environment variables an MCP binding took (models.json keys may not name them).
@(private = "file")
claimed_variables: map[string]bool

@(private = "file")
bind :: proc(name, url: string) -> bool {
	origin, ok := url_origin(url, context.allocator)
	if !ok || len(name) == 0 do return false
	if name not_in bindings do bindings[strings.clone(name)] = {}
	append(&bindings[name], origin)
	return true
}

load_credential_bindings :: proc() -> bool {
	for b in DEFAULT_BINDINGS do bind(b[0], b[1])
	extra := os.get_env("PRIME_CREDENTIAL_BINDINGS", context.temp_allocator)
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
	scrub_env("PRIME_CREDENTIAL_BINDINGS")
	if name := os.get_env("PRIME_INFERENCE_CREDENTIAL", context.allocator); name != "" {
		prime_inference_credential = name
	}
	load_mcp_credentials()
	load_models_credentials()
	// Children run as the same user: without this they could read the secrets from the
	// host's memory (/proc/<host>/mem) where ptrace is permitted. Reset by execve.
	linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
	return true
}

@(private = "file")
PR_SET_DUMPABLE :: 4

// $PRIME_DATA, default ~/.local/share/prime ("" without either).
data_dir :: proc() -> string {
	data := os.get_env("PRIME_DATA", context.temp_allocator)
	if data == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return ""
		data = strings.concatenate({home, "/.local/share/prime"}, context.temp_allocator)
	}
	return data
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

// One HTTP MCP server's credential as its configuration declares it: the one reading of
// that schema (agent/mcp.janet takes the result from native/mcp-servers and only names the
// credential). "bearerTokenEnvVar": NAME is "Authorization: Bearer <secret>"; a header
// {"env": NAME, "prefix"?: p} is that header; "oauth": true with neither is a login's token
// (oauth.odin), with "clientSecret" only as {"env": NAME}. refusal says why a declaration is
// unusable (Janet reports it); a declared credential is reported even when it could not be
// bound, so its requests are refused natively rather than sent without it.
Mcp_Credential :: struct {
	credential, header, prefix: string, // heap
	oauth:                      bool,
	refusal:                    string, // heap
	variable, client_secret:    string, // the environment variables named (temporary; not kept)
}

// The credentials of the configured HTTP MCP servers, by server name (startup only).
mcp_credentials: map[string]Mcp_Credential

@(private = "file")
mcp_credential :: proc(server: string, config: json.Object) -> (c: Mcp_Credential, declared: bool) {
	refuse :: proc(c: ^Mcp_Credential, server, why: string) -> (Mcp_Credential, bool) {
		return {refusal = strings.concatenate({"MCP server '", server, "' ", why})}, true
	}
	count := 0
	if bearer, given := config["bearerTokenEnvVar"]; given {
		variable, ok := bearer.(json.String)
		if !ok do return refuse(&c, server, "bearerTokenEnvVar must name an environment variable")
		c.variable, c.header, c.prefix = variable, "authorization", "Bearer "
		count += 1
	}
	if headers, ok := config["headers"].(json.Object); ok {
		for name, value in headers {
			reference, is_reference := value.(json.Object)
			env, env_ok := reference["env"].(json.String)
			if !is_reference || !env_ok do continue
			prefix, _ := reference["prefix"].(json.String)
			c.variable, c.header, c.prefix = env, strings.to_lower(name, context.temp_allocator), prefix
			count += 1
		}
	}
	if count > 1 do return refuse(&c, server, `takes one credential: bearerTokenEnvVar or one {"env": NAME} header`)
	if secret, given := config["clientSecret"]; given {
		reference, is_reference := secret.(json.Object)
		env, env_ok := reference["env"].(json.String)
		if !is_reference || !env_ok do return refuse(&c, server, `clientSecret carries a secret: name its variable as {"env": NAME}`)
		c.client_secret = env
	}
	// A configured token wins over a login, as in Rust.
	if oauth, _ := config["oauth"].(json.Boolean); oauth && count == 0 {
		c.oauth, c.header, c.prefix = true, "authorization", "Bearer "
		count += 1
	}
	if count == 0 do return {}, false
	c.credential = strings.concatenate({"mcp:", server})
	c.header, c.prefix = strings.clone(c.header), strings.clone(c.prefix)
	return c, true
}

// Bindings for the HTTP MCP servers of the merged configuration (see the top of this file).
// A declaration that is refused or ambiguous binds nothing; requests naming its credential
// are then refused as unbound.
@(private = "file")
load_mcp_credentials :: proc() {
	dir := data_dir()
	if dir == "" do return
	// The login store is guarded whenever it exists, whatever mcp.json says (it may hold
	// logins of servers no longer configured, or this file may not parse).
	defer oauth_open_store(dir)
	// The one MCP configuration: Rust's global settings mcpServers merged with mcp.json
	// (settings.odin), already parsed as strict JSON.
	parsed, parse_err := json.parse(transmute([]u8)mcp_servers_json(), .JSON, true, context.temp_allocator)
	if parse_err != nil do return
	servers, servers_ok := parsed.(json.Object)
	if !servers_ok do return
	scrub := make([dynamic]string, context.temp_allocator)
	for server, entry in servers {
		config, config_ok := entry.(json.Object)
		if !config_ok do continue
		url, url_ok := config["url"].(json.String)
		if !url_ok do continue
		if kind, has_kind := config["type"].(json.String); has_kind && kind != "http" do continue
		c, declared := mcp_credential(server, config)
		if !declared do continue
		mcp_credentials[strings.clone(server)] = {credential = c.credential, header = c.header, prefix = c.prefix, oauth = c.oauth, refusal = c.refusal}
		origin, origin_ok := url_origin(url)
		if c.refusal != "" || !origin_ok || !origin_allowed(origin) || c.credential in bindings do continue
		if c.oauth {
			client_secret := ""
			if c.client_secret != "" {
				if c.client_secret in bindings do continue
				append(&scrub, c.client_secret)
				client_secret, _ = os.lookup_env(c.client_secret, context.allocator)
			}
			if !bind(c.credential, url) do continue
			credential_headers[strings.clone(c.credential)] = "authorization"
			oauth_register(c.credential, url, client_secret)
			continue
		}
		if !bindable_header(c.header) || c.variable in bindings do continue
		append(&scrub, c.variable)
		claimed_variables[strings.clone(c.variable)] = true
		if !bind(c.credential, url) do continue
		credential_headers[strings.clone(c.credential)] = strings.clone(c.header)
		// Bound even when unset, so a request is refused as "not set" rather than "not bound".
		if value, found := os.lookup_env(c.variable, context.allocator); found && len(value) > 0 {
			secrets[strings.clone(c.credential)] = value
		}
	}
	for variable in scrub do scrub_env(variable)
}

// What became of each models.json provider's "apiKey": its credential, or why it is not bound.
Models_Credential :: struct {
	credential, refusal: string,
}
@(private = "file")
models_credentials: map[string]Models_Credential

// A provider name that can name a credential.
@(private = "file")
provider_name_ok :: proc(name: string) -> bool {
	if name == "" || len(name) > 64 do return false
	for ch in transmute([]u8)name {
		if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_' || ch == '.') do return false
	}
	return true
}

// Bindings for the models.json providers (see the top of this file).
@(private = "file")
load_models_credentials :: proc() {
	for provider, k in models_keys {
		credential := strings.concatenate({"models:", provider})
		refusal := ""
		origins := make([dynamic]string, context.temp_allocator)
		for url in k.origins {
			origin, ok := url_origin(url)
			if !ok || !origin_allowed(origin) {
				refusal = strings.concatenate({"its baseUrl ", url, " is not an https URL (plain HTTP only to this machine)"})
				break
			}
			append(&origins, url)
		}
		switch {
		case !provider_name_ok(provider):
			refusal = "its name is not a provider id (letters, digits, '-', '_', '.')"
		case strings.has_prefix(k.key, "!"):
			refusal = `its "apiKey" runs a command ("!..."), which prime-odin does not do: name an environment variable or give the key`
		case k.key in bindings || k.key in claimed_variables:
			refusal = strings.concatenate({`its "apiKey" names `, k.key, ", a credential bound to other origins; give this provider a key of its own"})
		case len(origins) == 0 && refusal == "":
			refusal = `its "apiKey" has no "baseUrl" to be sent to (a built-in provider's own key is its environment variable)`
		}
		if refusal == "" {
			for url in origins do bind(credential, url)
			// Set but empty is a missing key, never the variable's name (Rust).
			if value, found := os.lookup_env(k.key, context.allocator); found {
				if len(value) > 0 do secrets[strings.clone(credential)] = value
				scrub_env(k.key)
			} else {
				secrets[strings.clone(credential)] = k.key
			}
		}
		models_credentials[strings.clone(provider)] = {credential = credential, refusal = strings.clone(refusal)}
	}
}

// native/models-config's :credentials: {provider {:credential c} | {:credential c :error why}}.
models_credentials_janet :: proc() -> Janet {
	out := janet_table(i32(len(models_credentials)))
	for provider, c in models_credentials {
		entry := janet_table(2)
		janet_table_put(entry, jkeyword("credential"), jstring(c.credential))
		if c.refusal != "" do janet_table_put(entry, jkeyword("error"), jstring(c.refusal))
		janet_table_put(out, jstring(provider), janet_wrap_table(entry))
	}
	return janet_wrap_table(out)
}

// native/mcp-servers' :credentials: {server {:credential :header :prefix :oauth} | {:error}}.
mcp_credentials_janet :: proc() -> Janet {
	out := janet_table(i32(len(mcp_credentials)))
	for server, c in mcp_credentials {
		entry := janet_table(4)
		if c.refusal != "" {
			janet_table_put(entry, jkeyword("error"), jstring(c.refusal))
		} else {
			janet_table_put(entry, jkeyword("credential"), jstring(c.credential))
			janet_table_put(entry, jkeyword("header"), jstring(c.header))
			janet_table_put(entry, jkeyword("prefix"), jstring(c.prefix))
			janet_table_put(entry, jkeyword("oauth"), janet_wrap_boolean(c.oauth ? 1 : 0))
		}
		janet_table_put(out, jstring(server), janet_wrap_table(entry))
	}
	return janet_wrap_table(out)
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
	if oauth_uses(name) do return oauth_access(name)
	return secrets[name]
}

// Rust's Prime Inference scope key (pa-models prime_inference.rs scope_key): HMAC-SHA256
// over the team id, keyed by the credential, with Rust's domain separation. Janet learns the
// fingerprint a cache is stored under (Rust writes it to the cache file too), never the key.
// Only the Prime Inference credential has a scope: PRIME_API_KEY, or the name
// PRIME_INFERENCE_CREDENTIAL gives at startup (the tests' loopback key), so no other secret
// is ever used as an HMAC key for Janet.
// (native/credential-scope name team) -> lowercase hex, or nil when the credential is unset
// or is not the Prime Inference credential.
@(private = "file")
prime_inference_credential := "PRIME_API_KEY"

native_credential_scope :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	name, name_ok := jbytes(argv[0])
	team, team_ok := jbytes(argv[1])
	if !name_ok || !team_ok do janet_panic("native/credential-scope: expected (name team)")
	if name != prime_inference_credential do return janet_wrap_nil()
	secret, found := credential_secret(name)
	if !found || len(secret) == 0 do return janet_wrap_nil()
	message := strings.concatenate({"prime-agent:private-prime-authorization:v1\x00", team}, context.temp_allocator)
	tag: [32]u8
	hmac.sum(.SHA256, tag[:], transmute([]u8)message, transmute([]u8)secret)
	return jstring(string(hex.encode(tag[:], context.temp_allocator)))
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

// Whether an origin (url_origin's form) names this machine by its loopback host.
loopback_origin :: proc(origin: string) -> bool {
	_, _, rest := strings.partition(origin, "://")
	for host in ([?]string{"localhost:", "127.0.0.1:", "[::1]:"}) do if strings.has_prefix(rest, host) do return true
	return false
}

// Plain HTTP is only allowed to the local machine.
origin_allowed :: proc(origin: string) -> bool {
	return strings.has_prefix(origin, "https://") || strings.has_prefix(origin, "http://") && loopback_origin(origin)
}
