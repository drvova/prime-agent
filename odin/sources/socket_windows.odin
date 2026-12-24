#+private
package sources

import "core:net"
import win32 "core:sys/windows"
import "core:time"

wait_for_sockets :: proc(waits: []Socket_Wait, timeout: Maybe(time.Duration)) -> (problem: string) {
	polled := make([]win32.WSA_POLLFD, len(waits), context.temp_allocator)
	for wait, i in waits {
		polled[i].fd = win32.SOCKET(net.any_socket_to_socket(wait.socket))
		if wait.reads {
			polled[i].events |= win32.POLLRDNORM
		}
		if wait.writes {
			polled[i].events |= win32.POLLWRNORM
		}
	}
	count := win32.c_ulong(len(polled))
	if win32.WSAPoll(raw_data(polled), count, wait_milliseconds(timeout)) < 0 {
		return network_error_text()
	}
	for &wait, i in waits {
		wait.ready = polled[i].revents != 0
	}
	return ""
}

keep_from_children :: proc(socket: net.Any_Socket) {
	handle := win32.HANDLE(uintptr(net.any_socket_to_socket(socket)))
	win32.SetHandleInformation(handle, win32.HANDLE_FLAG_INHERIT, 0)
}

network_error_text :: proc() -> string {
	return net.last_platform_error_string()
}
