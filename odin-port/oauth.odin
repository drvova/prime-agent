package main

// MCP OAuth login and refresh (Rust: pa-core mcp/oauth.rs, oauth_discovery.rs,
// oauth_callback.rs, login.rs). Janet discovers the server's metadata and registers a
// client (agent/mcp.janet: nothing there is secret); everything secret stays here:
//   - the PKCE verifier and the state, made here; the authorization URL built here and
//     shown only to the user (the terminal, or a daemon client as a confirmation), never
//     to the model or a cell, and never opened by this process;
//   - the callback listener: 127.0.0.1 only (the redirect URI names 127.0.0.1, not
//     localhost), a port of 53700-53709 (or the configured callbackPort), single use (it
//     closes after the first request on /callback with the login's state; others are
//     refused, at most OAUTH_CALLBACK_ATTEMPTS of them) and closed after OAUTH_LOGIN_SECONDS;
//   - the token exchange and refresh (curl, from here), with the configured clientSecret,
//     connecting, beyond the configured server's own origin, only to public addresses
//     (loopback too when that server is local);
//     which mcp.json names as {"env": NAME}: read at startup and scrubbed like every
//     other secret (credentials.odin);
//   - the tokens: in this process's memory and in $PRIME_DATA/mcp-oauth.json (0600, Rust's
//     auth.json entry shape, `mcp:<server>` -> {"type":"oauth","access","refresh",
//     "expires","endpoint","tokenEndpoint","clientId","resource","issuer","audienceMode"}).
//     The file is guarded like the approval key (store.odin protect_file): host Janet's
//     file functions, cells' file capabilities and checkpoints refuse it by device and
//     inode. It is rewritten in place under flock(2), so its identity holds; other
//     processes' logins and refreshes are read back from it.
// An access token goes only where the credential "mcp:<server>" is bound: the origin of
// the URL mcp.json gave the server at startup, in the Authorization header, and only while
// the token's endpoint is that same URL (a server pointed elsewhere needs a new login).
// The refresh token and client secret go only to the token endpoint the login used.
// Janet sees handles and states:
//   (native/oauth-redirect-uris port?) -> the redirect URIs a registration offers
//   (native/oauth-begin request) -> login handle; starts the listener. request:
//     {:server :authorization-endpoint :token-endpoint :client-id :scope? :resource?
//      :issuer? :audience-mode? :callback-port? :offline?}
//   (native/oauth-login-terminal handle) -> {:status :message}: the login on the terminal
//   (native/oauth-status name) -> :none | :valid | :expiring
//   (native/oauth-refresh name facts force) -> nil; facts: the current discovery
//     {:token-endpoint :resource? :issuer? :audience-mode?}, checked against the login's
//   (native/oauth-logout name) -> whether a login was removed
// Cells finish a login with the capability "mcp-login" (capabilities.odin): the user is
// asked, the code exchanged, and the cell reads only {status, message}.
import "base:runtime"
import c "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import curl "vendor:curl"

OAUTH_CALLBACK_PORT_BASE :: 53_700
OAUTH_CALLBACK_PORT_COUNT :: 10
OAUTH_CALLBACK_PATH :: "/callback"
OAUTH_LOGIN_SECONDS :: 300
// A token is stored as expiring this long before the server says (Rust's
// TOKEN_EXPIRY_BUFFER_MS), and refreshed when that is less than the skew away.
OAUTH_EXPIRY_BUFFER_MS :: 5 * 60 * 1000
OAUTH_EXPIRY_SKEW_MS :: 30_000
OAUTH_MAX_LOGINS :: 4
OAUTH_MAX_RESPONSE :: 1024 * 1024
OAUTH_STORE_NAME :: "mcp-oauth.json"

OAuth_Server :: struct {
	url, client_secret: string,
}

OAuth_Token :: struct {
	access, refresh:  string,
	expires:          i64, // ms since the epoch
	endpoint:         string,
	token_endpoint:   string,
	client_id:        string,
	resource, issuer: string,
	audience_mode:    string,
}

// By credential name ("mcp:<server>"); set at startup, read-only afterwards.
@(private = "file")
oauth_servers: map[string]OAuth_Server
@(private = "file")
oauth_store: string
// Guarded by oauth_lock: the tokens (heap) and the logins in progress.
@(private = "file")
oauth_lock: sync.Mutex
@(private = "file")
oauth_tokens: map[string]OAuth_Token
@(private = "file")
oauth_logins: map[string]^OAuth_Login

@(private = "file")
OAuth_Login :: struct {
	handle, name:                   string,
	token_endpoint, client_id:      string,
	resource, issuer, audience_mode: string,
	verifier, state, redirect_uri:  string,
	url:                            string,
	listener:                       linux.Fd,
	listening:                      ^thread.Thread,
	deadline:                       time.Time,
	stop, received:                 bool, // atomic
	// Set by the listener before received.
	code, got_state, failure:       string,
}

// An HTTP MCP server of mcp.json with "oauth": true and no other credential (startup).
oauth_register :: proc(name, url, client_secret: string) {
	oauth_servers[strings.clone(name)] = {strings.clone(url), client_secret}
}

oauth_uses :: proc(name: string) -> bool {
	return name in oauth_servers
}

// After registration: opens the store (creating it, 0600, when a server logs in with OAuth)
// and protects it. An existing store is protected even when no server of this run uses
// OAuth (its logins are then not loaded): it may hold logins of servers configured before.
oauth_open_store :: proc(dir: string) {
	if dir == "" do return
	using_oauth := len(oauth_servers) > 0
	if using_oauth do os.make_directory_all(dir)
	path := strings.concatenate({dir, "/", OAUTH_STORE_NAME})
	// Read-only suffices to protect it; NONBLOCK: a FIFO in its place must not hang startup.
	flags: linux.Open_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if using_oauth do flags += {.RDWR, .CREAT}
	fd, err := linux.open(strings.clone_to_cstring(path, context.temp_allocator), flags, {.IRUSR, .IWUSR})
	if err != .NONE do return
	defer linux.close(fd)
	st: linux.Stat
	if linux.fstat(fd, &st) != .NONE || !linux.S_ISREG(st.mode) do return
	if st.mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} do linux.fchmod(fd, {.IRUSR, .IWUSR})
	protect_file(u64(st.dev), u64(st.ino))
	if !using_oauth do return
	oauth_store = path
	for name, entry in store_read(fd) do if name in oauth_servers do set_token(name, entry)
}

