package http

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "pa:abort"
import "pa:json"
import "pa:scope"
import "pa:wire"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"events", proc(given: json.Value) -> json.Value {
			events: Events
			told := make([dynamic]json.Value)
			take :: proc(events: ^Events, told: ^[dynamic]json.Value) {
				for event in next_event(events) {
					name := event.name
					if said, has_name := name.?; has_name {
						name = strings.clone(said)
					}
					append(told, recorded.list(name, strings.clone(event.data), event_lines(events)))
				}
			}
			for piece in given.(json.Array) {
				add_text(&events, piece.(string))
				take(&events, &told)
			}
			end_text(&events)
			take(&events, &told)
			return json.Array(told[:])
		}},
}

// A CR LF that two pieces share is one end of a line. The Rust release took it for two,
// the second of which ended the event.
@(private = "file")
OTHERS := []recorded.Other_Answer {
	{"events", `["data: a\r","\ndata: b\r\n\r\n"]`, `[[null,"a\nb","data: a\ndata: b"]]`},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS, OTHERS)
}

// A server on this machine. It takes one connection after the other and answers its
// requests with `answers`, each in parts; before every part but the first it waits for
// `next`. A connection ends after an answer that says so.
@(private = "file")
Server :: struct {
	listener: net.TCP_Socket,
	// Of the connection that is open. Its number is another's once it is closed.
	mutex:    sync.Mutex,
	client:   Maybe(net.TCP_Socket),
	url:      string,
	answers:  []Answer,
	next:     sync.Sema,
	// What it was asked, and on which connection.
	asked:    [dynamic]Asked,
	worker:   ^thread.Thread,
}

@(private = "file")
Answer :: struct {
	parts:  []string,
	closes: bool,
}

@(private = "file")
Asked :: struct {
	connection: int,
	text:       string,
}

@(private = "file", deferred_in = stop)
serve :: proc(t: ^testing.T, server: ^Server, answers: []Answer) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect_value(t, err, nil)
	at, _ := net.bound_endpoint(listener)
	server.listener = listener
	server.url = fmt.tprintf("http://127.0.0.1:%d/v1?key=k", at.port)
	server.answers = answers
	server.asked.allocator = context.temp_allocator
	server.worker = thread.create_and_start_with_poly_data(server, answer_all, context)
}

@(private = "file")
stop :: proc(t: ^testing.T, server: ^Server, answers: []Answer) {
	// It may wait on the last connection, which the client keeps.
	if sync.guard(&server.mutex); server.client != nil {
		net.shutdown(server.client.?, .Both)
	}
	thread.destroy(server.worker)
	net.close(server.listener)
}

@(private = "file")
answer_all :: proc(server: ^Server) {
	connection := 0
	for i := 0; i < len(server.answers); {
		if server.client == nil {
			accepted, _, err := net.accept_tcp(server.listener)
			if err != nil {
				return
			}
			sync.lock(&server.mutex)
			server.client = accepted
			sync.unlock(&server.mutex)
			connection += 1
		}
		client := server.client.?
		request, came := read_request(client)
		if !came {
			hang_up(server)
			continue
		}
		append(&server.asked, Asked{connection, request})
		answer := server.answers[i]
		for part, n in answer.parts {
			if n > 0 {
				sync.wait(&server.next)
			}
			net.send_tcp(client, transmute([]byte)part)
		}
		if answer.closes {
			hang_up(server)
		}
		i += 1
	}
	if server.client != nil {
		byte: [1]byte
		net.recv_tcp(server.client.?, byte[:])
		hang_up(server)
	}
}

@(private = "file")
hang_up :: proc(server: ^Server) {
	sync.guard(&server.mutex)
	net.close(server.client.?)
	server.client = nil
}

