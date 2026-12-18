package main

// OMP's OAuth logins, owned natively (ARCHITECTURE.md: credentials are native; Janet only
// names them). A small table derived from OMP's auth rules (packages/catalog/src/compat/
// rules/auth/anthropic.kdl, openai-codex.kdl) drives three things:
//   - startup (omp_data.odin): the first enabled plaintext `oauth` row of a provider in the
//     table is bound as "omp:<provider>" (its access token) to the provider's origins; an
//     access token within the provider's refresh window (KDL `refresh window-ms`, else
//     OMP's 60 s) is refreshed first. Later requests renew it the same way
//     ((native/credential-fresh name), called by agent/transport.janet before a transfer).
//   - refresh: OMP's refresh grant (token URL, JSON or form body, headers, scopes with the
//     invalid_scope retry), merged into the stored row as OMP's mergeRefreshedCredential
//     does (stored keys keep their order and bytes; access/refresh/expires and the
//     identity fields the response carries are replaced) and written back with OMP's
//     discipline for concurrent writers: the row is re-read first (another process may
//     have refreshed it already: then its token is adopted), OMP's refresh lease
//     (auth_credential_refresh_leases) is taken, and the write is a compare-and-set in a
//     write transaction (BEGIN IMMEDIATE; the row must still hold the data refreshed from).
//   - `omp login <provider>`: PKCE authorization-code flow (state, challenge and authorize
//     URL as OMP builds them), the code arriving at a loopback listener on OMP's callback
//     port or pasted on stdin (a redirect URL, `code#state` or the bare code), exchanged
//     here, and stored as OMP stores a login (oauth row upsert by identity key, API-key
//     rows of the provider retired). `omp login <provider> --api-key` reads a key from
//     stdin into an api_key row; `omp logout <provider>` retires the provider's rows as
//     OMP's "deleted by user". Rows are written plaintext, as OMP does where it has no OS
//     keychain (headless Linux); nothing here seals rows.
// No secret crosses into Janet: Janet starts a login and gets its URL and outcome
// ({:provider :row :email ...}), never a code, verifier or token.
// OMP_OAUTH_ENDPOINTS ("provider=origin;..." , HTTPS or loopback) moves a provider's
// authorize and token endpoints to another origin (tests use a loopback fixture); read
// once at startup and removed from the environment, like OMP_CREDENTIAL_BINDINGS.
import "base:runtime"
import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import curl "vendor:curl"

@(private = "file")
Oauth_Provider :: struct {
	id, name:         string,
	client_id:        string, // base64, as OMP's rules keep Anthropic's (decoded on use)
	client_id_b64:    bool,
	authorize_url:    string,
	scopes:           string,
	authorize_params: [][2]string,
	port:             int,
	port_env:         string,
	path:             string,
	redirect_uri:     string, // a fixed redirect URI; else http://localhost:<port><path>
	instructions:     string,
	token_url:        string,
	token_json:       bool,
	token_params:     [][2]string, // login exchange extras ({state})
	timeout_ms:       int,
	refresh_url:      string,
	refresh_json:     bool,
	refresh_headers:  [][2]string,
	refresh_scopes:   string,
	refresh_params:   [][2]string,
	window_ms:        i64,
	origins:          []string, // where the access token is sent
	anthropic_map:    bool, // token response identity paths (account.uuid, ...)
	codex_profile:    bool, // OMP's openai-codex-profile hook (JWT claims); token headers below
	token_env:        string, // the provider's token variable (catalog env), also a token of this kind
}

// Claude Code's axios version (OMP claude-code-fingerprint.ts), sent on Anthropic refreshes.
@(private = "file")
CLAUDE_CODE_AXIOS_VERSION :: "1.15.2"
// OMP's OAUTH_REFRESH_SKEW_MS: the default refresh window.
@(private = "file")
DEFAULT_WINDOW_MS :: 60_000
@(private = "file")
DEFAULT_TIMEOUT_MS :: 30_000
@(private = "file")
MAX_TOKEN_RESPONSE :: 1024 * 1024
// OMP's refresh lease: one minute covers a slow grant and a save.
@(private = "file")
LEASE_MS :: 60_000
@(private = "file")
LOGIN_WAIT :: 10 * time.Minute

@(private = "file")
OAUTH_PROVIDERS := [?]Oauth_Provider {
	{
		id = "anthropic",
		name = "Anthropic (Claude Pro/Max)",
		client_id = "OWQxYzI1MGEtZTYxYi00NGQ5LTg4ZWQtNTk0NGQxOTYyZjVl",
		client_id_b64 = true,
		authorize_url = "https://claude.ai/oauth/authorize",
		scopes = "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload",
		authorize_params = {{"code", "true"}},
		port = 54545,
		port_env = "PI_ANTHROPIC_OAUTH_CALLBACK_PORT",
		path = "/callback",
		instructions = "Complete login in your browser. If the browser cannot reach this machine, paste the final redirect URL or authorization code when prompted.",
		token_url = "https://api.anthropic.com/v1/oauth/token",
		token_json = true,
		token_params = {{"state", "{state}"}},
		refresh_url = "https://platform.claude.com/v1/oauth/token",
		refresh_json = true,
		refresh_headers = {{"Accept", "application/json, text/plain, */*"}, {"User-Agent", "axios/{claude_code_axios_version}"}},
		refresh_scopes = "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload user:plugins",
		window_ms = 300_000,
		origins = {"https://api.anthropic.com"},
		anthropic_map = true,
	},
	{
		id = "openai-codex",
		name = "ChatGPT Plus/Pro (Codex Subscription)",
		client_id = "app_EMoamEEZ73f0CkXaXp7hrann",
		authorize_url = "https://auth.openai.com/oauth/authorize",
		scopes = "openid profile email offline_access api.connectors.read api.connectors.invoke",
		authorize_params = {{"id_token_add_organizations", "true"}, {"codex_cli_simplified_flow", "true"}, {"originator", "omp"}},
		port = 1455,
		path = "/auth/callback",
		redirect_uri = "http://localhost:1455/auth/callback",
		instructions = "A browser window should open. Complete login to finish.",
		token_url = "https://auth.openai.com/oauth/token",
		timeout_ms = 15_000,
		refresh_url = "https://auth.openai.com/oauth/token",
		refresh_params = {{"refresh_reason", "{refresh_reason}"}},
		window_ms = DEFAULT_WINDOW_MS,
		origins = {"https://chatgpt.com"},
		codex_profile = true,
		token_env = "OPENAI_CODEX_OAUTH_TOKEN",
	},
}

@(private = "file")
oauth_provider :: proc(id: string) -> ^Oauth_Provider {
	for &p in OAUTH_PROVIDERS do if p.id == id do return &p
	return nil
}

// Whether OMP's oauth rows of this provider are used natively.
oauth_supported :: proc(provider: string) -> bool {
	return oauth_provider(provider) != nil
}

// The API origins a provider's access token is sent to (unless models.yml moves them).
oauth_origins :: proc(provider: string) -> []string {
	def := oauth_provider(provider)
	return def.origins if def != nil else nil
}

// Provider -> origin replacing its authorize and token endpoints' (OMP_OAUTH_ENDPOINTS).
@(private = "file")
endpoint_overrides: map[string]string

// Startup: OMP_OAUTH_ENDPOINTS, then scrubbed. False when malformed.
load_oauth_settings :: proc() -> bool {
	raw := os.get_env("OMP_OAUTH_ENDPOINTS", context.temp_allocator)
	scrub_env("OMP_OAUTH_ENDPOINTS")
	rest := raw
	for entry in strings.split_iterator(&rest, ";") {
		if strings.trim_space(entry) == "" do continue
		id, _, url := strings.partition(entry, "=")
		origin, ok := url_origin(strings.trim_space(url), context.allocator)
		if !ok || !origin_allowed(origin) || oauth_provider(strings.trim_space(id)) == nil do return false
		endpoint_overrides[strings.clone(strings.trim_space(id))] = origin
	}
	return true
}

