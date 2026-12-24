#+build linux, darwin, freebsd, openbsd, netbsd
package platform

import "core:c"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sys/posix"
import "core:time"

Listener :: struct {
	socket: posix.FD,
	// What `stop_listening` wakes an `accept` through.
	woken:  [2]posix.FD,
}

Stream :: struct {
	socket: posix.FD,
}

// A path as the system takes it. `directory` stays open while it is used.
@(private)
Address :: struct {
	using name: posix.sockaddr_un,
	directory:  Maybe(posix.FD),
}

// The longest path the system takes, the zero at its end left out.
@(private)
LONGEST_ADDRESS :: size_of(posix.sockaddr_un{}.sun_path) - 1

@(private)
too_long :: proc(path: string) -> string {
	return fmt.tprintf(
		"AF_UNIX socket path exceeds the %d-byte limit: %s",
		LONGEST_ADDRESS,
		path,
	)
}

@(private)
address_named :: proc(name: string) -> (address: Address) {
	address.sun_family = .UNIX
	copy(([^]byte)(&address.sun_path)[:LONGEST_ADDRESS], name)
	return address
}

@(private = "file")
release_address :: proc(address: Address) {
	if directory, is_open := address.directory.?; is_open {
		posix.close(directory)
	}
}

@(private)
system_error :: proc() -> os.Error {
	#partial switch code := posix.errno(); code {
	case .ENOENT:
		return .Not_Exist
	case .EACCES, .EPERM:
		return .Permission_Denied
	case .EAGAIN:
		return .Timeout
	case .EPIPE:
		return .Broken_Pipe
	case:
		return os.Platform_Error(code)
	}
}

// Makes the socket file at `path`, which must not be there.
listen :: proc(path: string) -> (listener: Listener, problem: Endpoint_Problem) {
	WAITING :: 1024
	address := address_of(path) or_return
	defer release_address(address)
	socket := open_socket()
	if socket < 0 {
		return {}, system_error()
	}
	if posix.bind(socket, (^posix.sockaddr)(&address.name), size_of(address.name)) != .OK ||
	   posix.listen(socket, WAITING) != .OK ||
	   posix.pipe(&listener.woken) != .OK {
		problem = system_error()
		posix.close(socket)
		return {}, problem
	}
	for end in listener.woken {
		posix.fcntl(end, .SETFD, c.int(posix.FD_CLOEXEC))
	}
	listener.socket = socket
	return listener, nil
}

// Waits for the next client; false once the listener was stopped.
accept :: proc(listener: Listener) -> (stream: Stream, err: os.Error, is_listening: bool) {
	for {
		waits := [2]posix.pollfd {
			{fd = listener.socket, events = {.IN}},
			{fd = listener.woken[0], events = {.IN}},
		}
		if posix.poll(raw_data(waits[:]), len(waits), -1) < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return {}, system_error(), true
		}
		if waits[1].revents != {} {
			return {}, nil, false
		}
		stream.socket = accept_socket(listener.socket)
		if stream.socket >= 0 {
			return stream, nil, true
		}
		#partial switch posix.errno() {
		case .EINTR, .ECONNABORTED, .EINVAL:
			// The last is a listener stopped since the wait.
			continue
		}
		return {}, system_error(), true
	}
}

/*
Has the listener take no more clients. Closing it alone would not: a process being
started holds a copy of every descriptor for a moment, and the socket listens as long
as any copy is open.
*/
stop_listening :: proc(listener: Listener) {
	// In this order an `accept` that the shutdown fails finds why.
	woken := [1]byte{}
	posix.write(listener.woken[1], raw_data(woken[:]), 1)
	posix.shutdown(listener.socket, .RDWR)
}

// The socket file stays where it is.
close_listener :: proc(listener: Listener) {
	stop_listening(listener)
	posix.close(listener.socket)
	posix.close(listener.woken[0])
	posix.close(listener.woken[1])
}

// Refuses a socket another user's process answers at: whoever may write to its
// directory could pass for the daemon.
connect :: proc(path: string) -> (stream: Stream, problem: Endpoint_Problem) {
	address := address_of(path) or_return
	defer release_address(address)
	socket := open_socket()
	if socket < 0 {
		return {}, system_error()
	}
	defer if problem != nil {
		posix.close(socket)
	}
	for posix.connect(socket, (^posix.sockaddr)(&address.name), size_of(address.name)) != .OK {
		if posix.errno() != .EINTR {
			return {}, system_error()
		}
	}
	peer, is_known := peer_user(socket)
	if !is_known {
		return {}, system_error()
	}
	if user := posix.geteuid(); peer != user {
		return {}, fmt.tprintf(
			"Socket %s is served by uid %d, not the current user (uid %d)",
			path,
			peer,
			user,
		)
	}
	return {socket}, nil
}

// From now on a read that has waited this long for its first byte gives up with
// `.Timeout`; 0 has it wait for ever.
set_read_timeout :: proc(stream: ^Stream, timeout: time.Duration) -> os.Error {
	limit := posix.timeval {
		tv_sec  = posix.time_t(timeout / time.Second),
		tv_usec = posix.suseconds_t(timeout % time.Second / time.Microsecond),
	}
	if posix.setsockopt(stream.socket, posix.SOL_SOCKET, .RCVTIMEO, &limit, size_of(limit)) !=
	   .OK {
		return system_error()
	}
	return nil
}

// Reads what has come, at least a byte. `.EOF` once the other side is done.
read_stream :: proc(stream: ^Stream, buffer: []byte) -> (count: int, err: os.Error) {
	for {
		count = posix.recv(stream.socket, raw_data(buffer), len(buffer), {})
		switch {
		case count > 0 || len(buffer) == 0:
			return count, nil
		case count == 0:
			return 0, io.Error.EOF
		case posix.errno() != .EINTR:
			return 0, system_error()
		}
	}
}

write_stream :: proc(stream: ^Stream, bytes: []byte) -> os.Error {
	left := bytes
	for len(left) > 0 {
		// The signal for a stream the other side left would end the process.
		count := posix.send(stream.socket, raw_data(left), len(left), {.NOSIGNAL})
		if count >= 0 {
			left = left[count:]
		} else if posix.errno() != .EINTR {
			return system_error()
		}
	}
	return nil
}

// Ends both directions, for the other side too.
hang_up :: proc(stream: ^Stream) {
	posix.shutdown(stream.socket, .RDWR)
}

close_stream :: proc(stream: ^Stream) {
	posix.close(stream.socket)
}