// The access token sent for name, when one is stored for the URL the server has now.
oauth_access :: proc(name: string) -> (string, bool) {
	server, found := oauth_servers[name]
	if !found do return "", false
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	token, has := oauth_tokens[name]
	if !has || token.access == "" || token.endpoint != server.url do return "", false
	return strings.clone(token.access, context.temp_allocator), true
}

@(private = "file")
now_ms :: proc() -> i64 {
	return time.time_to_unix_nano(time.now()) / 1_000_000
}

@(private = "file")
heap_token :: proc(t: OAuth_Token) -> OAuth_Token {
	h := heap()
	return {
		strings.clone(t.access, h), strings.clone(t.refresh, h), t.expires, strings.clone(t.endpoint, h),
		strings.clone(t.token_endpoint, h), strings.clone(t.client_id, h), strings.clone(t.resource, h),
		strings.clone(t.issuer, h), strings.clone(t.audience_mode, h),
	}
}

@(private = "file")
scrub_string :: proc(s: string, allocator: runtime.Allocator) {
	if len(s) > 0 do mem.zero_slice(transmute([]u8)s)
	delete(s, allocator)
}

@(private = "file")
drop_token :: proc(t: OAuth_Token) {
	h := heap()
	scrub_string(t.access, h)
	scrub_string(t.refresh, h)
	for s in ([?]string{t.endpoint, t.token_endpoint, t.client_id, t.resource, t.issuer, t.audience_mode}) do delete(s, h)
}

// Replaces the token in memory (oauth_lock held by the caller or not yet shared).
@(private = "file")
set_token_locked :: proc(name: string, t: Maybe(OAuth_Token)) {
	// Callers run with temporary allocators (cells' requests, offloaded work); the map
	// outlives them.
	context.allocator = heap()
	if old, found := oauth_tokens[name]; found {
		drop_token(old)
		delete_key(&oauth_tokens, name)
	}
	if token, given := t.?; given {
		key := name
		for k in oauth_servers do if k == name do key = k // the startup copy outlives callers' strings
		oauth_tokens[key] = heap_token(token)
	}
}

@(private = "file")
set_token :: proc(name: string, t: Maybe(OAuth_Token)) {
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	set_token_locked(name, t)
}

@(private = "file")
copy_token :: proc(name: string) -> (OAuth_Token, bool) {
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	t, found := oauth_tokens[name]
	if !found do return {}, false
	a := context.temp_allocator
	return {
			strings.clone(t.access, a), strings.clone(t.refresh, a), t.expires, strings.clone(t.endpoint, a),
			strings.clone(t.token_endpoint, a), strings.clone(t.client_id, a), strings.clone(t.resource, a),
			strings.clone(t.issuer, a), strings.clone(t.audience_mode, a),
		},
		true
}

// --- the store ---------------------------------------------------------------------------

@(private = "file")
LOCK_SH :: 1
@(private = "file")
LOCK_EX :: 2

// The store, locked, or -1 when there is none or it is no longer the file protected at
// startup (replaced since: it is then neither read nor written).
@(private = "file")
store_locked :: proc(exclusive: bool) -> linux.Fd {
	if oauth_store == "" do return -1
	fd, err := linux.open(strings.clone_to_cstring(oauth_store, context.temp_allocator), {.RDWR, .NOFOLLOW, .CLOEXEC})
	if err != .NONE do return -1
	if !key_file_fd(posix.FD(fd)) {
		linux.close(fd)
		return -1
	}
	for {
		ret := linux.syscall(linux.SYS_flock, fd, LOCK_EX if exclusive else LOCK_SH)
		if ret == 0 do return fd
		if linux.Errno(-ret) != .EINTR do break
	}
	linux.close(fd)
	return -1
}

// Every oauth entry of the store (temporary memory); a malformed store reads as empty.
@(private = "file")
store_read :: proc(fd: linux.Fd) -> map[string]OAuth_Token {
	entries := make(map[string]OAuth_Token, context.temp_allocator)
	data := make([dynamic]u8, context.temp_allocator)
	chunk: [4096]u8
	offset: i64 = 0
	for len(data) < OAUTH_MAX_RESPONSE {
		n, err := linux.pread(fd, chunk[:], offset)
		if err != .NONE || n <= 0 do break
		append(&data, ..chunk[:n])
		offset += i64(n)
	}
	parsed, parse_err := json.parse(data[:], allocator = context.temp_allocator)
	if parse_err != nil do return entries
	root, ok := parsed.(json.Object)
	if !ok do return entries
	for name, value in root {
		o, is_object := value.(json.Object)
		if !is_object || field(o, "type") != "oauth" do continue
		expires: i64
		#partial switch e in o["expires"] {
		case json.Integer: expires = e
		case json.Float: expires = i64(e)
		}
		entries[name] = {
			field(o, "access"), field(o, "refresh"), expires, field(o, "endpoint"), field(o, "tokenEndpoint"),
			field(o, "clientId"), field(o, "resource"), field(o, "issuer"), field(o, "audienceMode"),
		}
	}
	return entries
}

@(private = "file")
field :: proc(o: json.Object, key: string) -> string {
	s, _ := o[key].(json.String)
	return s
}

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	out, _ := json.marshal(s, {}, context.temp_allocator)
	strings.write_string(b, string(out))
}

