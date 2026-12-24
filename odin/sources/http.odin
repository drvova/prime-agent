#+private
package sources

import "core:fmt"
import "core:strings"
import "core:time"

/*
What a webhook reads and writes of HTTP/1.1, and of 1.0. Requests are read as
they arrive: `take_head` and `read_body` each go on from where they stopped, so
a sender that dribbles a request costs no more than one that does not.
*/

MAX_HEADERS :: 100
MAX_HEAD_BYTES :: 64 * 1024

// The answers a webhook gives, by their codes.
Status :: enum {
	None                            = 0,
	Continue                        = 100,
	Accepted                        = 202,
	Bad_Request                     = 400,
	Unauthorized                    = 401,
	Not_Found                       = 404,
	Method_Not_Allowed              = 405,
	Request_Timeout                 = 408,
	Payload_Too_Large               = 413,
	Request_Header_Fields_Too_Large = 431,
	Service_Unavailable             = 503,
}

Header :: struct {
	name, value: string,
}

// Its text is the head's it was read from.
Request :: struct {
	method:     string,
	// Of the target, without its query.
	path:       string,
	headers:    [MAX_HEADERS]Header,
	count:      int,
	// `Content-Length`, which a chunked body's framing overrules.
	length:     Maybe(u64),
	chunked:    bool,
	keep_alive: bool,
	// The sender waits for `100 Continue` before it sends the body.
	expects:    bool,
	version_1_0: bool,
}

// Finds the end of a request's head.
Head_Reader :: struct {
	// Up to where the input is read, where its last line begins, and where the
	// head does, after any empty lines.
	at, line, start: int,
}

// The head at the start of `input` once all of it is there, up to `reader.at`.
take_head :: proc(reader: ^Head_Reader, input: []byte) -> (head: string, refused: Status) {
	for reader.at < len(input) {
		c := input[reader.at]
		reader.at += 1
		switch {
		case c == '\n':
			line := input[reader.line:reader.at - 1]
			if len(line) == 0 || string(line) == "\r" {
				if reader.line > reader.start {
					return string(input[reader.start:reader.line]), .None
				}
				reader.start = reader.at
			}
			reader.line = reader.at
		case (c < ' ' && c != '\t' && c != '\r') || c == 0x7f:
			return "", .Bad_Request
		}
		if reader.at > MAX_HEAD_BYTES {
			return "", .Request_Header_Fields_Too_Large
		}
	}
	return "", .None
}

parse_head :: proc(head: string, request: ^Request) -> (refused: Status) {
	rest := head
	line, _ := strings.split_lines_iterator(&rest)
	parts := strings.split(line, " ", context.temp_allocator)
	if len(parts) != 3 || !is_token(parts[0]) || parts[1] == "" || strings.contains(line, "\r") {
		return .Bad_Request
	}
	request.count = 0
	request.length = nil
	request.method = parts[0]
	request.path = path_of(parts[1])
	switch parts[2] {
	case "HTTP/1.1":
		request.version_1_0 = false
	case "HTTP/1.0":
		request.version_1_0 = true
	case:
		return .Bad_Request
	}
	coding: Maybe(string)
	closes, keeps, expects: bool
	for text in strings.split_lines_iterator(&rest) {
		name, colon, value := strings.partition(text, ":")
		if colon == "" || !is_token(name) || strings.contains(value, "\r") {
			return .Bad_Request
		}
		if request.count == MAX_HEADERS {
			return .Request_Header_Fields_Too_Large
		}
		value = strings.trim(value, " \t")
		request.headers[request.count] = {name, value}
		request.count += 1
		switch {
		case strings.equal_fold(name, "content-length"):
			length, ok := digits(value)
			if !ok || (request.length != nil && request.length != length) {
				return .Bad_Request
			}
			request.length = length
		case strings.equal_fold(name, "transfer-encoding"):
			coding = strings.trim(value[strings.last_index_byte(value, ',') + 1:], " \t")
		case strings.equal_fold(name, "connection"):
			for option in strings.split_iterator(&value, ",") {
				closes ||= strings.equal_fold(strings.trim(option, " \t"), "close")
				keeps ||= strings.equal_fold(strings.trim(option, " \t"), "keep-alive")
			}
		case strings.equal_fold(name, "expect"):
			expects = strings.equal_fold(value, "100-continue")
		}
	}
	last_coding: string
	last_coding, request.chunked = coding.?
	if request.chunked && (request.version_1_0 || !strings.equal_fold(last_coding, "chunked")) {
		return .Bad_Request
	}
	request.expects = expects && !request.version_1_0
	request.keep_alive = !closes && (keeps || !request.version_1_0)
	if request.chunked && request.length != nil {
		// Something before this may have read another body than we do.
		request.keep_alive = false
	}
	return .None
}

// The first value of a header, its name in lower case.
header :: proc(request: ^Request, name: string) -> (value: string, found: bool) {
	for entry in request.headers[:request.count] {
		if strings.equal_fold(entry.name, name) {
			return entry.value, true
		}
	}
	return "", false
}

