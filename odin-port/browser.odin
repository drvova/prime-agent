package main

// The browser behind web-automate, web-read :save/:render and web-crawl :render (Rust:
// pa-core web_crawl/browser.rs, capture.rs, automate.rs): a headless Chromium driven
// natively over the DevTools protocol, for sessions granted {:web true} and trusted turns.
//
// Containment, all native:
//   - Chromium runs in its own user, network and PID namespaces (a `--browser-jail` copy
//     of this executable sets them up and execs it). The network namespace has only a
//     loopback interface, so the browser has no route anywhere: no DNS, no UDP (WebRTC,
//     QUIC), no direct TCP. Its one way out is a proxy listening on that loopback, whose
//     socket the jail hands to the host: the proxy runs here, in the host's network, and
//     connects only to public addresses (web.odin's test, PRIME_WEB_ALLOW_LOOPBACK
//     included) after resolving each name itself, so redirects, subresources, fetch/XHR,
//     WebSockets and DNS rebinding all meet the same check on the address it connects to.
//     Nothing outside the namespace can reach the proxy.
//   - The DevTools connection is a pipe (--remote-debugging-pipe) held by the host: no
//     port, and cells never see the protocol, only the operations below.
//   - A fresh profile in a private temporary directory, deleted when the browser closes;
//     no extensions, downloads denied, file choosers intercepted, http(s) navigation only.
//   - The jail is a process-group leader and Chromium is the init of its PID namespace:
//     killing the group ends every browser process. The browser closes when its cell
//     ends (session.odin), when the session closes, on cancellation, and when the host
//     dies (the jail watches a pipe). It is bounded by pages, steps, time (the cell's
//     deadline), traffic, memory (the group's resident size) and screenshot size.
//
// One capability request, "browse" with a JSON command, reaches it (capabilities.odin):
//   {"cmd":"open","viewport":[w,h],"javascript":bool,"initScript":js}
//   {"cmd":"goto","url":u,"wait":seconds,"waitSelector":css}
//   {"cmd":"steps","steps":[spider WebAutomation steps]}
//   {"cmd":"page","maxBytes":n}           -> {url,title,status,html,truncated}
//   {"cmd":"capture","path":p,"format":"png"|"pdf","fullPage":b,"omitBackground":b,
//                    "landscape":b,"background":b}  -> {path,bytes}
//   {"cmd":"close"}
// Every reply is a JSON object; "refused" lists the hosts the proxy refused since the last
// reply (host:port, not on the public internet).
import "base:intrinsics"
import "base:runtime"
import c "core:c"
import libc "core:c/libc"
import "core:encoding/base64"
import "core:encoding/json"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

MAX_BROWSERS :: 2                  // at once in this host (memory is shared)
MAX_BROWSER_PAGES :: 200           // navigations per browser
MAX_BROWSER_STEPS :: 1000          // automation steps per browser
MAX_STEPS_PER_CALL :: 100
MAX_PAGE_HTML :: 2 * 1024 * 1024
MAX_SHOT_BYTES :: 16 * 1024 * 1024
MAX_SHOT_WIDTH :: 2560
MAX_SHOT_HEIGHT :: 8192
MAX_VALUE_TEXT :: 64 * 1024
MAX_CDP_MESSAGE :: 64 * 1024 * 1024
MAX_PROXY_CONNECTIONS :: 48
MAX_PROXY_BYTES :: 256 * 1024 * 1024
MAX_PROXY_HEAD :: 16 * 1024
MAX_REFUSALS :: 50
DEFAULT_BROWSER_MEMORY_MB :: 1024
CDP_CALL_TIMEOUT :: 30 * time.Second

// Fixed at startup: the browser executable and the memory bound. Cells cannot change them.
@(private = "file")
browser_path: string
@(private = "file")
browser_memory: i64
@(private = "file")
browser_env: [dynamic]string
@(private = "file")
browsers_open: i32
@(private = "file")
browser_stderr: bool // PRIME_BROWSER_STDERR=yes: the browser's diagnostics on ours (debugging)

// PRIME_BROWSER (or Rust's CHROME_PATH) names the browser; otherwise the first of chromium,
// chromium-browser, google-chrome-stable and google-chrome on PATH. PRIME_BROWSER_MEMORY_MB
// bounds its resident memory.
load_browser_settings :: proc() {
	for name in ([]string{"PRIME_BROWSER", "CHROME_PATH"}) {
		if path := os.get_env(name, context.temp_allocator); path != "" && browser_path == "" {
			browser_path = strings.clone(path)
		}
	}
	if browser_path == "" {
		search: for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
			if dir == "" do continue
			for name in ([]string{"chromium", "chromium-browser", "google-chrome-stable", "google-chrome"}) {
				candidate := strings.concatenate({dir, "/", name}, context.temp_allocator)
				if posix.access(strings.clone_to_cstring(candidate, context.temp_allocator), {.X_OK}) == .OK {
					browser_path = strings.clone(candidate)
					break search
				}
			}
		}
	}
	browser_memory = DEFAULT_BROWSER_MEMORY_MB
	if mb, ok := strconv.parse_int(os.get_env("PRIME_BROWSER_MEMORY_MB", context.temp_allocator)); ok && mb > 0 {
		browser_memory = i64(mb)
	}
	browser_memory *= 1024 * 1024
	os.unset_env("PRIME_BROWSER_MEMORY_MB")
	browser_stderr = os.get_env("PRIME_BROWSER_STDERR", context.temp_allocator) == "yes"
	// What the browser's environment keeps of ours: locale and fonts only.
	for name in ([]string{"LANG", "FONTCONFIG_FILE", "FONTCONFIG_PATH"}) {
		if value := os.get_env(name, context.temp_allocator); value != "" {
			append(&browser_env, strings.concatenate({name, "=", value}))
		}
	}
}

// The proxy's state, shared by its threads; freed by whichever lets go of it last.
@(private = "file")
Proxy :: struct {
	listener:  linux.Fd,
	leader:    posix.pid_t,
	refs:      i32,
	stopping:  bool,
	conns:     i32,
	bytes:     i64,
	over_memory:  bool,
	over_traffic: bool,
	lock:      sync.Mutex,
	refused:   [dynamic]string,
	accepting: ^thread.Thread,
}

Browser :: struct {
	leader:   posix.pid_t,   // the jail: group leader, parent of the namespace's init
	to, from: posix.FD,      // DevTools pipe
	lifeline: posix.FD,      // closing it (or the host dying) ends the jail
	proxy:    ^Proxy,
	profile:  string,
	target:   string,        // the page's target (and main frame) id
	session:  string,        // its DevTools session
	next_id:  int,
	inbox:    [dynamic]u8,
	loading:  bool,
	crashed:  bool,
	pages:    int,
	steps:    int,
	broken:   string,        // why the browser can no longer be used
}

heap :: runtime.heap_allocator

// ---------------------------------------------------------------------------------------
// The jail: `prime-odin --browser-jail browser args...` with the DevTools pipe on 3 and 4,
// the handshake socket on 5 and the lifeline on 6.

@(private = "file")
CLONE_NEWUSER :: 0x10000000
@(private = "file")
CLONE_NEWNET :: 0x40000000
@(private = "file")
CLONE_NEWPID :: 0x20000000

@(private = "file")
jail_fail :: proc(message: string) -> int {
	reply := strings.concatenate({"E", message}, context.temp_allocator)
	posix.send(5, raw_data(reply), c.size_t(len(reply)), {.NOSIGNAL})
	return 1
}

@(private = "file")
write_proc_file :: proc(path: cstring, text: string) -> bool {
	fd, err := linux.open(path, {.WRONLY})
	if err != .NONE do return false
	defer linux.close(fd)
	n, write_err := linux.write(fd, transmute([]u8)text)
	return write_err == .NONE && n == len(text)
}

@(private = "file")
Ifreq :: struct {
	name:  [16]u8,
	flags: i16,
	_:     [22]u8,
}

