package main

// Streaming HTTP transfers driven from the Janet event loop (curl multi, one per transfer):
//   (native/http-open request) -> id; policy violations (bad URL, unbound credential,
//        unsafe header or method) raise a Janet error.
//        request: {:method "POST" :url s :headers {name value} :body s? :credential ref? :auth {:header :prefix}
//                  :oauth-server name?}
//        :oauth-server names the MCP server whose OAuth login or refresh the request serves
//        (agent/mcp.janet's discovery and registration, whose URLs a remote server names):
//        it connects under that server's OAuth address policy (oauth.odin oauth_policy):
//        anywhere at the origin mcp.json configured, elsewhere public addresses only
//        (loopback too when the configured server is on this machine); such a transfer
//        shares no connection or DNS cache with any other.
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
import "core:sys/posix"
import curl "vendor:curl"

foreign import dl "system:dl"
@(default_calling_convention = "c")
foreign dl {
	dlsym :: proc(handle: rawptr, symbol: cstring) -> rawptr ---
}

Multi_Waitfds :: #type proc "c" (multi: ^curl.CURLM, fds: [^]curl.waitfd, size: c.uint, count: ^c.uint) -> curl.Mcode

// curl_multi_waitfds came with libcurl 8.8; older libraries (Ubuntu 24.04 has 8.5) lack it.
@(private = "file")
multi_waitfds :: proc() -> Multi_Waitfds {
	@(static) resolved: bool
	@(static) found: Multi_Waitfds
	if !resolved {
		found = Multi_Waitfds(dlsym(nil, "curl_multi_waitfds"))
		resolved = true
	}
	return found
}

MAX_RESPONSE_BYTES :: 256 * 1024 * 1024
MAX_TRANSFERS :: 32
// Framing and routing belong to the transport; Janet may not set them.
RESERVED_HEADERS :: [?]string{"host", "content-length", "transfer-encoding", "connection", "te", "upgrade"}
METHODS :: [?]string{"GET", "POST", "PUT", "PATCH", "DELETE"}
// The response headers Janet may read (MCP's content type and session id, the OAuth
// resource-metadata pointer an MCP server's 401 carries, and the model catalog's ETag,
// agent/catalog.janet); nothing else.
RESPONSE_HEADERS :: [?]string{"content-type", "mcp-session-id", "www-authenticate", "etag"}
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
		terminal_restore()
		sync_pending_logs() // store.odin: fsync only, async-signal-safe
		libc._Exit(130)
	}
	sync.atomic_store(&cancel_requested, true)
	terminal_interrupted() // a line client waiting for an answer cancels its turn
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
	policy:       Address_Policy, // with :oauth-server, the connection check's state
	kept:         [len(RESPONSE_HEADERS)]string, // values of RESPONSE_HEADERS, heap-owned
	waiting:      bool, // a thread polls its sockets; only that thread's finish frees it
	closed:       bool, // released while waiting
	// What the waiting thread polls: curl's descriptors (struct pollfd layout) and wake,
	// which a close signals; filled on the main thread before the wait.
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

@(private = "file")
progress :: proc "c" (user: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	return sync.atomic_load(&cancel_requested) ? 1 : 0
}

@(private = "file")
header_safe :: proc(s: string) -> bool {
	for ch in transmute([]u8)s do if ch == '\r' || ch == '\n' || ch == 0 do return false
	return true
}

@(private = "file")
policy_message: [512]u8

// Copies the message to static storage so it survives cleanup before the panic.
@(private = "file")
refuse :: proc(reason: string, args: ..string) -> cstring {
	msg := strings.concatenate({reason, ": ", strings.join(args, " ", context.temp_allocator)}, context.temp_allocator)
	n := min(len(msg), len(policy_message) - 1)
	copy(policy_message[:n], msg)
	policy_message[n] = 0
	return cstring(&policy_message[0])
}

