package main

// Streaming HTTP transfers driven from the Janet event loop (curl multi, one per transfer):
//   (native/http-open request) -> id; policy violations (bad URL, unbound credential,
//        unsafe header or method) raise a Janet error (request_headers below).
//        request: {:method "POST" :url s :headers {name value} :body s? :credential ref? :auth {:header :prefix}
//                  :header-templates {name template}? :expand bool?}; templates and, with :expand,
//                  the URL have OMP's ${NAME} references expanded natively (MCP's configured servers)
//   (native/http-read id) -> {:status n :data bytes :done bool :headers {name value}?
//        :error s? :cancelled bool?}
//        advances the transfer without blocking and returns the bytes received since the
//        last read; a finished transfer reports its outcome once and is released.
//        :headers holds only the response headers in RESPONSE_HEADERS (lowercase names)
//        the final response sent so far.
//   (native/http-wait id) -> nil; suspends the calling fiber until the transfer's sockets
//        have activity (or curl's own timer is due), at most WAIT_SLICE_MS: the wait runs
//        on a thread (offload.odin), so an idle transfer costs no polling on the loop. The
//        thread only poll(2)s the descriptors curl named on the main thread; every curl
//        call stays on the main thread.
// A transfer is driven through curl's event interface (libcurl >= 7.81, any descriptor
// number): curl names each socket and the events it waits for through its socket
// callback (track_socket), and a read hands every named socket to curl, which tests it
// itself, then runs curl's due timers.
// Connections, TLS sessions and DNS answers are reused across transfers through one curl
// share per credential name (none being one more): a connection carries requests that
// all send the same credential, to the origin curl opened it for (curl reuses a
// connection only for the same scheme, host and port, with the same TLS settings and no
// proxy). Web fetches (web.odin) use no share: each of their connections passes the
// address check.
//   (native/http-close id) -> nil; aborts and releases (idempotent).
// agent/transport.janet drives these from a fiber, so other fibers run while it streams.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import curl "vendor:curl"

// libcurl's global state (OpenSSL's initialization, about 2 ms) is set up by the first
// transfer rather than at every start; any thread, once.
@(private = "file")
curl_once: sync.Once
@(private = "file")
curl_ready: bool

curl_init :: proc() -> bool {
	sync.once_do(&curl_once, proc() {curl_ready = curl.global_init(curl.GLOBAL_DEFAULT) == .E_OK})
	return curl_ready
}

curl_cleanup :: proc() {
	if curl_ready do curl.global_cleanup()
}

// The one easy-handle setup, under the host's one network policy (model transfers, MCP,
// OAuth grants, web reads): http(s) only, no redirects (a caller may enable them), proxies
// only from native configuration, never from the environment, no signals, any content
// encoding, libcurl's message in error_buffer (curl_failure); the request's headers (from
// request_headers), method and body. has_body: a body is sent (POST unless method says
// otherwise); without one the method defaults to GET.
curl_easy :: proc(url: string, error_buffer: ^[curl.ERROR_SIZE]u8, headers: ^curl.slist, method, body: string, has_body: bool) -> ^curl.CURL {
	e := curl.easy_init()
	if e == nil do return nil
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, CURLOPT_PROTOCOLS, c.long(curl.PROTO_HTTPS | curl.PROTO_HTTP)) // redirects too
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(e, .ERRORBUFFER, &error_buffer[0])
	if headers != nil do curl.easy_setopt(e, .HTTPHEADER, headers)
	if has_body {
		curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(body)))
		curl.easy_setopt(e, .COPYPOSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
	}
	if method != "" && method != (has_body ? "POST" : "GET") {
		curl.easy_setopt(e, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
	}
	return e
}

// CURLOPT_PROTOCOLS (libcurl 7.19.4), which Odin's binding leaves out as deprecated: its
// replacement, CURLOPT_PROTOCOLS_STR, needs libcurl 7.85, and an older one would ignore it.
@(private = "file")
CURLOPT_PROTOCOLS :: curl.option(curl.OPTTYPE_LONG + 181)