browser_jail_main :: proc(args: []string) -> int {
	if len(args) < 1 do return 2
	libc.signal(13 /* SIGPIPE */, transmute(proc "c" (i32))libc.SIG_DFL)
	none: posix.sigset_t
	posix.sigemptyset(&none)
	posix.pthread_sigmask(.SETMASK, &none, nil)
	uid, gid := linux.getuid(), linux.getgid()
	if r := int(intrinsics.syscall(linux.SYS_unshare, uintptr(CLONE_NEWUSER | CLONE_NEWNET | CLONE_NEWPID))); r < 0 {
		return jail_fail("the browser needs unprivileged user namespaces for its network isolation, and this system does not allow them")
	}
	buf: [64]u8
	uid_line := strings.concatenate({strconv.write_uint(buf[:], u64(uid), 10), " "}, context.temp_allocator)
	uid_line = strings.concatenate({uid_line, uid_line[:len(uid_line) - 1], " 1\n"}, context.temp_allocator)
	gid_line := strings.concatenate({strconv.write_uint(buf[:], u64(gid), 10), " "}, context.temp_allocator)
	gid_line = strings.concatenate({gid_line, gid_line[:len(gid_line) - 1], " 1\n"}, context.temp_allocator)
	if !write_proc_file("/proc/self/setgroups", "deny") || !write_proc_file("/proc/self/uid_map", uid_line) ||
	   !write_proc_file("/proc/self/gid_map", gid_line) {
		return jail_fail("cannot map the browser's user namespace")
	}
	// The namespace's loopback, the only interface, up.
	control, control_err := linux.socket(.INET, .DGRAM, {.CLOEXEC}, .HOPOPT)
	request := Ifreq{flags = 0x1 | 0x40} // IFF_UP | IFF_RUNNING
	copy(request.name[:], "lo")
	if control_err != .NONE || int(linux.ioctl(control, 0x8914 /* SIOCSIFFLAGS */, uintptr(&request))) < 0 {
		return jail_fail("cannot bring up the browser's loopback")
	}
	linux.close(control)
	listener, listen_err := linux.socket(.INET, .STREAM, {.CLOEXEC}, .TCP)
	address := linux.Sock_Addr_In{sin_family = .INET, sin_addr = {127, 0, 0, 1}}
	if listen_err != .NONE || linux.bind(listener, &address) != .NONE || linux.listen(listener, 64) != .NONE {
		return jail_fail("cannot listen for the browser's proxy")
	}
	bound: linux.Sock_Addr_Any
	linux.getsockname(listener, &bound)
	port := strconv.write_uint(buf[:], u64(u16(bound.ipv4.sin_port)), 10)
	port = strings.clone(port, context.temp_allocator)
	// The listening socket goes to the host, which serves it from outside the namespace.
	message := strings.concatenate({"P", port}, context.temp_allocator)
	iov := [1]linux.IO_Vec{{base = raw_data(message), len = uint(len(message))}}
	control_data: [24]u8
	(^uint)(&control_data[0])^ = 20 // CMSG_LEN(sizeof(int))
	(^i32)(&control_data[8])^ = 1   // SOL_SOCKET
	(^i32)(&control_data[12])^ = 1  // SCM_RIGHTS
	(^i32)(&control_data[16])^ = i32(listener)
	header := linux.Msg_Hdr{iov = iov[:], control = control_data[:]}
	if _, err := linux.sendmsg(5, &header, {.NOSIGNAL}); err != .NONE do return 1
	linux.close(listener)
	argv := make([dynamic]cstring)
	for arg in args do append(&argv, strings.clone_to_cstring(arg))
	append(&argv, strings.clone_to_cstring(strings.concatenate({"--proxy-server=http://127.0.0.1:", port})))
	append(&argv, nil)
	pid := posix.fork()
	if pid == 0 {
		intrinsics.syscall(linux.SYS_prctl, 1 /* PR_SET_PDEATHSIG */, 9 /* SIGKILL */)
		posix.close(5)
		posix.close(6)
		posix.execve(argv[0], raw_data(argv[:]), posix.environ)
		posix._exit(127)
	}
	posix.close(3)
	posix.close(4)
	posix.close(5)
	if pid < 0 do return 1
	status: c.int
	for {
		if posix.waitpid(pid, &status, {.NOHANG}) == pid do return 0
		lifeline := posix.pollfd{fd = 6, events = {.IN}}
		if posix.poll(&lifeline, 1, 500) > 0 {
			// The host closed the lifeline or died: the namespace's init, and with it every
			// browser process, ends. A host that died could not remove the profile, so the
			// jail does (the host's own removal, when it closed the browser, finds it gone).
			posix.kill(pid, .SIGKILL)
			posix.waitpid(pid, &status, {})
			for arg in args {
				if !strings.has_prefix(arg, "--user-data-dir=") do continue
				profile := arg[len("--user-data-dir="):]
				for _ in 0 ..< 40 {
					if os.remove_all(profile) == nil || !os.exists(profile) do break
					time.sleep(50 * time.Millisecond)
				}
			}
			return 0
		}
	}
}

// ---------------------------------------------------------------------------------------
// Launching and closing.

@(private = "file")
browser_args :: proc(profile: string, viewport: [2]int) -> []string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, browser_path,
		"--headless", "--remote-debugging-pipe",
		strings.concatenate({"--user-data-dir=", profile}, context.temp_allocator),
		"--no-first-run", "--no-default-browser-check", "--disable-extensions",
		"--disable-component-extensions-with-background-pages", "--disable-background-networking",
		"--disable-component-update", "--disable-sync", "--disable-default-apps", "--disable-breakpad",
		"--disable-crash-reporter", "--no-pings", "--disable-domain-reliability",
		"--disable-client-side-phishing-detection", "--disable-field-trial-config",
		"--disable-features=HttpsUpgrades,Translate,MediaRouter,OptimizationHints,AutofillServerCommunication,DialMediaRouteProvider,CertificateTransparencyComponentUpdater,InterestFeedContentSuggestions",
		"--disable-quic", "--proxy-bypass-list=<-loopback>",
		"--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1",
		"--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
		"--block-new-web-contents", "--deny-permission-prompts", "--disable-gpu", "--mute-audio",
		"--hide-scrollbars", "--password-store=basic", "--use-mock-keychain",
		"--renderer-process-limit=2", "--js-flags=--max-old-space-size=384",
		"--force-device-scale-factor=1",
		strings.concatenate({"--window-size=", int_text(viewport[0]), ",", int_text(viewport[1])}, context.temp_allocator),
		"about:blank")
	return args[:]
}

@(private = "file")
int_text :: proc(n: int) -> string {
	buf: [32]u8
	return strings.clone(strconv.write_int(buf[:], i64(n), 10), context.temp_allocator)
}

@(private = "file")
move_fd_high :: proc "contextless" (fd: posix.FD) -> posix.FD {
	return posix.FD(posix.fcntl(fd, .DUPFD, c.int(16)))
}