// url with its origin replaced by the provider's override, if any.
@(private = "file")
endpoint :: proc(def: ^Oauth_Provider, url: string, allocator := context.allocator) -> string {
	origin, found := endpoint_overrides[def.id]
	if !found do return strings.clone(url, allocator)
	scheme_end := strings.index(url, "://")
	path_start := strings.index_byte(url[scheme_end + 3:], '/')
	path := url[scheme_end + 3 + path_start:] if path_start >= 0 else "/"
	return strings.concatenate({origin, path}, allocator)
}

@(private = "file")
client_id :: proc(def: ^Oauth_Provider, allocator := context.temp_allocator) -> string {
	if !def.client_id_b64 do return def.client_id
	decoded, err := base64.decode(def.client_id, allocator = allocator)
	return string(decoded) if err == nil else ""
}

@(private = "file")
template :: proc(text: string, vars: [][2]string, allocator := context.temp_allocator) -> string {
	out := text
	for v in vars {
		replaced, _ := strings.replace_all(out, strings.concatenate({"{", v[0], "}"}, context.temp_allocator), v[1], allocator)
		out = replaced
	}
	return out
}

now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// --- JSON in OMP's shapes ---------------------------------------------------------------

// One top-level member of a JSON object: its key and its value's raw text.
@(private = "file")
Json_Field :: struct {
	key, raw: string,
}

@(private = "file")
skip_space :: proc(s: string, i: int) -> int {
	j := i
	for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\r') do j += 1
	return j
}

// The index after the string starting at s[i] ('"'), or -1.
@(private = "file")
string_end :: proc(s: string, i: int) -> int {
	for j := i + 1; j < len(s); j += 1 {
		if s[j] == '\\' do j += 1
		else if s[j] == '"' do return j + 1
	}
	return -1
}

// The index after the value starting at s[i], or -1.
@(private = "file")
value_end :: proc(s: string, i: int) -> int {
	if i >= len(s) do return -1
	if s[i] == '"' do return string_end(s, i)
	depth := 0
	for j := i; j < len(s); j += 1 {
		switch s[j] {
		case '"':
			end := string_end(s, j)
			if end < 0 do return -1
			j = end - 1
		case '{', '[':
			depth += 1
		case '}', ']':
			if depth == 0 do return j
			depth -= 1
			if depth == 0 do return j + 1
		case ',', ' ', '\t', '\n', '\r':
			if depth == 0 do return j
		}
	}
	return len(s) if depth == 0 else -1
}

// The members of a JSON object in their order (OMP's rows are JSON.stringify output, whose
// key order a rewrite keeps). Values stay raw text; nested values are kept as they are.
@(private = "file")
json_fields :: proc(text: string, allocator := context.temp_allocator) -> (fields: [dynamic]Json_Field, ok: bool) {
	if _, err := json.parse_string(text, allocator = context.temp_allocator); err != nil do return
	fields = make([dynamic]Json_Field, allocator)
	i := skip_space(text, 0)
	if i >= len(text) || text[i] != '{' do return
	i = skip_space(text, i + 1)
	if i < len(text) && text[i] == '}' do return fields, true
	for i < len(text) && text[i] == '"' {
		end := string_end(text, i)
		if end < 0 do return
		key, key_err := json.parse_string(text[i:end], allocator = allocator)
		if key_err != nil do return
		i = skip_space(text, end)
		if i >= len(text) || text[i] != ':' do return
		i = skip_space(text, i + 1)
		vend := value_end(text, i)
		if vend < 0 do return
		append(&fields, Json_Field{key.(json.String) or_else "", text[i:vend]})
		i = skip_space(text, vend)
		if i < len(text) && text[i] == ',' {
			i = skip_space(text, i + 1)
			continue
		}
		return fields, i < len(text) && text[i] == '}'
	}
	return
}

@(private = "file")
field_raw :: proc(fields: []Json_Field, key: string) -> (string, bool) {
	for f in fields do if f.key == key do return f.raw, true
	return "", false
}

@(private = "file")
field_string :: proc(fields: []Json_Field, key: string) -> string {
	raw, found := field_raw(fields, key)
	if !found do return ""
	value, err := json.parse_string(raw, allocator = context.temp_allocator)
	return value.(json.String) or_else "" if err == nil else ""
}

@(private = "file")
field_number :: proc(fields: []Json_Field, key: string) -> (i64, bool) {
	raw, found := field_raw(fields, key)
	if !found do return 0, false
	value, err := json.parse_string(raw, parse_integers = true, allocator = context.temp_allocator)
	if err != nil do return 0, false
	#partial switch v in value {
	case json.Integer: return v, true
	case json.Float: return i64(v), true
	}
	return 0, false
}

// Replaces the member's value where it is, else appends it (JS property order).
@(private = "file")
set_field :: proc(fields: ^[dynamic]Json_Field, key, raw: string) {
	for &f in fields do if f.key == key {
		f.raw = raw
		return
	}
	append(fields, Json_Field{key, raw})
}

// JSON.stringify of a string.
@(private = "file")
json_quote :: proc(s: string, allocator := context.temp_allocator) -> string {
	digits := "0123456789abcdef"
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	for ch in transmute([]u8)s {
		switch ch {
		case '"': strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case '\t': strings.write_string(&b, `\t`)
		case 0x08: strings.write_string(&b, `\b`)
		case 0x0c: strings.write_string(&b, `\f`)
		case:
			if ch < 0x20 {
				strings.write_string(&b, `\u00`)
				strings.write_byte(&b, digits[ch >> 4])
				strings.write_byte(&b, digits[ch & 15])
			} else do strings.write_byte(&b, ch)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
json_int :: proc(n: i64, allocator := context.temp_allocator) -> string {
	buf: [32]u8
	return strings.clone(strconv.write_int(buf[:], n, 10), allocator)
}

@(private = "file")
json_object :: proc(fields: []Json_Field, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '{')
	for f, i in fields {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, json_quote(f.key))
		strings.write_byte(&b, ':')
		strings.write_string(&b, f.raw)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// A dot path ("account.uuid") into a parsed body.
@(private = "file")
json_path :: proc(body: json.Value, path: string) -> json.Value {
	current := body
	rest := path
	for segment in strings.split_iterator(&rest, ".") {
		object, is_object := current.(json.Object)
		if !is_object do return nil
		current = object[segment]
	}
	return current
}

// OMP's scalarString: a non-empty string, or a finite number in JS's notation.
@(private = "file")
scalar :: proc(value: json.Value) -> (string, bool) {
	#partial switch v in value {
	case json.String:
		return v, len(v) > 0
	case json.Integer:
		return json_int(v), true
	case json.Float:
		if v == f64(i64(v)) do return json_int(i64(v)), true
		buf: [64]u8
		return strings.clone(strconv.write_float(buf[:], v, 'g', -1, 64), context.temp_allocator), true
	}
	return "", false
}

@(private = "file")
number :: proc(value: json.Value) -> (f64, bool) {
	#partial switch v in value {
	case json.Integer: return f64(v), true
	case json.Float: return v, true
	}
	return 0, false
}

// An unverified JWT payload (OMP decodeJwt); nil for anything else.
@(private = "file")
jwt_payload :: proc(token: string) -> json.Object {
	parts := strings.split(token, ".", context.temp_allocator)
	if len(parts) != 3 do return nil
	text, _ := strings.replace_all(parts[1], "-", "+", context.temp_allocator)
	text, _ = strings.replace_all(text, "_", "/", context.temp_allocator)
	for len(text) % 4 != 0 do text = strings.concatenate({text, "="}, context.temp_allocator)
	decoded, err := base64.decode(text, allocator = context.temp_allocator)
	if err != nil do return nil
	value, parse_err := json.parse(decoded, allocator = context.temp_allocator)
	if parse_err != nil do return nil
	return value.(json.Object) or_else nil
}

// --- Token endpoint -----------------------------------------------------------------------

@(private = "file")
collect_token :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	body := (^[dynamic]u8)(user)
	n := int(size * count)
	if len(body) + n > MAX_TOKEN_RESPONSE do return 0
	append(body, ..data[:n])
	return c.size_t(n)
}