// A blocking transfer's response body (OAuth grants, web reads): kept up to limit bytes;
// more stops the transfer (too_large).
Buffered :: struct {
	body:      [dynamic]u8,
	limit:     int,
	too_large: bool,
}

collect_buffered :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	b := (^Buffered)(user)
	n := int(size * count)
	keep := min(n, b.limit - len(b.body))
	if keep > 0 do append(&b.body, ..data[:keep])
	if keep < n {
		b.too_large = true
		return 0
	}
	return c.size_t(n)
}

// Why a transfer failed: libcurl's detailed message, else the code's.
curl_failure :: proc(code: curl.code, error_buffer: ^[curl.ERROR_SIZE]u8) -> string {
	detail := string(cstring(&error_buffer[0]))
	return detail if detail != "" else string(curl.easy_strerror(code))
}

MAX_RESPONSE_BYTES :: 256 * 1024 * 1024
MAX_TRANSFERS :: 32
// Framing and routing belong to the transport; Janet may not set them.
RESERVED_HEADERS :: [?]string{"host", "content-length", "transfer-encoding", "connection", "te", "upgrade"}
METHODS :: [?]string{"GET", "POST", "PUT", "PATCH", "DELETE"}
// The response headers Janet may read (MCP's content type and session id, Anthropic's request id); nothing else.
RESPONSE_HEADERS :: [?]string{"content-type", "mcp-session-id", "request-id"}
MAX_RESPONSE_HEADER :: 1024
CONNECT_TIMEOUT_SECONDS :: 30
STALL_SECONDS :: 300 // abort when less than one byte arrives in this window
// A wait ends after this long even without activity, so SIGINT and a session's cancel
// (both checked by the reading fiber) are noticed promptly.
WAIT_SLICE_MS :: 50

cancel_requested: bool
@(private = "file")
transfers_open: i32

// SIGINT cancels every open transfer and all native work in flight (cells, helper
// replies); with none it exits as usual.
interrupt :: proc "c" (sig: c.int) {
	if sync.atomic_load(&transfers_open) == 0 && sync.atomic_load(&natives_busy) == 0 {
		end_all_groups()
		terminal_restore()
		libc._Exit(130)
	}
	sync.atomic_store(&cancel_requested, true)
}

@(private = "file")
Transfer :: struct {
	multi:        ^curl.CURLM,
	easy:         ^curl.CURL,
	headers:      ^curl.slist,
	status:       c.long,
	received:     int,
	pending:      [dynamic]u8, // received since the last read
	too_large:    bool,
	error_buffer: [curl.ERROR_SIZE]u8,
	kept:         [len(RESPONSE_HEADERS)]string, // values of RESPONSE_HEADERS, heap-owned
	waiting:      bool, // a thread polls its sockets; only that thread's finish frees it
	closed:       bool, // released while waiting
	// The sockets curl named and the events it waits for (track_socket), main thread only.
	sockets:      [MAX_POLLED]linux.Poll_Fd,
	socket_count: int,
	// What the waiting thread polls: a copy of sockets and wake, which a close signals;
	// filled on the main thread before the wait.
	polled:       [MAX_POLLED + 1]linux.Poll_Fd,
	polled_count: int,
	poll_ms:      i32,
	wake:         linux.Fd,
}

@(private = "file")
MAX_POLLED :: 8

// Shares by credential name ("" for none). Used from the main thread only.
@(private = "file")
shares: map[string]^curl.CURLSH

@(private = "file")
share_for :: proc(credential: string) -> ^curl.CURLSH {
	if share, found := shares[credential]; found do return share
	share := curl.share_init()
	if share == nil do return nil
	for data in ([?]curl.lock_data{.CONNECT, .SSL_SESSION, .DNS}) {
		curl.share_setopt(share, .CURLSHOPT_SHARE, data)
	}
	shares[strings.clone(credential)] = share
	return share
}

@(private = "file")
transfers: map[i32]^Transfer
@(private = "file")
next_transfer: i32

@(private = "file")
receive :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	t := (^Transfer)(user)
	n := int(size * count)
	t.received += n
	if t.received > MAX_RESPONSE_BYTES {
		t.too_large = true
		return 0
	}
	append(&t.pending, ..data[:n])
	return c.size_t(n)
}

