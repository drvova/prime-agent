package main

// Web reading for eval sessions granted {:web true}: one GET without credentials or
// cookies, http(s) only (redirects too, at most 5), bounded by size, the cell's
// deadline and cancellation. Connections to loopback, private, link-local (cloud
// metadata), shared, multicast and unspecified addresses are refused before connecting,
// for every hop, so a page cannot steer a session into the local network.
//   fetch url max-bytes -> "<status>\n<content-type>\n<final url>\n<whole|cut>\n<body>"
// OMP_WEB_ALLOW_LOOPBACK=yes (read at startup, for tests) admits 127.0.0.0/8 and ::1.
// Web search providers (agent/omp-web-search.janet) use web_request: a GET or POST with
// headers and a body, and optionally one search credential (web_search.odin) bound to the
// URL's origin, injected here into the header its binding names. A request that carries a
// credential, or goes to a self-hosted search origin the user configured, follows no
// redirect; only such an origin may resolve to a non-public address.
import "base:runtime"
import c "core:c"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import curl "vendor:curl"

MAX_FETCH :: 8 * 1024 * 1024

@(private = "file")
allow_loopback: bool

load_web_settings :: proc() {
	allow_loopback = os.get_env("OMP_WEB_ALLOW_LOOPBACK", context.temp_allocator) == "yes"
	os.unset_env("OMP_WEB_ALLOW_LOOPBACK")
}

@(private = "file")
public_ipv4 :: proc "contextless" (a: [4]u8) -> bool {
	switch {
	case a[0] == 127: return allow_loopback
	case a[0] == 0, a[0] == 10, a[0] >= 224: return false
	case a[0] == 100 && a[1] & 0xC0 == 64: return false // 100.64.0.0/10
	case a[0] == 169 && a[1] == 254: return false
	case a[0] == 172 && a[1] & 0xF0 == 16: return false
	case a[0] == 192 && a[1] == 168: return false
	case a[0] == 192 && a[1] == 0 && a[2] == 0: return false
	case a[0] == 198 && a[1] & 0xFE == 18: return false // benchmarking
	}
	return true
}

@(private = "file")
public_ipv6 :: proc "contextless" (a: [16]u8) -> bool {
	zero_prefix := true
	for i in 0 ..< 10 do if a[i] != 0 do zero_prefix = false
	if zero_prefix && a[10] == 0xFF && a[11] == 0xFF do return public_ipv4({a[12], a[13], a[14], a[15]})
	if zero_prefix && a[10] == 0 && a[11] == 0 {
		// ::/96 holds :: and the IPv4-compatible forms, all refused; ::1 is loopback.
		return a[12] == 0 && a[13] == 0 && a[14] == 0 && a[15] == 1 && allow_loopback
	}
	switch {
	case a == {0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0, a[12], a[13], a[14], a[15]}: return false // IPv4-translated
	case a[0] == 0x20 && a[1] == 0x02: return public_ipv4({a[2], a[3], a[4], a[5]}) // 6to4 embeds IPv4
	case a[0] == 0x20 && a[1] == 0x01 && a[2] == 0 && a[3] == 0: return false // Teredo
	case a[0] == 0xFE && a[1] & 0xC0 == 0xC0: return false // site-local (deprecated)
	case a[0] & 0xFE == 0xFC: return false // unique local
	case a[0] == 0xFE && a[1] & 0xC0 == 0x80: return false // link-local
	case a[0] == 0xFF: return false // multicast
	case a[0] == 0x20 && a[1] == 0x01 && a[2] == 0x0D && a[3] == 0xB8: return false // documentation
	case a[0] == 0x00 && a[1] == 0x64 && a[2] == 0xFF && a[3] == 0x9B: return false // NAT64 can reach IPv4 space
	}
	return true
}

// Admits a connection only to a public address.
@(private = "file")
open_socket :: proc "c" (client: rawptr, purpose: curl.socktype, address: ^curl.sockaddr) -> curl.socket_t {
	raw := ([^]u8)(&address.addr)
	family := (^u16)(raw)^
	allowed := false
	switch c.int(family) {
	case c.int(posix.AF.INET): allowed = public_ipv4({raw[4], raw[5], raw[6], raw[7]})
	case c.int(posix.AF.INET6):
		a: [16]u8
		for i in 0 ..< 16 do a[i] = raw[8 + i]
		allowed = public_ipv6(a)
	}
	f := (^Fetch)(client)
	if !allowed && !f.trusted {
		f.blocked = true
		return curl.SOCKET_BAD
	}
	return curl.socket_t(posix.socket(posix.AF(address.family), posix.Sock(address.socktype), posix.Protocol(address.protocol)))
}

@(private = "file")
Fetch :: struct {
	body:      [dynamic]u8,
	limit:     int,
	too_large: bool,
	deadline:  time.Time,
	blocked:   bool,
	trusted:   bool, // a self-hosted search origin: any address (web_search.odin)
}

@(private = "file")
collect_body :: proc "c" (data: [^]u8, size, count: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context()
	f := (^Fetch)(user)
	n := int(size * count)
	keep := min(n, f.limit - len(f.body))
	if keep > 0 do append(&f.body, ..data[:keep])
	if keep < n {
		f.too_large = true // the transfer stops; the reply says the body was cut
		return 0
	}
	return c.size_t(n)
}