// application/x-www-form-urlencoded as URLSearchParams writes it.
@(private = "file")
form_encode :: proc(b: ^strings.Builder, s: string) {
	digits := "0123456789ABCDEF"
	for ch in transmute([]u8)s {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '*', '-', '.', '_':
			strings.write_byte(b, ch)
		case ' ':
			strings.write_byte(b, '+')
		case:
			strings.write_byte(b, '%')
			strings.write_byte(b, digits[ch >> 4])
			strings.write_byte(b, digits[ch & 15])
		}
	}
}

@(private = "file")
form_decode :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		switch {
		case s[i] == '+':
			strings.write_byte(&b, ' ')
		case s[i] == '%' && i + 2 < len(s):
			value, ok := strconv.parse_int(s[i + 1:i + 3], 16)
			if ok {
				strings.write_byte(&b, u8(value))
				i += 2
			} else do strings.write_byte(&b, '%')
		case:
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
query_param :: proc(query, name: string) -> (string, bool) {
	rest := query
	for pair in strings.split_iterator(&rest, "&") {
		key, _, value := strings.partition(pair, "=")
		if form_decode(key) == name do return form_decode(value), true
	}
	return "", false
}

// A token-style POST of params (string values) as JSON or a form, as OMP's
// postTokenRequest. Response bodies are capped; the status and body are returned.
@(private = "file")
token_post :: proc(url: string, params: [][2]string, as_json: bool, headers: [][2]string, timeout_ms: int) -> (status: int, body: string, err: string) {
	origin, ok := url_origin(url)
	if !ok || !origin_allowed(origin) do return 0, "", strings.concatenate({"token URL not allowed: ", url})
	if !curl_init() do return 0, "", "libcurl initialization failed"
	payload := strings.builder_make(context.temp_allocator)
	if as_json do strings.write_byte(&payload, '{')
	for p, i in params {
		if as_json {
			if i > 0 do strings.write_byte(&payload, ',')
			strings.write_string(&payload, json_quote(p[0]))
			strings.write_byte(&payload, ':')
			strings.write_string(&payload, json_quote(p[1]))
		} else {
			if i > 0 do strings.write_byte(&payload, '&')
			form_encode(&payload, p[0])
			strings.write_byte(&payload, '=')
			form_encode(&payload, p[1])
		}
	}
	if as_json do strings.write_byte(&payload, '}')
	data := strings.to_string(payload)
	e := curl.easy_init()
	if e == nil do return 0, "", "cannot start a request"
	defer curl.easy_cleanup(e)
	list: ^curl.slist
	defer curl.slist_free_all(list)
	for h in headers {
		list = curl.slist_append(list, strings.clone_to_cstring(strings.concatenate({h[0], ": ", h[1]}, context.temp_allocator), context.temp_allocator))
	}
	list = curl.slist_append(list, "Content-Type: application/json" if as_json else "Content-Type: application/x-www-form-urlencoded")
	received := make([dynamic]u8, context.temp_allocator)
	error_buffer: [curl.ERROR_SIZE]u8
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .TIMEOUT_MS, c.long(timeout_ms if timeout_ms > 0 else DEFAULT_TIMEOUT_MS))
	curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(e, .HTTPHEADER, list)
	curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(data)))
	curl.easy_setopt(e, .COPYPOSTFIELDS, raw_data(data))
	curl.easy_setopt(e, .WRITEFUNCTION, collect_token)
	curl.easy_setopt(e, .WRITEDATA, &received)
	curl.easy_setopt(e, .ERRORBUFFER, &error_buffer[0])
	code := curl.easy_perform(e)
	if code != .E_OK {
		detail := string(cstring(&error_buffer[0]))
		return 0, "", strings.concatenate({"request to ", url, " failed: ", detail if detail != "" else string(curl.easy_strerror(code))})
	}
	response_code: c.long
	curl.easy_getinfo(e, .RESPONSE_CODE, &response_code)
	return int(response_code), string(received[:]), ""
}

// The members OMP's mapCredentials (+ the provider's credential map) gives a token
// response, in its order: access, refresh, expires, then the identity fields present.
// login: the login map (organization fields too); previous_refresh: kept when a refresh
// response does not rotate it.
@(private = "file")
map_token :: proc(def: ^Oauth_Provider, body: json.Value, login: bool, previous_refresh: string) -> (fields: [dynamic]Json_Field, access: string, expires: i64, err: string) {
	fields = make([dynamic]Json_Field, context.temp_allocator)
	access, _ = scalar(json_path(body, "access_token"))
	if access == "" do return fields, "", 0, strings.concatenate({def.id, " token response missing access token"})
	refresh, has_refresh := scalar(json_path(body, "refresh_token"))
	if !has_refresh do refresh = previous_refresh
	seconds, has_seconds := number(json_path(body, "expires_in"))
	if !has_seconds do return fields, "", 0, strings.concatenate({def.id, " token response missing expires_in"})
	expires = now_ms() + i64(seconds * 1000)
	append(&fields, Json_Field{"access", json_quote(access)}, Json_Field{"refresh", json_quote(refresh)}, Json_Field{"expires", json_int(expires)})
	if def.anthropic_map {
		paths := [?][2]string{{"email", "account.email_address"}, {"accountId", "account.uuid"}, {"orgId", "organization.uuid"}, {"orgName", "organization.name"}, {"scope", "scope"}}
		for p in paths {
			if !login && (p[0] == "orgId" || p[0] == "orgName" || p[0] == "scope") do continue
			if value, ok := scalar(json_path(body, p[1])); ok do append(&fields, Json_Field{p[0], json_quote(value)})
		}
		if refresh_seconds, ok := number(json_path(body, "refresh_token_expires_in")); ok {
			append(&fields, Json_Field{"refreshExpires", json_int(now_ms() + i64(refresh_seconds * 1000))})
		}
	}
	if def.codex_profile {
		// openai-codex-profile: identity from the access token's (or id_token's) claims.
		claims := jwt_payload(access)
		id_claims: json.Object
		if id_token, ok := json_path(body, "id_token").(json.String); ok do id_claims = jwt_payload(id_token)
		claim :: proc(a, b: json.Object, group, key: string) -> string {
			for payload in ([2]json.Object{a, b}) {
				if payload == nil do continue
				if value, ok := json_path(payload[group], key).(json.String); ok && value != "" do return value
			}
			return ""
		}
		account := claim(claims, id_claims, "https://api.openai.com/auth", "chatgpt_account_id")
		email := strings.to_lower(strings.trim_space(claim(claims, id_claims, "https://api.openai.com/profile", "email")), context.temp_allocator)
		plan := strings.to_lower(strings.trim_space(claim(claims, id_claims, "https://api.openai.com/auth", "chatgpt_plan_type")), context.temp_allocator)
		if login && account == "" && email == "" do return fields, "", 0, "Failed to extract account identity from token"
		if account != "" do set_field(&fields, "accountId", json_quote(account))
		if email != "" do set_field(&fields, "email", json_quote(email))
		if login && account != "" do set_field(&fields, "orgId", json_quote(account))
		if login && plan != "" do set_field(&fields, "orgName", json_quote(plan))
	}
	return fields, access, expires, ""
}

// OMP's token error text: "<provider> token refresh failed: <status> <body>".
@(private = "file")
token_failure :: proc(def: ^Oauth_Provider, what: string, status: int, body: string) -> string {
	return strings.concatenate({def.id, " ", what, " failed: ", json_int(i64(status)), " ", body[:min(len(body), 500)]})
}

