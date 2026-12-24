/*
One HTTP request whose answer is read as it comes, over libcurl, and the server-sent
events in it.

A thread that opens a response reads it, and waits in that. An abort wakes it. A
connection is kept for the next request to the same server; two requests at once have one
each. Nothing is asked twice: whether to is for the caller to say.
*/
package http

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "vendor:curl"

import "pa:abort"
import "pa:text"
import "pa:wire"

Request :: struct {
	// "" is GET.
	method:    string,
	url:       string `fmt:"-"`,
	headers:   wire.Texts `fmt:"-"`,
	// Called JSON, unless a header says what it is.
	body:      string `fmt:"-"`,
	signal:    ^abort.Signal,
	// How long the answer may take to begin; 0 is any time.
	timeout:   time.Duration,
	transport: Transport,
}

Transport :: enum {
	Http1,
	// HTTP/2 where the server offers it over TLS.
	Http2,
}

Error :: union {
	Aborted,
	Failure,
}

Aborted :: struct {}

Failure :: struct {
	cause:  Cause,
	// What the system said of it.
	detail: string,
}

Cause :: enum {
	// There was no connection to the server.
	Refused,
	Timed_Out,
	// There was one, and it ended.
	Reset,
	// The two disagreed on HTTP/2, or one ended the stream.
	Http2,
}

/*
An answer that has begun. `status` and `headers`, their names in lower case, stay as
long as it is open; of a header given twice they have the last.
*/
Response :: struct {
	status:        u16,
	headers:       wire.Texts,
	using private: Transfer,
}

@(private)
Transfer :: struct {
	link:       Link,
	origin:     string,
	signal:     ^abort.Signal,
	listener:   abort.Listener,
	ctx:        runtime.Context,
	fields:     ^curl.slist,
	head:       [dynamic]wire.Text,
	// The head of the last answer has come. An interim one or a redirect has a head too.
	has_begun:  bool,
	has_ended:  bool,
	result:     curl.code,
	problem:    [curl.ERROR_SIZE]byte,
	arrived:    [dynamic]byte,
	// What arrived was given to the reader, who is done with it at the next read.
	is_given:   bool,
	// The start of a character whose other bytes are still to come.
	cut:        [4]byte,
	cut_length: int,
}

// How long a request goes on without an answer of the server's before the connection is
// asked whether it still stands.
@(private = "file")
KEEP_ALIVE :: 15

/*
Sends the request and waits for the answer to begin. Any status is an answer. The caller
closes it with `close`, also after a read that failed.

Up to 10 redirects are followed.
*/
open :: proc(request: Request) -> (response: ^Response, err: Error) {
	if abort.is_raised(request.signal) {
		return nil, Aborted{}
	}
	start()
	response = new(Response)
	response.ctx = context
	response.signal = request.signal
	response.origin = strings.clone(origin_of(request.url, request.transport))
	response.link = take_link(response.origin)
	if problem := prepare(response, request); problem != "" {
		close(response)
		return nil, Failure{.Reset, problem}
	}
	response.listener.notify = proc(listener: ^abort.Listener) {
		curl.multi_wakeup(container_of(listener, Response, "listener").link.multi)
	}
	abort.listen(request.signal, &response.listener)
	started := time.tick_now()
	for !response.has_begun && !response.has_ended {
		left := time.Duration(max(i64))
		if request.timeout > 0 {
			left = request.timeout - time.tick_since(started)
			if left <= 0 {
				detail := fmt.aprintf("no answer within %v", request.timeout)
				close(response)
				return nil, Failure{.Timed_Out, detail}
			}
		}
		if err = advance(response, left); err != nil {
			close(response)
			return nil, err
		}
	}
	if err = ended_with(response); err != nil && !response.has_begun {
		close(response)
		return nil, err
	}
	return response, nil
}

// The next bytes of the body, which stay until the next read; none at its end.
read :: proc(response: ^Response) -> (bytes: []byte, err: Error) {
	if response.is_given {
		clear(&response.arrived)
		response.is_given = false
	}
	for {
		if abort.is_raised(response.signal) {
			return nil, Aborted{}
		}
		if len(response.arrived) > 0 {
			response.is_given = true
			return response.arrived[:], nil
		}
		if response.has_ended {
			return nil, ended_with(response)
		}
		advance(response, max(time.Duration)) or_return
	}
}