// Keeps the allowlisted headers of the latest response (an interim 1xx response's
// headers are replaced by the final one's).
@(private = "file")
receive_header :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	t := (^Transfer)(user)
	n := int(size * count)
	line := string(data[:n])
	if strings.has_prefix(line, "HTTP/") {
		for &v in t.kept {
			delete(v)
			v = ""
		}
		return c.size_t(n)
	}
	name, sep, value := strings.partition(line, ":")
	if sep == "" do return c.size_t(n)
	value = strings.trim_space(value)
	if len(value) > MAX_RESPONSE_HEADER do return c.size_t(n)
	lower := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	for h, i in RESPONSE_HEADERS {
		if lower == h {
			delete(t.kept[i])
			t.kept[i] = strings.clone(value)
		}
	}
	return c.size_t(n)
}

// curl's socket callback, called from within curl's calls on the main thread: what is
// CURL_POLL_IN, _OUT, both, or _REMOVE. A socket past MAX_POLLED is not tracked; its
// activity is noticed when the wait slice ends.
@(private = "file")
track_socket :: proc "c" (easy: ^curl.CURL, s: curl.socket_t, what: c.int, user: rawptr, socketp: rawptr) -> c.int {
	t := (^Transfer)(user)
	fd := linux.Fd(s)
	i := 0
	for i < t.socket_count && t.sockets[i].fd != fd do i += 1
	if what == curl.POLL_REMOVE {
		if i < t.socket_count {
			t.socket_count -= 1
			t.sockets[i] = t.sockets[t.socket_count]
		}
		return 0
	}
	if i == t.socket_count {
		if i == MAX_POLLED do return 0
		t.socket_count += 1
	}
	events: linux.Fd_Poll_Events
	if what & curl.POLL_IN != 0 do events += {.IN}
	if what & curl.POLL_OUT != 0 do events += {.OUT}
	t.sockets[i] = {fd = fd, events = events}
	return 0
}

@(private = "file")
progress :: proc "c" (user: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	return sync.atomic_load(&cancel_requested) ? 1 : 0
}

header_safe :: proc(s: string) -> bool {
	for ch in transmute([]u8)s do if ch == '\r' || ch == '\n' || ch == 0 do return false
	return true
}

// A header name is an RFC 9110 token: no space, colon or control byte, so "Cookie " or
// "X-Api-Key\t" cannot slip past the reserved and credential checks below.
header_token :: proc(s: string) -> bool {
	if s == "" do return false
	for ch in transmute([]u8)s {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		case: return false
		}
	}
	return true
}

@(private = "file")
policy_message: [512]u8

// Copies the message to static storage so it survives cleanup before the panic.
@(private = "file")
refuse :: proc(reason: string) -> cstring {
	n := min(len(reason), len(policy_message) - 1)
	copy(policy_message[:n], reason)
	policy_message[n] = 0
	return cstring(&policy_message[0])
}

Header :: struct {
	name, value: string,
}

