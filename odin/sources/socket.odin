#+private
package sources

import "core:net"
import "core:time"

/*
A socket waited for. `socket_posix.odin` and `socket_windows.odin` each provide

	wait_for_sockets    waits until one is ready, or the end of `timeout` (nil:
	                    for ever), and marks those that are
	network_error_text  why the last call of `core:net` on this thread failed
	keep_from_children  a socket is not handed to the programs this one starts
*/
Socket_Wait :: struct {
	socket: net.Any_Socket,
	reads:  bool,
	writes: bool,
	// To be read or written, or it has failed, which reading or writing tells.
	ready:  bool,
}

wait_milliseconds :: proc(timeout: Maybe(time.Duration)) -> i32 {
	left, bounded := timeout.?
	// One more, so that a wait does not end just before its time.
	return bounded ? i32(min(left / time.Millisecond + 1, 1_000_000)) : -1
}