@(private = "file")
is_token :: proc(text: string) -> bool {
	for c in transmute([]byte)text {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		case:
			return false
		}
	}
	return text != ""
}

@(private = "file")
path_of :: proc(target: string) -> string {
	path := target
	if end := strings.index_any(path, "?#"); end >= 0 {
		path = path[:end]
	}
	if strings.has_prefix(path, "/") {
		return path
	}
	if _, scheme, rest := strings.partition(path, "://"); scheme != "" {
		slash := strings.index_byte(rest, '/')
		return slash < 0 ? "/" : rest[slash:]
	}
	return path
}

// Reads a request's body out of its framing.
Body_Reader :: struct {
	chunked: bool,
	next:    Body_Part,
	// Of the body, or of the chunk.
	left:    u64,
	sized:   bool,
}

Body_Part :: enum {
	Size,
	// Spaces after a chunk's size, and what may follow a `;`.
	Size_End,
	Extension,
	Size_Newline,
	Data,
	Data_Return,
	Data_Newline,
	Trailer_Start,
	Trailer,
	Last_Newline,
	Done,
}

Body_Progress :: enum {
	Unfinished,
	Finished,
	Malformed,
	Too_Large,
}

body_reader :: proc(request: ^Request) -> Body_Reader {
	if request.chunked {
		return {chunked = true}
	}
	length := request.length.? or_else 0
	return {left = length, next = length == 0 ? .Done : .Data}
}

// Adds what `input` holds of the body to `body`, nil when it is not kept, and
// stops before it is longer than `limit`. `used` is how much of the input was
// read, and what follows a finished body is the next request's.
read_body :: proc(
	reader: ^Body_Reader,
	input: []byte,
	body: ^[dynamic]byte,
	limit: u64,
) -> (
	used: int,
	progress: Body_Progress,
) {
	for reader.next != .Done {
		if used == len(input) {
			return used, .Unfinished
		}
		if reader.next == .Data {
			count := int(min(reader.left, u64(len(input) - used)))
			if body != nil {
				if u64(count) > limit - u64(len(body)) {
					return used, .Too_Large
				}
				append(body, ..input[used:][:count])
			}
			used += count
			reader.left -= u64(count)
			if reader.left == 0 {
				reader.next = reader.chunked ? .Data_Return : .Done
			}
			continue
		}
		c := input[used]
		used += 1
		expected: byte
		following: Body_Part
		switch reader.next {
		case .Size:
			digit: u64
			switch c {
			case '0' ..= '9':
				digit = u64(c - '0')
			case 'a' ..= 'f':
				digit = u64(c - 'a') + 10
			case 'A' ..= 'F':
				digit = u64(c - 'A') + 10
			case:
				if !reader.sized {
					return used, .Malformed
				}
				reader.next = .Size_End
				used -= 1
				continue
			}
			if reader.left > max(u64) >> 4 {
				return used, .Malformed
			}
			reader.left = reader.left << 4 | digit
			reader.sized = true
			continue
		case .Size_End:
			switch c {
			case ' ', '\t':
			case ';':
				reader.next = .Extension
			case '\r':
				reader.next = .Size_Newline
			case:
				return used, .Malformed
			}
			continue
		case .Extension:
			if c == '\n' {
				return used, .Malformed
			}
			if c == '\r' {
				reader.next = .Size_Newline
			}
			continue
		case .Size_Newline:
			reader.sized = false
			expected, following = '\n', reader.left == 0 ? .Trailer_Start : .Data
		case .Data_Return:
			expected, following = '\r', .Data_Newline
		case .Data_Newline:
			expected, following = '\n', .Size
		case .Trailer_Start:
			reader.next = c == '\r' ? .Last_Newline : .Trailer
			continue
		case .Trailer:
			if c == '\n' {
				reader.next = .Trailer_Start
			}
			continue
		case .Last_Newline:
			expected, following = '\n', .Done
		case .Data, .Done:
		}
		if c != expected {
			return used, .Malformed
		}
		reader.next = following
	}
	return used, .Finished
}

// An answer without a body, in `context.temp_allocator`.
answer_text :: proc(status: Status, closes, version_1_0: bool) -> string {
	reason, _ := strings.replace_all(fmt.tprint(status), "_", " ", context.temp_allocator)
	if status == .Continue {
		return fmt.tprintf("HTTP/1.1 %d %s\r\n\r\n", int(status), reason)
	}
	connection := ""
	if closes {
		connection = "connection: close\r\n"
	} else if version_1_0 {
		connection = "connection: keep-alive\r\n"
	}
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock_from_time(now)
	return fmt.tprintf(
		"HTTP/1.1 %d %s\r\n%scontent-length: 0\r\ndate: %s, %2d %s %d %2d:%2d:%2d GMT\r\n\r\n",
		int(status),
		reason,
		connection,
		fmt.tprint(time.weekday(now))[:3],
		day,
		fmt.tprint(month)[:3],
		year,
		hour,
		minute,
		second,
	)
}