/*
As `read`, for a body that is text: a character is given whole, and what is none as
U+FFFD. The text is in `context.temp_allocator`.
*/
read_text :: proc(response: ^Response) -> (said: string, err: Error) {
	for {
		bytes := read(response) or_return
		held := string(response.cut[:response.cut_length])
		joined := strings.concatenate({held, string(bytes)}, context.temp_allocator)
		cut := 0 if len(bytes) == 0 else cut_character(joined)
		response.cut_length = copy(response.cut[:], joined[len(joined) - cut:])
		whole := joined[:len(joined) - cut]
		if whole != "" || len(bytes) == 0 {
			return strings.to_valid_utf8(whole, "\ufffd", context.temp_allocator), nil
		}
	}
}

// All of the body that is left.
read_all_text :: proc(response: ^Response) -> (body: string, err: Error) {
	b := strings.builder_make()
	defer if err != nil {
		strings.builder_destroy(&b)
	}
	for {
		said := read_text(response) or_return
		if said == "" {
			return strings.to_string(b), nil
		}
		strings.write_string(&b, said)
	}
}

// Ends the request, wherever it is.
close :: proc(response: ^Response) {
	context.allocator = response.ctx.allocator
	if response.listener.notify != nil {
		abort.unlisten(response.signal, &response.listener)
	}
	// A connection still in use is closed by this.
	curl.multi_remove_handle(response.link.multi, response.link.easy)
	curl.easy_reset(response.link.easy)
	keep_link(response.origin, response.link)
	curl.slist_free_all(response.fields)
	clear_head(response)
	delete(response.head)
	delete(response.arrived)
	delete(response.origin)
	free(response)
}

// Moves the transfer on, waiting up to `limit` for something to happen.
@(private = "file")
advance :: proc(response: ^Response, limit: time.Duration) -> Error {
	if abort.is_raised(response.signal) {
		return Aborted{}
	}
	multi := response.link.multi
	response.ctx = context
	had_begun, before := response.has_begun, len(response.arrived)
	running: c.int
	if code := curl.multi_perform(multi, &running); code != .OK {
		return Failure{.Reset, strings.clone_from_cstring(curl.multi_strerror(code))}
	}
	for {
		queued: c.int
		message := curl.multi_info_read(multi, &queued)
		if message == nil {
			break
		}
		if message.msg == .DONE {
			response.result = message.data.result
			response.has_ended = true
		}
	}
	if response.has_ended || response.has_begun != had_begun || len(response.arrived) > before {
		return nil
	}
	// curl itself wakes when a time of its own is up.
	wait := clamp(time.duration_milliseconds(limit), 1, 60_000)
	if code := curl.multi_poll(multi, nil, 0, c.int(wait), nil); code != .OK {
		return Failure{.Reset, strings.clone_from_cstring(curl.multi_strerror(code))}
	}
	return nil
}

@(private = "file")
ended_with :: proc(response: ^Response) -> Error {
	if !response.has_ended || response.result == .E_OK {
		return nil
	}
	cause := Cause.Reset
	#partial switch response.result {
	case .E_COULDNT_RESOLVE_PROXY,
	     .E_COULDNT_RESOLVE_HOST,
	     .E_COULDNT_CONNECT,
	     .E_PROXY,
	     .E_SSL_CONNECT_ERROR,
	     .E_SSL_CACERT_BADFILE,
	     .E_PEER_FAILED_VERIFICATION:
		cause = .Refused
	case .E_OPERATION_TIMEDOUT:
		cause = .Timed_Out
	case .E_HTTP2, .E_HTTP2_STREAM:
		cause = .Http2
	}
	detail := string(cstring(raw_data(response.problem[:])))
	if detail == "" {
		detail = string(curl.easy_strerror(response.result))
	}
	return Failure{cause, strings.clone(detail)}
}

