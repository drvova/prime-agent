package main

// Web reading for eval sessions granted {:web true}: one GET without credentials or
// cookies, http(s) only (redirects too, at most 5), bounded by size, the cell's
// deadline and cancellation. Connections to loopback, private, link-local (cloud
// metadata), shared, multicast and unspecified addresses are refused before connecting,
// for every hop, so a page cannot steer a session into the local network.
//   fetch url max-bytes -> "<status>\n<content-type>\n<final url>\n<whole|cut>\n<body>"
// PRIME_WEB_ALLOW_LOOPBACK=yes (read at startup, for tests) admits 127.0.0.0/8 and ::1.
import "base:runtime"
import c "core:c"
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
	allow_loopback = os.get_env("PRIME_WEB_ALLOW_LOOPBACK", context.temp_allocator) == "yes"
	os.unset_env("PRIME_WEB_ALLOW_LOOPBACK")
	load_browser_settings()
}

public_ipv4 :: proc "contextless" (a: [4]u8) -> bool {
	return public_ipv4_with(a, allow_loopback)
}

// The same test with loopback (127.0.0.0/8, ::1) admitted only when loopback is set.
public_ipv4_with :: proc "contextless" (a: [4]u8, loopback: bool) -> bool {
	switch {
	case a[0] == 127: return loopback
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

public_ipv6 :: proc "contextless" (a: [16]u8) -> bool {
	return public_ipv6_with(a, allow_loopback)
}

public_ipv6_with :: proc "contextless" (a: [16]u8, loopback: bool) -> bool {
	zero_prefix := true
	for i in 0 ..< 10 do if a[i] != 0 do zero_prefix = false
	if zero_prefix && a[10] == 0xFF && a[11] == 0xFF do return public_ipv4_with({a[12], a[13], a[14], a[15]}, loopback)
	if zero_prefix && a[10] == 0 && a[11] == 0 {
		// ::/96 holds :: and the IPv4-compatible forms, all refused; ::1 is loopback.
		return a[12] == 0 && a[13] == 0 && a[14] == 0 && a[15] == 1 && loopback
	}
	switch {
	case a == {0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0, a[12], a[13], a[14], a[15]}: return false // IPv4-translated
	case a[0] == 0x20 && a[1] == 0x02: return public_ipv4_with({a[2], a[3], a[4], a[5]}, loopback) // 6to4 embeds IPv4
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

// Whether a socket address (struct sockaddr bytes) is public; the browser's proxy
// (browser.odin) applies the same test to every connection it makes.
public_sockaddr :: proc "contextless" (raw: [^]u8) -> bool {
	family := (^u16)(raw)^
	switch c.int(family) {
	case c.int(posix.AF.INET): return public_ipv4({raw[4], raw[5], raw[6], raw[7]})
	case c.int(posix.AF.INET6):
		a: [16]u8
		for i in 0 ..< 16 do a[i] = raw[8 + i]
		return public_ipv6(a)
	}
	return false
}

// The address policy of a transfer outside the web capability (MCP OAuth discovery,
// registration and token requests: transport.odin's :public, oauth.odin): public
// addresses only, loopback only when loopback is set (the configured MCP server is itself
// on this machine), whatever PRIME_WEB_ALLOW_LOOPBACK says. blocked records a refusal.
Address_Policy :: struct {
	loopback, blocked: bool,
}

public_sockaddr_with :: proc "contextless" (raw: [^]u8, loopback: bool) -> bool {
	family := (^u16)(raw)^
	switch c.int(family) {
	case c.int(posix.AF.INET): return public_ipv4_with({raw[4], raw[5], raw[6], raw[7]}, loopback)
	case c.int(posix.AF.INET6):
		a: [16]u8
		for i in 0 ..< 16 do a[i] = raw[8 + i]
		return public_ipv6_with(a, loopback)
	}
	return false
}

// curl's OPENSOCKETFUNCTION for an Address_Policy (its OPENSOCKETDATA).
policy_open_socket :: proc "c" (client: rawptr, purpose: curl.socktype, address: ^curl.sockaddr) -> curl.socket_t {
	policy := (^Address_Policy)(client)
	if !public_sockaddr_with(([^]u8)(&address.addr), policy.loopback) {
		policy.blocked = true
		return curl.SOCKET_BAD
	}
	return curl.socket_t(posix.socket(posix.AF(address.family), posix.Sock(address.socktype), posix.Protocol(address.protocol)))
}

// Admits a connection only to a public address.
@(private = "file")
open_socket :: proc "c" (client: rawptr, purpose: curl.socktype, address: ^curl.sockaddr) -> curl.socket_t {
	if !public_sockaddr(([^]u8)(&address.addr)) {
		(^bool)(client)^ = true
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
	if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") do return false, "only http and https URLs can be read"
	f := Fetch{body = make([dynamic]u8, context.temp_allocator), deadline = deadline}
	f.limit = clamp(strconv.parse_int(max_text, 10) or_else 2 * 1024 * 1024, 1024, MAX_FETCH)
	error_buffer: [curl.ERROR_SIZE]u8
	e := curl.easy_init()
	if e == nil do return false, "cannot start a request"
	defer curl.easy_cleanup(e)
	curl.easy_setopt(e, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(e, .PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .REDIR_PROTOCOLS_STR, cstring("https,http"))
	curl.easy_setopt(e, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(e, .MAXREDIRS, c.long(5))
	curl.easy_setopt(e, .PROXY, cstring(""))
	curl.easy_setopt(e, .NOPROXY, cstring("*"))
	curl.easy_setopt(e, .NOSIGNAL, c.long(1))
	curl.easy_setopt(e, .CONNECTTIMEOUT, c.long(20))
	curl.easy_setopt(e, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(e, .USERAGENT, cstring("Mozilla/5.0 (compatible; Prime Agent)"))
	curl.easy_setopt(e, .OPENSOCKETFUNCTION, open_socket)
	curl.easy_setopt(e, .OPENSOCKETDATA, &f.blocked)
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