// One refresh grant (OMP engine/refresh.ts): the stored row's fields -> the merged row.
// recovery: the provider refused the access token (OMP's "auth-recovery" refresh reason).
@(private = "file")
refresh_grant :: proc(def: ^Oauth_Provider, stored: []Json_Field, recovery := false) -> (merged: [dynamic]Json_Field, access: string, expires: i64, err: string) {
	refresh := field_string(stored, "refresh")
	if refresh == "" do return nil, "", 0, strings.concatenate({def.id, " credentials are missing refresh; sign in again (omp login ", def.id, ")"})
	vars := [?][2]string{{"claude_code_axios_version", CLAUDE_CODE_AXIOS_VERSION}, {"refresh_reason", "unauthorized_recovery" if recovery else "proactive_expiry"}}
	headers := make([dynamic][2]string, context.temp_allocator)
	for h in def.refresh_headers do append(&headers, [2]string{h[0], template(h[1], vars[:])})
	url := endpoint(def, def.refresh_url, context.temp_allocator)
	scope := def.refresh_scopes
	status: int
	body, post_err: string
	for {
		params := make([dynamic][2]string, context.temp_allocator)
		append(&params, [2]string{"grant_type", "refresh_token"}, [2]string{"refresh_token", refresh}, [2]string{"client_id", client_id(def)})
		if scope != "" do append(&params, [2]string{"scope", scope})
		if organization := field_string(stored, "activeOrganizationId"); organization != "" do append(&params, [2]string{"organization_id", organization})
		for p in def.refresh_params do append(&params, [2]string{p[0], template(p[1], vars[:])})
		status, body, post_err = token_post(url, params[:], def.refresh_json, headers[:], def.timeout_ms)
		if post_err != "" do return nil, "", 0, post_err
		// A grant from before a requested scope existed is refused whole; without `scope`
		// the server reissues the scopes it holds (RFC 6749 §6).
		if status == 400 && scope != "" && strings.contains(body, "invalid_scope") {
			scope = ""
			continue
		}
		break
	}
	if status < 200 || status >= 300 do return nil, "", 0, token_failure(def, "token refresh", status, body)
	parsed, parse_err := json.parse_string(body, allocator = context.temp_allocator)
	if parse_err != nil do return nil, "", 0, token_failure(def, "token refresh", status, body)
	refreshed, new_access, new_expires, map_err := map_token(def, parsed, false, refresh)
	if map_err != "" do return nil, "", 0, map_err
	// mergeRefreshedCredential: the stored row with the refreshed values over it.
	merged = make([dynamic]Json_Field, context.temp_allocator)
	append(&merged, ..stored)
	for f in refreshed {
		switch f.key {
		case "refreshExpires":
			// A refresh can only bring a known end of the grant forward.
			if current, has := field_number(stored[:], "refreshExpires"); has {
				next, _ := field_number(refreshed[:], "refreshExpires")
				set_field(&merged, "refreshExpires", json_int(min(current, next)))
			}
		case:
			set_field(&merged, f.key, f.raw)
		}
	}
	return merged, new_access, new_expires, ""
}

// --- agent.db -------------------------------------------------------------------------

@(private = "file")
SQL_NOW :: "CAST(strftime('%s','now') AS INTEGER)"

// OMP's auth_credentials schema (sqlite-credential-store.ts), for an agent.db a login
// creates; OMP migrates the rest of its schema when it next opens the file.
@(private = "file")
SCHEMA := [?]string {
	"CREATE TABLE IF NOT EXISTS auth_credentials (id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, credential_type TEXT NOT NULL, data TEXT NOT NULL, salt TEXT DEFAULT NULL, disabled_cause TEXT DEFAULT NULL, identity_key TEXT DEFAULT NULL, created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)), updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)))",
	"CREATE INDEX IF NOT EXISTS idx_auth_provider ON auth_credentials(provider)",
	"CREATE INDEX IF NOT EXISTS idx_auth_provider_identity ON auth_credentials(provider, identity_key) WHERE identity_key IS NOT NULL",
}

@(private = "file")
LEASE_SCHEMA := [?]string {
	"CREATE TABLE IF NOT EXISTS auth_credential_refresh_leases (credential_id INTEGER PRIMARY KEY, owner TEXT NOT NULL, expires_at_ms INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
	"CREATE INDEX IF NOT EXISTS idx_auth_credential_refresh_leases_expires ON auth_credential_refresh_leases(expires_at_ms)",
}

@(private = "file")
exec :: proc(db: ^Sqlite, sql: string, params: ..Sql_Value) -> string {
	_, err := sqlite_query(db, sql, params, context.temp_allocator)
	return err
}

// The row's data when it is an enabled plaintext oauth row.
@(private = "file")
read_oauth_row :: proc(db: ^Sqlite, row: i64) -> (data: string, err: string) {
	result, query_err := sqlite_query(db, "SELECT credential_type, data, salt, disabled_cause FROM auth_credentials WHERE id = ?1", []Sql_Value{row}, context.temp_allocator)
	if query_err != "" do return "", query_err
	if len(result.rows) == 0 do return "", "the credential row is gone (signed out?)"
	r := result.rows[0]
	if _, disabled := r[3].(string); disabled do return "", "the credential row was disabled"
	if r[2] != nil do return "", "the credential row is now sealed"
	if (r[0].(string) or_else "") != "oauth" do return "", "the credential row is no longer an oauth login"
	return r[1].(string) or_else "", ""
}

@(private = "file")
lease_owner :: proc() -> string {
	random: [8]u8
	crypto.rand_bytes(random[:])
	return strings.concatenate({"omp-native:", json_int(i64(posix.getpid())), ":", string(hex.encode(random[:], context.temp_allocator))}, context.temp_allocator)
}

// OMP's tryAcquireCredentialRefreshLease.
@(private = "file")
acquire_lease :: proc(db: ^Sqlite, row: i64, owner: string) -> (bool, string) {
	for sql in LEASE_SCHEMA do if err := exec(db, sql); err != "" do return false, err
	now := now_ms()
	if err := exec(db, "INSERT INTO auth_credential_refresh_leases (credential_id, owner, expires_at_ms, updated_at) VALUES (?1, ?2, ?3, " + SQL_NOW + ") ON CONFLICT(credential_id) DO UPDATE SET owner = excluded.owner, expires_at_ms = excluded.expires_at_ms, updated_at = excluded.updated_at WHERE auth_credential_refresh_leases.expires_at_ms <= ?4", row, owner, now + LEASE_MS, now); err != "" do return false, err
	result, err := sqlite_query(db, "SELECT owner FROM auth_credential_refresh_leases WHERE credential_id = ?1", []Sql_Value{row}, context.temp_allocator)
	if err != "" do return false, err
	return len(result.rows) == 1 && (result.rows[0][0].(string) or_else "") == owner, ""
}

@(private = "file")
release_lease :: proc(db: ^Sqlite, row: i64, owner: string) {
	exec(db, "DELETE FROM auth_credential_refresh_leases WHERE credential_id = ?1 AND owner = ?2", row, owner)
}

// The work of one refresh, on any thread: what it reads and what it produces.
@(private = "file")
Refresh_Job :: struct {
	def:     ^Oauth_Provider,
	db_path: string,
	row:     i64,
	name:    string,
	// refused: the access token the provider answered 401 to (heap; zeroed when done).
	// The row is then renewed even when it looks fresh, unless it holds another token
	// already (a peer renewed it: adopted), as OMP's forceRefresh with rejectedAccessToken.
	refused: string,
	// out (heap)
	data:    string,
	access:  string,
	expires: i64,
	err:     string,
}