@(private = "file")
build_headers :: proc(request: Janet, origin: string) -> (list: ^curl.slist, refusal: cstring) {
	auth_header := ""
	credential := jfield(request, "credential")
	if !jis(credential, .Nil) {
		name, _ := jbytes(credential)
		if !credential_bound(name, origin) do return list, refuse(CREDENTIAL_NOT_BOUND, name, origin)
		auth := jfield(request, "auth")
		header, _ := jbytes(jfield(auth, "header"))
		prefix, _ := jbytes(jfield(auth, "prefix"))
		auth_header = strings.to_lower(header, context.temp_allocator)
		allowed := false
		for h in AUTH_HEADERS do allowed ||= h == auth_header
		if bound, has := credential_header(name); has do allowed = bound == auth_header
		if !allowed || !header_safe(prefix) do return list, refuse("credential header not allowed", header)
		secret, found := credential_secret(name)
		if !found do return list, refuse(CREDENTIAL_NOT_SET, name)
		if !header_safe(secret) do return list, refuse("credential contains a line break", name)
		line := strings.concatenate({auth_header, ": ", prefix, secret}, context.temp_allocator)
		cline := strings.clone_to_cstring(line, context.temp_allocator)
		list = curl.slist_append(list, cline)
		// libcurl keeps its own copy; scrub ours before the temp allocator reuses them.
		mem.zero_slice(transmute([]u8)line)
		mem.zero(rawptr(cline), len(line))
	}
	entries: [^]Janet_KV
	count, capacity: i32
	headers := jfield(request, "headers")
	if !jis(headers, .Nil) && janet_dictionary_view(headers, &entries, &count, &capacity) == 0 {
		return list, refuse("headers must be a dictionary", "")
	}
	for kv in entries[:capacity] {
		if jis(kv.key, .Nil) do continue
		name, name_ok := jbytes(kv.key)
		value, value_ok := jbytes(kv.value)
		if !name_ok || !value_ok || !header_safe(name) || !header_safe(value) || strings.contains(name, ":") {
			return list, refuse("unsafe header", name)
		}
		lower := strings.to_lower(name, context.temp_allocator)
		if auth_header != "" && lower == auth_header {
			return list, refuse("header would override the credential", name)
		}
		for reserved in RESERVED_HEADERS {
			if lower == reserved || strings.has_prefix(lower, "proxy-") {
				return list, refuse("header is reserved for the transport", name)
			}
		}
		line := strings.concatenate({name, ": ", value}, context.temp_allocator)
		list = curl.slist_append(list, strings.clone_to_cstring(line, context.temp_allocator))
	}
	return list, nil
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

// The options every transfer starts from (this file's, web.odin's fetches, oauth.odin's
// token requests): http(s) only, no redirects, proxies only from native configuration
// (never the environment), no signals, a connect timeout; with a policy, its address
// check on every connection and no connection reused.
curl_common :: proc(e: ^curl.CURL, url: string, policy: ^Address_Policy, connect_seconds := CONNECT_TIMEOUT_SECONDS) {
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(connect_seconds))
	if policy != nil {
		curl.easy_setopt(e, .OPENSOCKETFUNCTION, policy_open_socket)
		curl.easy_setopt(e, .OPENSOCKETDATA, policy)
		curl.easy_setopt(e, .FRESH_CONNECT, c.long(1))
		curl.easy_setopt(e, .FORBID_REUSE, c.long(1))
	}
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
		url, url_ok := jbytes(jfield(request, "url"))
		method, _ := jbytes(jfield(request, "method"))
		body, has_body := jbytes(jfield(request, "body"))
		origin, origin_ok := url_origin(url)
		if !url_ok || !origin_ok || !origin_allowed(origin) {
			refusal = refuse(URL_NOT_ALLOWED, url)
		}
		if method == "" do method = has_body ? "POST" : "GET"
		known := false
		for m in METHODS do known ||= m == method
		if !known do refusal = refuse("method not allowed", method)
		if len(transfers) >= MAX_TRANSFERS do refusal = refuse("too many open transfers", url)
		headers: ^curl.slist
		if refusal == nil do headers, refusal = build_headers(request, origin)
		credential, _ := jbytes(jfield(request, "credential"))
		if refusal != nil {
			curl.slist_free_all(headers)
		} else {
			t := new(Transfer)
			t.headers = headers
			t.easy = curl.easy_init()
			t.multi = curl.multi_init()
			e := t.easy
			// An MCP OAuth request (agent/mcp.janet's discovery and registration, whose URLs a
			// remote server names) connects under oauth_policy (oauth.odin), and shares no
			// connection or DNS cache with any other transfer.
			policy: ^Address_Policy
			if server, given := jbytes(jfield(request, "oauth-server")); given {
				applies: bool
				if t.policy, applies = oauth_policy(strings.concatenate({"mcp:", server}, context.temp_allocator), origin); applies do policy = &t.policy
			}
			curl_common(e, url, policy)
			curl.easy_setopt(e, .LOW_SPEED_LIMIT, c.long(1))
			curl.easy_setopt(e, .LOW_SPEED_TIME, c.long(STALL_SECONDS))
			curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
			curl.easy_setopt(e, .HTTPHEADER, headers)
			if policy == nil do if share := share_for(credential); share != nil do curl.easy_setopt(e, .SHARE, share)
			curl.easy_setopt(e, .ERRORBUFFER, &t.error_buffer[0])
			curl.easy_setopt(e, .WRITEFUNCTION, receive)
			curl.easy_setopt(e, .WRITEDATA, t)
			curl.easy_setopt(e, .HEADERFUNCTION, receive_header)
			curl.easy_setopt(e, .HEADERDATA, t)
			curl.easy_setopt(e, .NOPROGRESS, c.long(0))
			curl.easy_setopt(e, .XFERINFOFUNCTION, progress)
			if has_body {
				curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(body)))
				curl.easy_setopt(e, .COPYPOSTFIELDS, raw_data(body))
			}
			if method != (has_body ? "POST" : "GET") {
				curl.easy_setopt(e, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
			}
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
	running: c.int
	curl.multi_perform(t.multi, &running)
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
		case t.policy.blocked:
			message = ADDRESS_NOT_ALLOWED + ": a private, link-local or loopback address"
		case code == .E_ABORTED_BY_CALLBACK:
			cancelled = true
			message = CANCELLED
		case:
			detail := string(cstring(&t.error_buffer[0]))
			message = detail != "" ? detail : string(curl.easy_strerror(code))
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
	fds: [MAX_POLLED]curl.waitfd
	count: c.uint
	t.polled_count = 0
	if waitfds := multi_waitfds(); waitfds != nil {
		if waitfds(t.multi, &fds[0], len(fds), &count) == .OK {
			// struct curl_waitfd is struct pollfd, and CURL_WAIT_POLL* are POLL*.
			for f in fds[:count] {
				t.polled[t.polled_count] = {fd = linux.Fd(f.fd), events = transmute(linux.Fd_Poll_Events)u16(f.events)}
				t.polled_count += 1
			}
		}
	} else {
		// libcurl before 8.8: its fd sets. A descriptor beyond FD_SETSIZE is not named and
		// is then seen when the slice ends.
		r, w, x: posix.fd_set
		top: c.int = -1
		if curl.multi_fdset(t.multi, &r, &w, &x, &top) == .OK {
			for fd in 0 ..= top {
				if t.polled_count == MAX_POLLED do break
				events: linux.Fd_Poll_Events
				if posix.FD_ISSET(posix.FD(fd), &r) do events += {.IN}
				if posix.FD_ISSET(posix.FD(fd), &w) do events += {.OUT}
				if posix.FD_ISSET(posix.FD(fd), &x) do events += {.PRI}
				if events == {} do continue
				t.polled[t.polled_count] = {fd = linux.Fd(fd), events = events}
				t.polled_count += 1
			}
		}
	}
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

// (native/credential-bound? name url): whether the native policy would send the secret.
native_credential_bound :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	name, name_ok := jbytes(argv[0])
	url, url_ok := jbytes(argv[1])
	origin, origin_ok := url_origin(url)
	bound := name_ok && url_ok && origin_ok && origin_allowed(origin) && credential_bound(name, origin)
	return janet_wrap_boolean(bound ? 1 : 0)
}

// An interrupt cancels the turn it lands in; only a new turn forgets it, so a Ctrl-C that
// lands between two transfers or cells of a turn is not lost.
native_turn_start :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	sync.atomic_store(&cancel_requested, false)
	sync.atomic_store(&interrupt_unseen, false)
	return janet_wrap_nil()
}

