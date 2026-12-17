package main

// Credential bindings are a native security boundary: a secret is only sent to
// the origins it is bound to, whatever URL Janet asks for. Bindings come from
// these defaults and PRIME_CREDENTIAL_BINDINGS ("NAME=origin,origin;NAME=origin"),
// read once at startup so evaluated code cannot widen them.
// At startup each bound secret is copied from the environment variable of the same
// name into native memory and removed from the process environment, so Janet code
// (os/getenv, os/environ) and child processes never see it.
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
	// Children run as the same user: without this they could read the secrets from the
	// host's memory (/proc/<host>/mem) where ptrace is permitted. Reset by execve.
	linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
	return true
}

@(private = "file")
PR_SET_DUMPABLE :: 4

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