// Errors about the browser itself (missing, failed to start, broken, at a limit) start with
// NO_BROWSER or THE_BROWSER (errors.odin): their kind, :browser, ends a crawl that renders
// (agent/cell-api.janet), where an error about one page does not.
@(private = "file")
launch_browser :: proc(viewport: [2]int, deadline: time.Time) -> (^Browser, string) {
	if browser_path == "" do return nil, NO_BROWSER + ": install Chromium or Chrome, or name one with PRIME_BROWSER (read at startup)"
	if sync.atomic_add(&browsers_open, 1) >= MAX_BROWSERS {
		sync.atomic_sub(&browsers_open, 1)
		return nil, "too many browsers are open in this host; try again when another cell's browser has closed"
	}
	ok := false
	defer if !ok do sync.atomic_sub(&browsers_open, 1)
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	if temporary == "" do temporary = "/tmp"
	template := strings.clone_to_cstring(strings.concatenate({temporary, "/prime-browser-XXXXXX"}, context.temp_allocator), context.temp_allocator)
	made := posix.mkdtemp(([^]u8)(template))
	if made == nil do return nil, "cannot create the browser's profile directory"
	profile := strings.clone(string(made), heap())
	defer if !ok {
		_ = os.remove_all(profile)
		delete(profile, heap())
	}
	posix.mkdir(strings.clone_to_cstring(strings.concatenate({profile, "/tmp"}, context.temp_allocator), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "/proc/self/exe", "--browser-jail")
	for arg in browser_args(profile, viewport) do append(&argv, strings.clone_to_cstring(arg, context.temp_allocator))
	append(&argv, nil)
	env := make([dynamic]cstring, context.temp_allocator)
	own := []string{
		strings.concatenate({"HOME=", profile}, context.temp_allocator),
		strings.concatenate({"XDG_CONFIG_HOME=", profile, "/.config"}, context.temp_allocator),
		strings.concatenate({"XDG_CACHE_HOME=", profile, "/.cache"}, context.temp_allocator),
		strings.concatenate({"XDG_DATA_HOME=", profile, "/.local/share"}, context.temp_allocator),
		// Its singleton socket and other temporary files go inside the profile too.
		strings.concatenate({"TMPDIR=", profile, "/tmp"}, context.temp_allocator),
		"PATH=/run/current-system/sw/bin:/usr/bin:/bin",
	}
	for entry in own do append(&env, strings.clone_to_cstring(entry, context.temp_allocator))
	for entry in browser_env do append(&env, strings.clone_to_cstring(entry, context.temp_allocator))
	append(&env, nil)

	commands, events, lifeline: [2]posix.FD
	handshake: [2]linux.Fd
	if !cloexec_pipe(&commands) do return nil, "cannot create the browser's pipes"
	if !cloexec_pipe(&events) {
		posix.close(commands[0]); posix.close(commands[1])
		return nil, "cannot create the browser's pipes"
	}
	if !cloexec_pipe(&lifeline) {
		posix.close(commands[0]); posix.close(commands[1]); posix.close(events[0]); posix.close(events[1])
		return nil, "cannot create the browser's pipes"
	}
	if int(intrinsics.syscall(linux.SYS_socketpair, 1 /* AF_UNIX */, 1 | 0x80000 /* SOCK_STREAM | SOCK_CLOEXEC */, 0, uintptr(&handshake))) < 0 {
		for fd in ([]posix.FD{commands[0], commands[1], events[0], events[1], lifeline[0], lifeline[1]}) do posix.close(fd)
		return nil, "cannot create the browser's handshake"
	}
	pid := posix.fork()
	if pid == 0 {
		posix.setsid()
		// Moved above 6 first, so no target number is overwritten before it is read.
		sources := [4]posix.FD{commands[0], events[1], posix.FD(handshake[1]), lifeline[0]}
		for &fd in sources do fd = move_fd_high(fd)
		null := posix.open("/dev/null", {.RDWR})
		posix.dup2(null, 0)
		posix.dup2(null, 1)
		if !browser_stderr do posix.dup2(null, 2)
		for fd, i in sources do posix.dup2(fd, posix.FD(3 + i))
		linux.close_range(7, max(linux.Fd), {})
		posix.execve("/proc/self/exe", raw_data(argv[:]), raw_data(env[:]))
		posix._exit(127)
	}
	posix.close(commands[0])
	posix.close(events[1])
	posix.close(lifeline[0])
	linux.close(handshake[1])
	defer linux.close(handshake[0])
	if pid < 0 {
		posix.close(commands[1]); posix.close(events[0]); posix.close(lifeline[1])
		return nil, "cannot start the browser"
	}
	b := new(Browser, heap())
	b^ = {leader = pid, to = commands[1], from = events[0], lifeline = lifeline[1], profile = profile}
	b.inbox = make([dynamic]u8, heap())
	// The jail answers with the proxy's listening socket, or why it could not isolate.
	listener, refusal := receive_listener(handshake[0], deadline)
	if refusal != "" {
		ok = true // destroy_browser releases the count and the profile
		destroy_browser(b)
		return nil, refusal
	}
	p := new(Proxy, heap())
	p^ = {listener = listener, leader = pid, refs = 2}
	p.refused = make([dynamic]string, heap())
	b.proxy = p
	{
		// The thread outlives this request's temporary memory.
		context.allocator = heap()
		p.accepting = thread.create_and_start_with_data(p, proxy_accept)
	}
	ok = true
	posix.fcntl(b.to, .SETFL, posix.fcntl(b.to, .GETFL) | c.int(posix.O_NONBLOCK))
	if _, err := cdp(b, "Browser.setDownloadBehavior", `{"behavior":"deny"}`, deadline, browser_level = true); err != "" {
		close_browser(b)
		return nil, strings.concatenate({"the browser did not start: ", err})
	}
	return b, ""
}

@(private = "file")
receive_listener :: proc(fd: linux.Fd, deadline: time.Time) -> (linux.Fd, string) {
	limit := time.time_add(time.now(), 20 * time.Second)
	if time.diff(deadline, limit) > 0 do limit = deadline
	for {
		if interrupted() do return -1, CANCELLED
		remaining := time.diff(time.now(), limit)
		if remaining <= 0 do return -1, "the browser's isolation did not start in time"
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		if posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100))) > 0 do break
	}
	data: [512]u8
	control: [24]u8
	iov := [1]linux.IO_Vec{{base = &data[0], len = len(data)}}
	header := linux.Msg_Hdr{iov = iov[:], control = control[:]}
	n, err := linux.recvmsg(fd, &header, {.CMSG_CLOEXEC})
	if err != .NONE || n <= 0 do return -1, "the browser's isolation did not start"
	if data[0] == 'E' do return -1, strings.clone(string(data[1:n]), context.temp_allocator)
	if data[0] != 'P' || (^i32)(&control[8])^ != 1 || (^i32)(&control[12])^ != 1 do return -1, "the browser's isolation did not start"
	return linux.Fd((^i32)(&control[16])^), ""
}

// Ends every browser process and removes the profile.
@(private = "file")
destroy_browser :: proc(b: ^Browser) {
	posix.kill(-b.leader, .SIGKILL)
	posix.close(b.lifeline)
	posix.close(b.to)
	posix.close(b.from)
	status: c.int
	for posix.waitpid(b.leader, &status, {}) < 0 && posix.errno() == .EINTR {}
	if p := b.proxy; p != nil {
		sync.atomic_store(&p.stopping, true)
		thread.join(p.accepting)
		thread.destroy(p.accepting)
		linux.close(p.listener)
		proxy_release(p)
	}
	// The namespace's processes die with its init; a file one of them was still writing
	// can outlive the first pass.
	for _ in 0 ..< 20 {
		if os.remove_all(b.profile) == nil || !os.exists(b.profile) do break
		time.sleep(50 * time.Millisecond)
	}
	delete(b.profile, heap())
	delete(b.target, heap())
	delete(b.session, heap())
	delete(b.inbox)
	free(b, heap())
	sync.atomic_sub(&browsers_open, 1)
}

close_browser :: proc(b: ^Browser) {
	if b != nil do destroy_browser(b)
}

// The session's browser ends with its cell (session.odin) and with the session.
end_policy_browser :: proc(policy: ^Policy) {
	if policy.browser != nil {
		close_browser(policy.browser)
		policy.browser = nil
	}
}

// ---------------------------------------------------------------------------------------
// The filtering proxy.

@(private = "file")
proxy_release :: proc(p: ^Proxy) {
	if sync.atomic_sub(&p.refs, 1) != 1 do return
	for entry in p.refused do delete(entry, heap())
	delete(p.refused)
	free(p, heap())
}

@(private = "file")
proxy_refuse :: proc(p: ^Proxy, host_port: string) {
	sync.mutex_lock(&p.lock)
	defer sync.mutex_unlock(&p.lock)
	for entry in p.refused do if entry == host_port do return
	if len(p.refused) < MAX_REFUSALS do append(&p.refused, strings.clone(host_port, heap()))
}

@(private = "file")
Proxy_Conn :: struct {
	proxy:  ^Proxy,
	client: posix.FD,
}

@(private = "file")
proxy_accept :: proc(raw: rawptr) {
	p := (^Proxy)(raw)
	checked := time.now()
	for !sync.atomic_load(&p.stopping) {
		pfd := posix.pollfd{fd = posix.FD(p.listener), events = {.IN}}
		ready := posix.poll(&pfd, 1, 250)
		if time.diff(checked, time.now()) >= 500 * time.Millisecond {
			checked = time.now()
			if group_resident_bytes(p.leader) > browser_memory {
				sync.atomic_store(&p.over_memory, true)
				posix.kill(-p.leader, .SIGKILL)
			}
			free_all(context.temp_allocator)
		}
		if ready <= 0 do continue
		client, err := linux.accept(p.listener, (^linux.Sock_Addr_Any)(nil), {.CLOEXEC})
		if err != .NONE do continue
		if sync.atomic_load(&p.conns) >= MAX_PROXY_CONNECTIONS {
			linux.close(client)
			continue
		}
		sync.atomic_add(&p.conns, 1)
		sync.atomic_add(&p.refs, 1)
		conn := new(Proxy_Conn, heap())
		conn^ = {proxy = p, client = posix.FD(client)}
		context.allocator = heap()
		if thread.create_and_start_with_data(conn, proxy_serve, self_cleanup = true) == nil {
			linux.close(client)
			free(conn, heap())
			sync.atomic_sub(&p.conns, 1)
			sync.atomic_sub(&p.refs, 1)
		}
	}
}