// Renews the row's access token unless it is fresh already (another process may have
// renewed it: then that token is adopted). See the top of this file for the discipline.
@(private = "file")
refresh_row :: proc(job: ^Refresh_Job) {
	def := job.def
	db, open_err := sqlite_open(job.db_path, writable = true)
	if open_err != "" {
		job.err = strings.concatenate({"agent.db could not be opened for writing: ", open_err})
		return
	}
	defer sqlite_close(db)
	owner := lease_owner()
	deadline := time.time_add(time.now(), 30 * time.Second)
	for {
		data, read_err := read_oauth_row(db, job.row)
		if read_err != "" {
			job.err = strings.clone(read_err)
			return
		}
		fields, ok := json_fields(data)
		if !ok {
			job.err = strings.clone("the stored oauth row is not a JSON object")
			return
		}
		expires, _ := field_number(fields[:], "expires")
		stored_access := field_string(fields[:], "access")
		if job.refused != "" ? stored_access != job.refused : expires - now_ms() > def.window_ms {
			job.data = strings.clone(data)
			job.access = strings.clone(field_string(fields[:], "access"))
			job.expires = expires
			return
		}
		acquired, lease_err := acquire_lease(db, job.row, owner)
		if lease_err != "" {
			job.err = strings.concatenate({"agent.db refresh lease: ", lease_err})
			return
		}
		if !acquired {
			// Another process refreshes this row: wait for its result.
			if time.diff(time.now(), deadline) <= 0 {
				job.err = strings.clone("another process holds the refresh of this login")
				return
			}
			time.sleep(200 * time.Millisecond)
			continue
		}
		defer release_lease(db, job.row, owner)
		merged, access, new_expires, grant_err := refresh_grant(def, fields[:], job.refused != "")
		if grant_err != "" {
			job.err = strings.clone(grant_err)
			return
		}
		new_data := json_object(merged[:], context.temp_allocator)
		// Compare-and-set: written only over the data refreshed from.
		if err := exec(db, "BEGIN IMMEDIATE"); err != "" {
			job.err = strings.concatenate({"agent.db write: ", err})
			return
		}
		current, current_err := read_oauth_row(db, job.row)
		if current_err != "" || current != data {
			exec(db, "ROLLBACK")
			job.err = strings.clone(current_err if current_err != "" else "the login changed while it was refreshed; refresh again")
			return
		}
		if err := exec(db, "UPDATE auth_credentials SET data = ?1, updated_at = " + SQL_NOW + " WHERE id = ?2", new_data, job.row); err != "" {
			exec(db, "ROLLBACK")
			job.err = strings.concatenate({"agent.db write: ", err})
			return
		}
		if err := exec(db, "COMMIT"); err != "" {
			exec(db, "ROLLBACK")
			job.err = strings.concatenate({"agent.db write: ", err})
			return
		}
		job.data = strings.clone(new_data)
		job.access = strings.clone(access)
		job.expires = new_expires
		return
	}
}

// --- Live logins --------------------------------------------------------------------------

@(private = "file")
Oauth_Live :: struct {
	def:        ^Oauth_Provider,
	db_path:    string,
	row:        i64,
	expires:    i64,
	refreshing: bool,
	account:    string, // the row's accountId (Claude Code's metadata.user_id), heap
}

// By credential name ("omp:<provider>"); main thread only.
@(private = "file")
oauth_live: map[string]^Oauth_Live

// Startup: an oauth row's access token to bind, refreshed first when due. warning: the
// refresh failed but the stored token is still valid (bound until it expires).
oauth_startup_token :: proc(provider: string, row: i64, data, db_path: string) -> (access: string, expires: i64, warning, err: string) {
	def := oauth_provider(provider)
	if def == nil do return "", 0, "", strings.concatenate({"oauth credentials of ", provider, " are not supported natively"}, context.temp_allocator)
	fields, ok := json_fields(data)
	if !ok do return "", 0, "", "oauth row data is not a JSON object"
	access = field_string(fields[:], "access")
	expires, _ = field_number(fields[:], "expires")
	if access == "" do return "", 0, "", "oauth row without an access token"
	if expires - now_ms() > def.window_ms do return access, expires, "", ""
	job := Refresh_Job{def = def, db_path = db_path, row = row}
	refresh_row(&job)
	if job.err == "" do return job.access, job.expires, "", ""
	if expires > now_ms() do return access, expires, strings.concatenate({"could not be refreshed (", job.err, "); its token is used until it expires"}, context.temp_allocator), ""
	return "", 0, "", strings.concatenate({"expired and could not be refreshed: ", job.err}, context.temp_allocator)
}

// Startup: the bound credential name now renews itself (native/credential-fresh).
oauth_register :: proc(name, provider, db_path: string, row, expires: i64, data: string) {
	live := new(Oauth_Live)
	live^ = {oauth_provider(provider), strings.clone(db_path), row, expires, false, ""}
	if fields, ok := json_fields(data); ok do live.account = strings.clone(field_string(fields[:], "accountId"))
	oauth_live[strings.clone(name)] = live
}

// (native/claude-code-user-id name install-id session-id) -> Claude Code's metadata.user_id
// for an Anthropic OAuth request (OMP anthropic-identity.ts generateClaudeJsonUserId):
// {"device_id","account_uuid"?,"session_id"} with the device id derived from OMP's install
// id and the login's account (deriveClaudeDeviceId); the account is the bound login's.
native_claude_code_user_id :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 3)
	name, name_ok := jbytes(argv[0])
	install, install_ok := jbytes(argv[1])
	session, session_ok := jbytes(argv[2])
	if !name_ok || !install_ok || !session_ok do janet_panic("native/claude-code-user-id: expected bytes")
	account := ""
	if live, found := oauth_live[name]; found do account = live.account
	seed := strings.concatenate({"omp-claude-device-id-v2\x00", install, "\x00", account}, context.temp_allocator) if account != "" else strings.concatenate({"omp-claude-device-id-v1:", install}, context.temp_allocator)
	device := string(hex.encode(hash.hash_string(.SHA256, seed, context.temp_allocator), context.temp_allocator))
	account_field := strings.concatenate({",\"account_uuid\":", json_quote(account)}, context.temp_allocator) if account != "" else ""
	return jstring(strings.concatenate({"{\"device_id\":", json_quote(device), account_field, ",\"session_id\":", json_quote(session), "}"}, context.temp_allocator))
}

// The bound login's access-token expiry (epoch ms), if name is an oauth login.
oauth_expires :: proc(name: string) -> (i64, bool) {
	live, found := oauth_live[name]
	if !found do return 0, false
	return live.expires, true
}

@(private = "file")
refresh_work :: proc(data: rawptr) {
	refresh_row((^Refresh_Job)(data))
}

@(private = "file")
refresh_done :: proc(data: rawptr, resumed: bool) -> Janet {
	job := (^Refresh_Job)(data)
	result := janet_wrap_nil()
	if live, found := oauth_live[job.name]; found {
		live.refreshing = false
		if job.err == "" {
			replace_credential_secret(job.name, job.access)
			live.expires = job.expires
			if fields, ok := json_fields(job.data); ok {
				if account := field_string(fields[:], "accountId"); account != "" && account != live.account {
					delete(live.account)
					live.account = strings.clone(account)
				}
			}
		} else if job.refused != "" || live.expires <= now_ms() {
			result = jstring(strings.concatenate({job.name, " could not be refreshed: ", job.err}, context.temp_allocator))
		}
	}
	mem.zero_slice(transmute([]u8)job.refused)
	delete(job.refused)
	if len(job.access) > 0 do mem.zero_slice(transmute([]u8)job.access)
	delete(job.data)
	delete(job.access)
	delete(job.err)
	delete(job.name)
	free(job)
	return result
}

// (native/credential-fresh name &opt refused) -> nil, or why an expired login could not
// be renewed. Renews an oauth login's access token within its refresh window (on a
// thread; the calling fiber waits); anything else returns at once. With refused (the
// provider answered 401 to the token, agent/transport.janet) the login is renewed now
// whatever its expiry, once: nil means its token changed and the request may be retried;
// anything that is not a renewable login answers why not.
native_credential_fresh :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 1, 2)
	name, ok := jbytes(argv[0])
	if !ok do return janet_wrap_nil()
	refused := argc > 1 && janet_truthy(argv[1]) != 0
	live, found := oauth_live[name]
	if refused {
		if !found do return jstring("not an OAuth login")
		if live.refreshing do return jstring("its refresh is already running")
	} else if !found || live.refreshing || live.expires - now_ms() > live.def.window_ms {
		// While a refresh runs the current token stays valid (the window is before expiry).
		return janet_wrap_nil()
	}
	live.refreshing = true
	job := new(Refresh_Job)
	job^ = {def = live.def, db_path = live.db_path, row = live.row, name = strings.clone(name)}
	if refused {
		secret, _ := credential_secret(name)
		job.refused = strings.clone(secret)
	}
	await_thread(refresh_work, refresh_done, job)
}

// Request headers an access token implies (sent with it, never seen by Janet): a Codex
// token's ChatGPT account (OMP getCodexAccountId: chatgpt-account-id) and its workspace's
// data residency (getCodexResidency: x-openai-internal-codex-residency, unless the request
// names one; an unconstrained account sends none). name: the bound credential, an oauth
// login ("omp:<provider>") or the provider's token variable.
Token_Header :: struct {
	name, value:  string,
	caller_wins:  bool, // a request header of the same name is kept instead
}

