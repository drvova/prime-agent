package sources

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:time"

import "pa:events"
import "pa:json"

/*
An HTTP listener that publishes each authenticated `POST` to its path on
`source/<name>/received`, always as untrusted, since its body is whatever the
sender wrote: `{"body": <json>, "headers": {...}}` with the headers of
`REPORTED_HEADERS`, or, when the body is not JSON, `{"body": <text>}`.

It listens on this machine only unless `allow_remote` is set. A webhook has a
`token`, an `hmac_secret` or both, and a request must pass every one it has;
without any, a page open in the user's browser could post to it.

It answers 202 when the event is published, 401 without the right credentials,
404 for another path, 405 for another method, 408 for a body that takes too long,
413 for one over `max_body_bytes`, 400 for what is not HTTP,
431 for a head that is too large, and 503 when the runtime takes no more events.
*/
Webhook_Options :: struct {
	// An IP address and a port, 0 for any free one.
	bind:           string `wire:",optional"`,
	path:           string `wire:",optional"`,
	// Expected as `Authorization: Bearer <token>`.
	token:          Maybe(Secret) `fmt:"-"`,
	// Expected as `X-Signature-256: sha256=<hex>`, the HMAC-SHA256 of the body.
	hmac_secret:    Maybe(Secret) `wire:"hmac_secret,optional" fmt:"-"`,
	max_body_bytes: u64 `wire:"max_body_bytes,optional"`,
	allow_remote:   bool `wire:"allow_remote,optional"`,
}

DEFAULT_WEBHOOK_OPTIONS :: Webhook_Options {
	bind           = "127.0.0.1:0",
	path           = "/",
	max_body_bytes = 1024 * 1024,
}

// Never to be printed, nor put in a message.
Secret :: events.Secret

// The headers an event carries: what kind of delivery it is, no credentials.
REPORTED_HEADERS :: [?]string {
	"content-type",
	"user-agent",
	"x-github-event",
	"x-github-delivery",
	"x-gitlab-event",
	"x-request-id",
}

// More wait to be accepted.
MAX_CONNECTIONS :: 64

// How long a sender has.
Webhook_Times :: struct {
	// For a request's head, from when it connected or was last answered, and to
	// take an answer.
	head: time.Duration,
	// For a request's body.
	body: time.Duration,
	// To read its last answer before the connection is closed: what it still
	// sends is read meanwhile, for closing with something unread would discard
	// the answer.
	last: time.Duration,
}

WEBHOOK_TIMES :: Webhook_Times {
	head = 10 * time.Second,
	body = 30 * time.Second,
	last = 2 * time.Second,
}

// How long nothing is accepted when the system has no more sockets to give.
@(private = "file")
ACCEPT_PAUSE :: time.Second

@(private = "file")
Webhook :: struct {
	name:        string,
	topic:       events.Topic,
	path:        string,
	token:       Secret `fmt:"-"`,
	hmac_secret: Secret `fmt:"-"`,
	limit:       u64,
	publisher:   Publisher,
	times:       Webhook_Times,
	listener:    Maybe(net.TCP_Socket),
	// A socket that is sent to itself: what ends a wait on every system.
	wake:        Maybe(net.UDP_Socket),
	wake_at:     net.Endpoint,
	connections: [dynamic]^Connection,
	received:    [64 * 1024]byte,
}

@(private = "file")
Phase :: enum {
	Head,
	Body,
	Answering,
	// Answered for the last time, until the sender closes too.
	Lingering,
	Closed,
}

@(private = "file")
Connection :: struct {
	socket:   net.TCP_Socket,
	phase:    Phase,
	deadline: time.Tick,
	// Received and not read yet.
	input:    [dynamic]byte,
	// The sender has sent all it will.
	ended:    bool,
	reader:   Head_Reader,
	head:     [dynamic]byte,
	request:  Request,
	framing:  Body_Reader,
	body:     [dynamic]byte,
	// What the request is answered whatever its body is, or `None`.
	refused:  Status,
	// Not sent yet.
	output:   [dynamic]byte,
	closes:   bool,
}