// The memory of every process in the browser's group: proportional set sizes, so pages
// the processes share (the browser's code, shared memory) count once.
@(private = "file")
group_resident_bytes :: proc(leader: posix.pid_t) -> i64 {
	dir := posix.opendir("/proc")
	if dir == nil do return 0
	defer posix.closedir(dir)
	total: i64
	buf: [4096]u8
	for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
		name := string(cstring(&entry.d_name[0]))
		if len(name) == 0 || name[0] < '0' || name[0] > '9' do continue
		text := read_small(strings.concatenate({"/proc/", name, "/stat"}, context.temp_allocator), buf[:])
		close_paren := strings.last_index_byte(text, ')')
		if close_paren < 0 do continue
		fields := strings.fields(text[close_paren + 1:], context.temp_allocator)
		if len(fields) < 22 do continue
		group, _ := strconv.parse_int(fields[2])
		if posix.pid_t(group) != leader do continue
		rollup := read_small(strings.concatenate({"/proc/", name, "/smaps_rollup"}, context.temp_allocator), buf[:])
		if at := strings.index(rollup, "\nPss:"); at >= 0 {
			line := rollup[at + 5:]
			if end := strings.index_byte(line, '\n'); end >= 0 do line = line[:end]
			kilobytes, _ := strconv.parse_i64(strings.trim_suffix(strings.trim_space(line), " kB"))
			total += kilobytes * 1024
		} else {
			pages, _ := strconv.parse_i64(fields[21])
			total += pages * 4096
		}
	}
	return total
}

@(private = "file")
read_small :: proc(path: string, buf: []u8) -> string {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {})
	if fd < 0 do return ""
	defer posix.close(fd)
	n := posix.read(fd, raw_data(buf), c.size_t(len(buf)))
	return string(buf[:n]) if n > 0 else ""
}

@(private = "file")
send_all :: proc(fd: posix.FD, data: []u8) -> bool {
	rest := data
	for len(rest) > 0 {
		n := posix.send(fd, raw_data(rest), c.size_t(len(rest)), {.NOSIGNAL})
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			posix.poll(&pfd, 1, 200)
			continue
		}
		if n <= 0 do return false
		rest = rest[n:]
	}
	return true
}

@(private = "file")
proxy_reply :: proc(fd: posix.FD, status, text: string) {
	reply := strings.concatenate({"HTTP/1.1 ", status, "\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: ",
		int_text(len(text)), "\r\n\r\n", text}, context.temp_allocator)
	send_all(fd, transmute([]u8)reply)
}

// One proxied connection: CONNECT host:port (TLS, WebSockets) or an absolute-form http://
// request, forwarded only to a public address the proxy resolved itself.
@(private = "file")
proxy_serve :: proc(raw: rawptr) {
	conn := (^Proxy_Conn)(raw)
	p, client := conn.proxy, conn.client
	free(conn, heap())
	upstream: posix.FD = -1
	defer {
		posix.close(client)
		if upstream >= 0 do posix.close(upstream)
		sync.atomic_sub(&p.conns, 1)
		proxy_release(p)
		free_all(context.temp_allocator)
	}
	head := make([dynamic]u8, context.temp_allocator)
	chunk: [16 * 1024]u8
	end := -1
	started := time.now()
	for end < 0 {
		if sync.atomic_load(&p.stopping) || time.diff(started, time.now()) > 30 * time.Second || len(head) > MAX_PROXY_HEAD do return
		pfd := posix.pollfd{fd = client, events = {.IN}}
		if posix.poll(&pfd, 1, 200) <= 0 do continue
		n := posix.recv(client, &chunk[0], len(chunk), {})
		if n <= 0 do return
		append(&head, ..chunk[:n])
		end = strings.index(string(head[:]), "\r\n\r\n")
	}
	text := string(head[:end])
	rest := head[end + 4:]
	lines := strings.split(text, "\r\n", context.temp_allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(parts) != 3 {
		proxy_reply(client, "400 Bad Request", "malformed request")
		return
	}
	method, target, version := parts[0], parts[1], parts[2]
	tunnel := method == "CONNECT"
	authority, path: string
	if tunnel {
		authority = target
	} else if len(target) > 7 && strings.to_lower(target[:7], context.temp_allocator) == "http://" {
		after := target[7:]
		slash := strings.index_byte(after, '/')
		authority, path = after, "/"
		if slash >= 0 do authority, path = after[:slash], after[slash:]
	} else {
		proxy_reply(client, "400 Bad Request", "only proxied http requests and CONNECT")
		return
	}
	if at := strings.last_index_byte(authority, '@'); at >= 0 do authority = authority[at + 1:]
	host, port := authority, "80"
	if strings.has_prefix(host, "[") {
		close_bracket := strings.index_byte(host, ']')
		if close_bracket < 0 {
			proxy_reply(client, "400 Bad Request", "malformed host")
			return
		}
		if close_bracket + 1 < len(host) && host[close_bracket + 1] == ':' do port = host[close_bracket + 2:]
		host = host[1:close_bracket]
	} else if colon := strings.last_index_byte(host, ':'); colon >= 0 {
		host, port = host[:colon], host[colon + 1:]
	} else if tunnel {
		port = "443"
	}
	port_number, port_ok := strconv.parse_int(port)
	if !port_ok || port_number < 1 || port_number > 65535 || host == "" {
		proxy_reply(client, "400 Bad Request", "malformed host")
		return
	}
	lower_host := strings.to_lower(host, context.temp_allocator)
	if strings.contains_rune(lower_host, ':') do lower_host = strings.concatenate({"[", lower_host, "]"}, context.temp_allocator)
	shown := strings.concatenate({lower_host, ":", port}, context.temp_allocator)
	upstream_fd, refused := connect_public(host, port, &p.stopping)
	upstream = upstream_fd
	if refused {
		proxy_refuse(p, shown)
		proxy_reply(client, "403 Forbidden", "refused: the address is not on the public internet")
		return
	}
	if upstream < 0 {
		proxy_reply(client, "502 Bad Gateway", "cannot connect")
		return
	}
	if tunnel {
		if !send_all(client, transmute([]u8)string("HTTP/1.1 200 Connection established\r\n\r\n")) do return
	} else {
		out := strings.builder_make(context.temp_allocator)
		strings.write_string(&out, method)
		strings.write_byte(&out, ' ')
		strings.write_string(&out, path)
		strings.write_byte(&out, ' ')
		strings.write_string(&out, version)
		strings.write_string(&out, "\r\n")
		for line in lines[1:] {
			colon := strings.index_byte(line, ':')
			name := strings.to_lower(strings.trim_space(line[:colon]) if colon >= 0 else line, context.temp_allocator)
			if strings.has_prefix(name, "proxy-") || name == "connection" || name == "keep-alive" do continue
			strings.write_string(&out, line)
			strings.write_string(&out, "\r\n")
		}
		// One request per connection: a later request on it could name another host.
		strings.write_string(&out, "Connection: close\r\n\r\n")
		if !send_all(upstream, out.buf[:]) do return
	}
	if len(rest) > 0 && !send_all(upstream, rest) do return
	pump(p, client, upstream)
}

// Resolves host here (never in the browser) and connects to its first public address
// that answers; refused when it has no public address.
@(private = "file")
connect_public :: proc(host, port: string, stopping: ^bool) -> (fd: posix.FD, refused: bool) {
	hints := posix.addrinfo{ai_socktype = .STREAM}
	result: ^posix.addrinfo
	if posix.getaddrinfo(strings.clone_to_cstring(host, context.temp_allocator), strings.clone_to_cstring(port, context.temp_allocator), &hints, &result) != nil {
		return -1, false
	}
	defer posix.freeaddrinfo(result)
	any_public := false
	for ai := result; ai != nil; ai = ai.ai_next {
		if ai.ai_addr == nil || !public_sockaddr(([^]u8)(ai.ai_addr), web_address_policy().loopback) do continue
		any_public = true
		raw_fd, err := linux.socket(linux.Address_Family(ai.ai_family), .STREAM, {.CLOEXEC, .NONBLOCK}, .TCP)
		if err != .NONE do continue
		fd = posix.FD(raw_fd)
		if posix.connect(fd, ai.ai_addr, ai.ai_addrlen) != .OK && posix.errno() != .EINPROGRESS {
			posix.close(fd)
			continue
		}
		connected := false
		for waited := 0; waited < 50 && !sync.atomic_load(stopping); waited += 1 {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			if posix.poll(&pfd, 1, 200) <= 0 do continue
			problem: c.int
			size := posix.socklen_t(size_of(problem))
			posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &problem, &size)
			connected = problem == 0
			break
		}
		if connected do return fd, false
		posix.close(fd)
	}
	return -1, !any_public
}

