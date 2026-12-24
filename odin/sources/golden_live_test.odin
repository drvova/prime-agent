package sources

import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "pa:events"
import "pa:json"
import "pa:wire"

// A publisher that keeps what it is given.
Inbox :: struct {
	mutex:   sync.Mutex,
	arrived: sync.Cond,
	events:  [dynamic]events.New_Event,
	closed:  bool,
}

inbox_publisher :: proc(inbox: ^Inbox) -> Publisher {
	return {data = inbox, publish = proc(data: rawptr, event: events.New_Event) -> bool {
			inbox := (^Inbox)(data)
			sync.guard(&inbox.mutex)
			if inbox.closed {
				return false
			}
			append(&inbox.events, wire.clone(event, inbox.events.allocator))
			sync.cond_signal(&inbox.arrived)
			return true
		}}
}

make_inbox :: proc() -> (inbox: ^Inbox) {
	inbox = new(Inbox)
	inbox.events.allocator = context.allocator
	return inbox
}

destroy_inbox :: proc(inbox: ^Inbox) {
	for &event in inbox.events {
		wire.destroy(&event)
	}
	delete(inbox.events)
	free(inbox)
}

// Event number `index`, waited for, as JSON in `context.temp_allocator`; "" when
// it does not come.
arrival :: proc(inbox: ^Inbox, index: int, patience := 10 * time.Second) -> string {
	context.allocator = context.temp_allocator
	since := time.tick_now()
	sync.guard(&inbox.mutex)
	for len(inbox.events) <= index {
		left := patience - time.tick_since(since)
		if left <= 0 {
			return ""
		}
		sync.cond_wait_with_timeout(&inbox.arrived, &inbox.mutex, left)
	}
	return json.to_string(wire.encode(inbox.events[index]))
}

// How many events have come.
arrived :: proc(inbox: ^Inbox) -> int {
	sync.guard(&inbox.mutex)
	return len(inbox.events)
}

@(test)
sources_start_or_are_refused_as_recorded :: proc(t: ^testing.T) {
	recorded: Golden
	{
		context.allocator = context.temp_allocator
		recorded = golden(t)
	}
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	for c in recorded.starts {
		source, problem := start(c.kind, c.name, c.options, inbox_publisher(inbox))
		if source != nil {
			testing.expect_value(t, stop(source), "")
		}
		testing.expect_value(t, source == nil, problem != "")
		expected := c.error.? or_else ""
		if strings.contains(expected, "[::1]:0") {
			// It was recorded where there is no IPv6.
			testing.expect(t, problem == "" || strings.has_prefix(problem, expected[:30]))
			continue
		}
		own_words := false
		for theirs in ([]string {
				": invalid type: ",
				": invalid value: ",
				": invalid length ",
				": unknown variant ",
			}) {
			if at := strings.index(expected, theirs); at >= 0 {
				own_words = true
				testing.expectf(
					t,
					strings.has_prefix(problem, expected[:at + 2]) &&
					strings.contains(problem, "expected "),
					"%q, recorded %q",
					problem,
					expected,
				)
			}
		}
		if !own_words {
			if at := strings.index(expected, " (os error"); at >= 0 {
				expected = expected[:at]
			}
			testing.expect_value(t, problem, expected)
		}
	}
	testing.expect_value(t, arrived(inbox), 0)
}

@(test)
schemas_are_as_recorded_and_say_what_the_options_are :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in golden(t).schemas {
		schema, err := json.parse(OPTIONS_SCHEMAS[c.kind])
		testing.expect_value(t, err, nil)
		testing.expect(t, json.equal(schema, c.schema))

		unknown := json.Object{{"no such option", nil}}
		problem: string
		defaults: json.Value
		switch c.kind {
		case .Timer:
			options: Timer_Options
			defaults = wire.encode(options)
			problem = wire.decode_options(unknown, &options)
		case .Watch:
			options := DEFAULT_WATCH_OPTIONS
			defaults = wire.encode(options)
			problem = wire.decode_options(unknown, &options)
		case .Webhook:
			options := DEFAULT_WEBHOOK_OPTIONS
			defaults = wire.encode(options)
			problem = wire.decode_options(unknown, &options)
		}
		names: [dynamic]string
		for property in json.get(schema, "properties").(json.Object) {
			append(&names, strings.concatenate({"`", property.key, "`"}))
			if value, has_default := json.get(property.value, "default"); has_default {
				testing.expectf(
					t,
					json.equal(value, json.get(defaults, property.key)),
					"%s",
					property.key,
				)
			}
		}
		_, _, known := strings.partition(problem, "expected one of ")
		testing.expect_value(t, known, strings.join(names[:], ", "))
	}
}

connect :: proc(t: ^testing.T, source: ^Source) -> net.TCP_Socket {
	socket, err := net.dial_tcp(source.endpoint.?)
	testing.expect_value(t, err, nil)
	net.set_option(socket, .Receive_Timeout, 5 * time.Second)
	return socket
}

send :: proc(t: ^testing.T, socket: net.TCP_Socket, text: string) {
	_, err := net.send_tcp(socket, transmute([]byte)text)
	testing.expect_value(t, err, nil)
}

// The next answer's status and headers, as text in `context.temp_allocator`; 0
// when the connection is closed.
read_answer :: proc(t: ^testing.T, socket: net.TCP_Socket) -> (status: i64, answer: string) {
	received := make([dynamic]byte, context.temp_allocator)
	for !strings.has_suffix(string(received[:]), "\r\n\r\n") {
		c: [1]byte
		size, err := net.recv_tcp(socket, c[:])
		testing.expect_value(t, err, nil)
		if size == 0 || err != nil {
			testing.expect_value(t, len(received), 0)
			return 0, ""
		}
		append(&received, c[0])
	}
	answer = string(received[:])
	status, _ = strconv.parse_i64(answer[len("HTTP/1.1 "):][:3], 10)
	return status, answer
}

@(test)
requests_are_answered_as_recorded :: proc(t: ^testing.T) {
	recorded: Golden
	{
		context.allocator = context.temp_allocator
		recorded = golden(t)
	}
	for c in recorded.exchanges {
		inbox := make_inbox()
		defer destroy_inbox(inbox)
		inbox.closed = c.runtime_closed
		source, problem := start(.Webhook, "inbox", c.options, inbox_publisher(inbox))
		if !testing.expect_value(t, problem, "") {
			return
		}
		defer stop(source)
		socket := connect(t, source)
		defer net.close(socket)

		sent := make([dynamic]byte, context.temp_allocator)
		for c in c.sent {
			append(&sent, byte(c))
		}
		if len(sent) > 0 {
			send(t, socket, string(sent[:]))
		}
		if c.ends {
			net.shutdown(socket, .Send)
		}
		for status in c.statuses {
			got, _ := read_answer(t, socket)
			testing.expectf(t, got == status, "%d, recorded %d: %q", got, status, c.sent)
		}
		if c.closes {
			got, _ := read_answer(t, socket)
			testing.expectf(t, got == 0, "answered %d again: %q", got, c.sent)
		} else {
			// Only to catch a close that came with the answer.
			net.set_option(socket, .Receive_Timeout, 10 * time.Millisecond)
			c_: [1]byte
			size, err := net.recv_tcp(socket, c_[:])
			testing.expectf(t, size == 0 && err != nil, "closed: %q", c.sent)
		}
		testing.expect_value(t, arrived(inbox), len(c.events))
		for event, i in c.events {
			testing.expect_value(t, arrival(inbox, i, 0), event)
		}
	}
}