@(private = "file")
read_request :: proc(client: net.TCP_Socket) -> (request: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	for {
		buffer: [4096]byte
		count, err := net.recv_tcp(client, buffer[:])
		if err != nil || count == 0 {
			return "", false
		}
		strings.write_bytes(&b, buffer[:count])
		said := strings.to_string(b)
		head := strings.index(said, "\r\n\r\n")
		if head < 0 {
			continue
		}
		length := 0
		if at := strings.index(said, "Content-Length: "); at >= 0 {
			for c in transmute([]byte)said[at + 16:] {
				if c < '0' || c > '9' {
					break
				}
				length = length * 10 + int(c - '0')
			}
		}
		if len(said) >= head + 4 + length {
			return said, true
		}
	}
}

@(private = "file")
OK :: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"

@(private = "file")
is_failure :: proc(err: Error, cause: Cause) -> bool {
	failure, is_one := err.(Failure)
	return is_one && failure.cause == cause && failure.detail != ""
}

@(test)
a_request_is_sent_as_it_is_given :: proc(t: ^testing.T) {
	server: Server
	serve(t, &server, {{parts = {OK}}, {parts = {OK}}, {parts = {OK}}, {parts = {OK}}})
	host := server.url[len("http://"):][:strings.index(server.url[len("http://"):], "/")]
	requests := [?]Request {
		{method = "POST", headers = {{"X-Key", "a:b "}, {"X-Empty", ""}}, body = "{}"},
		{method = "PATCH", headers = {{"Content-Type", "text/plain"}}, body = strings.repeat("x", 1 << 20 + 1, context.temp_allocator)},
		{method = "POST"},
		{},
	}
	wanted := [?]string {
		"POST /v1?key=k HTTP/1.1\r\nHost: %s\r\nAccept: */*\r\nAccept-Encoding: gzip\r\nX-Key: a:b \r\nX-Empty:\r\ncontent-type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
		"PATCH /v1?key=k HTTP/1.1\r\nHost: %s\r\nAccept: */*\r\nAccept-Encoding: gzip\r\nContent-Type: text/plain\r\nContent-Length: 1048577\r\n\r\n",
		"POST /v1?key=k HTTP/1.1\r\nHost: %s\r\nAccept: */*\r\nAccept-Encoding: gzip\r\ncontent-type: application/json\r\nContent-Length: 0\r\n\r\n",
		"GET /v1?key=k HTTP/1.1\r\nHost: %s\r\nAccept: */*\r\nAccept-Encoding: gzip\r\n\r\n",
	}
	for &request, i in requests {
		request.url = server.url
		response, err := open(request)
		if !testing.expect_value(t, err, nil) {
			return
		}
		body, read_err := read_all_text(response)
		defer delete(body)
		testing.expect_value(t, read_err, nil)
		testing.expect_value(t, body, "hi")
		testing.expect_value(t, response.status, 200)
		close(response)
		asked := server.asked[i]
		if i == 1 {
			testing.expect(t, strings.has_suffix(asked.text, request.body))
			asked.text = asked.text[:len(asked.text) - len(request.body)]
		}
		testing.expect_value(t, asked.text, fmt.tprintf(wanted[i], host))
		// One after the other, they use one connection.
		testing.expect_value(t, asked.connection, 1)
	}
}

@(test)
an_answer_is_read_as_it_comes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	server: Server
	serve(
		t,
		&server,
		{
			{
				parts = {
					"HTTP/1.1 100 Continue\r\nX-A: interim\r\n\r\nHTTP/1.1 429 No\r\nX-A: 1\r\nx-a:  2 \r\nTransfer-Encoding: chunked\r\nTrailer: X-T\r\n\r\n",
					"3\r\na\xe2\x82\r\n",
					"2\r\n\xacb\r\n",
					"2\r\n\xffc\r\n",
					"1\r\n\xf0\r\n0\r\nX-T: 1\r\n\r\n",
				},
			},
		},
	)
	response, err := open({url = server.url})
	if !testing.expect_value(t, err, nil) {
		return
	}
	defer close(response)
	testing.expect_value(t, response.status, 429)
	value, _ := wire.text_of(response.headers, "x-a")
	testing.expect_value(t, value, "2")
	for wanted in ([?]string{"a", "€b", "\ufffdc", "\ufffd", ""}) {
		if wanted != "" {
			sync.post(&server.next)
		}
		said, read_err := read_text(response)
		testing.expect_value(t, read_err, nil)
		testing.expect_value(t, said, wanted)
	}
	testing.expect_value(t, len(response.headers), 3)
}