@(private = "file")
pump :: proc(p: ^Proxy, client, upstream: posix.FD) {
	chunk: [32 * 1024]u8
	client_open := true
	idle := time.now()
	for !sync.atomic_load(&p.stopping) {
		pfds := [2]posix.pollfd{{fd = client if client_open else -1, events = {.IN}}, {fd = upstream, events = {.IN}}}
		if posix.poll(&pfds[0], 2, 200) <= 0 {
			if time.diff(idle, time.now()) > 120 * time.Second do return
			continue
		}
		idle = time.now()
		for i in 0 ..< 2 {
			if pfds[i].revents == {} do continue
			from, to := client, upstream
			if i == 1 do from, to = upstream, client
			n := posix.recv(from, &chunk[0], len(chunk), {})
			if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
			if n <= 0 {
				if i == 1 do return // the server is done
				client_open = false
				posix.shutdown(upstream, .WR)
				continue
			}
			if sync.atomic_add(&p.bytes, i64(n)) + i64(n) > MAX_PROXY_BYTES {
				sync.atomic_store(&p.over_traffic, true)
				return
			}
			if !send_all(to, chunk[:n]) do return
		}
	}
}

// ---------------------------------------------------------------------------------------
// The DevTools protocol over the pipe: NUL-terminated JSON messages.

@(private = "file")
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	digits := "0123456789abcdef"
	for i := 0; i < len(s); {
		ch := s[i]
		if ch >= 0x80 {
			// Invalid UTF-8 would make the browser drop the whole message.
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size <= 1 do strings.write_string(b, `\ufffd`)
			else do strings.write_string(b, s[i:i + size])
			i += max(size, 1)
			continue
		}
		switch ch {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if ch < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, digits[ch >> 4])
				strings.write_byte(b, digits[ch & 15])
			} else {
				strings.write_byte(b, ch)
			}
		}
		i += 1
	}
	strings.write_byte(b, '"')
}

@(private = "file")
quoted :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	json_quote(&b, s)
	return strings.to_string(b)
}

// A JSON value written back as text.
@(private = "file")
write_value :: proc(b: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null: strings.write_string(b, "null")
	case json.Integer: strings.write_i64(b, x)
	case json.Float:
		buf: [64]u8
		if x == f64(i64(x)) && abs(x) < 1e15 do strings.write_i64(b, i64(x))
		else do strings.write_string(b, strings.trim_prefix(strconv.write_float(buf[:], x, 'g', -1, 64), "+"))
	case json.Boolean: strings.write_string(b, "true" if x else "false")
	case json.String: json_quote(b, x)
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in x {
			if i > 0 do strings.write_byte(b, ',')
			write_value(b, item)
		}
		strings.write_byte(b, ']')
	case json.Object:
		strings.write_byte(b, '{')
		first := true
		for key, item in x {
			if !first do strings.write_byte(b, ',')
			first = false
			json_quote(b, key)
			strings.write_byte(b, ':')
			write_value(b, item)
		}
		strings.write_byte(b, '}')
	}
}

@(private = "file")
field :: proc(v: json.Value, key: string) -> json.Value {
	if object, ok := v.(json.Object); ok do return object[key]
	return nil
}

@(private = "file")
text_of :: proc(v: json.Value) -> string {
	if s, ok := v.(json.String); ok do return s
	return ""
}

@(private = "file")
number_of :: proc(v: json.Value, default: f64) -> f64 {
	#partial switch x in v {
	case json.Integer: return f64(x)
	case json.Float: return x
	}
	return default
}

@(private = "file")
bool_of :: proc(v: json.Value) -> bool {
	if x, ok := v.(json.Boolean); ok do return x
	return false
}

