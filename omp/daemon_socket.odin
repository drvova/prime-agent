package main

// The daemon's Unix socket (agent/daemon.janet, agent/client.janet), made and checked here:
//   (native/daemon-listen path) -> a listening stream. A stale socket of this user at path is
//     replaced; anything else there is refused. The socket is bound under umask 077 and then
//     chmod 0600, so no other user can connect, before it listens.
//   (native/daemon-connect path) -> a connected stream, only to a socket owned by this user
//     whose listening process runs as this user (SO_PEERCRED).
//   (native/daemon-peer-ok? stream) -> whether an accepted connection's peer runs as this user.
// Janet gets the descriptors as ordinary core streams (net/read, net/write, net/chunk,
// net/flush, ev/close, net/accept, net/accept-loop as methods): its event loop only waits on
// them (accept, read and write readiness); creation, permissions and peer checks are native.
import "base:runtime"
import c "core:c"
import "core:strings"
import "core:sys/posix"

@(private = "file")
STREAM_SOCKET :: 0x2
@(private = "file")
STREAM_READABLE :: 0x200
@(private = "file")
STREAM_WRITABLE :: 0x400
@(private = "file")
STREAM_ACCEPTABLE :: 0x800

// Linux's SO_PEERCRED and its struct ucred.
@(private = "file")
SO_PEERCRED :: 17
@(private = "file")
Ucred :: struct {
	pid: i32,
	uid: u32,
	gid: u32,
}

// Core's stream methods by their core names, resolved once (on the main thread).
@(private = "file")
stream_methods: [8]Janet_Method

@(private = "file")
methods :: proc() -> [^]Janet_Method {
	if stream_methods[0].name == nil {
		names := [?][2]cstring {
			{"read", "net/read"},
			{"chunk", "net/chunk"},
			{"write", "net/write"},
			{"flush", "net/flush"},
			{"close", "ev/close"},
			{"accept", "net/accept"},
			{"accept-loop", "net/accept-loop"},
		}
		for pair, i in names {
			value := janet_resolve_core(pair[1])
			assert(jis(value, .CFunction), string(pair[1]))
			stream_methods[i] = {pair[0], janet_unwrap_cfunction(value)}
		}
	}
	return &stream_methods[0]
}

@(private = "file")
socket_address :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	if path == "" || len(path) >= len(addr.sun_path) || strings.index_byte(path, 0) >= 0 do return
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	return addr, true
}

@(private = "file")
nonblocking_cloexec :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | c.int(posix.O_NONBLOCK))
}

// Whether the process at the other end of a Unix socket runs as this user.
@(private = "file")
peer_is_user :: proc(fd: posix.FD) -> bool {
	cred: Ucred
	size := posix.socklen_t(size_of(cred))
	if posix.getsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(SO_PEERCRED), &cred, &size) != .OK do return false
	return cred.uid == u32(posix.getuid())
}

@(private = "file")
user_socket :: proc(st: posix.stat_t) -> bool {
	return posix.S_ISSOCK(st.st_mode) && u32(st.st_uid) == u32(posix.getuid())
}

native_daemon_listen :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	refusal: cstring
	fd := posix.FD(-1)
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 1)
		path, _ := jbytes(argv[0])
		addr, ok := socket_address(path)
		name := strings.clone_to_cstring(path, context.temp_allocator)
		st: posix.stat_t
		switch {
		case !ok:
			refusal = "native/daemon-listen: expected a socket path (shorter than 108 bytes)"
		case posix.lstat(name, &st) == .OK && !user_socket(st):
			refusal = "native/daemon-listen: the path exists and is not this user's socket"
		case:
			posix.unlink(name) // a stale socket of a daemon that is gone
			fd = posix.socket(.UNIX, .STREAM)
			if fd < 0 {
				refusal = "native/daemon-listen: cannot create a socket"
				break
			}
			nonblocking_cloexec(fd)
			// Created user-only, so no other user can connect before it is served.
			previous := posix.umask(transmute(posix.mode_t)posix._mode_t(0o077))
			bound := posix.bind(fd, (^posix.sockaddr)(&addr), size_of(addr)) == .OK
			posix.umask(previous)
			if !bound || posix.chmod(name, transmute(posix.mode_t)posix._mode_t(0o600)) != .OK || posix.listen(fd, 64) != .OK {
				posix.close(fd)
				fd = -1
				refusal = "native/daemon-listen: cannot listen on the socket path"
			}
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_abstract(janet_stream(c.int(fd), STREAM_SOCKET | STREAM_ACCEPTABLE, methods()))
}

native_daemon_connect :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	refusal: cstring
	fd := posix.FD(-1)
	{
		defer free_all(context.temp_allocator)
		janet_fixarity(argc, 1)
		path, _ := jbytes(argv[0])
		addr, ok := socket_address(path)
		name := strings.clone_to_cstring(path, context.temp_allocator)
		st: posix.stat_t
		switch {
		case !ok:
			refusal = "native/daemon-connect: expected a socket path (shorter than 108 bytes)"
		case posix.lstat(name, &st) != .OK:
			refusal = "native/daemon-connect: no daemon is listening there"
		case !user_socket(st):
			refusal = "native/daemon-connect: the path is not this user's socket"
		case:
			fd = posix.socket(.UNIX, .STREAM)
			if fd < 0 {
				refusal = "native/daemon-connect: cannot create a socket"
				break
			}
			posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
			// A local connect completes at once (or is refused): no need to wait on it.
			switch {
			case posix.connect(fd, (^posix.sockaddr)(&addr), size_of(addr)) != .OK:
				refusal = "native/daemon-connect: no daemon is listening there"
			case !peer_is_user(fd):
				refusal = "native/daemon-connect: the daemon there does not run as this user"
			}
			if refusal != nil {
				posix.close(fd)
				fd = -1
			} else do nonblocking_cloexec(fd)
		}
	}
	if refusal != nil do janet_panic(refusal)
	return janet_wrap_abstract(janet_stream(c.int(fd), STREAM_SOCKET | STREAM_READABLE | STREAM_WRITABLE, methods()))
}

native_daemon_peer_ok :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	stream := janet_checkabstract(argv[0], &janet_stream_type)
	if stream == nil do janet_panic("native/daemon-peer-ok?: expected a stream")
	// A JanetStream starts with its handle (store.odin opened_key reads it the same way).
	return janet_wrap_boolean(peer_is_user(posix.FD((^i32)(stream)^)) ? 1 : 0)
}