@(test)
a_redirect_and_gzip_are_followed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// "hi" as gzip has it.
	PACKED :: "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\xc8\x04\x00\xac\x2a\x93\xd8\x02\x00\x00\x00"
	server: Server
	serve(
		t,
		&server,
		{
			{parts = {"HTTP/1.1 307 Go\r\nLocation: /other\r\nX-Old: 1\r\nContent-Length: 4\r\n\r\ngone"}},
			{parts = {"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 22\r\n\r\n" + PACKED}},
			{parts = {"HTTP/1.1 201 Made\r\nLocation: /new\r\nContent-Length: 0\r\n\r\n"}},
		},
	)
	response, err := open({method = "POST", url = server.url, body = "b"})
	if !testing.expect_value(t, err, nil) {
		return
	}
	testing.expect_value(t, response.status, 200)
	testing.expect_value(t, len(response.headers), 2)
	body, _ := read_all_text(response)
	testing.expect_value(t, body, "hi")
	close(response)
	testing.expect(t, strings.has_prefix(server.asked[1].text, "POST /other "))
	testing.expect(t, strings.has_suffix(server.asked[1].text, "\r\n\r\nb"))
	response, err = open({url = server.url})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, response.status, 201)
	close(response)
}

@(test)
an_abort_ends_a_wait :: proc(t: ^testing.T) {
	server: Server
	serve(t, &server, {{parts = {"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhi", "never"}}, {parts = {"", "never"}}})
	for waits_for_head in ([?]bool{false, true}) {
		signal: abort.Signal
		response: ^Response
		err: Error
		if !waits_for_head {
			response, err = open({url = server.url, signal = &signal})
			testing.expect_value(t, err, nil)
			bytes, _ := read(response)
			testing.expect_value(t, string(bytes), "hi")
		}
		other := thread.create_and_start_with_poly_data(&signal, proc(signal: ^abort.Signal) {
			time.sleep(50 * time.Millisecond)
			abort.raise(signal)
		})
		started := time.tick_now()
		if waits_for_head {
			_, err = open({url = server.url, signal = &signal})
		} else {
			_, err = read(response)
			close(response)
		}
		testing.expect_value(t, err, Aborted{})
		testing.expect(t, time.tick_since(started) < 10 * time.Second)
		thread.destroy(other)
		// It no longer waits to say the rest.
		sync.post(&server.next)
		_, err = open({url = server.url, signal = &signal})
		testing.expect_value(t, err, Aborted{})
	}
	testing.expect_value(t, len(server.asked), 2)
}

@(test)
a_failure_says_how_far_it_came :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	server: Server
	serve(
		t,
		&server,
		{
			{parts = {""}, closes = true},
			{parts = {"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhi"}, closes = true},
			{parts = {"", ""}},
		},
	)
	_, err := open({url = server.url})
	testing.expect(t, is_failure(err, .Reset))

	response: ^Response
	response, err = open({url = server.url})
	testing.expect_value(t, err, nil)
	bytes: []byte
	bytes, err = read(response)
	testing.expect_value(t, string(bytes), "hi")
	testing.expect_value(t, err, nil)
	for _ in 0 ..< 2 {
		_, err = read(response)
		testing.expect(t, is_failure(err, .Reset))
	}
	close(response)

	_, err = open({url = server.url, timeout = 50 * time.Millisecond})
	testing.expect(t, is_failure(err, .Timed_Out))
	sync.post(&server.next)

	unused, _ := net.listen_tcp({net.IP4_Loopback, 0})
	at, _ := net.bound_endpoint(unused)
	net.close(unused)
	_, err = open({url = fmt.tprintf("http://127.0.0.1:%d/", at.port)})
	testing.expect(t, is_failure(err, .Refused))

	for header in ([?]wire.Text{{"X-A", "a\r\nX-B: secret"}, {"X\nA", "secret"}}) {
		_, err = open({url = server.url, headers = {header}})
		testing.expect(t, is_failure(err, .Reset))
		testing.expect(t, !strings.contains(fmt.tprint(err), "secret"))
	}
	testing.expect(t, !strings.contains(fmt.tprint(Request{url = "http://x/?key=secret", body = "secret"}), "secret"))
	_, err = open({url = "file:///etc/hostname"})
	testing.expect(t, is_failure(err, .Reset))
}