@(private = "file")
fetch_progress :: proc "c" (user: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	f := (^Fetch)(user)
	if interrupted() do return 1
	context = runtime.default_context()
	return 1 if time.diff(time.now(), f.deadline) <= 0 else 0
}

web_fetch :: proc(url, max_text: string, deadline: time.Time) -> (bool, string) {
	return web_request("GET", url, "", "", "", "", max_text, deadline)
}

// headers: "Name: value" lines. credential: a search credential's name, or "".
web_request :: proc(method, url, headers, body, credential, prefix, max_text: string, deadline: time.Time) -> (bool, string) {
	if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") do return false, "only http and https URLs can be read"
	if method != "GET" && method != "POST" do return false, "only GET and POST requests are sent"
	origin, origin_ok := url_origin(url)
	if !origin_ok do return false, "the URL is not usable"
	f := Fetch{body = make([dynamic]u8, context.temp_allocator), deadline = deadline}
	f.trusted = self_hosted_search_origin(origin)
	f.limit = clamp(strconv.parse_int(max_text, 10) or_else 2 * 1024 * 1024, 1024, MAX_FETCH)
	list: ^curl.slist
	defer curl.slist_free_all(list)
	rest := headers
	for line in strings.split_lines_iterator(&rest) {
		if line == "" do continue
		name, sep, _ := strings.partition(line, ":")
		lower := strings.to_lower(strings.trim_space(name), context.temp_allocator)
		if sep == "" || lower == "" || strings.contains(line, "\x00") || strings.contains(line, "\r") do return false, "unsafe header"
		for reserved in RESERVED_HEADERS do if lower == reserved do return false, "header is reserved for the transport"
		if strings.has_prefix(lower, "proxy-") || lower == "cookie" do return false, "header is reserved for the transport"
		if credential != "" && lower == search_credential_header(credential) do return false, "header would override the credential"
		list = curl.slist_append(list, strings.clone_to_cstring(line, context.temp_allocator))
	}
	if credential != "" {
		if !search_credential(credential) do return false, strings.concatenate({"not a web search credential: ", credential})
		if !credential_bound(credential, origin) do return false, strings.concatenate({"credential is not bound to origin: ", credential, " ", origin})
		secret, found := credential_secret(credential)
		if !found do return false, strings.concatenate({"credential is not set: ", credential})
		if strings.contains_any(prefix, "\r\n\x00") || strings.contains_any(secret, "\r\n\x00") do return false, "unsafe credential header"
		line := strings.concatenate({search_credential_header(credential), ": ", prefix, secret}, context.temp_allocator)
		cline := strings.clone_to_cstring(line, context.temp_allocator)
		list = curl.slist_append(list, cline)
		// libcurl keeps its own copy; scrub ours before the temp allocator reuses them.
		mem.zero_slice(transmute([]u8)line)
		mem.zero(rawptr(cline), len(line))
	}
	error_buffer: [curl.ERROR_SIZE]u8
	if !curl_init() do return false, "libcurl initialization failed"
	e := curl.easy_init()
	if e == nil do return false, "cannot start a request"
	defer curl.easy_cleanup(e)
	follow := credential == "" && !f.trusted
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .REDIR_PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(1 if follow else 0))
	curl.easy_setopt(e, .MAXREDIRS, c.long(5))
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(20))
	curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(e, .USERAGENT, cstring("Mozilla/5.0 (compatible; Prime Agent)"))
	if list != nil do curl.easy_setopt(e, .HTTPHEADER, list)
	if method == "POST" {
		curl.easy_setopt(e, .POSTFIELDSIZE_LARGE, curl.off_t(len(body)))
		curl.easy_setopt(e, .COPYPOSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
	}
	curl.easy_setopt(e, .OPENSOCKETFUNCTION, open_socket)
	curl.easy_setopt(e, .OPENSOCKETDATA, &f)
	curl.easy_setopt(e, .WRITEFUNCTION, collect_body)
	curl.easy_setopt(e, .WRITEDATA, &f)
	curl.easy_setopt(e, .NOPROGRESS, c.long(0))
	curl.easy_setopt(e, .XFERINFOFUNCTION, fetch_progress)
	curl.easy_setopt(e, .XFERINFODATA, &f)
	curl.easy_setopt(e, .ERRORBUFFER, &error_buffer[0])
	code := curl.easy_perform(e)
	switch {
	case f.blocked: return false, "refused: the address is not on the public internet"
	case interrupted(): return false, "cancelled"
	case code == .E_ABORTED_BY_CALLBACK: return false, "the cell's time ran out"
	case code == .E_WRITE_ERROR && f.too_large:
	case code != .E_OK:
		detail := string(cstring(&error_buffer[0]))
		return false, strings.concatenate({"request failed: ", detail if detail != "" else string(curl.easy_strerror(code))})
	}
	status: c.long
	content_type, final_url: cstring
	curl.easy_getinfo(e, .RESPONSE_CODE, &status)
	curl.easy_getinfo(e, .CONTENT_TYPE, &content_type)
	curl.easy_getinfo(e, .EFFECTIVE_URL, &final_url)
	b := strings.builder_make()
	strings.write_int(&b, int(status))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, string(content_type) if content_type != nil else "")
	strings.write_byte(&b, '\n')
	strings.write_string(&b, string(final_url) if final_url != nil else url)
	strings.write_string(&b, "\ncut\n" if f.too_large else "\nwhole\n")
	strings.write_bytes(&b, f.body[:])
	return true, strings.to_string(b)
}
