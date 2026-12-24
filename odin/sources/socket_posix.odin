#+private
#+build linux, darwin
package sources

import "core:net"
import "core:sys/posix"
import "core:time"

wait_for_sockets :: proc(waits: []Socket_Wait, timeout: Maybe(time.Duration)) -> (problem: string) {
	polled := make([]posix.pollfd, len(waits), context.temp_allocator)
	for wait, i in waits {
		polled[i].fd = posix.FD(net.any_socket_to_socket(wait.socket))
		if wait.reads {
			polled[i].events += {.IN}
		}
		if wait.writes {
			polled[i].events += {.OUT}
		}
	}
	count := posix.nfds_t(len(polled))
	if posix.poll(raw_data(polled), count, wait_milliseconds(timeout)) < 0 {
		return posix.errno() == .EINTR ? "" : error_text(posix.errno())
	}
	for &wait, i in waits {
		wait.ready = polled[i].revents != {}
	}
	return ""
}

keep_from_children :: proc(socket: net.Any_Socket) {
	posix.fcntl(posix.FD(net.any_socket_to_socket(socket)), .SETFD, posix.FD_CLOEXEC)
}

network_error_text :: proc() -> string {
	return error_text(posix.Errno(net.last_platform_error()))
}