start_webhook :: proc(
	name: string,
	options: Webhook_Options,
	publisher: Publisher,
	times := WEBHOOK_TIMES,
) -> (
	source: ^Source,
	problem: string,
) {
	endpoint, is_endpoint := parse_bind(options.bind)
	if !is_endpoint {
		return nil, fmt.tprintf(
			"invalid options for Webhook source %s: invalid socket address syntax",
			events.quoted(name),
		)
	}
	hook := new(Webhook)
	defer if source == nil {
		release_webhook(hook, context.allocator)
	}
	hook.name = strings.clone(name)
	hook.publisher = publisher
	hook.times = times
	hook.limit = options.max_body_bytes
	if hook.topic, problem = source_topic("source", name, "received"); problem != "" {
		return nil, problem
	}
	if !is_loopback(endpoint.address) && !options.allow_remote {
		return nil, fmt.tprintf(
			"webhook %s: %s is not a loopback address; listening on it needs `allow_remote: true`",
			events.quoted(name),
			options.bind,
		)
	}
	hook.token = Secret(strings.clone(string(options.token.? or_else "")))
	hook.hmac_secret = Secret(strings.clone(string(options.hmac_secret.? or_else "")))
	if hook.token == "" && hook.hmac_secret == "" {
		return nil, fmt.tprintf(
			"webhook %s: needs a `token`, an `hmac_secret`, or both",
			events.quoted(name),
		)
	}
	if !strings.has_prefix(options.path, "/") {
		return nil, fmt.tprintf(
			"webhook %s: `path` starts with `/`: %s",
			events.quoted(name),
			events.quoted(options.path),
		)
	}
	hook.path = strings.clone(options.path)
	if err := listen(hook, &endpoint); err != nil {
		return nil, fmt.tprintf(
			"webhook %s: bind %s: %s",
			events.quoted(name),
			options.bind,
			network_error_text(),
		)
	}
	return launch({hook, run_webhook, wake_webhook, release_webhook}, endpoint)
}

// Opens the sockets; `endpoint` becomes the one that was given.
@(private = "file")
listen :: proc(hook: ^Webhook, endpoint: ^net.Endpoint) -> net.Network_Error {
	listener := net.listen_tcp(endpoint^) or_return
	hook.listener = listener
	keep_from_children(listener)
	net.set_blocking(listener, false) or_return
	endpoint^ = net.bound_endpoint(listener) or_return
	wake := net.make_bound_udp_socket(net.IP4_Loopback, 0) or_return
	hook.wake = wake
	keep_from_children(wake)
	net.set_blocking(wake, false) or_return
	hook.wake_at = net.bound_endpoint(wake) or_return
	return nil
}

// `127.0.0.1:80` or `[::1]:80`, and nothing looser.
@(private = "file")
parse_bind :: proc(text: string) -> (endpoint: net.Endpoint, ok: bool) {
	colon := strings.last_index_byte(text, ':')
	if colon < 0 {
		return {}, false
	}
	port := digits(text[colon + 1:]) or_return
	host := text[:colon]
	if port > u64(max(u16)) {
		return {}, false
	}
	endpoint.port = int(port)
	// The address parsers take a port of their own, which is refused here.
	if strings.has_prefix(host, "[") && strings.has_suffix(host, "]") {
		if strings.contains(host[1:], "[") {
			return {}, false
		}
		endpoint.address = net.parse_ip6_address(host[1:len(host) - 1]) or_return
		return endpoint, true
	}
	address := net.parse_ip4_address(host) or_return
	endpoint.address = address
	written := net.address_to_string(address, context.temp_allocator)
	return endpoint, written == host
}

@(private = "file")
is_loopback :: proc(address: net.Address) -> bool {
	switch a in address {
	case net.IP4_Address:
		return a[0] == 127
	case net.IP6_Address:
		return a == net.IP6_Loopback
	}
	return false
}

@(private = "file")
run_webhook :: proc(data: rawptr, source: ^Source) -> (problem: string) {
	hook := (^Webhook)(data)
	listener, wake := hook.listener.?, hook.wake.?
	paused_until: Maybe(time.Tick)
	for !is_stopping(source) {
		free_all(context.temp_allocator)
		now := time.tick_now()
		waits := make([dynamic]Socket_Wait, context.temp_allocator)
		append(&waits, Socket_Wait{socket = wake, reads = true})
		until: Maybe(time.Tick)
		if len(hook.connections) < MAX_CONNECTIONS {
			until = paused_until
		}
		for connection in hook.connections {
			append(
				&waits,
				Socket_Wait {
					socket = connection.socket,
					reads = !connection.ended && connection.phase != .Answering,
					writes = len(connection.output) > 0,
				},
			)
			if end, bounded := until.?; !bounded || time.tick_diff(connection.deadline, end) > 0 {
				until = connection.deadline
			}
		}
		if len(hook.connections) < MAX_CONNECTIONS && paused_until == nil {
			append(&waits, Socket_Wait{socket = listener, reads = true})
		}
		timeout: Maybe(time.Duration)
		if end, bounded := until.?; bounded {
			timeout = max(0, time.tick_diff(now, end))
		}
		if problem = wait_for_sockets(waits[:], timeout); problem != "" {
			return fmt.tprintf("webhook %s: %s", events.quoted(hook.name), problem)
		}

		now = time.tick_now()
		if waits[0].ready {
			_, _, _ = net.recv_udp(wake, hook.received[:])
		}
		for connection, i in hook.connections {
			if waits[i + 1].ready {
				exchange(hook, connection, waits[i + 1])
			}
			// Also of one that always has something to read.
			if connection.phase != .Closed && time.tick_diff(connection.deadline, now) >= 0 {
				expire(hook, connection)
			}
		}
		for i := len(hook.connections) - 1; i >= 0; i -= 1 {
			if hook.connections[i].phase == .Closed {
				close_connection(hook.connections[i], source.allocator)
				unordered_remove(&hook.connections, i)
			}
		}
		if until, paused := paused_until.?; paused && time.tick_diff(until, now) >= 0 {
			paused_until = nil
		}
		if len(hook.connections) < MAX_CONNECTIONS && paused_until == nil {
			switch err := accept(hook, listener); err {
			case .None, .Would_Block, .Aborted, .Interrupted, .Timeout:
			case .Insufficient_Resources, .Network_Unreachable, .Unknown:
				paused_until = time.tick_add(now, ACCEPT_PAUSE)
			case .Invalid_Argument, .Unsupported_Socket, .Not_Listening:
				return fmt.tprintf(
					"webhook %s: accept: %s",
					events.quoted(hook.name),
					network_error_text(),
				)
			}
		}
	}
	return ""
}

