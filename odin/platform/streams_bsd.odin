#+build darwin, freebsd, openbsd, netbsd
package platform

import "core:c"
import "core:sys/posix"

foreign import libc "system:c"

@(private = "file")
foreign libc {
	getpeereid :: proc(socket: posix.FD, user: ^posix.uid_t, group: ^posix.gid_t) -> c.int ---
}

@(private)
open_socket :: proc() -> posix.FD {
	return kept_from_children(posix.socket(.UNIX, .STREAM))
}

@(private)
accept_socket :: proc(listener: posix.FD) -> posix.FD {
	return kept_from_children(posix.accept(listener, nil, nil))
}

@(private = "file")
kept_from_children :: proc(socket: posix.FD) -> posix.FD {
	if socket >= 0 {
		posix.fcntl(socket, .SETFD, c.int(posix.FD_CLOEXEC))
	}
	return socket
}

@(private)
address_of :: proc(path: string) -> (address: Address, problem: Endpoint_Problem) {
	if len(path) > LONGEST_ADDRESS {
		return {}, too_long(path)
	}
	return address_named(path), nil
}

// The user whose process listens at the other end.
@(private)
peer_user :: proc(socket: posix.FD) -> (user: posix.uid_t, ok: bool) {
	group: posix.gid_t
	return user, getpeereid(socket, &user, &group) == 0
}

// Never certain here: a listener too busy to answer refuses as a missing one does.
is_listener_gone :: proc(path: string) -> bool {
	return false
}
