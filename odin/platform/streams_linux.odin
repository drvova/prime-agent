package platform

import "core:fmt"
import "core:os"
import "core:sys/linux"
import "core:sys/posix"

// A process started meanwhile never holds a copy of these two past its start.

@(private)
open_socket :: proc() -> posix.FD {
	return as_descriptor(linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT))
}

@(private)
accept_socket :: proc(listener: posix.FD) -> posix.FD {
	from: linux.Sock_Addr_Any
	return as_descriptor(linux.accept(linux.Fd(listener), &from, {.CLOEXEC}))
}

@(private = "file")
as_descriptor :: proc(fd: linux.Fd, errno: linux.Errno) -> posix.FD {
	if errno != .NONE {
		posix.errno(posix.Errno(errno))
		return -1
	}
	return posix.FD(fd)
}

// A path too long for the system goes by its directory, held open for it: the socket
// file is still where `path` says.
@(private)
address_of :: proc(path: string) -> (address: Address, problem: Endpoint_Problem) {
	if len(path) <= LONGEST_ADDRESS {
		return address_named(path), nil
	}
	parent, name := os.split_path(path)
	if name == "" {
		return {}, fmt.tprintf("socket path has no file name: %s", path)
	}
	directory, errno := linux.open(
		fmt.ctprint(parent if parent != "" else "."),
		{.PATH, .CLOEXEC, .DIRECTORY},
	)
	if errno != .NONE {
		return {}, fmt.tprintf(
			"open socket directory %s: %s",
			parent,
			os.error_string(os.Platform_Error(errno)),
		)
	}
	short := fmt.tprintf("/proc/self/fd/%d/%s", directory, name)
	if len(short) > LONGEST_ADDRESS {
		linux.close(directory)
		return {}, too_long(path)
	}
	address = address_named(short)
	address.directory = posix.FD(directory)
	return address, nil
}

// The user whose process listens at the other end.
@(private)
peer_user :: proc(socket: posix.FD) -> (user: posix.uid_t, ok: bool) {
	Credentials :: struct {
		pid: posix.pid_t,
		uid: posix.uid_t,
		gid: posix.gid_t,
	}
	peer: Credentials
	size := posix.socklen_t(size_of(peer))
	PEERCRED :: posix.Sock_Option(linux.Socket_Option.PEERCRED)
	is_read := posix.getsockopt(socket, posix.SOL_SOCKET, PEERCRED, &peer, &size) == .OK
	return peer.uid, is_read
}

// Whether it is certain that nothing listens at `path`, so that its file may go. A
// listener too busy to answer does not count as none.
is_listener_gone :: proc(path: string) -> bool {
	address, problem := address_of(path)
	if problem != nil {
		return false
	}
	defer if directory, is_open := address.directory.?; is_open {
		posix.close(directory)
	}
	socket, errno := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .HOPOPT)
	if errno != .NONE {
		return false
	}
	defer linux.close(socket)
	connected := posix.connect(
		posix.FD(socket),
		(^posix.sockaddr)(&address.name),
		size_of(address.name),
	)
	return connected != .OK && posix.errno() == .ECONNREFUSED
}