token_headers :: proc(name, secret: string, allocator := context.temp_allocator) -> []Token_Header {
	def: ^Oauth_Provider
	if live, found := oauth_live[name]; found do def = live.def
	for &p in OAUTH_PROVIDERS do if p.token_env != "" && p.token_env == name do def = &p
	if def == nil || !def.codex_profile do return nil
	auth, _ := jwt_payload(secret)["https://api.openai.com/auth"].(json.Object)
	if auth == nil do return nil
	out := make([dynamic]Token_Header, allocator)
	if account, ok := auth["chatgpt_account_id"].(json.String); ok && account != "" {
		append(&out, Token_Header{"chatgpt-account-id", strings.clone(account, allocator), false})
	}
	// The first present claim is authoritative (data residency, then compute residency).
	for claim in ([?]string{"chatgpt_data_residency", "chatgpt_compute_residency"}) {
		value, ok := auth[claim].(json.String)
		if !ok || strings.trim_space(value) == "" do continue
		residency := strings.trim_space(value)
		if strings.to_lower(residency, context.temp_allocator) != "no_constraint" {
			append(&out, Token_Header{"x-openai-internal-codex-residency", strings.clone(residency, allocator), true})
		}
		break
	}
	return out[:]
}

// --- Writing logins -------------------------------------------------------------------------

@(private = "file")
open_store :: proc(path: string) -> (db: ^Sqlite, err: string) {
	if path == "" do return nil, "OMP's agent directory is unknown"
	if mkdir_err := os.make_directory_all(os.dir(path)); mkdir_err != nil && !os.exists(os.dir(path)) {
		return nil, "cannot create OMP's agent directory"
	}
	db, err = sqlite_open(path, writable = true)
	if err != "" do return nil, err
	for sql in SCHEMA {
		if schema_err := exec(db, sql); schema_err != "" {
			sqlite_close(db)
			return nil, schema_err
		}
	}
	return db, ""
}

// OMP's identity key for an org-scoped login (both providers here are): email (with the
// org), else the account (with the org), else the org.
@(private = "file")
identity_key :: proc(fields: []Json_Field) -> Sql_Value {
	email := strings.to_lower(strings.trim_space(field_string(fields, "email")), context.temp_allocator)
	org := strings.trim_space(field_string(fields, "orgId"))
	account := strings.trim_space(field_string(fields, "accountId"))
	base := strings.concatenate({"email:", email}, context.temp_allocator) if email != "" else (strings.concatenate({"account:", account}, context.temp_allocator) if account != "" else "")
	switch {
	case base != "" && org != "": return strings.concatenate({base, "|org:", org}, context.temp_allocator)
	case base != "": return base
	case org != "": return strings.concatenate({"org:", org}, context.temp_allocator)
	}
	return nil
}

// OMP's upsertAuthCredential for an oauth login: the provider's API-key rows retired, the
// active login of the same identity updated in place (others of it retired), else a new row.
@(private = "file")
store_login :: proc(path, provider, data: string, key: Sql_Value) -> (row: i64, err: string) {
	db, open_err := open_store(path)
	if open_err != "" do return 0, open_err
	defer sqlite_close(db)
	if begin_err := exec(db, "BEGIN IMMEDIATE"); begin_err != "" do return 0, begin_err
	fail :: proc(db: ^Sqlite, err: string) -> (i64, string) {
		exec(db, "ROLLBACK")
		return 0, err
	}
	if e := exec(db, "UPDATE auth_credentials SET disabled_cause = 'replaced by oauth login', updated_at = " + SQL_NOW + " WHERE provider = ?1 AND credential_type = 'api_key' AND disabled_cause IS NULL", provider); e != "" do return fail(db, e)
	existing, query_err := sqlite_query(db, "SELECT id, identity_key, data, salt FROM auth_credentials WHERE provider = ?1 AND credential_type = 'oauth' AND disabled_cause IS NULL ORDER BY id", []Sql_Value{provider}, context.temp_allocator)
	if query_err != "" do return fail(db, query_err)
	target: i64
	if wanted, has_key := key.(string); has_key {
		for r in existing.rows {
			stored := r[1].(string) or_else ""
			if stored == "" && r[3] == nil {
				if fields, ok := json_fields(r[2].(string) or_else ""); ok do stored = identity_key(fields[:]).(string) or_else ""
			}
			if stored != wanted do continue
			if target == 0 {
				target = r[0].(i64) or_else 0
				continue
			}
			if e := exec(db, "UPDATE auth_credentials SET disabled_cause = 'replaced by newer credential', updated_at = " + SQL_NOW + " WHERE id = ?1 AND disabled_cause IS NULL", r[0]); e != "" do return fail(db, e)
		}
	}
	if target != 0 {
		if e := exec(db, "UPDATE auth_credentials SET credential_type = 'oauth', data = ?1, salt = NULL, identity_key = ?2, updated_at = " + SQL_NOW + " WHERE id = ?3", data, key, target); e != "" do return fail(db, e)
	} else {
		inserted, e := sqlite_query(db, "INSERT INTO auth_credentials (provider, credential_type, data, salt, identity_key, created_at, updated_at) VALUES (?1, 'oauth', ?2, NULL, ?3, " + SQL_NOW + ", " + SQL_NOW + ") RETURNING id", []Sql_Value{provider, data, key}, context.temp_allocator)
		if e != "" do return fail(db, e)
		target = inserted.rows[0][0].(i64) or_else 0
	}
	if e := exec(db, "COMMIT"); e != "" do return fail(db, e)
	return target, ""
}

// An API key from `omp login <provider> --api-key`: the provider's other API-key rows are
// retired (one key per provider, as OMP's saveApiKey), the key stored as a login key.
@(private = "file")
store_api_key :: proc(path, provider, key: string) -> (row: i64, err: string) {
	db, open_err := open_store(path)
	if open_err != "" do return 0, open_err
	defer sqlite_close(db)
	if begin_err := exec(db, "BEGIN IMMEDIATE"); begin_err != "" do return 0, begin_err
	data := json_object([]Json_Field{{"key", json_quote(key)}, {"source", `"login"`}}, context.temp_allocator)
	if e := exec(db, "UPDATE auth_credentials SET disabled_cause = 'replaced by newer credential', updated_at = " + SQL_NOW + " WHERE provider = ?1 AND credential_type = 'api_key' AND disabled_cause IS NULL", provider); e != "" {
		exec(db, "ROLLBACK")
		return 0, e
	}
	inserted, e := sqlite_query(db, "INSERT INTO auth_credentials (provider, credential_type, data, salt, identity_key, created_at, updated_at) VALUES (?1, 'api_key', ?2, NULL, NULL, " + SQL_NOW + ", " + SQL_NOW + ") RETURNING id", []Sql_Value{provider, data}, context.temp_allocator)
	if e != "" {
		exec(db, "ROLLBACK")
		return 0, e
	}
	if commit_err := exec(db, "COMMIT"); commit_err != "" {
		exec(db, "ROLLBACK")
		return 0, commit_err
	}
	return inserted.rows[0][0].(i64) or_else 0, ""
}

@(private = "file")
provider_name_ok :: proc(id: string) -> bool {
	if id == "" || len(id) > 64 do return false
	for ch in transmute([]u8)id {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_' || ch == '.') do return false
	}
	return true
}

// --- omp login -------------------------------------------------------------------------------

@(private = "file")
Login :: struct {
	def:          ^Oauth_Provider,
	db_path:      string,
	verifier:     string,
	state:        string,
	redirect_uri: string,
	listener:     posix.FD,
	// out (heap)
	row:          i64,
	email:        string,
	account:      string,
	org:          string,
	expires:      i64,
	err:          string,
}

@(private = "file")
pending_login: ^Login

