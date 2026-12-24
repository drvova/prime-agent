package platform

import "core:os"

/*
The local streams the product's processes talk over: a Unix socket at a path, or a
named pipe on Windows. One thread may read a stream while another writes it.

	listen, accept, stop_listening, close_listener
	connect, read_stream, write_stream, hang_up, close_stream

A call that waits is let go from another thread by `stop_listening` or `hang_up`,
whichever is its side. Only then, with no thread in a call, comes the close.
*/

// Why there is no endpoint: what the system said, or in words, in
// `context.temp_allocator`, what the system would not have refused.
Endpoint_Problem :: union {
	os.Error,
	string,
}