// The one request header policy and the one place a secret enters a request (model
// transfers and MCP through native/http-open, a cell's web request, OAuth grants). The
// caller's headers go as given, unless unsafe (a line break or NUL, a ':' in the name),
// reserved for the transport (RESERVED_HEADERS, proxy-*, cookie) or the credential's own.
// credential (optional): a bound credential's secret goes first, in its header, only to an
// origin it is bound to. Its header is auth_header (one of AUTH_HEADERS, or the one the
// binding names), or for a cell (from_worker) the one SEARCH_KEYS names, a cell carrying no
// other credential. refusal: why the request may not be sent ("" when it may).
request_headers :: proc(origin: string, headers: []Header, credential := "", auth_header := "", prefix := "", from_worker := false) -> (list: ^curl.slist, refusal: string) {
	header := ""
	if credential != "" {
		b := credential_binding(credential)
		if from_worker && (b == nil || b.search_header == "") do return list, strings.concatenate({"not a web search credential: ", credential}, context.temp_allocator)
		if !credential_bound(credential, origin) do return list, strings.concatenate({"credential is not bound to origin: ", credential, " ", origin}, context.temp_allocator)
		if from_worker {
			header = b.search_header
		} else {
			header = strings.to_lower(auth_header, context.temp_allocator)
			allowed := false
			for h in AUTH_HEADERS do allowed ||= h == header
			if b.header != "" do allowed = b.header == header
			if !allowed do return list, strings.concatenate({"credential header not allowed: ", auth_header}, context.temp_allocator)
		}
		if b.secret == "" do return list, strings.concatenate({"credential is not set: ", credential}, context.temp_allocator)
		if !header_safe(prefix) || !header_safe(b.secret) do return list, strings.concatenate({"unsafe credential header: ", credential}, context.temp_allocator)
		line := strings.concatenate({header, ": ", prefix, b.secret}, context.temp_allocator)
		cline := strings.clone_to_cstring(line, context.temp_allocator)
		list = curl.slist_append(list, cline)
		// libcurl keeps its own copy; scrub ours before the temp allocator reuses them.
		mem.zero_slice(transmute([]u8)line)
		mem.zero(rawptr(cline), len(line))
	}
	for h in headers {
		if !header_token(h.name) || !header_safe(h.value) {
			return list, strings.concatenate({"unsafe header: ", h.name}, context.temp_allocator)
		}
		lower := strings.to_lower(h.name, context.temp_allocator)
		if header != "" && lower == header do return list, strings.concatenate({"header would override the credential: ", h.name}, context.temp_allocator)
		reserved := strings.has_prefix(lower, "proxy-") || lower == "cookie"
		for r in RESERVED_HEADERS do reserved ||= lower == r
		if reserved do return list, strings.concatenate({"header is reserved for the transport: ", h.name}, context.temp_allocator)
		list = curl.slist_append(list, strings.clone_to_cstring(strings.concatenate({h.name, ": ", h.value}, context.temp_allocator), context.temp_allocator))
	}
	return list, ""
}

// A request's :headers as given, then its :header-templates (MCP's configured headers)
// with OMP's ${NAME} references expanded here. A server's own values (a session id) are
// never expanded.
@(private = "file")
janet_headers :: proc(request: Janet) -> (headers: [dynamic]Header, refusal: string) {
	headers = make([dynamic]Header, context.temp_allocator)
	for field in ([?]cstring{"headers", "header-templates"}) {
		entries: [^]Janet_KV
		count, capacity: i32
		value := jfield(request, field)
		if jis(value, .Nil) do continue
		if janet_dictionary_view(value, &entries, &count, &capacity) == 0 do return headers, "headers must be a dictionary"
		for kv in entries[:capacity] {
			if jis(kv.key, .Nil) do continue
			name, name_ok := jbytes(kv.key)
			text, text_ok := jbytes(kv.value)
			if !name_ok || !text_ok do return headers, strings.concatenate({"unsafe header: ", name}, context.temp_allocator)
			if field == "header-templates" do text = expand_env_references(text)
			append(&headers, Header{name, text})
		}
	}
	return headers, ""
}

@(private = "file")
release :: proc(id: i32) {
	t, found := transfers[id]
	if !found do return
	delete_key(&transfers, id)
	sync.atomic_sub(&transfers_open, 1)
	if t.waiting {
		// The waiting thread returns at once and its finish frees the transfer.
		t.closed = true
		one := u64(1)
		if t.wake > 0 do linux.write(t.wake, ([^]u8)(&one)[:8])
		return
	}
	free_transfer(t)
}

@(private = "file")
free_transfer :: proc(t: ^Transfer) {
	curl.multi_remove_handle(t.multi, t.easy)
	curl.easy_cleanup(t.easy)
	curl.multi_cleanup(t.multi)
	curl.slist_free_all(t.headers)
	if t.wake > 0 do linux.close(t.wake)
	delete(t.pending)
	for v in t.kept do delete(v)
	free(t)
}