// Rewrites the store in place (its identity is what guards it) and syncs it.
@(private = "file")
store_write :: proc(fd: linux.Fd, entries: map[string]OAuth_Token) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{")
	first := true
	for name, t in entries {
		if !first do strings.write_string(&b, ",")
		first = false
		write_json_string(&b, name)
		strings.write_string(&b, `:{"type":"oauth","access":`)
		write_json_string(&b, t.access)
		fmt.sbprintf(&b, `,"expires":%d`, t.expires)
		pairs := [?][2]string {
			{"refresh", t.refresh}, {"endpoint", t.endpoint}, {"tokenEndpoint", t.token_endpoint},
			{"clientId", t.client_id}, {"resource", t.resource}, {"issuer", t.issuer}, {"audienceMode", t.audience_mode},
		}
		for p in pairs {
			if p[1] == "" do continue
			strings.write_string(&b, ",")
			write_json_string(&b, p[0])
			strings.write_string(&b, ":")
			write_json_string(&b, p[1])
		}
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, "}\n")
	data := b.buf[:]
	defer mem.zero_slice(data)
	if linux.ftruncate(fd, 0) != .NONE do return false
	written := 0
	for written < len(data) {
		n, err := linux.pwrite(fd, data[written:], i64(written))
		if err != .NONE || n <= 0 do return false
		written += n
	}
	return linux.fsync(fd) == .NONE
}

// Reads name's entry back from the store (another process may have logged in or
// refreshed since).
@(private = "file")
oauth_sync :: proc(name: string) {
	fd := store_locked(false)
	if fd < 0 do return
	defer linux.close(fd)
	entries := store_read(fd)
	if t, found := entries[name]; found do set_token(name, t)
	else do set_token(name, nil)
}

// Stores (or with nil removes) name's entry; false when the store cannot be written.
@(private = "file")
oauth_save :: proc(name: string, t: Maybe(OAuth_Token)) -> bool {
	fd := store_locked(true)
	if fd < 0 do return false
	defer linux.close(fd)
	entries := store_read(fd)
	if token, given := t.?; given do entries[name] = token
	else do delete_key(&entries, name)
	if !store_write(fd, entries) do return false
	set_token(name, t)
	return true
}

// --- HTTP: the token endpoint -------------------------------------------------------------

@(private = "file")
Collected :: struct {
	data:      [dynamic]u8,
	too_large: bool,
}

@(private = "file")
collect :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	b := (^Collected)(user)
	n := int(size * count)
	if len(b.data) + n > OAUTH_MAX_RESPONSE {
		b.too_large = true
		return 0
	}
	append(&b.data, ..data[:n])
	return c.size_t(n)
}

// The address policy of an OAuth request for server name to origin (agent/mcp.janet's
// discovery applies the same): none for the origin mcp.json configured (the user chose
// it), else the web's (web.odin): public addresses, loopback only when the configured
// server is itself on this machine (a literal loopback host).
@(private = "file")
oauth_policy :: proc(name, origin: string) -> (policy: Address_Policy, applies: bool) {
	configured, ok := url_origin(oauth_servers[name].url)
	if !ok do return {}, true
	if configured == origin do return {}, false
	_, _, rest := strings.partition(configured, "://")
	for host in ([?]string{"localhost:", "127.0.0.1:", "[::1]:"}) do if strings.has_prefix(rest, host) do policy.loopback = true
	return policy, true
}

// One form POST (the token endpoint of server name's login): its status and body, or why
// it failed. The form, which carries secrets, is zeroed.
@(private = "file")
token_post :: proc(url, form, name: string) -> (status: int, body: string, failure: string) {
	defer mem.zero_slice(transmute([]u8)form)
	origin, ok := url_origin(url)
	if !ok || !origin_allowed(origin) do return 0, "", "the token endpoint is not allowed (HTTPS, or plain HTTP to this machine only)"
	policy, checked := oauth_policy(name, origin)
	e := curl.easy_init()
	if e == nil do return 0, "", "the HTTP client is unavailable"
	defer curl.easy_cleanup(e)
	headers: ^curl.slist
	headers = curl.slist_append(headers, "Content-Type: application/x-www-form-urlencoded")
	headers = curl.slist_append(headers, "Accept: application/json")
	defer curl.slist_free_all(headers)
	collected := Collected{data = make([dynamic]u8, context.temp_allocator)}
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(CONNECT_TIMEOUT_SECONDS))
	curl.easy_setopt(e, .TIMEOUT, c.long(60))
	curl.easy_setopt(e, .HTTPHEADER, headers)
	curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(form)))
	curl.easy_setopt(e, .COPYPOSTFIELDS, raw_data(form))
	curl.easy_setopt(e, .WRITEFUNCTION, collect)
	curl.easy_setopt(e, .WRITEDATA, &collected)
	if checked {
		curl.easy_setopt(e, .OPENSOCKETFUNCTION, policy_open_socket)
		curl.easy_setopt(e, .OPENSOCKETDATA, &policy)
	}
	if curl.easy_perform(e) != .E_OK {
		mem.zero_slice(collected.data[:])
		if policy.blocked do return 0, "", "the token endpoint's address is not allowed (a private, link-local or loopback address)"
		return 0, "", "the token endpoint could not be reached"
	}
	code: c.long
	curl.easy_getinfo(e, .RESPONSE_CODE, &code)
	return int(code), string(collected.data[:]), ""
}