@(private = "file")
listen_loopback :: proc(port: int) -> posix.FD {
	fd := posix.socket(.INET, .STREAM)
	if fd < 0 do return -1
	one: c.int = 1
	posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	address := posix.sockaddr_in {
		sin_family = .INET,
		sin_port   = posix.in_port_t(port),
		sin_addr   = {s_addr = posix.in_addr_t(0x7f000001)},
	}
	if posix.bind(fd, (^posix.sockaddr)(&address), size_of(address)) != .OK || posix.listen(fd, 8) != .OK {
		posix.close(fd)
		return -1
	}
	return fd
}

@(private = "file")
close_login :: proc(login: ^Login) {
	if login.listener >= 0 do posix.close(login.listener)
	delete(login.verifier)
	delete(login.state)
	delete(login.redirect_uri)
	delete(login.db_path)
	delete(login.email)
	delete(login.account)
	delete(login.org)
	delete(login.err)
	free(login)
}

@(private = "file")
base64url :: proc(data: []u8) -> string {
	return base64.encode(data, base64.ENC_URL_TABLE, context.allocator, {.No_Padding})
}

// (native/oauth-login-start provider) -> {:provider :name :url :redirect-uri :listening
// :instructions}: a PKCE authorization request; the code is awaited by oauth-login-finish.
native_oauth_login_start :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	provider, _ := jbytes(argv[0])
	def := oauth_provider(provider)
	if def == nil do janet_panic("no native OAuth login for this provider (anthropic, openai-codex)")
	if omp_agent_db_path() == "" do janet_panic("OMP's agent directory is unknown (HOME is not set?)")
	if pending_login != nil {
		close_login(pending_login)
		pending_login = nil
	}
	port := def.port
	if def.port_env != "" {
		if raw := strings.trim_space(os.get_env(def.port_env, context.temp_allocator)); raw != "" {
			value, ok := strconv.parse_int(raw, 10)
			if !ok || value < 0 || value > 65535 do janet_panic("the OAuth callback port variable must be a port number")
			port = value
		}
	}
	login := new(Login)
	login.def = def
	login.db_path = strings.clone(omp_agent_db_path())
	login.listener = listen_loopback(port) if port > 0 else -1
	random: [96]u8
	crypto.rand_bytes(random[:])
	login.verifier = base64url(random[:])
	challenge := base64url(hash.hash_string(.SHA256, login.verifier, context.temp_allocator))
	state: [16]u8
	crypto.rand_bytes(state[:])
	login.state = string(hex.encode(state[:]))
	login.redirect_uri = strings.clone(def.redirect_uri) if def.redirect_uri != "" else strings.concatenate({"http://localhost:", json_int(i64(port)), def.path})
	pending_login = login
	// OMP's generateAuthUrl: the standard parameters, then the rule's.
	params := make([dynamic][2]string, context.temp_allocator)
	append(&params, [2]string{"client_id", client_id(def)}, [2]string{"response_type", "code"}, [2]string{"redirect_uri", login.redirect_uri}, [2]string{"scope", def.scopes}, [2]string{"code_challenge", challenge}, [2]string{"code_challenge_method", "S256"}, [2]string{"state", login.state})
	defer delete(challenge)
	for p in def.authorize_params do append(&params, p)
	url := strings.builder_make(context.temp_allocator)
	strings.write_string(&url, endpoint(def, def.authorize_url, context.temp_allocator))
	for p, i in params {
		strings.write_byte(&url, '?' if i == 0 else '&')
		form_encode(&url, p[0])
		strings.write_byte(&url, '=')
		form_encode(&url, p[1])
	}
	out := janet_table(6)
	janet_table_put(out, jkeyword("provider"), jstring(def.id))
	janet_table_put(out, jkeyword("name"), jstring(def.name))
	janet_table_put(out, jkeyword("url"), jstring(strings.to_string(url)))
	janet_table_put(out, jkeyword("redirect-uri"), jstring(login.redirect_uri))
	janet_table_put(out, jkeyword("listening"), janet_wrap_boolean(1 if login.listener >= 0 else 0))
	janet_table_put(out, jkeyword("instructions"), jstring(def.instructions))
	return janet_wrap_table(out)
}

// What a pasted line or a callback carried.
@(private = "file")
Callback :: struct {
	code, state, error: string,
}

// OMP's parseCallbackInput: a redirect URL, a query string, or `code#state`.
@(private = "file")
parse_pasted :: proc(input: string) -> Callback {
	value := strings.trim_space(input)
	query := ""
	if strings.contains(value, "://") {
		_, _, after := strings.partition(value, "?")
		query, _, _ = strings.partition(after, "#")
	} else if strings.contains(value, "code=") || strings.contains(value, "error=") {
		query = strings.trim_prefix(value, "?")
	} else {
		code, _, state := strings.partition(value, "#")
		return {code, state, ""}
	}
	code, _ := query_param(query, "code")
	state, _ := query_param(query, "state")
	failure, _ := query_param(query, "error")
	return {code, state, failure}
}

@(private = "file")
respond :: proc(conn: posix.FD, status, body: string) {
	text := strings.concatenate({"HTTP/1.1 ", status, "\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: ", json_int(i64(len(body))), "\r\n\r\n", body}, context.temp_allocator)
	posix.send(conn, raw_data(text), c.size_t(len(text)), {})
}

