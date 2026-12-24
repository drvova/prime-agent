package sources

import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

import "pa:json"

@(private = "file")
hook_for_test :: proc(
	t: ^testing.T,
	inbox: ^Inbox,
	limit: u64 = 1024 * 1024,
	times := WEBHOOK_TIMES,
) -> ^Source {
	options := DEFAULT_WEBHOOK_OPTIONS
	options.token = Secret("t")
	options.max_body_bytes = limit
	source, problem := start_webhook("inbox", options, inbox_publisher(inbox), times)
	testing.expect_value(t, problem, "")
	return source
}

@(private = "file")
POST :: "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\n"

@(test)
a_request_may_arrive_a_byte_at_a_time :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	source := hook_for_test(t, inbox)
	defer stop(source)
	socket := connect(t, source)
	defer net.close(socket)
	net.set_option(socket, .TCP_Nodelay, true)
	request :=
		"\r\n" + POST + "Transfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n" +
		"2;x\r\n[1\r\n1 \r\n]\r\n0\r\nA: b\r\n\r\n"
	for i in 0 ..< len(request) {
		send(t, socket, request[i:][:1])
	}
	status, _ := read_answer(t, socket)
	testing.expect_value(t, status, 100)
	answer: string
	status, answer = read_answer(t, socket)
	testing.expect_value(t, status, 202)
	testing.expect(t, strings.contains(answer, "\r\ncontent-length: 0\r\n"), answer)
	testing.expect(t, strings.contains(answer, " GMT\r\n"), answer)
	testing.expect_value(
		t,
		arrival(inbox, 0),
		`{"topic":"source/inbox/received","source":"inbox","payload":{"body":[1],"headers":{}},"trust":"untrusted"}`,
	)
}

@(test)
a_slow_sender_is_given_up_on :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	// Each is told apart by the other one being too long to wait for.
	HOUR :: time.Hour
	{
		source := hook_for_test(t, inbox, times = {head = HOUR, body = 50 * time.Millisecond, last = HOUR})
		defer stop(source)
		socket := connect(t, source)
		defer net.close(socket)
		send(t, socket, POST + "Content-Length: 2\r\n\r\n1")
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, 408)
		status, _ = read_answer(t, socket)
		testing.expect_value(t, status, 0)
	}
	{
		source := hook_for_test(t, inbox, times = {head = 50 * time.Millisecond, body = HOUR, last = HOUR})
		defer stop(source)
		socket := connect(t, source)
		defer net.close(socket)
		send(t, socket, "POST / HT")
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, 0)
	}
	testing.expect_value(t, arrived(inbox), 0)
}

@(test)
a_sender_that_never_pauses_is_given_up_on_too :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	SHORT :: 50 * time.Millisecond
	source := hook_for_test(t, inbox, times = {head = SHORT, body = SHORT, last = SHORT})
	defer stop(source)
	socket := connect(t, source)
	defer net.close(socket)
	// An extension of a chunk, which may be as long as it likes.
	send(t, socket, POST + "Transfer-Encoding: chunked\r\n\r\n1;")
	extension := strings.repeat("x", 64 * 1024, context.temp_allocator)
	since := time.tick_now()
	for time.tick_since(since) < 5 * time.Second {
		if _, err := net.send_tcp(socket, transmute([]byte)extension); err != nil {
			return
		}
	}
	testing.expect(t, false, "it is still read")
}