// The session's own, whatever the process has.
@(test)
a_session_has_its_own_proxy :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	server: Server
	serve(t, &server, {{parts = {OK}, closes = true}, {parts = {OK}, closes = true}})
	proxy := server.url[:strings.last_index(server.url, "/")]
	for exempt in ([?]string{"", "other.test,127.0.0.1"}) {
		session := scope.create("s", "/", {{"HTTP_PROXY", proxy}, {"NO_PROXY", exempt}}, {})
		defer scope.destroy(session)
		scope.enter(session)
		url := server.url if exempt != "" else "http://models.test/v1"
		response, err := open({url = url})
		if testing.expect_value(t, err, nil) {
			close(response)
		}
	}
	testing.expect(t, strings.has_prefix(server.asked[0].text, "GET http://models.test/v1 HTTP/1.1"))
	testing.expect(t, strings.has_prefix(server.asked[1].text, "GET /v1?key=k HTTP/1.1"))

	Row :: struct {
		url:       string,
		variables: wire.Texts,
		proxy:     string,
	}
	rows := [?]Row {
		{"https://a", {{"HTTP_PROXY", "h"}, {"https_proxy", " s "}, {"ALL_PROXY", "a"}}, "s"},
		{"https://a", {{"HTTP_PROXY", "h"}, {"all_proxy", "a"}}, "a"},
		{"HTTPS://a", {{"HTTPS_PROXY", "S"}, {"https_proxy", "s"}}, "S"},
		{"http://a", {{"HTTPS_PROXY", "s"}}, ""},
		{"http://a", {{"http_proxy", ""}, {"ALL_PROXY", "a"}}, ""},
	}
	hidden := []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"}
	for row in rows {
		session := scope.create("s", "/", row.variables, hidden)
		defer scope.destroy(session)
		scope.enter(session)
		given, _ := proxy_for(row.url)
		testing.expect_value(t, given, row.proxy)
	}
}

@(test)
certificates_end_at_the_first_that_is_none :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// A sequence of 256 zeros.
	good := fmt.tprintf("-----BEGIN CERTIFICATE-----\nMIIB%s=\n-----END CERTIFICATE-----", strings.repeat("A", 343))
	short := fmt.tprintf("-----BEGIN CERTIFICATE-----\nMIIB%s\n-----END CERTIFICATE-----", strings.repeat("A", 336))
	two := strings.concatenate({"# mine\n", good, "\n", good})
	testing.expect_value(t, whole_certificates(two), two)
	testing.expect_value(t, whole_certificates(strings.concatenate({two, "\n", short, good})), two)
	testing.expect_value(t, whole_certificates(strings.concatenate({two, "\n", good[:90]})), two)
	testing.expect_value(t, whole_certificates("-----BEGIN CERTIFICATE-----\n!\n-----END CERTIFICATE-----"), "")

	// They are trusted beside the system's, not in their place.
	folder, _ := os.make_directory_temp("", "http-*", context.temp_allocator)
	defer os.remove_all(folder)
	file :: proc(folder, name, text: string) -> string {
		path := fmt.tprintf("%s/%s", folder, name)
		_ = os.write_entire_file(path, text)
		return path
	}
	system := file(folder, "system", "the system's")
	extra := file(folder, "extra", strings.concatenate({two, "\n", short}))
	for _ in 0 ..< 2 {
		testing.expect_value(t, with_extra_trust(system, extra), strings.concatenate({"the system's\n", two}))
	}
	testing.expect_value(t, with_extra_trust(system, file(folder, "none", "no certificate")), "")
	testing.expect_value(t, with_extra_trust(system, "/no/such/file"), "")
}