// A token endpoint's answer (Rust exchange_token): access_token required, refresh_token
// and expires_in checked when present; previous_refresh is kept when none comes back.
@(private = "file")
token_from :: proc(status: int, body: string, previous_refresh: string) -> (t: OAuth_Token, failure: string) {
	defer mem.zero_slice(transmute([]u8)body)
	if status < 200 || status > 299 do return t, fmt.tprintf("the token endpoint refused the request (HTTP %d)", status)
	parsed, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	o, ok := parsed.(json.Object)
	if err != nil || !ok do return t, "the token endpoint returned invalid JSON"
	access, access_ok := o["access_token"].(json.String)
	if !access_ok || access == "" do return t, "the token endpoint returned no access_token"
	t.access = strings.clone(access, context.temp_allocator)
	t.refresh = previous_refresh
	if value, given := o["refresh_token"]; given {
		refresh, is_string := value.(json.String)
		if !is_string do return {}, "the token endpoint returned an invalid refresh_token"
		t.refresh = strings.clone(refresh, context.temp_allocator)
	}
	seconds: i64 = 3600
	if value, given := o["expires_in"]; given {
		#partial switch v in value {
		case json.Integer: seconds = v
		case json.Float:
			if v != f64(i64(v)) do return {}, "the token endpoint returned an invalid expires_in"
			seconds = i64(v)
		case: return {}, "the token endpoint returned an invalid expires_in"
		}
	}
	// The parsed copies of the secrets are zeroed with the body's.
	if s, is := o["access_token"].(json.String); is do mem.zero_slice(transmute([]u8)s)
	if s, is := o["refresh_token"].(json.String); is do mem.zero_slice(transmute([]u8)s)
	t.expires = now_ms() + seconds * 1000 - OAUTH_EXPIRY_BUFFER_MS
	return t, ""
}

// --- encoding -------------------------------------------------------------------------------

