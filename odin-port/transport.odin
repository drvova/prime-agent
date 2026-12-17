package main

// Generic streaming HTTP transport exposed to Janet as (native/http request on-chunk).
//
// request: {:method "POST" :url s :headers {name value} :body s? :credential ref? :auth {:header :prefix}}
// on-chunk: (fn [status bytes]) called per received body chunk; returning :cancel aborts.
// Returns {:status n} or {:status n :error message :cancelled bool} for transport failures.
// Policy violations (bad URL, unbound credential, unsafe header) raise a Janet error.
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:mem"
import "core:strings"
import "core:sync"
import curl "vendor:curl"

MAX_RESPONSE_BYTES :: 256 * 1024 * 1024
// Framing and routing belong to the transport; Janet may not set them.
RESERVED_HEADERS :: [?]string{"host", "content-length", "transfer-encoding", "connection", "te", "upgrade"}
METHODS :: [?]string{"GET", "POST", "PUT", "PATCH", "DELETE"}
CONNECT_TIMEOUT_SECONDS :: 30
STALL_SECONDS :: 300 // abort when less than one byte arrives in this window

cancel_requested: bool
@(private = "file")
transfer_active: bool

// SIGINT cancels the active transfer or cell; with neither active it exits as usual.
interrupt :: proc "c" (sig: c.int) {
	if !sync.atomic_load(&transfer_active) && !sync.atomic_load(&cell_active) do libc._Exit(130)
	sync.atomic_store(&cancel_requested, true)
}

Transfer :: struct {
	easy:          ^curl.CURL,
	on_chunk:      ^Janet_Function,
	status:        c.long,
	received:      int,
	cancelled:     bool,
	too_large:     bool,
	raised:        bool,
	janet_error:   Janet,
}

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
	if t.status == 0 do curl.easy_getinfo(t.easy, .RESPONSE_CODE, &t.status)
	args := [2]Janet{janet_wrap_integer(i32(t.status)), janet_wrap_string(janet_string(data, i32(n)))}
	out: Janet
	signal := janet_pcall(t.on_chunk, 2, &args[0], &out, nil)
	if signal != 0 {
		t.raised = true
		// Only errors carry a message; a yield or event cannot resume inside a transfer.
		t.janet_error = signal == 1 ? out : jstring("native/http: on-chunk may not yield")
		return 0
	}
	if out == jkeyword("cancel") {
		t.cancelled = true
		return 0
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
		if !credential_bound(name, origin) do return list, refuse("credential is not bound to origin", name, origin)
		auth := jfield(request, "auth")
		header, _ := jbytes(jfield(auth, "header"))
		prefix, _ := jbytes(jfield(auth, "prefix"))
		auth_header = strings.to_lower(header, context.temp_allocator)
		allowed := false
		for h in AUTH_HEADERS do allowed ||= h == auth_header
		if !allowed || !header_safe(prefix) do return list, refuse("credential header not allowed", header)
		secret, found := credential_secret(name)
		if !found do return list, refuse("credential is not set", name)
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
result_table :: proc(t: ^Transfer, message: string) -> Janet {
	result := janet_table(4)
	janet_table_put(result, jkeyword("status"), janet_wrap_integer(i32(t.status)))
	if message != "" {
		janet_table_put(result, jkeyword("error"), jstring(message))
		janet_table_put(result, jkeyword("cancelled"), janet_wrap_boolean(t.cancelled ? 1 : 0))
	}
	return janet_wrap_table(result)
}

native_http :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	on_chunk := janet_getfunction(argv, 1)
	request := argv[0]
	if !jis(request, .Table) && !jis(request, .Struct) do janet_panic("native/http: request must be a dictionary")

	refusal: cstring
	result: Janet
	t := Transfer{on_chunk = on_chunk}
	{
		defer free_all(context.temp_allocator)
		url, url_ok := jbytes(jfield(request, "url"))
		method, _ := jbytes(jfield(request, "method"))
		body, has_body := jbytes(jfield(request, "body"))
		origin, origin_ok := url_origin(url)
		if !url_ok || !origin_ok || !origin_allowed(origin) {
			refusal = refuse("URL not allowed", url)
		}
		if method == "" do method = has_body ? "POST" : "GET"
		known := false
		for m in METHODS do known ||= m == method
		if !known do refusal = refuse("method not allowed", method)
		if sync.atomic_load(&transfer_active) do refusal = refuse("nested transfers are not allowed", url)
		headers: ^curl.slist
		if refusal == nil do headers, refusal = build_headers(request, origin)
		defer curl.slist_free_all(headers)
		if refusal == nil {
			error_buffer: [curl.ERROR_SIZE]u8
			t.easy = curl.easy_init()
			defer curl.easy_cleanup(t.easy)
			e := t.easy
			curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
			curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
			// Proxies come only from native configuration, never from the environment.
			curl.easy_setopt(e, .PROXY, cstring(""))
			curl.easy_setopt(e, .NOPROXY, cstring("*"))
			curl.easy_setopt(e, .FOLLOWLOCATION, c.long(0))
			curl.easy_setopt(e, .NOSIGNAL, c.long(1))
			curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(CONNECT_TIMEOUT_SECONDS))
			curl.easy_setopt(e, .LOW_SPEED_LIMIT, c.long(1))
			curl.easy_setopt(e, .LOW_SPEED_TIME, c.long(STALL_SECONDS))
			curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
			curl.easy_setopt(e, .HTTPHEADER, headers)
			curl.easy_setopt(e, .ERRORBUFFER, &error_buffer[0])
			curl.easy_setopt(e, .WRITEFUNCTION, receive)
			curl.easy_setopt(e, .WRITEDATA, &t)
			curl.easy_setopt(e, .NOPROGRESS, c.long(0))
			curl.easy_setopt(e, .XFERINFOFUNCTION, progress)
			if has_body {
				curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(body)))
				curl.easy_setopt(e, .COPYPOSTFIELDS, raw_data(body))
			}
			if method != (has_body ? "POST" : "GET") {
				curl.easy_setopt(e, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
			}
			sync.atomic_store(&cancel_requested, false)
			sync.atomic_store(&transfer_active, true)
			code := curl.easy_perform(e)
			sync.atomic_store(&transfer_active, false)
			if t.status == 0 do curl.easy_getinfo(e, .RESPONSE_CODE, &t.status)
			message := ""
			switch {
			case t.raised:
			case code == .E_OK:
			case t.too_large:
				message = "response exceeds the native size limit"
			case t.cancelled || code == .E_ABORTED_BY_CALLBACK:
				t.cancelled = true
				message = "cancelled"
			case:
				detail := string(cstring(&error_buffer[0]))
				message = detail != "" ? detail : string(curl.easy_strerror(code))
			}
			if !t.raised do result = result_table(&t, message)
		}
	}
	if refusal != nil do janet_panic(refusal)
	if t.raised do janet_panicv(t.janet_error)
	return result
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