// Tells curl what to ask. `problem` is why it cannot be asked.
@(private = "file")
prepare :: proc(response: ^Response, request: Request) -> (problem: string) {
	easy := response.link.easy
	set :: curl.easy_setopt
	// curl keeps copies of all texts but the body.
	c_text :: proc(said: string) -> cstring {
		return strings.clone_to_cstring(said, context.temp_allocator)
	}
	is_typed := false
	for header in request.headers {
		if strings.index_any(header.name, "\r\n\x00:") >= 0 || strings.index_any(header.value, "\r\n\x00") >= 0 {
			// Its value may be a secret.
			return fmt.aprintf("the header %q cannot be sent", header.name)
		}
		is_typed ||= strings.equal_fold(header.name, "content-type")
		// curl leaves out a header with nothing after its colon.
		format := "%s: %s" if header.value != "" else "%s;%s"
		response.fields = curl.slist_append(response.fields, c_text(fmt.tprintf(format, header.name, header.value)))
	}
	method := request.method if request.method != "" else "GET"
	has_body := request.body != "" || method == "POST"
	if has_body {
		if !is_typed {
			response.fields = curl.slist_append(response.fields, "content-type: application/json")
		}
		// Without this, curl asks first whether a long one is welcome.
		response.fields = curl.slist_append(response.fields, "Expect:")
		set(easy, .POSTFIELDSIZE_LARGE, curl.off_t(len(request.body)))
		set(easy, .POSTFIELDS, raw_data(request.body) if request.body != "" else raw_data(string(" ")))
	}
	if method != "GET" && method != "POST" || method == "GET" && has_body {
		set(easy, .CUSTOMREQUEST, c_text(method))
	}
	set(easy, .PROTOCOLS_STR, cstring("http,https"))
	set(easy, .REDIR_PROTOCOLS_STR, cstring("http,https"))
	set(easy, .URL, c_text(request.url))
	set(easy, .HTTPHEADER, response.fields)
	set(easy, .FOLLOWLOCATION, c.long(1))
	set(easy, .MAXREDIRS, c.long(10))
	set(easy, .ACCEPT_ENCODING, cstring("gzip"))
	version: c.long = curl.HTTP_VERSION_2TLS if request.transport == .Http2 else curl.HTTP_VERSION_1_1
	set(easy, .HTTP_VERSION, version)
	set(easy, .TCP_KEEPALIVE, c.long(1))
	set(easy, .TCP_KEEPIDLE, c.long(KEEP_ALIVE))
	set(easy, .TCP_KEEPINTVL, c.long(KEEP_ALIVE))
	set(easy, .MAXAGE_CONN, c.long(time.duration_seconds(IDLE_LIMIT)))
	set(easy, .NOSIGNAL, c.long(1))
	set(easy, .QUICK_EXIT, c.long(1))
	set(easy, .SUPPRESS_CONNECT_HEADERS, c.long(1))
	set(easy, .ERRORBUFFER, raw_data(response.problem[:]))
	set(easy, .HEADERFUNCTION, take_header)
	set(easy, .HEADERDATA, response)
	set(easy, .WRITEFUNCTION, take_body)
	set(easy, .WRITEDATA, response)
	set_environment(easy, request.url)
	if code := curl.multi_add_handle(response.link.multi, easy); code != .OK {
		return strings.clone_from_cstring(curl.multi_strerror(code))
	}
	return ""
}

@(private = "file")
take_body :: proc "c" (buffer: [^]byte, size, count: c.size_t, data: rawptr) -> c.size_t {
	response := (^Response)(data)
	context = response.ctx
	append(&response.arrived, ..buffer[:size * count])
	return size * count
}

// Called for each line of a head, and for what follows a body in parts.
@(private = "file")
take_header :: proc "c" (buffer: [^]byte, size, count: c.size_t, data: rawptr) -> c.size_t {
	response := (^Response)(data)
	context = response.ctx
	if response.has_begun {
		return size * count
	}
	line := strings.trim_right(string(buffer[:size * count]), "\r\n")
	name, colon, value := strings.partition(line, ":")
	switch {
	case strings.has_prefix(line, "HTTP/"):
		clear_head(response)
		_, _, code := strings.partition(line, " ")
		status, _ := text.whole_number(code[:min(3, len(code))])
		response.status = u16(status)
	case line == "":
		is_redirect := false
		if 300 <= response.status && response.status <= 399 {
			for header in response.head {
				is_redirect ||= header.name == "location"
			}
		}
		response.has_begun = response.status >= 200 && !is_redirect
		response.headers = wire.Texts(response.head[:])
	case colon != "":
		header := wire.Text{strings.to_lower(name), strings.clone(strings.trim(value, " \t"))}
		for &earlier in response.head {
			if earlier.name == header.name {
				delete(earlier.name)
				delete(earlier.value)
				earlier = header
				return size * count
			}
		}
		append(&response.head, header)
	}
	return size * count
}