@(private = "file")
cdp_send :: proc(b: ^Browser, message: string, deadline: time.Time) -> string {
	data := transmute([]u8)strings.concatenate({message, "\x00"}, context.temp_allocator)
	for len(data) > 0 {
		if interrupted() do return CANCELLED
		if time.diff(time.now(), deadline) <= 0 do return "the browser did not answer in time"
		pfd := posix.pollfd{fd = b.to, events = {.OUT}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.write(b.to, raw_data(data), c.size_t(len(data)))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if n <= 0 do return "the browser closed"
		data = data[n:]
	}
	return ""
}

// The next message, or why there is none (timeout "" with ok false and no error when
// only waiting until a time).
@(private = "file")
cdp_receive :: proc(b: ^Browser, until: time.Time) -> (message: json.Value, err: string, got: bool) {
	chunk: [64 * 1024]u8
	for {
		if end := strings.index_byte(string(b.inbox[:]), 0); end >= 0 {
			text := strings.clone(string(b.inbox[:end]), context.temp_allocator)
			remove_range(&b.inbox, 0, end + 1)
			value, parse_err := json.parse_string(text, allocator = context.temp_allocator)
			if parse_err != .None do return nil, "the browser sent malformed data", false
			return value, "", true
		}
		if len(b.inbox) > MAX_CDP_MESSAGE do return nil, "the browser sent too much data", false
		if interrupted() do return nil, CANCELLED, false
		remaining := time.diff(time.now(), until)
		if remaining <= 0 do return nil, "", false
		pfd := posix.pollfd{fd = b.from, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(min(time.duration_milliseconds(remaining) + 1, 100))) <= 0 do continue
		n := posix.read(b.from, &chunk[0], len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return nil, "the browser closed", false
		append(&b.inbox, ..chunk[:n])
	}
}

@(private = "file")
handle_event :: proc(b: ^Browser, message: json.Value, deadline: time.Time) {
	method := text_of(field(message, "method"))
	params := field(message, "params")
	switch method {
	case "Page.javascriptDialogOpening":
		// Dismissed, so a page cannot stall the browser with alert() or confirm().
		cdp_post(b, "Page.handleJavaScriptDialog", `{"accept":false}`, deadline)
	case "Page.frameStartedLoading":
		if text_of(field(params, "frameId")) == b.target do b.loading = true
	case "Page.frameStoppedLoading":
		if text_of(field(params, "frameId")) == b.target do b.loading = false
	case "Inspector.targetCrashed", "Target.targetCrashed":
		b.crashed = true
	case "Target.detachedFromTarget":
		if text_of(field(params, "sessionId")) == b.session do b.crashed = true
	}
}

@(private = "file")
cdp_message :: proc(b: ^Browser, method, params: string, browser_level: bool) -> (int, string) {
	b.next_id += 1
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, `{"id":`)
	strings.write_int(&out, b.next_id)
	strings.write_string(&out, `,"method":`)
	json_quote(&out, method)
	strings.write_string(&out, `,"params":`)
	strings.write_string(&out, params if params != "" else "{}")
	if !browser_level && b.session != "" {
		strings.write_string(&out, `,"sessionId":`)
		json_quote(&out, b.session)
	}
	strings.write_byte(&out, '}')
	return b.next_id, strings.to_string(out)
}

// A command whose answer nobody waits for.
@(private = "file")
cdp_post :: proc(b: ^Browser, method, params: string, deadline: time.Time) {
	_, message := cdp_message(b, method, params, false)
	cdp_send(b, message, deadline)
}

// One command and its result; events that arrive meanwhile are handled.
@(private = "file")
cdp :: proc(b: ^Browser, method, params: string, deadline: time.Time, browser_level := false) -> (json.Value, string) {
	if b.broken != "" do return nil, b.broken
	until := time.time_add(time.now(), CDP_CALL_TIMEOUT)
	if time.diff(deadline, until) > 0 do until = deadline
	id, message := cdp_message(b, method, params, browser_level)
	if err := cdp_send(b, message, until); err != "" do return nil, broken(b, err)
	for {
		reply, err, got := cdp_receive(b, until)
		if err != "" do return nil, broken(b, err)
		if !got do return nil, broken(b, "the browser did not answer in time")
		if text_of(field(reply, "method")) != "" {
			handle_event(b, reply, until)
			continue
		}
		if int(number_of(field(reply, "id"), -1)) != id do continue
		if problem := field(reply, "error"); problem != nil {
			return nil, strings.concatenate({method, ": ", text_of(field(problem, "message"))}, context.temp_allocator)
		}
		return field(reply, "result"), ""
	}
}

// Marks the browser unusable, naming the limit that ended it when one did.
@(private = "file")
broken :: proc(b: ^Browser, err: string) -> string {
	reason := err
	if b.proxy != nil && sync.atomic_load(&b.proxy.over_memory) {
		reason = strings.concatenate({"the browser exceeded its memory limit (", int_text(int(browser_memory / (1024 * 1024))), " MiB) and was closed"}, context.temp_allocator)
	} else if b.crashed {
		reason = "the page crashed"
	}
	if err != CANCELLED && b.broken == "" do b.broken = strings.clone(reason, heap())
	return reason
}

// Handles events until the time comes.
@(private = "file")
pump_events :: proc(b: ^Browser, until: time.Time) -> string {
	for {
		message, err, got := cdp_receive(b, until)
		if err != "" do return broken(b, err)
		if !got do return ""
		if text_of(field(message, "method")) != "" do handle_event(b, message, until)
	}
}

@(private = "file")
pause :: proc(b: ^Browser, d: time.Duration, deadline: time.Time) -> string {
	until := time.time_add(time.now(), d)
	if time.diff(deadline, until) > 0 do until = deadline
	return pump_events(b, until)
}

// Waits until the main frame stops loading and its document is complete.
@(private = "file")
settle :: proc(b: ^Browser, deadline: time.Time, limit := 15 * time.Second) -> string {
	until := time.time_add(time.now(), limit)
	if time.diff(deadline, until) > 0 do until = deadline
	if err := pause(b, 120 * time.Millisecond, until); err != "" do return err
	for time.diff(time.now(), until) > 0 {
		if b.loading {
			if err := pause(b, 50 * time.Millisecond, until); err != "" do return err
			continue
		}
		state, eval_err := evaluate(b, "document.readyState", until)
		if eval_err == "" && text_of(state) == "complete" do return ""
		if b.broken != "" do return b.broken
		if err := pause(b, 50 * time.Millisecond, until); err != "" do return err
	}
	return ""
}

// The value of a JavaScript expression in the page (awaited when a promise).
@(private = "file")
evaluate :: proc(b: ^Browser, expression: string, deadline: time.Time) -> (json.Value, string) {
	params := strings.concatenate({`{"expression":`, quoted(expression), `,"returnByValue":true,"awaitPromise":true,"userGesture":true}`}, context.temp_allocator)
	result, err := cdp(b, "Runtime.evaluate", params, deadline)
	if err != "" do return nil, err
	if details := field(result, "exceptionDetails"); details != nil {
		description := text_of(field(field(details, "exception"), "description"))
		if description == "" do description = text_of(field(details, "text"))
		return nil, strings.concatenate({"the script failed: ", description}, context.temp_allocator)
	}
	return field(field(result, "result"), "value"), ""
}

// ---------------------------------------------------------------------------------------
// Commands.

@(private = "file")
http_url :: proc(url: string) -> bool {
	lower := strings.to_lower(url, context.temp_allocator)
	return strings.has_prefix(lower, "http://") || strings.has_prefix(lower, "https://")
}

@(private = "file")
open_page :: proc(b: ^Browser, command: json.Value, deadline: time.Time) -> string {
	created, err := cdp(b, "Target.createTarget", `{"url":"about:blank"}`, deadline, browser_level = true)
	if err != "" do return err
	b.target = strings.clone(text_of(field(created, "targetId")), heap())
	attached, attach_err := cdp(b, "Target.attachToTarget", strings.concatenate({`{"targetId":`, quoted(b.target), `,"flatten":true}`}, context.temp_allocator), deadline, browser_level = true)
	if attach_err != "" do return attach_err
	b.session = strings.clone(text_of(field(attached, "sessionId")), heap())
	viewport := field(command, "viewport")
	width, height := 1280, 800
	if sizes, ok := viewport.(json.Array); ok && len(sizes) == 2 {
		width = clamp(int(number_of(sizes[0], 1280)), 200, MAX_SHOT_WIDTH)
		height = clamp(int(number_of(sizes[1], 800)), 200, MAX_SHOT_WIDTH)
	}
	setup := [?][2]string{
		{"Page.enable", ""},
		{"Page.bringToFront", ""},
		{"Page.setInterceptFileChooserDialog", `{"enabled":true}`},
		{"Page.setDownloadBehavior", `{"behavior":"deny"}`},
		{"Emulation.setDeviceMetricsOverride", strings.concatenate({`{"width":`, int_text(width), `,"height":`, int_text(height), `,"deviceScaleFactor":1,"mobile":false}`}, context.temp_allocator)},
	}
	for step in setup {
		if _, step_err := cdp(b, step[0], step[1], deadline); step_err != "" && step[0] != "Page.setDownloadBehavior" do return step_err
	}
	if v, given := field(command, "javascript").(json.Boolean); given && !v {
		if _, js_err := cdp(b, "Emulation.setScriptExecutionDisabled", `{"value":true}`, deadline); js_err != "" do return js_err
	}
	if script := text_of(field(command, "initScript")); script != "" {
		if _, init_err := cdp(b, "Page.addScriptToEvaluateOnNewDocument", strings.concatenate({`{"source":`, quoted(script), `}`}, context.temp_allocator), deadline); init_err != "" do return init_err
	}
	return ""
}

// The refusals since the last reply, as a JSON array.
@(private = "file")
drain_refusals :: proc(b: ^Browser) -> []string {
	if b == nil || b.proxy == nil do return nil
	p := b.proxy
	sync.mutex_lock(&p.lock)
	defer sync.mutex_unlock(&p.lock)
	list := make([]string, len(p.refused), context.temp_allocator)
	for entry, i in p.refused {
		list[i] = strings.clone(entry, context.temp_allocator)
		delete(entry, heap())
	}
	clear(&p.refused)
	return list
}

@(private = "file")
url_host_port :: proc(url: string) -> string {
	lower := strings.to_lower(url, context.temp_allocator)
	tls := strings.has_prefix(lower, "https://")
	rest := lower[8:] if tls else (lower[7:] if strings.has_prefix(lower, "http://") else "")
	if end := strings.index_any(rest, "/?#"); end >= 0 do rest = rest[:end]
	if at := strings.last_index_byte(rest, '@'); at >= 0 do rest = rest[at + 1:]
	has_port := strings.has_prefix(rest, "[") ? strings.contains(rest, "]:") : strings.contains_rune(rest, ':')
	if has_port do return rest
	return strings.concatenate({rest, ":443" if tls else ":80"}, context.temp_allocator)
}

@(private = "file")
REFUSED :: "refused: the address is not on the public internet"

@(private = "file")
goto_page :: proc(b: ^Browser, command: json.Value, out: ^strings.Builder, refused: ^[dynamic]string, deadline: time.Time) -> string {
	url := text_of(field(command, "url"))
	if !http_url(url) do return "only http and https URLs can be opened"
	if b.pages >= MAX_BROWSER_PAGES do return strings.concatenate({"the browser has opened its limit of ", int_text(MAX_BROWSER_PAGES), " pages"}, context.temp_allocator)
	b.pages += 1
	b.loading = true // until the main frame says it stopped
	navigated, err := cdp(b, "Page.navigate", strings.concatenate({`{"url":`, quoted(url), `}`}, context.temp_allocator), deadline)
	if err != "" do return err
	if text_of(field(navigated, "loaderId")) == "" do b.loading = false // same document
	failure := text_of(field(navigated, "errorText"))
	if settled := settle(b, deadline, 30 * time.Second); settled != "" do return settled
	if wait := number_of(field(command, "wait"), 0); wait > 0 {
		if paused := pause(b, time.Duration(min(wait, 60) * f64(time.Second)), deadline); paused != "" do return paused
	}
	if selector := text_of(field(command, "waitSelector")); selector != "" {
		if waited := wait_for(b, selector, 30 * time.Second, deadline); waited != "" do return waited
	}
	location, _ := evaluate(b, "location.href", deadline)
	for entry in drain_refusals(b) do append(refused, entry)
	final := text_of(location)
	for entry in refused {
		if entry == url_host_port(url) || entry == url_host_port(final) do return strings.concatenate({REFUSED, " (", entry, ")"}, context.temp_allocator)
	}
	if failure != "" do return strings.concatenate({"the page did not load: ", failure}, context.temp_allocator)
	if final != "" && final != "about:blank" && !http_url(final) {
		cdp(b, "Page.navigate", `{"url":"about:blank"}`, deadline)
		return "the page went to a URL that is not http(s)"
	}
	return page_state(b, out, 0, false, deadline)
}

// {url,title,status[,html,truncated]} of the page, written into out (without braces).
@(private = "file")
page_state :: proc(b: ^Browser, out: ^strings.Builder, max_bytes: int, with_html: bool, deadline: time.Time) -> string {
	expression := strings.concatenate({`(() => { const n = performance.getEntriesByType('navigation')[0];
		const h = document.documentElement ? document.documentElement.outerHTML : '';
		return {url: location.href, title: document.title, status: n && n.responseStatus || 0, size: h.length,
			html: h.slice(0, `, int_text(max_bytes if with_html else 0), `)}; })()`}, context.temp_allocator)
	state, err := evaluate(b, expression, deadline)
	if err != "" do return err
	strings.write_string(out, `"url":`)
	json_quote(out, text_of(field(state, "url")))
	strings.write_string(out, `,"title":`)
	json_quote(out, text_of(field(state, "title")))
	strings.write_string(out, `,"status":`)
	strings.write_int(out, int(number_of(field(state, "status"), 0)))
	if with_html {
		html := text_of(field(state, "html"))
		strings.write_string(out, `,"html":`)
		json_quote(out, html)
		strings.write_string(out, `,"truncated":`)
		strings.write_string(out, "true" if int(number_of(field(state, "size"), 0)) > len(html) else "false")
	}
	return ""
}

@(private = "file")
wait_for :: proc(b: ^Browser, selector: string, limit: time.Duration, deadline: time.Time) -> string {
	until := time.time_add(time.now(), limit)
	if time.diff(deadline, until) > 0 do until = deadline
	probe := strings.concatenate({`!!document.querySelector(`, quoted(selector), `)`}, context.temp_allocator)
	for {
		found, err := evaluate(b, probe, until)
		if err != "" && b.broken != "" do return err
		if err != "" && strings.has_prefix(err, "the script failed") do return strings.concatenate({"not a valid selector: ", selector}, context.temp_allocator)
		if bool_of(found) do return ""
		if time.diff(time.now(), until) <= 0 do return strings.concatenate({"timed out waiting for ", selector}, context.temp_allocator)
		if paused := pause(b, 100 * time.Millisecond, until); paused != "" do return paused
	}
}

// The centre of the first element matching selector, scrolled into view.
@(private = "file")
element_point :: proc(b: ^Browser, selector: string, deadline: time.Time) -> (x, y: f64, err: string) {
	expression := strings.concatenate({`(() => { const e = document.querySelector(`, quoted(selector), `);
		if (!e) return null; e.scrollIntoView({block: 'center', inline: 'center'});
		const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`}, context.temp_allocator)
	point, eval_err := evaluate(b, expression, deadline)
	if eval_err != "" do return 0, 0, eval_err
	pair, ok := point.(json.Array)
	if !ok || len(pair) != 2 do return 0, 0, strings.concatenate({"no element matches ", selector}, context.temp_allocator)
	return number_of(pair[0], 0), number_of(pair[1], 0), ""
}

@(private = "file")
click_at :: proc(b: ^Browser, x, y: f64, deadline: time.Time) -> string {
	at := strings.concatenate({`"x":`, int_text(int(x)), `,"y":`, int_text(int(y))}, context.temp_allocator)
	for kind in ([]string{"mouseMoved", "mousePressed", "mouseReleased"}) {
		params := strings.concatenate({`{"type":"`, kind, `",`, at, `,"button":"left","clickCount":1}` if kind != "mouseMoved" else `}`}, context.temp_allocator)
		if _, err := cdp(b, "Input.dispatchMouseEvent", params, deadline); err != "" do return err
	}
	return ""
}

@(private = "file")
press_key :: proc(b: ^Browser, key, code: string, key_code: int, text: string, deadline: time.Time) -> string {
	down := strings.concatenate({`{"type":"keyDown","key":`, quoted(key), `,"code":`, quoted(code), `,"windowsVirtualKeyCode":`, int_text(key_code), `,"text":`, quoted(text), `}`}, context.temp_allocator)
	up := strings.concatenate({`{"type":"keyUp","key":`, quoted(key), `,"code":`, quoted(code), `,"windowsVirtualKeyCode":`, int_text(key_code), `}`}, context.temp_allocator)
	if _, err := cdp(b, "Input.dispatchKeyEvent", down, deadline); err != "" do return err
	_, err := cdp(b, "Input.dispatchKeyEvent", up, deadline)
	return err
}

// Text into the focused element: runs of characters inserted, Enter and Tab pressed.
@(private = "file")
type_text :: proc(b: ^Browser, text: string, deadline: time.Time) -> string {
	start := 0
	flush :: proc(b: ^Browser, run: string, deadline: time.Time) -> string {
		if run == "" do return ""
		_, err := cdp(b, "Input.insertText", strings.concatenate({`{"text":`, quoted(run), `}`}, context.temp_allocator), deadline)
		return err
	}
	for i in 0 ..< len(text) {
		if text[i] != '\n' && text[i] != '\t' do continue
		if err := flush(b, text[start:i], deadline); err != "" do return err
		err := press_key(b, "Enter", "Enter", 13, "\r", deadline) if text[i] == '\n' else press_key(b, "Tab", "Tab", 9, "", deadline)
		if err != "" do return err
		start = i + 1
	}
	return flush(b, text[start:], deadline)
}

// One spider WebAutomation step ({"Click":"css"}, "WaitForNavigation", ...).
@(private = "file")
run_step :: proc(policy: ^Policy, b: ^Browser, step: json.Value, values: ^strings.Builder, shots: ^strings.Builder, deadline: time.Time) -> string {
	name: string
	arg: json.Value
	switch s in step {
	case json.String: name = s
	case json.Object:
		if len(s) != 1 do return "a step is one name with its argument"
		for key, value in s do name, arg = key, value
	case json.Null, json.Integer, json.Float, json.Boolean, json.Array:
		return "a step is a name or {name: argument}"
	}
	selector := text_of(arg)
	switch name {
	case "WaitForNavigation":
		return settle(b, deadline, 30 * time.Second)
	case "Wait":
		return pause(b, time.Duration(clamp(number_of(arg, 0), 0, 60_000)) * time.Millisecond, deadline)
	case "WaitFor":
		return wait_for(b, selector, 30 * time.Second, deadline)
	case "WaitForWithTimeout":
		return wait_for(b, text_of(field(arg, "selector")), time.Duration(clamp(number_of(field(arg, "timeout"), 5000), 0, 60_000)) * time.Millisecond, deadline)
	case "WaitForDom":
		target := text_of(field(arg, "selector")) if field(arg, "selector") != nil else selector
		if target == "" do target = "body"
		limit := time.Duration(clamp(number_of(field(arg, "timeout"), 5000), 0, 60_000)) * time.Millisecond
		if err := wait_for(b, target, limit, deadline); err != "" do return err
		probe := strings.concatenate({`(() => { const e = document.querySelector(`, quoted(target), `); return e ? e.innerHTML.length + ':' + e.getElementsByTagName('*').length : ''; })()`}, context.temp_allocator)
		until := time.time_add(time.now(), limit)
		previous := ""
		for time.diff(time.now(), until) > 0 {
			current, eval_err := evaluate(b, probe, deadline)
			if eval_err != "" do return eval_err
			if text_of(current) == previous do return ""
			previous = strings.clone(text_of(current), context.temp_allocator)
			if err := pause(b, 300 * time.Millisecond, deadline); err != "" do return err
		}
		return ""
	case "Click", "WaitForAndClick":
		if name == "WaitForAndClick" {
			if err := wait_for(b, selector, 30 * time.Second, deadline); err != "" do return err
		}
		x, y, point_err := element_point(b, selector, deadline)
		if point_err != "" do return point_err
		if err := click_at(b, x, y, deadline); err != "" do return err
		return settle(b, deadline)
	case "ClickAll":
		_, err := evaluate(b, strings.concatenate({`document.querySelectorAll(`, quoted(selector), `).forEach(e => e.click())`}, context.temp_allocator), deadline)
		if err != "" do return err
		return settle(b, deadline)
	case "ClickPoint":
		if err := click_at(b, number_of(field(arg, "x"), 0), number_of(field(arg, "y"), 0), deadline); err != "" do return err
		return settle(b, deadline)
	case "Fill":
		target := text_of(field(arg, "selector"))
		value := text_of(field(arg, "value"))
		expression := strings.concatenate({`(() => { const e = document.querySelector(`, quoted(target), `); if (!e) return false;
			e.focus(); const v = `, quoted(value), `;
			if (e.isContentEditable) { e.textContent = v; } else {
				const d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(e), 'value');
				if (d && d.set) d.set.call(e, v); else e.value = v; }
			e.dispatchEvent(new Event('input', {bubbles: true})); e.dispatchEvent(new Event('change', {bubbles: true}));
			return true; })()`}, context.temp_allocator)
		filled, err := evaluate(b, expression, deadline)
		if err != "" do return err
		if !bool_of(filled) do return strings.concatenate({"no element matches ", target}, context.temp_allocator)
		return ""
	case "Type":
		text := selector if selector != "" else text_of(field(arg, "value"))
		if err := type_text(b, text, deadline); err != "" do return err
		return settle(b, deadline)
	case "Evaluate":
		value, err := evaluate(b, selector, deadline)
		if err != "" do return err
		if strings.builder_len(values^) > 1 do strings.write_byte(values, ',')
		text := strings.builder_make(context.temp_allocator)
		write_value(&text, value)
		if strings.builder_len(text) > MAX_VALUE_TEXT do json_quote(values, "[value longer than 64 KiB, not shown]")
		else do strings.write_string(values, strings.to_string(text))
		return settle(b, deadline)
	case "ScrollY", "ScrollX":
		amount := int_text(int(number_of(arg, 0)))
		_, err := evaluate(b, strings.concatenate({"window.scrollBy(", "0, " if name == "ScrollY" else "", amount, ", 0" if name == "ScrollX" else "", ")"}, context.temp_allocator), deadline)
		if err != "" do return err
		return pause(b, 100 * time.Millisecond, deadline)
	case "InfiniteScroll":
		for _ in 0 ..< clamp(int(number_of(arg, 1)), 0, 50) {
			if _, err := evaluate(b, "window.scrollTo(0, document.body ? document.body.scrollHeight : 0)", deadline); err != "" do return err
			if err := pause(b, 500 * time.Millisecond, deadline); err != "" do return err
		}
		return ""
	case "Screenshot":
		capture := strings.concatenate({`{"path":`, quoted(text_of(field(arg, "output"))), `,"fullPage":`,
			"true" if bool_of(field(arg, "full_page")) else "false", `,"omitBackground":`,
			"true" if bool_of(field(arg, "omit_background")) else "false", `}`}, context.temp_allocator)
		parsed, _ := json.parse_string(capture, allocator = context.temp_allocator)
		if strings.builder_len(shots^) > 1 do strings.write_byte(shots, ',')
		strings.write_byte(shots, '{')
		err := capture_page(policy, b, parsed, shots, deadline)
		strings.write_byte(shots, '}')
		return err
	}
	return strings.concatenate({"unknown step ", name, " (spider's WebAutomation steps: Click, ClickAll, ClickPoint, Fill, Type, Evaluate, Wait, WaitFor, WaitForWithTimeout, WaitForAndClick, WaitForDom, WaitForNavigation, ScrollX, ScrollY, InfiniteScroll, Screenshot)"}, context.temp_allocator)
}

// A PNG screenshot or a PDF of the page, written under the session root.
@(private = "file")
capture_page :: proc(policy: ^Policy, b: ^Browser, command: json.Value, out: ^strings.Builder, deadline: time.Time) -> string {
	path := text_of(field(command, "path"))
	if path == "" do return "a capture needs a path to save it at"
	if refusal := needs(policy^, .Write); refusal != "" do return refusal
	format := text_of(field(command, "format"))
	data: json.Value
	if format == "pdf" {
		params := strings.concatenate({`{"landscape":`, "true" if bool_of(field(command, "landscape")) else "false",
			`,"printBackground":`, "true" if bool_of(field(command, "background")) else "false", `}`}, context.temp_allocator)
		result, err := cdp(b, "Page.printToPDF", params, deadline)
		if err != "" do return err
		data = field(result, "data")
	} else if format == "" || format == "png" {
		transparent := bool_of(field(command, "omitBackground"))
		if transparent {
			cdp(b, "Emulation.setDefaultBackgroundColorOverride", `{"color":{"r":0,"g":0,"b":0,"a":0}}`, deadline)
		}
		defer if transparent do cdp(b, "Emulation.setDefaultBackgroundColorOverride", "", deadline)
		params := `{"format":"png"}`
		if bool_of(field(command, "fullPage")) {
			metrics, err := cdp(b, "Page.getLayoutMetrics", "", deadline)
			if err != "" do return err
			size := field(metrics, "cssContentSize")
			width := clamp(int(number_of(field(size, "width"), 1280)), 1, MAX_SHOT_WIDTH)
			height := clamp(int(number_of(field(size, "height"), 800)), 1, MAX_SHOT_HEIGHT)
			params = strings.concatenate({`{"format":"png","captureBeyondViewport":true,"clip":{"x":0,"y":0,"width":`, int_text(width), `,"height":`, int_text(height), `,"scale":1}}`}, context.temp_allocator)
		}
		result, err := cdp(b, "Page.captureScreenshot", params, deadline)
		if err != "" do return err
		data = field(result, "data")
	} else {
		return "the capture format is png or pdf"
	}
	encoded := text_of(data)
	if len(encoded) / 4 * 3 > MAX_SHOT_BYTES do return strings.concatenate({"the capture is larger than ", int_text(MAX_SHOT_BYTES / (1024 * 1024)), " MiB"}, context.temp_allocator)
	bytes, decode_err := base64.decode(encoded, allocator = context.temp_allocator)
	if decode_err != nil do return "the browser sent a malformed capture"
	written, saved := write_file(policy^, path, string(bytes))
	if !written do return saved
	strings.write_string(out, `"path":`)
	json_quote(out, saved)
	strings.write_string(out, `,"bytes":`)
	strings.write_int(out, len(bytes))
	return ""
}

// Performs one "browse" command for a session granted the web (capabilities.odin).
browser_perform :: proc(policy: ^Policy, command_text: string, deadline: time.Time) -> (bool, string) {
	command, parse_err := json.parse_string(command_text, allocator = context.temp_allocator)
	if parse_err != .None do return false, "browse: malformed command"
	cmd := text_of(field(command, "cmd"))
	deadline := deadline
	if seconds := number_of(field(command, "timeout"), 0); seconds > 0 {
		limit := time.time_add(time.now(), time.Duration(min(seconds, 600) * f64(time.Second)))
		if time.diff(limit, deadline) > 0 do deadline = limit
	}
	out := strings.builder_make(context.temp_allocator)
	strings.write_byte(&out, '{')
	refused := make([dynamic]string, context.temp_allocator)
	err: string
	switch cmd {
	case "close":
		end_policy_browser(policy)
	case "open":
		end_policy_browser(policy)
		width, height := 1280, 800
		if sizes, ok := field(command, "viewport").(json.Array); ok && len(sizes) == 2 {
			width = clamp(int(number_of(sizes[0], 1280)), 200, MAX_SHOT_WIDTH)
			height = clamp(int(number_of(sizes[1], 800)), 200, MAX_SHOT_WIDTH)
		}
		b, launch_err := launch_browser({width, height}, deadline)
		if launch_err != "" do return false, launch_err
		policy.browser = b
		err = open_page(b, command, deadline)
		if err != "" do end_policy_browser(policy)
		strings.write_string(&out, `"open":true`)
	case "goto", "steps", "page", "capture":
		b := policy.browser
		if b == nil do return false, "no browser is open in this cell"
		switch cmd {
		case "goto":
			err = goto_page(b, command, &out, &refused, deadline)
		case "page":
			err = page_state(b, &out, clamp(int(number_of(field(command, "maxBytes"), MAX_PAGE_HTML)), 1, MAX_PAGE_HTML), true, deadline)
		case "capture":
			err = capture_page(policy, b, command, &out, deadline)
		case "steps":
			steps, ok := field(command, "steps").(json.Array)
			if !ok do return false, "steps must be a list"
			if len(steps) > MAX_STEPS_PER_CALL do return false, strings.concatenate({"at most ", int_text(MAX_STEPS_PER_CALL), " steps at once"})
			values := strings.builder_make(context.temp_allocator)
			shots := strings.builder_make(context.temp_allocator)
			strings.write_byte(&values, '[')
			strings.write_byte(&shots, '[')
			done := 0
			for step in steps {
				if b.steps >= MAX_BROWSER_STEPS {
					err = strings.concatenate({"the browser has run its limit of ", int_text(MAX_BROWSER_STEPS), " steps"}, context.temp_allocator)
					break
				}
				b.steps += 1
				if err = run_step(policy, b, step, &values, &shots, deadline); err != "" do break
				done += 1
			}
			strings.write_byte(&values, ']')
			strings.write_byte(&shots, ']')
			strings.write_string(&out, `"done":`)
			strings.write_int(&out, done)
			strings.write_string(&out, `,"values":`)
			strings.write_string(&out, strings.to_string(values))
			strings.write_string(&out, `,"shots":`)
			strings.write_string(&out, strings.to_string(shots))
			if err != "" && b.broken == "" && err != CANCELLED {
				// A step that failed is reported with what ran; the browser stays usable.
				strings.write_string(&out, `,"error":`)
				json_quote(&out, err)
				err = ""
			}
		}
	case:
		return false, "browse: unknown command"
	}
	b := policy.browser
	for entry in drain_refusals(b) do append(&refused, entry)
	if b != nil && b.broken != "" {
		reason := strings.clone(b.broken, context.temp_allocator)
		end_policy_browser(policy)
		if err == "" do err = reason
	}
	if err != "" {
		if err == CANCELLED do end_policy_browser(policy)
		return false, err
	}
	if strings.builder_len(out) > 1 do strings.write_byte(&out, ',')
	strings.write_string(&out, `"refused":[`)
	for entry, i in refused {
		if i > 0 do strings.write_byte(&out, ',')
		json_quote(&out, entry)
	}
	strings.write_string(&out, "]}")
	return true, strings.to_string(out)
}
