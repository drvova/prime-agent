package telemetry

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// A server on this machine that answers one request per connection, each with
// the next of `replies`, and keeps what it was sent.
@(private = "file")
Stub :: struct {
	listener: net.TCP_Socket,
	endpoint: string,
	replies:  []string,
	requests: [dynamic]string,
	server:   ^thread.Thread,
}

@(private = "file")
stub_start :: proc(stub: ^Stub, replies: []string) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	assert(err == nil)
	at, _ := net.bound_endpoint(listener)
	stub.listener = listener
	stub.endpoint = fmt.aprintf("http://127.0.0.1:%d/events", at.port)
	stub.replies = replies
	stub.requests.allocator = context.allocator
	stub.server = thread.create_and_start_with_poly_data(stub, serve)
}

@(private = "file")
stub_destroy :: proc(stub: ^Stub) {
	thread.destroy(stub.server)
	net.close(stub.listener)
	for request in stub.requests {
		delete(request, stub.requests.allocator)
	}
	delete(stub.requests)
	delete(stub.endpoint)
}

@(private = "file")
serve :: proc(stub: ^Stub) {
	for reply in stub.replies {
		client, _, err := net.accept_tcp(stub.listener)
		if err != nil {
			return
		}
		defer net.close(client)
		request := strings.builder_make(stub.requests.allocator)
		buffer: [4096]byte
		for !is_whole(strings.to_string(request)) {
			count, failed := net.recv_tcp(client, buffer[:])
			if failed != nil || count == 0 {
				break
			}
			strings.write_bytes(&request, buffer[:count])
		}
		append(&stub.requests, strings.to_string(request))
		net.send_tcp(client, transmute([]byte)reply)
	}
}

@(private = "file")
is_whole :: proc(request: string) -> bool {
	head, _, body := strings.partition(request, "\r\n\r\n")
	length, _ := strconv.parse_int(header(head, "content-length"))
	return strings.contains(request, "\r\n\r\n") && len(body) >= length
}

@(private = "file")
header :: proc(head, name: string) -> string {
	lines := head
	for line in strings.split_lines_iterator(&lines) {
		key, _, value := strings.partition(line, ":")
		if strings.equal_fold(key, name) {
			return strings.trim_space(value)
		}
	}
	return ""
}

@(private = "file")
reply_of :: proc(status, body: string) -> string {
	return fmt.tprintf(
		"HTTP/1.1 %s\r\ncontent-length: %d\r\nconnection: close\r\n\r\n%s",
		status,
		len(body),
		body,
	)
}

@(test)
a_batch_is_the_rust_releases_request_and_its_reply_decides :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	cases := [?]struct {
		reply:   string,
		outcome: Outcome,
	} {
		{reply_of("202 Accepted", `{"accepted":4}`), .Sent},
		{reply_of("200 OK", "not json"), .Sent},
		{reply_of("202 Accepted", `{"accepted":0}`), .Dropped},
		{reply_of("500 Internal Server Error", `{"accepted":4}`), .Dropped},
		{reply_of("302 Found\r\nlocation: /elsewhere", ""), .Dropped},
	}
	replies: [len(cases)]string
	for item, i in cases {
		replies[i] = item.reply
	}
	stub: Stub
	stub_start(&stub, replies[:])
	defer stub_destroy(&stub)
	analytics: Analytics
	testing.expect(t, analytics_init(&analytics, stub.endpoint, "0.9.9-beta.3"))
	defer analytics_destroy(&analytics)
	sink := analytics_sink(&analytics)

	context.allocator = context.temp_allocator
	for item in cases {
		outcome := sink.send(sink.data, INSTALL_ID, recorded_events())
		testing.expectf(t, outcome == item.outcome, "%s: %v", item.reply, outcome)
	}
	thread.join(stub.server)
	for request in stub.requests {
		head, _, body := strings.partition(request, "\r\n\r\n")
		testing.expect(t, strings.has_prefix(head, "POST /events HTTP/1.1\r\n"))
		testing.expect_value(t, header(head, "content-type"), "application/json")
		testing.expect_value(t, header(head, "user-agent"), "prime-agent/0.9.9-beta.3")
		testing.expect_value(t, header(head, "authorization"), "")
		testing.expect_value(t, body, recorded_text("body"))
	}
}

@(test)
an_endpoint_that_never_answers_is_given_up :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	// It accepts connections, as any listener does, and nobody reads them.
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	analytics: Analytics
	endpoint := fmt.tprintf("http://127.0.0.1:%d/", at.port)
	testing.expect(
		t,
		analytics_init(&analytics, endpoint, "1.0.0", timeout = 50 * time.Millisecond),
	)
	defer analytics_destroy(&analytics)
	context.allocator = context.temp_allocator
	sink := analytics_sink(&analytics)
	testing.expect_value(t, sink.send(sink.data, INSTALL_ID, {{name = "a"}}), Outcome.Dropped)
}