@(private = "file")
transfer_arg :: proc(argv: [^]Janet, name: cstring) -> i32 {
	if !jis(argv[0], .Number) do janet_panic(name)
	return i32(janet_unwrap_number(argv[0]))
}

native_http_open :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	request := argv[0]
	if !jis(request, .Table) && !jis(request, .Struct) do janet_panic("native/http-open: request must be a dictionary")

	refusal: cstring
	id: i32
	{
		defer free_all(context.temp_allocator)
		// :expand (MCP's configured servers): OMP's ${NAME} references in the URL are
		// expanded here (as in :header-templates, janet_headers), so Janet holds only the
		// template; refusals quote the template.
		expand := janet_truthy(jfield(request, "expand")) != 0
		template, url_ok := jbytes(jfield(request, "url"))
		url := expand_env_references(template) if expand && url_ok else template
		method, _ := jbytes(jfield(request, "method"))
		body, has_body := jbytes(jfield(request, "body"))
		origin, origin_ok := url_origin(url)
		if !url_ok || !origin_ok || !origin_allowed(origin) {
			refusal = refuse(strings.concatenate({"URL not allowed: ", template}, context.temp_allocator))
		}
		if method == "" do method = has_body ? "POST" : "GET"
		known := false
		for m in METHODS do known ||= m == method
		if !known do refusal = refuse(strings.concatenate({"method not allowed: ", method}, context.temp_allocator))
		if len(transfers) >= MAX_TRANSFERS do refusal = refuse(strings.concatenate({"too many open transfers: ", template}, context.temp_allocator))
		if refusal == nil && !curl_init() do refusal = refuse(strings.concatenate({"libcurl initialization failed: ", template}, context.temp_allocator))
		credential, _ := jbytes(jfield(request, "credential"))
		headers: ^curl.slist
		if refusal == nil {
			given, why := janet_headers(request)
			auth := jfield(request, "auth")
			auth_header, _ := jbytes(jfield(auth, "header"))
			prefix, _ := jbytes(jfield(auth, "prefix"))
			if why == "" do headers, why = request_headers(origin, given[:], credential, auth_header, prefix)
			if why != "" do refusal = refuse(why)
		}
		if refusal != nil {
			curl.slist_free_all(headers)
		} else {
			t := new(Transfer)
			t.headers = headers
			t.easy = curl_easy(url, &t.error_buffer, headers, method, body, has_body)
			t.multi = curl.multi_init()
			curl.multi_setopt(t.multi, .SOCKETFUNCTION, track_socket)
			curl.multi_setopt(t.multi, .SOCKETDATA, t)
			e := t.easy
			curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(CONNECT_TIMEOUT_SECONDS))
			curl.easy_setopt(e, .LOW_SPEED_LIMIT, c.long(1))
			curl.easy_setopt(e, .LOW_SPEED_TIME, c.long(STALL_SECONDS))
			if share := share_for(credential); share != nil do curl.easy_setopt(e, .SHARE, share)
			curl.easy_setopt(e, .WRITEFUNCTION, receive)
			curl.easy_setopt(e, .WRITEDATA, t)
			curl.easy_setopt(e, .HEADERFUNCTION, receive_header)
			curl.easy_setopt(e, .HEADERDATA, t)
			curl.easy_setopt(e, .NOPROGRESS, c.long(0))
			curl.easy_setopt(e, .XFERINFOFUNCTION, progress)
			curl.multi_add_handle(t.multi, e)
			next_transfer += 1
			id = next_transfer
			transfers[id] = t
			sync.atomic_add(&transfers_open, 1)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_integer(id)
}