// One connection to the callback listener: the callback's parameters when it is the
// redirect (state checked), else answered and ignored.
@(private = "file")
serve_callback :: proc(login: ^Login, conn: posix.FD) -> (Callback, bool) {
	request := make([dynamic]u8, context.temp_allocator)
	chunk: [4096]u8
	started := time.now()
	for !strings.contains(string(request[:]), "\r\n\r\n") && len(request) < 16384 && time.since(started) < 5 * time.Second {
		pfd := posix.pollfd{fd = conn, events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.recv(conn, &chunk[0], len(chunk), {})
		if n <= 0 do break
		append(&request, ..chunk[:n])
	}
	line, _, _ := strings.partition(string(request[:]), "\r\n")
	parts := strings.split(line, " ", context.temp_allocator)
	if len(parts) < 2 || parts[0] != "GET" {
		respond(conn, "400 Bad Request", "Bad request")
		return {}, false
	}
	path, _, query := strings.partition(parts[1], "?")
	if path != login.def.path {
		respond(conn, "404 Not Found", "Not found")
		return {}, false
	}
	code, _ := query_param(query, "code")
	state, _ := query_param(query, "state")
	failure, _ := query_param(query, "error")
	if state != login.state {
		respond(conn, "400 Bad Request", "<p>This sign-in link is not the one omp is waiting for (state mismatch).</p>")
		return {}, false
	}
	if failure != "" {
		respond(conn, "200 OK", "<p>Sign-in failed. You can close this tab.</p>")
		return {"", state, failure}, true
	}
	if code == "" {
		respond(conn, "400 Bad Request", "<p>Missing authorization code.</p>")
		return {}, false
	}
	respond(conn, "200 OK", "<p>Signed in to omp. You can close this tab.</p>")
	return {code, state, ""}, true
}

// Waits for the code (callback or stdin), exchanges it and stores the login.
@(private = "file")
login_work :: proc(data: rawptr) {
	login := (^Login)(data)
	def := login.def
	callback: Callback
	got := false
	stdin_open := true
	line := make([dynamic]u8, context.temp_allocator)
	started := time.now()
	for !got {
		if interrupted() {
			login.err = strings.clone("login cancelled")
			return
		}
		if time.since(started) > LOGIN_WAIT {
			login.err = strings.clone("timed out waiting for the authorization code")
			return
		}
		if !stdin_open && login.listener < 0 {
			login.err = strings.clone("no authorization code was given")
			return
		}
		fds: [2]posix.pollfd
		n := 0
		if login.listener >= 0 {
			fds[n] = {fd = login.listener, events = {.IN}}
			n += 1
		}
		if stdin_open {
			fds[n] = {fd = 0, events = {.IN}}
			n += 1
		}
		if posix.poll(&fds[0], posix.nfds_t(n), 250) <= 0 do continue
		for pfd in fds[:n] {
			if pfd.revents == {} || got do continue
			if pfd.fd == login.listener {
				conn := posix.accept(login.listener, nil, nil)
				if conn < 0 do continue
				callback, got = serve_callback(login, conn)
				posix.close(conn)
				continue
			}
			chunk: [1024]u8
			r := posix.read(0, &chunk[0], len(chunk))
			if r <= 0 {
				stdin_open = false
				if len(line) == 0 do continue
			} else do append(&line, ..chunk[:r])
			for {
				text := string(line[:])
				newline := strings.index_byte(text, '\n')
				if newline < 0 && stdin_open do break
				entry := text[:newline] if newline >= 0 else text
				pasted := parse_pasted(entry)
				if newline >= 0 do remove_range(&line, 0, newline + 1)
				else do clear(&line)
				// A pasted answer for another login (its state differs) is ignored, as OMP does.
				if pasted.state != "" && pasted.state != login.state do continue
				if pasted.error != "" || pasted.code != "" {
					callback, got = pasted, true
					break
				}
				if newline < 0 do break
			}
		}
	}
	if callback.error != "" {
		login.err = strings.concatenate({"Authorization failed: ", callback.error})
		return
	}
	// OMP's exchangeToken: the standard grant parameters, then the rule's.
	vars := [?][2]string{{"state", login.state}}
	params := make([dynamic][2]string, context.temp_allocator)
	append(&params, [2]string{"grant_type", "authorization_code"}, [2]string{"client_id", client_id(def)}, [2]string{"code", callback.code}, [2]string{"redirect_uri", login.redirect_uri}, [2]string{"code_verifier", login.verifier})
	for p in def.token_params do append(&params, [2]string{p[0], template(p[1], vars[:])})
	status, body, post_err := token_post(endpoint(def, def.token_url, context.temp_allocator), params[:], def.token_json, nil, def.timeout_ms)
	if post_err != "" {
		login.err = strings.clone(post_err)
		return
	}
	if status < 200 || status >= 300 {
		login.err = strings.clone(token_failure(def, "token exchange", status, body))
		return
	}
	parsed, parse_err := json.parse_string(body, allocator = context.temp_allocator)
	if parse_err != nil {
		login.err = strings.clone(token_failure(def, "token exchange", status, body))
		return
	}
	fields, _, expires, map_err := map_token(def, parsed, true, "")
	if map_err != "" {
		login.err = strings.clone(map_err)
		return
	}
	// The interactive-login instant (OMP's authorizedAt).
	set_field(&fields, "authorizedAt", json_int(now_ms()))
	row, store_err := store_login(login.db_path, def.id, json_object(fields[:], context.temp_allocator), identity_key(fields[:]))
	if store_err != "" {
		login.err = strings.concatenate({"the login could not be stored in agent.db: ", store_err})
		return
	}
	login.row = row
	login.expires = expires
	login.email = strings.clone(field_string(fields[:], "email"))
	login.account = strings.clone(field_string(fields[:], "accountId"))
	login.org = strings.clone(field_string(fields[:], "orgName"))
}

@(private = "file")
login_done :: proc(data: rawptr, resumed: bool) -> Janet {
	login := (^Login)(data)
	defer {
		if pending_login == login do pending_login = nil
		close_login(login)
	}
	if login.err != "" {
		offload_raise = true
		return jstring(login.err)
	}
	protect_credential_store(login.db_path)
	out := janet_table(6)
	janet_table_put(out, jkeyword("provider"), jstring(login.def.id))
	janet_table_put(out, jkeyword("row"), janet_wrap_number(f64(login.row)))
	janet_table_put(out, jkeyword("expires"), janet_wrap_number(f64(login.expires)))
	janet_table_put(out, jkeyword("agent-db"), jstring(login.db_path))
	if login.email != "" do janet_table_put(out, jkeyword("email"), jstring(login.email))
	if login.account != "" do janet_table_put(out, jkeyword("account"), jstring(login.account))
	if login.org != "" do janet_table_put(out, jkeyword("org"), jstring(login.org))
	return janet_wrap_table(out)
}

// (native/oauth-login-finish) -> {:provider :row :expires :agent-db :email? :account? :org?}:
// waits for the started login's code (the loopback callback, or a line on stdin), then
// exchanges and stores it; raises why it failed.
native_oauth_login_finish :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	if pending_login == nil do janet_panic("no OAuth login was started")
	await_thread(login_work, login_done, pending_login, busy = false)
}

@(private = "file")
Key_Read :: struct {
	provider, db_path: string,
	row:               i64,
	err:               string,
}

// Reads one line from stdin without echo on a terminal.
@(private = "file")
read_secret_line :: proc() -> string {
	saved: posix.termios
	tty := posix.isatty(0) && posix.tcgetattr(0, &saved) == .OK
	if tty {
		quiet := saved
		quiet.c_lflag -= {.ECHO}
		posix.tcsetattr(0, .TCSANOW, &quiet)
	}
	defer if tty {
		posix.tcsetattr(0, .TCSANOW, &saved)
		posix.write(2, raw_data(string("\n")), 1)
	}
	line := make([dynamic]u8, context.temp_allocator)
	chunk: [1]u8
	// Polled, so Ctrl-C (counted as busy work: it cancels instead of exiting) restores echo.
	for len(line) < 16384 && !interrupted() {
		pfd := posix.pollfd{fd = 0, events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		if posix.read(0, &chunk[0], 1) <= 0 || chunk[0] == '\n' do break
		append(&line, chunk[0])
	}
	return "" if interrupted() else strings.trim_space(string(line[:]))
}

@(private = "file")
key_work :: proc(data: rawptr) {
	job := (^Key_Read)(data)
	key := read_secret_line()
	if key == "" {
		job.err = strings.clone("cancelled" if interrupted() else "no API key was given")
		return
	}
	row, err := store_api_key(job.db_path, job.provider, key)
	job.row = row
	if err != "" do job.err = strings.concatenate({"the key could not be stored in agent.db: ", err})
}

@(private = "file")
key_done :: proc(data: rawptr, resumed: bool) -> Janet {
	job := (^Key_Read)(data)
	defer {
		delete(job.provider)
		delete(job.db_path)
		delete(job.err)
		free(job)
	}
	if job.err != "" {
		offload_raise = true
		return jstring(job.err)
	}
	protect_credential_store(job.db_path)
	out := janet_table(3)
	janet_table_put(out, jkeyword("provider"), jstring(job.provider))
	janet_table_put(out, jkeyword("row"), janet_wrap_number(f64(job.row)))
	janet_table_put(out, jkeyword("agent-db"), jstring(job.db_path))
	return janet_wrap_table(out)
}

// (native/login-api-key provider) -> {:provider :row :agent-db}: reads a key from stdin
// (not echoed on a terminal) into an api_key row of OMP's agent.db.
native_login_api_key :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	provider, _ := jbytes(argv[0])
	if !provider_name_ok(provider) do janet_panic("provider ids use lowercase letters, digits, '.', '-' and '_'")
	if omp_agent_db_path() == "" do janet_panic("OMP's agent directory is unknown (HOME is not set?)")
	job := new(Key_Read)
	job^ = {provider = strings.clone(provider), db_path = strings.clone(omp_agent_db_path())}
	await_thread(key_work, key_done, job)
}

// (native/oauth-logout provider) -> number of credential rows retired ("deleted by user",
// as OMP's remove).
native_oauth_logout :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	provider, _ := jbytes(argv[0])
	if !provider_name_ok(provider) do janet_panic("provider ids use lowercase letters, digits, '.', '-' and '_'")
	path := omp_agent_db_path()
	if path == "" || !os.exists(path) do return janet_wrap_number(0)
	db, err := sqlite_open(path, writable = true)
	if err != "" do janet_panic(strings.clone_to_cstring(err, context.temp_allocator))
	defer sqlite_close(db)
	result, update_err := sqlite_query(db, "UPDATE auth_credentials SET disabled_cause = 'deleted by user', updated_at = " + SQL_NOW + " WHERE provider = ?1 AND disabled_cause IS NULL RETURNING id", []Sql_Value{provider}, context.temp_allocator)
	if update_err != "" do janet_panic(strings.clone_to_cstring(update_err, context.temp_allocator))
	return janet_wrap_number(f64(len(result.rows)))
}