@(private = "file")
base64url :: proc(data: []u8) -> string {
	return base64.encode(data, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
}

@(private = "file")
random_text :: proc() -> string {
	bytes: [32]u8
	crypto.rand_bytes(bytes[:])
	return base64url(bytes[:])
}

@(private = "file")
unreserved :: proc(ch: u8) -> bool {
	return ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '.' || ch == '_' || ch == '~'
}

@(private = "file")
form_encode :: proc(pairs: [][2]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for p, i in pairs {
		if i > 0 do strings.write_byte(&b, '&')
		for part, j in p {
			if j > 0 do strings.write_byte(&b, '=')
			for ch in transmute([]u8)part {
				if unreserved(ch) do strings.write_byte(&b, ch)
				else do fmt.sbprintf(&b, "%%%02X", ch)
			}
		}
	}
	return strings.to_string(b)
}

@(private = "file")
percent_decode :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		switch {
		case s[i] == '+': strings.write_byte(&b, ' ')
		case s[i] == '%' && i + 2 < len(s):
			if v, ok := strconv.parse_uint(s[i + 1:i + 3], 16); ok {
				strings.write_byte(&b, u8(v))
				i += 2
			} else do strings.write_byte(&b, s[i])
		case: strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

// The value of a form parameter, or false.
@(private = "file")
form_value :: proc(query, name: string) -> (string, bool) {
	rest := query
	for pair in strings.split_iterator(&rest, "&") {
		key, _, value := strings.partition(pair, "=")
		if percent_decode(key) == name do return percent_decode(value), true
	}
	return "", false
}

// --- the callback listener ----------------------------------------------------------------

@(private = "file")
redirect_uri_for :: proc(port: int) -> string {
	// The loopback literal the listener binds (RFC 8252 §7.3; Rust says localhost, which a
	// browser may resolve to ::1, where another local process could listen).
	return fmt.tprintf("http://127.0.0.1:%d%s", port, OAUTH_CALLBACK_PATH)
}

@(private = "file")
candidate_ports :: proc(callback_port: int) -> []int {
	if callback_port > 0 {
		ports := make([]int, 1, context.temp_allocator)
		ports[0] = callback_port
		return ports
	}
	ports := make([]int, OAUTH_CALLBACK_PORT_COUNT, context.temp_allocator)
	for &p, i in ports do p = OAUTH_CALLBACK_PORT_BASE + i
	return ports
}

@(private = "file")
PAGE_DONE :: "<!doctype html><title>Prime Agent</title><p>Prime Agent authentication completed. You can close this window.</p>"
@(private = "file")
PAGE_FAILED :: "<!doctype html><title>Prime Agent</title><p>Prime Agent authentication failed.</p>"
@(private = "file")
PAGE_MISSING :: "<!doctype html><title>Prime Agent</title><p>Callback route not found.</p>"

@(private = "file")
respond_page :: proc(fd: linux.Fd, status, page: string) {
	text := fmt.tprintf("HTTP/1.1 %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n%s", status, len(page), page)
	linux.write(fd, transmute([]u8)text)
}

// One request on the listener: a request for /callback with the login's state settles it
// (its code, or the error the server reported); any other request is answered and the
// listener goes on (Rust's CallbackServer with its expected state), so a page or process
// that guesses the port cannot end the login. The login checks the state again.
@(private = "file")
serve_callback :: proc(l: ^OAuth_Login, fd: linux.Fd) -> bool {
	head := make([dynamic]u8, context.temp_allocator)
	chunk: [1024]u8
	until := time.time_add(time.now(), 5 * time.Second)
	for len(head) < 8192 && !strings.contains(string(head[:]), "\r\n\r\n") {
		left := time.diff(time.now(), until)
		if left <= 0 do break
		pfd := []linux.Poll_Fd{{fd = fd, events = {.IN}}}
		if n, _ := linux.poll(pfd, i32(time.duration_milliseconds(left)) + 1); n <= 0 do break
		got, err := linux.read(fd, chunk[:])
		if err != .NONE || got <= 0 do break
		append(&head, ..chunk[:got])
	}
	line, _, _ := strings.partition(string(head[:]), "\r\n")
	parts := strings.fields(line, context.temp_allocator)
	target := ""
	if len(parts) >= 2 do target = parts[1]
	path, _, query := strings.partition(target, "?")
	if path != OAUTH_CALLBACK_PATH {
		respond_page(fd, "404 Not Found", PAGE_MISSING)
		return false
	}
	code, has_code := form_value(query, "code")
	state, has_state := form_value(query, "state")
	if !has_state || state != l.state {
		respond_page(fd, "400 Bad Request", PAGE_FAILED)
		return false
	}
	failure := ""
	if _, has_error := form_value(query, "error"); has_error {
		failure = "the authorization server reported an error"
	} else if !has_code || !has_state || code == "" || state == "" {
		failure = "the callback carried no code or state"
	}
	h := heap()
	l.code, l.got_state, l.failure = strings.clone(code, h), strings.clone(state, h), strings.clone(failure, h)
	sync.atomic_store(&l.received, true)
	if failure == "" do respond_page(fd, "200 OK", PAGE_DONE)
	else do respond_page(fd, "400 Bad Request", PAGE_FAILED)
	return true
}

// At most this many requests that do not settle the login (wrong path or state) are
// answered; then the listener closes and the login fails.
OAUTH_CALLBACK_ATTEMPTS :: 32

@(private = "file")
listen_loop :: proc(raw: rawptr) {
	l := (^OAuth_Login)(raw)
	defer linux.close(l.listener)
	attempts := 0
	for !sync.atomic_load(&l.stop) && time.diff(time.now(), l.deadline) > 0 {
		pfd := []linux.Poll_Fd{{fd = l.listener, events = {.IN}}}
		if n, _ := linux.poll(pfd, 200); n <= 0 do continue
		client, err := linux.accept(l.listener, (^linux.Sock_Addr_Any)(nil), {.CLOEXEC})
		if err != .NONE do continue
		settled := serve_callback(l, client)
		linux.close(client)
		free_all(context.temp_allocator)
		if settled do return // single use
		attempts += 1
		if attempts >= OAUTH_CALLBACK_ATTEMPTS {
			h := heap()
			l.code, l.got_state = strings.clone("", h), strings.clone("", h)
			l.failure = strings.clone("too many callback requests without the login's state", h)
			sync.atomic_store(&l.received, true)
			return
		}
	}
}

@(private = "file")
listen_on :: proc(port: int) -> (linux.Fd, bool) {
	fd, err := linux.socket(.INET, .STREAM, {.CLOEXEC}, .TCP)
	if err != .NONE do return -1, false
	one: i32 = 1
	linux.setsockopt(fd, linux.SOL_SOCKET, .REUSEADDR, &one)
	address := linux.Sock_Addr_In{sin_family = .INET, sin_port = u16be(port), sin_addr = {127, 0, 0, 1}}
	if linux.bind(fd, &address) != .NONE || linux.listen(fd, 8) != .NONE {
		linux.close(fd)
		return -1, false
	}
	return fd, true
}

@(private = "file")
free_login :: proc(l: ^OAuth_Login) {
	sync.atomic_store(&l.stop, true)
	if l.listening != nil {
		thread.join(l.listening)
		thread.destroy(l.listening)
	}
	h := heap()
	scrub_string(l.verifier, h)
	scrub_string(l.state, h)
	scrub_string(l.code, h)
	scrub_string(l.url, h)
	for s in ([?]string{l.handle, l.name, l.token_endpoint, l.client_id, l.resource, l.issuer, l.audience_mode, l.redirect_uri, l.got_state, l.failure}) do delete(s, h)
	free(l, h)
}

// Logins past their deadline that nobody finished (oauth_lock held).
@(private = "file")
sweep_logins :: proc() {
	expired := make([dynamic]string, context.temp_allocator)
	for handle, l in oauth_logins do if time.diff(time.now(), l.deadline) <= 0 do append(&expired, handle)
	for handle in expired {
		l := oauth_logins[handle]
		delete_key(&oauth_logins, handle)
		free_login(l)
	}
}

@(private = "file")
take_login :: proc(handle: string) -> ^OAuth_Login {
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	l, found := oauth_logins[handle]
	if !found do return nil
	delete_key(&oauth_logins, handle)
	return l
}

@(private = "file")
login_exists :: proc(handle: string) -> bool {
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	return handle in oauth_logins
}

// What the user is shown (the host's words; the server name and URL escaped).
@(private = "file")
login_prompt :: proc(handle: string) -> string {
	sync.mutex_lock(&oauth_lock)
	defer sync.mutex_unlock(&oauth_lock)
	l := oauth_logins[handle]
	if l == nil do return ""
	server := strings.trim_prefix(l.name, "mcp:")
	return fmt.tprintf(
		"[login] Log in to the MCP server '%s' (%s): open this address in a browser and complete the login there:\n  %s\nAnswer yes once the browser says the login completed; if the browser runs on another machine, paste the address it was sent to (%s?...).",
		one_line(printable(server)), one_line(printable(oauth_servers[l.name].url)), one_line(printable(l.url)), l.redirect_uri)
}

// --- completing a login ----------------------------------------------------------------------

@(private = "file")
login_reply :: proc(status, message: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"status":`)
	write_json_string(&b, status)
	strings.write_string(&b, `,"message":`)
	write_json_string(&b, message)
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
login_failed :: proc(server, why: string) -> (string, string) {
	return "failed", fmt.tprintf("the login to %s did not complete (%s); ask the user to run prime-odin mcp login %s", server, why, server)
}

// A pasted redirect (Rust parse_redirect_input): a full URL, a query string or a bare code;
// a state that disagrees with the login's is refused.
@(private = "file")
pasted_code :: proc(input, expected_state: string) -> (code, state, failure: string) {
	value := strings.trim_space(input)
	query := ""
	if strings.contains(value, "://") {
		_, _, query = strings.partition(value, "?")
		query, _, _ = strings.partition(query, "#")
	} else if strings.contains(value, "=") {
		query = value
	} else {
		return value, expected_state, "" if value != "" else "Missing authorization code"
	}
	got_code, _ := form_value(query, "code")
	got_state, has_state := form_value(query, "state")
	if has_state && got_state != expected_state do return "", "", "OAuth state mismatch"
	if got_code == "" do return "", "", "Missing authorization code"
	return got_code, got_state if has_state else expected_state, ""
}

// Finishes a login the user answered: answer is what they typed or chose ("yes" once the
// browser finished; a pasted redirect; "no", "timed_out", "cancelled" or "no_user").
// Frees the login. Returns the status and message a cell reads.
@(private = "file")
complete_login :: proc(l: ^OAuth_Login, given: string) -> (string, string) {
	defer free_login(l)
	server := strings.trim_prefix(l.name, "mcp:")
	answer := strings.trim_space(given)
	lowered := strings.to_lower(answer, context.temp_allocator)
	switch lowered {
	case "no_user":
		return "unavailable", fmt.tprintf("interactive login is not available in this run; ask the user to run prime-odin mcp login %s", server)
	case "no", "n": return login_failed(server, "the user declined")
	case "timed_out": return login_failed(server, "no answer in time")
	case "cancelled": return login_failed(server, "cancelled")
	}
	confirmed := lowered == "" || lowered == "yes" || lowered == "y"
	// A browser redirect in flight when the user answered still wins.
	if confirmed && !sync.atomic_load(&l.received) {
		until := time.time_add(time.now(), 10 * time.Second)
		for !sync.atomic_load(&l.received) && time.diff(time.now(), until) > 0 && !interrupted() do time.sleep(50 * time.Millisecond)
	}
	code, state: string
	if sync.atomic_load(&l.received) {
		if l.failure != "" do return login_failed(server, l.failure)
		code, state = l.code, l.got_state
	} else if confirmed {
		return login_failed(server, "no authorization code arrived")
	} else {
		failure: string
		code, state, failure = pasted_code(answer, l.state)
		if failure != "" do return login_failed(server, failure)
	}
	if state != l.state do return login_failed(server, "OAuth state mismatch")
	pairs := make([dynamic][2]string, context.temp_allocator)
	append(&pairs, [2]string{"grant_type", "authorization_code"}, [2]string{"code", code}, [2]string{"redirect_uri", l.redirect_uri},
		[2]string{"client_id", l.client_id}, [2]string{"code_verifier", l.verifier})
	if secret := oauth_servers[l.name].client_secret; secret != "" do append(&pairs, [2]string{"client_secret", secret})
	if l.resource != "" do append(&pairs, [2]string{"resource", l.resource})
	status, body, failure := token_post(l.token_endpoint, form_encode(pairs[:]), l.name)
	if failure != "" do return login_failed(server, failure)
	token, token_failure := token_from(status, body, "")
	if token_failure != "" do return login_failed(server, token_failure)
	token.endpoint = oauth_servers[l.name].url
	token.token_endpoint, token.client_id = l.token_endpoint, l.client_id
	token.resource, token.issuer, token.audience_mode = l.resource, l.issuer, l.audience_mode
	defer {
		mem.zero_slice(transmute([]u8)token.access)
		if token.refresh != "" do mem.zero_slice(transmute([]u8)token.refresh)
	}
	if !oauth_save(l.name, token) do return login_failed(server, "the login could not be stored")
	return "logged_in", fmt.tprintf("logged in to %s", server)
}

// The capability "mcp-login" (a cell's mcp-reload :login, after the host began the login):
// the user is asked where cells' questions go (a daemon client, as a confirmation, or the
// terminal under run/chat); with nobody to ask the login is unavailable.
oauth_login_perform :: proc(handle: string, clock: ^time.Time, asking: ^Asking) -> (bool, string) {
	if !login_exists(handle) do return false, "unknown or expired login"
	if questions_to_host {
		given, answered := asking.answer.?
		if !answered {
			asking.kind, asking.question, asking.digest = "confirm", login_prompt(handle), handle
			return true, ""
		}
		if asking.digest != handle do return false, "the login changed while the user was asked"
		l := take_login(handle)
		if l == nil do return false, "unknown or expired login"
		status, message := complete_login(l, given)
		return true, login_reply(status, message)
	}
	prompt := login_prompt(handle)
	l := take_login(handle)
	if l == nil do return false, "unknown or expired login"
	if !questions_to_terminal {
		status, message := complete_login(l, "no_user")
		return true, login_reply(status, message)
	}
	asked := time.now()
	answer := ask_login_terminal(l, prompt)
	clock^ = time.time_add(clock^, time.diff(asked, time.now()))
	status, message := complete_login(l, answer)
	return true, login_reply(status, message)
}

// The login on the terminal: the prompt stays until the user answers or the browser's
// redirect arrives.
@(private = "file")
ask_login_terminal :: proc(l: ^OAuth_Login, prompt: string) -> string {
	line, status := terminal_line(strings.concatenate({"\n", prompt, "\n> "}, context.temp_allocator), 4096,
		time.Duration(OAUTH_LOGIN_SECONDS) * time.Second, &l.received)
	switch status {
	case .No_Terminal: return "no_user"
	case .Timed_Out: return "timed_out"
	case .Cancelled: return "cancelled"
	case .Answered:
	}
	return line
}

// --- natives ------------------------------------------------------------------------------------

@(private = "file")
string_field :: proc(request: Janet, key: cstring) -> string {
	s, _ := jbytes(jfield(request, key))
	return s
}

// (native/oauth-redirect-uris port?) -> the redirect URIs a dynamic registration offers.
native_oauth_redirect_uris :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_arity(argc, 0, 1)
	port := 0
	if argc == 1 && jis(argv[0], .Number) do port = int(janet_unwrap_number(argv[0]))
	if argc == 1 && !jis(argv[0], .Nil) && (port < 1 || port > 65535) do janet_panic("OAuth callbackPort must be between 1 and 65535")
	ports := candidate_ports(port)
	out := janet_array(i32(len(ports)))
	for p in ports do janet_array_push(out, jstring(redirect_uri_for(p)))
	return janet_wrap_array(out)
}

@(private = "file")
oauth_message: [512]u8

@(private = "file")
oauth_refuse :: proc(message: string) -> cstring {
	n := min(len(message), len(oauth_message) - 1)
	copy(oauth_message[:n], message)
	oauth_message[n] = 0
	return cstring(&oauth_message[0])
}

// (native/oauth-begin request) -> handle: PKCE, state and the listener for one login.
native_oauth_begin :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	refusal: cstring
	handle_text: string
	{
		defer free_all(context.temp_allocator)
		request := argv[0]
		name := strings.concatenate({"mcp:", string_field(request, "server")}, context.temp_allocator)
		authorize := string_field(request, "authorization-endpoint")
		token_endpoint := string_field(request, "token-endpoint")
		client_id := string_field(request, "client-id")
		port := 0
		if p := jfield(request, "callback-port"); jis(p, .Number) do port = int(janet_unwrap_number(p))
		a_origin, a_ok := url_origin(authorize)
		t_origin, t_ok := url_origin(token_endpoint)
		switch {
		case !oauth_uses(name): refusal = oauth_refuse("the server does not use OAuth login (\"oauth\": true in mcp.json, read at startup)")
		case oauth_store == "": refusal = oauth_refuse("the MCP login store is unavailable")
		case !a_ok || !origin_allowed(a_origin) || strings.contains(authorize, "#"): refusal = oauth_refuse("the authorization endpoint is not allowed")
		case !t_ok || !origin_allowed(t_origin): refusal = oauth_refuse("the token endpoint is not allowed")
		case client_id == "": refusal = oauth_refuse("a client id is required")
		case port < 0 || port > 65535: refusal = oauth_refuse("OAuth callbackPort must be between 1 and 65535")
		}
		if refusal == nil {
			sync.mutex_lock(&oauth_lock)
			sweep_logins()
			full := len(oauth_logins) >= OAUTH_MAX_LOGINS
			sync.mutex_unlock(&oauth_lock)
			if full do refusal = oauth_refuse("too many logins in progress")
		}
		listener: linux.Fd = -1
		bound := 0
		if refusal == nil {
			for p in candidate_ports(port) {
				if fd, ok := listen_on(p); ok {
					listener, bound = fd, p
					break
				}
			}
			if listener < 0 do refusal = oauth_refuse("could not start the OAuth callback listener: its ports are in use; close other logins and retry")
		}
		if refusal == nil {
			h := heap()
			verifier := random_text()
			challenge := base64url(hash.hash_string(.SHA256, verifier, context.temp_allocator))
			state := random_text()
			handle_bytes: [16]u8
			crypto.rand_bytes(handle_bytes[:])
			redirect := redirect_uri_for(bound)
			params := make([dynamic][2]string, context.temp_allocator)
			append(&params, [2]string{"client_id", client_id}, [2]string{"response_type", "code"}, [2]string{"redirect_uri", redirect},
				[2]string{"code_challenge", challenge}, [2]string{"code_challenge_method", "S256"}, [2]string{"state", state})
			if scope := string_field(request, "scope"); scope != "" do append(&params, [2]string{"scope", scope})
			resource := string_field(request, "resource")
			if resource != "" do append(&params, [2]string{"resource", resource})
			if janet_truthy(jfield(request, "offline")) != 0 {
				append(&params, [2]string{"access_type", "offline"}, [2]string{"prompt", "consent"})
			}
			separator := "&" if strings.contains(authorize, "?") else "?"
			l := new(OAuth_Login, h)
			l^ = {
				handle = strings.clone(string(hex.encode(handle_bytes[:], context.temp_allocator)), h),
				name = strings.clone(name, h),
				token_endpoint = strings.clone(token_endpoint, h),
				client_id = strings.clone(client_id, h),
				resource = strings.clone(resource, h),
				issuer = strings.clone(string_field(request, "issuer"), h),
				audience_mode = strings.clone(string_field(request, "audience-mode"), h),
				verifier = strings.clone(verifier, h),
				state = strings.clone(state, h),
				redirect_uri = strings.clone(redirect, h),
				url = strings.concatenate({authorize, separator, form_encode(params[:])}, h),
				listener = listener,
				deadline = time.time_add(time.now(), OAUTH_LOGIN_SECONDS * time.Second),
			}
			mem.zero_slice(transmute([]u8)verifier)
			mem.zero_slice(transmute([]u8)state)
			context.allocator = h
			l.listening = thread.create_and_start_with_data(l, listen_loop)
			if l.listening == nil {
				linux.close(listener)
				free_login(l)
				refusal = oauth_refuse("could not start the OAuth callback listener")
			} else {
				sync.mutex_lock(&oauth_lock)
				oauth_logins[l.handle] = l
				sync.mutex_unlock(&oauth_lock)
				handle_text = l.handle
			}
		}
	}
	if refusal != nil do janet_panic(refusal)
	return jstring(handle_text)
}

// (native/oauth-login-terminal handle) -> {:status :message}: `prime-odin mcp login`.
native_oauth_login_terminal :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	handle, _ := jbytes(argv[0])
	prompt := login_prompt(handle)
	l := take_login(handle)
	if l == nil do janet_panic("unknown or expired login")
	status, message := complete_login(l, ask_login_terminal(l, prompt))
	result := janet_table(2)
	janet_table_put(result, jkeyword("status"), jstring(status))
	janet_table_put(result, jkeyword("message"), jstring(message))
	return janet_wrap_table(result)
}

@(private = "file")
token_state :: proc(name: string) -> string {
	t, found := copy_token(name)
	if !found || t.access == "" || t.endpoint != oauth_servers[name].url do return "none"
	return "expiring" if t.expires <= now_ms() + OAUTH_EXPIRY_SKEW_MS else "valid"
}

// (native/oauth-status name) -> :none | :valid | :expiring (within the skew of its expiry)
native_oauth_status :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	name, _ := jbytes(argv[0])
	if !oauth_uses(name) do return jkeyword("none")
	// The store is read again each time: another process may have logged in, refreshed
	// or logged out since.
	oauth_sync(name)
	return jkeyword(strings.clone_to_cstring(token_state(name), context.temp_allocator))
}

@(private = "file")
Refresh_Job :: struct {
	name, token_endpoint, resource, issuer, audience_mode: string,
	force:                                                bool,
	failure:                                              string,
}

// Whether the stored login still fits the current discovery (Rust mcp_refresh_token).
@(private = "file")
refresh_check :: proc(job: ^Refresh_Job, t: OAuth_Token) -> string {
	server := strings.trim_prefix(job.name, "mcp:")
	if t.endpoint != oauth_servers[job.name].url do return fmt.tprintf("the stored login is not bound to the server's URL; log in to %s again", server)
	if (t.resource != "") != (t.issuer != "") do return "the stored login has an incomplete resource binding; log in again"
	if t.resource != "" && t.audience_mode != "" && t.audience_mode != "exact" && t.audience_mode != "origin" do return "the stored login has an unknown audience mode; log in again"
	if t.refresh == "" do return fmt.tprintf("no refresh token is stored for %s; log in again", server)
	if (t.resource != "") != (job.resource != "") do return "the server's OAuth discovery mode changed; log in again"
	if t.resource != "" {
		if t.resource != job.resource || t.issuer != job.issuer do return "the stored login does not match the server's protected-resource metadata; log in again"
		legacy := t.audience_mode == ""
		if legacy && job.audience_mode != "exact" do return "the stored login predates origin-level audiences; log in again"
		if !legacy && job.audience_mode != t.audience_mode do return "the stored login does not match the server's resource audience; log in again"
	}
	if t.token_endpoint != "" && t.token_endpoint != job.token_endpoint do return "the stored token endpoint does not match the authorization server's metadata; log in again"
	return ""
}

@(private = "file")
refresh_work :: proc(data: rawptr) {
	job := (^Refresh_Job)(data)
	defer free_all(context.temp_allocator)
	fail :: proc(job: ^Refresh_Job, message: string) {
		job.failure = strings.clone(message, heap())
	}
	fd := store_locked(true)
	if fd < 0 {
		fail(job, "the MCP login store is unavailable")
		return
	}
	defer linux.close(fd)
	entries := store_read(fd)
	stored, has := entries[job.name]
	if !has {
		set_token(job.name, nil)
		fail(job, "not logged in")
		return
	}
	// Another process (or caller) refreshed or logged in since: its token is the one to use.
	held, _ := copy_token(job.name)
	if stored.access != held.access {
		set_token(job.name, stored)
		if job.force || stored.expires > now_ms() + OAUTH_EXPIRY_SKEW_MS do return
	}
	if why := refresh_check(job, stored); why != "" {
		fail(job, why)
		return
	}
	token_endpoint := stored.token_endpoint if stored.token_endpoint != "" else job.token_endpoint
	pairs := make([dynamic][2]string, context.temp_allocator)
	append(&pairs, [2]string{"grant_type", "refresh_token"}, [2]string{"refresh_token", stored.refresh})
	if stored.client_id != "" do append(&pairs, [2]string{"client_id", stored.client_id})
	if secret := oauth_servers[job.name].client_secret; secret != "" do append(&pairs, [2]string{"client_secret", secret})
	if stored.resource != "" do append(&pairs, [2]string{"resource", stored.resource})
	status, body, failure := token_post(token_endpoint, form_encode(pairs[:]), job.name)
	if failure != "" {
		fail(job, failure)
		return
	}
	token, token_failure := token_from(status, body, stored.refresh)
	if token_failure != "" {
		fail(job, token_failure)
		return
	}
	token.endpoint, token.token_endpoint, token.client_id = stored.endpoint, token_endpoint, stored.client_id
	token.resource, token.issuer, token.audience_mode = stored.resource, stored.issuer, stored.audience_mode
	entries[job.name] = token
	if !store_write(fd, entries) {
		fail(job, "the refreshed login could not be stored")
		return
	}
	set_token(job.name, token)
}

@(private = "file")
refresh_done :: proc(data: rawptr, resumed: bool) -> Janet {
	job := (^Refresh_Job)(data)
	h := heap()
	defer {
		for s in ([?]string{job.name, job.token_endpoint, job.resource, job.issuer, job.audience_mode, job.failure}) do delete(s, h)
		free(job, h)
	}
	if job.failure != "" {
		offload_raise = true
		return jstring(job.failure)
	}
	return janet_wrap_nil()
}

// (native/oauth-refresh name facts force) -> nil, or raises why the login cannot be
// refreshed. Waits off the event loop.
native_oauth_refresh :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 3)
	job: ^Refresh_Job
	{
		defer free_all(context.temp_allocator)
		name, _ := jbytes(argv[0])
		if !oauth_uses(name) do janet_panic("the server does not use OAuth login")
		h := heap()
		facts := argv[1]
		job = new(Refresh_Job, h)
		job^ = {
			name = strings.clone(name, h),
			token_endpoint = strings.clone(string_field(facts, "token-endpoint"), h),
			resource = strings.clone(string_field(facts, "resource"), h),
			issuer = strings.clone(string_field(facts, "issuer"), h),
			audience_mode = strings.clone(string_field(facts, "audience-mode"), h),
			force = janet_truthy(argv[2]) != 0,
		}
	}
	await_thread(refresh_work, refresh_done, job)
}

// (native/oauth-logout name) -> whether a login was removed.
native_oauth_logout :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 1)
	name, _ := jbytes(argv[0])
	if !oauth_uses(name) do return janet_wrap_boolean(0)
	oauth_sync(name)
	_, had := copy_token(name)
	if had && !oauth_save(name, nil) do janet_panic("the MCP login store cannot be written")
	return janet_wrap_boolean(had ? 1 : 0)
}