@(test)
a_large_body_is_whole_and_one_too_large_is_told_so :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	source := hook_for_test(t, inbox)
	defer stop(source)
	largest := strings.repeat("x", 1024 * 1024, context.temp_allocator)
	{
		socket := connect(t, source)
		defer net.close(socket)
		send(t, socket, POST + "Content-Length: 1048576\r\n\r\n")
		send(t, socket, largest)
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, 202)
		testing.expect(t, strings.contains(arrival(inbox, 0), largest))
	}
	// The answer comes before the body is read, and is not lost with it.
	for head in ([]string {
			POST + "Content-Length: 4194304\r\n\r\n",
			POST + "Transfer-Encoding: chunked\r\n\r\n400000\r\n",
			"GET / HTTP/1.1\r\nContent-Length: 4194304\r\n\r\n",
		}) {
		socket := connect(t, source)
		defer net.close(socket)
		send(t, socket, head)
		for _ in 0 ..< 4 {
			send(t, socket, largest)
		}
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, strings.has_prefix(head, "GET") ? 405 : 413)
		status, _ = read_answer(t, socket)
		testing.expect_value(t, status, 0)
	}
	{
		// Nor is the body waited for.
		socket := connect(t, source)
		defer net.close(socket)
		send(t, socket, POST + "Content-Length: 1048577\r\n\r\n")
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, 413)
	}
	testing.expect_value(t, arrived(inbox), 1)
}

@(test)
a_head_that_does_not_end_is_refused :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	source := hook_for_test(t, inbox)
	defer stop(source)
	socket := connect(t, source)
	defer net.close(socket)
	send(t, socket, POST)
	send(t, socket, strings.repeat("a", MAX_HEAD_BYTES, context.temp_allocator))
	status, _ := read_answer(t, socket)
	testing.expect_value(t, status, 431)
}

@(test)
connections_past_the_most_wait_their_turn :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	source := hook_for_test(t, inbox)
	sockets: [MAX_CONNECTIONS]net.TCP_Socket
	for &socket in sockets {
		socket = connect(t, source)
		// Answered, so accepted.
		send(t, socket, "GET / HTTP/1.1\r\n\r\n")
		status, _ := read_answer(t, socket)
		testing.expect_value(t, status, 405)
	}
	waiting := connect(t, source)
	defer net.close(waiting)
	send(t, waiting, "GET / HTTP/1.1\r\n\r\n")
	// Nor does another's request let it in.
	send(t, sockets[1], "GET / HTTP/1.1\r\n\r\n")
	again, _ := read_answer(t, sockets[1])
	testing.expect_value(t, again, 405)
	net.set_option(waiting, .Receive_Timeout, 100 * time.Millisecond)
	c: [1]byte
	_, err := net.recv_tcp(waiting, c[:])
	testing.expect(t, err != nil, "answered beside the most connections")
	net.set_option(waiting, .Receive_Timeout, 10 * time.Second)
	net.close(sockets[0])
	status, _ := read_answer(t, waiting)
	testing.expect_value(t, status, 405)

	// Open connections do not hold a stop, and end with it.
	before := time.tick_now()
	endpoint := source.endpoint.?
	testing.expect_value(t, stop(source), "")
	testing.expect(t, time.tick_since(before) < 5 * time.Second)
	for socket in sockets[1:] {
		_, err = net.recv_tcp(socket, c[:])
		testing.expect(t, err == nil || err == .Connection_Closed)
		net.close(socket)
	}
	_, refused := net.dial_tcp(endpoint)
	testing.expect(t, refused != nil)
}

@(test)
a_secret_of_the_wrong_kind_is_not_repeated :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	options := json.Object{{"token", i64(8675309)}}
	source, problem := start(.Webhook, "inbox", options, inbox_publisher(inbox))
	testing.expect(t, source == nil)
	testing.expect_value(
		t,
		problem,
		"invalid options for Webhook source \"inbox\": `token`: expected a string",
	)
}

@(test)
a_port_in_use_is_refused_with_the_reason :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	source := hook_for_test(t, inbox)
	defer stop(source)
	bind := net.endpoint_to_string(source.endpoint.?, context.temp_allocator)
	options := json.Object{{"token", "t"}, {"bind", bind}}
	second, problem := start(.Webhook, "second", options, inbox_publisher(inbox))
	testing.expect(t, second == nil)
	start_of := strings.concatenate(
		{"webhook \"second\": bind ", bind, ": "},
		context.temp_allocator,
	)
	testing.expect(t, strings.has_prefix(problem, start_of), problem)
	when ODIN_OS != .Windows {
		testing.expect_value(t, problem[len(start_of):], "Address already in use")
	}
}