@(private = "file")
accept :: proc(hook: ^Webhook, listener: net.TCP_Socket) -> net.Accept_Error {
	socket, _, err := net.accept_tcp(listener)
	if err != .None {
		return err
	}
	keep_from_children(socket)
	if net.set_blocking(socket, false) != nil {
		net.close(socket)
		return .None
	}
	connection := new(Connection)
	connection.socket = socket
	connection.deadline = time.tick_add(time.tick_now(), hook.times.head)
	append(&hook.connections, connection)
	return .None
}

@(private = "file")
close_connection :: proc(connection: ^Connection, allocator: mem.Allocator) {
	net.close(connection.socket)
	delete(connection.input)
	delete(connection.head)
	delete(connection.body)
	delete(connection.output)
	free(connection, allocator)
}

// Receives and sends what it can, and goes on with the request.
@(private = "file")
exchange :: proc(hook: ^Webhook, connection: ^Connection, wait: Socket_Wait) {
	if wait.reads {
		size, err := net.recv_tcp(connection.socket, hook.received[:])
		switch {
		case err == .Would_Block || err == .Interrupted:
		case err != .None:
			connection.phase = .Closed
			return
		case size == 0:
			connection.ended = true
		case:
			append(&connection.input, ..hook.received[:size])
		}
	}
	for connection.phase != .Closed && advance(hook, connection) {
	}
}

// One step of a request; false when the next needs the sender.
@(private = "file")
advance :: proc(hook: ^Webhook, connection: ^Connection) -> (more: bool) {
	if len(connection.output) > 0 {
		sent, err := net.send_tcp(connection.socket, connection.output[:])
		if err != .None && err != .Would_Block && err != .Interrupted {
			connection.phase = .Closed
			return false
		}
		remove_range(&connection.output, 0, sent)
	}
	switch connection.phase {
	case .Head:
		head, refused := take_head(&connection.reader, connection.input[:])
		if refused == .None && head == "" {
			if connection.ended {
				connection.phase = .Closed
			}
			return false
		}
		if refused == .None {
			clear(&connection.head)
			append(&connection.head, head)
			remove_range(&connection.input, 0, connection.reader.at)
			refused = parse_head(string(connection.head[:]), &connection.request)
		}
		if refused != .None {
			answer(hook, connection, refused, closes = true)
			return true
		}
		connection.phase = .Body
		connection.deadline = time.tick_add(time.tick_now(), hook.times.body)
		connection.framing = body_reader(&connection.request)
		clear(&connection.body)
		connection.refused = check_head(hook, &connection.request)
		if connection.refused == .None &&
		   connection.request.expects &&
		   connection.framing.next != .Done {
			append(
				&connection.output,
				answer_text(.Continue, closes = false, version_1_0 = false),
			)
		}
		return true
	case .Body:
		used, progress := read_body(
			&connection.framing,
			connection.input[:],
			connection.refused == .None ? &connection.body : nil,
			hook.limit,
		)
		remove_range(&connection.input, 0, used)
		switch progress {
		case .Too_Large:
			connection.refused = .Payload_Too_Large
		case .Malformed:
			refused := connection.refused
			answer(hook, connection, refused == .None ? .Bad_Request : refused, closes = true)
		case .Finished:
			status := connection.refused
			if status == .None {
				status = receive(hook, &connection.request, connection.body[:])
			}
			answer(hook, connection, status, closes = !connection.request.keep_alive)
		case .Unfinished:
			// What will be refused anyway is not waited for.
			if connection.refused != .None {
				answer(hook, connection, connection.refused, closes = true)
			} else if connection.ended {
				answer(hook, connection, .Bad_Request, closes = true)
			} else {
				// Its `100 Continue` is still to be sent.
				return false
			}
		}
		return true
	case .Answering:
		if len(connection.output) > 0 {
			return false
		}
		if connection.closes {
			connection.phase = .Lingering
			connection.deadline = time.tick_add(time.tick_now(), hook.times.last)
			_ = net.shutdown(connection.socket, .Send)
			return true
		}
		connection.phase = .Head
		connection.reader = {}
		connection.deadline = time.tick_add(time.tick_now(), hook.times.head)
		return true
	case .Lingering:
		clear(&connection.input)
		if connection.ended {
			connection.phase = .Closed
		}
	case .Closed:
	}
	return false
}