native_http_read :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	id := transfer_arg(argv, "native/http-read: transfer id expected")
	t, found := transfers[id]
	if !found do janet_panic("native/http-read: unknown transfer")
	if t.waiting do janet_panic("native/http-read: the transfer is being waited for")
	// Advances without blocking: curl tests each socket it named (no events given), then
	// runs its due timers, which is also how a new transfer starts.
	running: c.int
	named := t.sockets
	for s in named[:t.socket_count] do curl.multi_socket_action(t.multi, curl.socket_t(s.fd), 0, &running)
	curl.multi_socket_action(t.multi, curl.SOCKET_TIMEOUT, 0, &running)
	done := false
	code := curl.code.E_OK
	left: c.int
	for msg := curl.multi_info_read(t.multi, &left); msg != nil; msg = curl.multi_info_read(t.multi, &left) {
		if msg.msg == .DONE {
			done = true
			code = msg.data.result
		}
	}
	if t.status == 0 do curl.easy_getinfo(t.easy, .RESPONSE_CODE, &t.status)
	result := janet_table(7)
	janet_table_put(result, jkeyword("status"), janet_wrap_integer(i32(t.status)))
	headers := janet_table(i32(len(RESPONSE_HEADERS)))
	any_header := false
	for h, i in RESPONSE_HEADERS {
		if t.kept[i] == "" do continue
		any_header = true
		janet_table_put(headers, jstring(h), jstring(t.kept[i]))
	}
	if any_header do janet_table_put(result, jkeyword("headers"), janet_wrap_table(headers))
	janet_table_put(result, jkeyword("data"), janet_wrap_string(janet_string(raw_data(t.pending), i32(len(t.pending)))))
	clear(&t.pending)
	janet_table_put(result, jkeyword("done"), janet_wrap_boolean(done ? 1 : 0))
	if done {
		message := ""
		cancelled := false
		switch {
		case code == .E_OK:
		case t.too_large:
			message = "response exceeds the native size limit"
		case code == .E_ABORTED_BY_CALLBACK:
			cancelled = true
			message = "cancelled"
		case:
			message = curl_failure(code, &t.error_buffer)
		}
		if message != "" {
			janet_table_put(result, jkeyword("error"), jstring(message))
			janet_table_put(result, jkeyword("cancelled"), janet_wrap_boolean(cancelled ? 1 : 0))
		}
		release(id)
	}
	return janet_wrap_table(result)
}

native_http_wait :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	t, found := transfers[transfer_arg(argv, "native/http-wait: transfer id expected")]
	if !found do janet_panic("native/http-wait: unknown transfer")
	if t.waiting do janet_panic("native/http-wait: the transfer is already waited for")
	// Activity already pending (a connect that completed at once) or curl's timer due: no
	// thread needed.
	ready: c.int
	timeout: c.long
	if curl.multi_wait(t.multi, nil, 0, 0, &ready) != .OK || ready > 0 do return janet_wrap_nil()
	if curl.multi_timeout(t.multi, &timeout) != .OK || timeout == 0 do return janet_wrap_nil()
	t.poll_ms = i32(WAIT_SLICE_MS if timeout < 0 else min(timeout, WAIT_SLICE_MS))
	copy(t.polled[:], t.sockets[:t.socket_count])
	t.polled_count = t.socket_count
	if t.wake <= 0 {
		// Without one (no descriptor left), a close is seen when the slice ends.
		wake, err := linux.eventfd(0, {.CLOEXEC})
		t.wake = wake if err == .NONE else -1
	}
	t.polled[t.polled_count] = {fd = t.wake, events = {.IN}}
	t.waiting = true
	await_thread(wait_transfer, transfer_waited, t)
}

// On a thread: polls the descriptors curl named (no curl call: the connection share is
// the main thread's). The main thread neither reads the transfer nor frees it while it
// is waited for; a close only signals wake.
@(private = "file")
wait_transfer :: proc(data: rawptr) {
	t := (^Transfer)(data)
	linux.poll(t.polled[:t.polled_count + 1], t.poll_ms)
}

@(private = "file")
transfer_waited :: proc(data: rawptr, resumed: bool) -> Janet {
	t := (^Transfer)(data)
	t.waiting = false
	if t.closed do free_transfer(t)
	return janet_wrap_nil()
}

native_http_close :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	release(transfer_arg(argv, "native/http-close: transfer id expected"))
	return janet_wrap_nil()
}

// An interrupt cancels the turn it lands in; only a new turn forgets it, so a Ctrl-C that
// lands between two transfers or cells of a turn is not lost.
native_turn_start :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	sync.atomic_store(&cancel_requested, false)
	return janet_wrap_nil()
}