@(private = "file")
clear_head :: proc(response: ^Response) {
	for header in response.head {
		delete(header.name)
		delete(header.value)
	}
	clear(&response.head)
	response.headers = nil
}

// How many bytes at the end begin a character that is not whole.
@(private = "file")
cut_character :: proc(said: string) -> int {
	for back in 1 ..= min(3, len(said)) {
		b := said[len(said) - back]
		if b & 0xc0 == 0x80 {
			continue
		}
		size := 1
		switch b {
		case 0xc2 ..= 0xdf:
			size = 2
		case 0xe0 ..= 0xef:
			size = 3
		case 0xf0 ..= 0xf4:
			size = 4
		}
		return back if size > back else 0
	}
	return 0
}

// A connection as curl has it: a request, and the connections kept for those after it.
@(private)
Link :: struct {
	easy:  ^curl.CURL,
	multi: ^curl.CURLM,
}

@(private = "file")
Idle_Link :: struct {
	link:   Link,
	origin: string,
	since:  time.Tick,
}

// How long a connection is kept that nobody uses, and how many.
@(private = "file")
IDLE_LIMIT :: 90 * time.Second
@(private = "file")
IDLE_COUNT :: 16

@(private = "file")
idle: struct {
	mutex: sync.Mutex,
	// The one kept last is last.
	links: [dynamic; IDLE_COUNT]Idle_Link,
}

// The scheme, the server and the transport: what one connection is good for. curl itself
// looks whether it is also right in all else, such as the proxy and who is trusted.
@(private = "file")
origin_of :: proc(url: string, transport: Transport) -> string {
	end := strings.index(url, "://")
	end = end + 3 if end >= 0 else 0
	if path := strings.index_any(url[end:], "/?#"); path >= 0 {
		end += path
	} else {
		end = len(url)
	}
	return fmt.tprintf("%v %s", transport, url[:end])
}

@(private = "file")
take_link :: proc(origin: string) -> (link: Link) {
	drop_old_links()
	{
		sync.guard(&idle.mutex)
		#reverse for kept, i in idle.links {
			if kept.origin == origin {
				link = kept.link
				delete(kept.origin, runtime.default_allocator())
				ordered_remove(&idle.links, i)
				break
			}
		}
	}
	if link.easy == nil {
		link = {curl.easy_init(), curl.multi_init()}
		assert(link.easy != nil && link.multi != nil, "curl has no memory")
	}
	return link
}

@(private = "file")
keep_link :: proc(origin: string, link: Link) {
	drop_old_links(leaving = IDLE_COUNT - 1)
	sync.guard(&idle.mutex)
	kept := Idle_Link{link, strings.clone(origin, runtime.default_allocator()), time.tick_now()}
	if append(&idle.links, kept) == 0 {
		// Others were kept in between.
		drop_link(kept)
	}
}

// Closes the connections kept for too long, and the oldest beyond `leaving`.
@(private = "file")
drop_old_links :: proc(leaving := IDLE_COUNT) {
	for {
		oldest: Idle_Link
		{
			sync.guard(&idle.mutex)
			if len(idle.links) == 0 ||
			   len(idle.links) <= leaving && time.tick_since(idle.links[0].since) < IDLE_LIMIT {
				return
			}
			oldest = idle.links[0]
			ordered_remove(&idle.links, 0)
		}
		drop_link(oldest)
	}
}

@(private = "file")
drop_link :: proc(kept: Idle_Link) {
	curl.easy_cleanup(kept.link.easy)
	curl.multi_cleanup(kept.link.multi)
	delete(kept.origin, runtime.default_allocator())
}