@(private = "file")
answer :: proc(hook: ^Webhook, connection: ^Connection, status: Status, closes: bool) {
	append(&connection.output, answer_text(status, closes, connection.request.version_1_0))
	connection.closes = closes
	connection.phase = .Answering
	connection.deadline = time.tick_add(time.tick_now(), hook.times.head)
}

@(private = "file")
expire :: proc(hook: ^Webhook, connection: ^Connection) {
	if connection.phase != .Body {
		connection.phase = .Closed
		return
	}
	answer(hook, connection, .Request_Timeout, closes = true)
	for connection.phase != .Closed && advance(hook, connection) {
	}
}

// What a request is refused with before its body is read.
@(private = "file")
check_head :: proc(hook: ^Webhook, request: ^Request) -> Status {
	if request.path != hook.path {
		return .Not_Found
	}
	if request.method != "POST" {
		return .Method_Not_Allowed
	}
	if hook.token != "" {
		SCHEME :: "Bearer "
		value, _ := header(request, "authorization")
		if !strings.has_prefix(value, SCHEME) ||
		   crypto.compare_constant_time(
			   transmute([]byte)value[len(SCHEME):],
			   transmute([]byte)hook.token,
		   ) !=
			   1 {
			return .Unauthorized
		}
	}
	if length, given := request.length.?; given && length > hook.limit {
		return .Payload_Too_Large
	}
	return .None
}

// Checks a whole body's signature and publishes it.
@(private = "file")
receive :: proc(hook: ^Webhook, request: ^Request, body: []byte) -> Status {
	if hook.hmac_secret != "" {
		SCHEME :: "sha256="
		value, _ := header(request, "x-signature-256")
		if !strings.has_prefix(value, SCHEME) {
			return .Unauthorized
		}
		tag, not_hex := hex.decode(transmute([]byte)value[len(SCHEME):], context.temp_allocator)
		if not_hex != nil ||
		   !hmac.verify(.SHA256, tag, body, transmute([]byte)hook.hmac_secret) {
			return .Unauthorized
		}
	}
	context.allocator = context.temp_allocator
	payload: [dynamic]json.Member
	text := lossy(body)
	document, not_json := json.parse(text)
	if not_json != nil || len(text) != len(body) || raw_data(text) != raw_data(body) {
		append(&payload, json.Member{"body", text})
	} else {
		reported: [dynamic]json.Member
		for name in REPORTED_HEADERS {
			if value, given := header(request, name); given && is_visible(value) {
				append(&reported, json.Member{name, value})
			}
		}
		append(&payload, json.Member{"body", document})
		append(&payload, json.Member{"headers", json.Object(reported[:])})
	}
	event := events.New_Event {
		topic   = hook.topic,
		source  = hook.name,
		payload = json.Object(payload[:]),
		trust   = .Untrusted,
	}
	taken := hook.publisher.publish(hook.publisher.data, event)
	return taken ? .Accepted : .Service_Unavailable
}

// Whether a header's value is ASCII, which is all that is sure to be text.
@(private = "file")
is_visible :: proc(value: string) -> bool {
	for c in transmute([]byte)value {
		if c >= 0x80 {
			return false
		}
	}
	return true
}

@(private = "file")
wake_webhook :: proc(data: rawptr) {
	hook := (^Webhook)(data)
	// When its buffer is full, there is something to wake for already.
	_, _ = net.send_udp(hook.wake.?, {0}, hook.wake_at)
}

@(private = "file")
release_webhook :: proc(data: rawptr, allocator: mem.Allocator) {
	hook := (^Webhook)(data)
	for connection in hook.connections {
		close_connection(connection, allocator)
	}
	delete(hook.connections)
	if listener, opened := hook.listener.?; opened {
		net.close(listener)
	}
	if wake, opened := hook.wake.?; opened {
		net.close(wake)
	}
	delete(hook.name, allocator)
	delete(string(hook.topic), allocator)
	delete(hook.path, allocator)
	delete(string(hook.token), allocator)
	delete(string(hook.hmac_secret), allocator)
	free(hook, allocator)
}
