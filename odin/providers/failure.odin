/*
What every provider's calls have in common, as far as it needs no network: how a
failure is told and how long it asks to wait, what a request may carry and costs, how
the conversation is replayed to another model, and when a reply only repeats itself.

What a procedure here returns is in `context.allocator` and may point into what it was
given, unless it says otherwise.
*/
package providers

import "core:fmt"
import "core:strings"

import "pa:ai"
import "pa:json"
import "pa:scope"
import "pa:text"
import "pa:wire"

Failure_Kind :: enum {
	Unknown,
	Refusal,
	Safety,
	// The account is empty, which no retry changes.
	Payment_Required,
	Overloaded,
	Rate_Limit,
	Server_Error,
	Auth,
	Permission,
	Invalid_Request,
	Malformed_Response,
	// The stream ended without saying that the reply had.
	Stream_Drop,
	// The reply was cut because it repeated itself (`Loop_Guard`).
	Repetition_Loop,
}

@(private = "file", rodata)
KIND_TEXTS := [Failure_Kind]string {
	.Unknown            = "Provider stream failed",
	.Refusal            = "Model refused to respond",
	.Safety             = "Response blocked by provider safety filters",
	.Payment_Required   = "Provider requires payment",
	.Overloaded         = "Provider overloaded",
	.Rate_Limit         = "Provider rate limit exceeded",
	.Server_Error       = "Provider server error",
	.Auth               = "Provider authentication failed",
	.Permission         = "Provider denied access to the requested resource",
	.Invalid_Request    = "Provider rejected the request",
	.Malformed_Response = "Provider returned a malformed response",
	.Stream_Drop        = "Provider dropped the response stream",
	.Repetition_Loop    = "Model output started repeating itself",
}

Failure_Info :: struct {
	kind:                Failure_Kind,
	// The provider's own name for it: an error's type or a stop reason.
	provider_error_type: Maybe(string),
	status:              Maybe(u16),
	request_id:          Maybe(string),
	// How long the provider asked to be left alone.
	retry_after_ms:      Maybe(u64),
	// What it sent, as `shortened_payload` leaves it.
	raw:                 Maybe(string),
}

Provider_Error :: union {
	Settled_Failure,
	Http_Failure,
	Connection_Failure,
	Http2_Failure,
	Socket_Failure,
	Text_Failure,
	Abort,
}

// One already told as it stays.
Settled_Failure :: struct {
	message: string,
	info:    Failure_Info,
}

// An answer with an error status, or an error the provider sent as one.
Http_Failure :: struct {
	message:             string,
	status:              Maybe(u16),
	body:                string,
	headers:             wire.Texts,
	request_id:          Maybe(string),
	// The class the provider's own client library has for it.
	name:                Maybe(string),
	// Goes before what the headers say.
	retry_after_ms:      Maybe(u64),
	provider_error_type: Maybe(string),
}

// No answer: the connection failed.
Connection_Failure :: struct {
	profile: Connection_Profile,
	cause:   Connection_Cause,
	// What the system said of it.
	detail:  string,
	// `host:port`.
	address: string,
}

// Whose words a connection's failure is told in. Retries match them, so they stay as
// they are.
Connection_Profile :: enum {
	Sdk,
	Raw_Fetch,
	Mistral_Sdk,
	Aws_Http1,
	Aws_Http2,
}

Connection_Cause :: enum {
	Refused,
	Timed_Out,
	Reset,
}

@(private = "file")
Connection_Words :: struct {
	// `{}` is the address of a connection that was refused, else the detail.
	text: string,
	name: string,
	code: string,
}

@(private = "file")
UNREACHABLE :: "Unable to connect. Is the computer able to access the url?"

@(private = "file", rodata)
CONNECTION_WORDS := [Connection_Profile][Connection_Cause]Connection_Words {
	.Sdk = {
		.Refused = {"Connection error.", "Error", ""},
		.Timed_Out = {"Request timed out.", "Error", ""},
		.Reset = {"Connection error.", "Error", ""},
	},
	.Raw_Fetch = {
		.Refused = {UNREACHABLE, "TypeError", "ConnectionRefused"},
		.Timed_Out = {"Request timed out: {}", "TypeError", "ConnectionRefused"},
		.Reset = {UNREACHABLE, "TypeError", "ConnectionRefused"},
	},
	.Mistral_Sdk = {
		.Refused = {
			"Unexpected HTTP client error: TypeError: " + UNREACHABLE,
			"UnexpectedClientError",
			"UnexpectedClientError",
		},
		.Timed_Out = {"Request timed out: {}", "UnexpectedClientError", "UnexpectedClientError"},
		.Reset = {
			"Unexpected HTTP client error: TypeError: " + UNREACHABLE,
			"UnexpectedClientError",
			"UnexpectedClientError",
		},
	},
	.Aws_Http1 = {
		.Refused = {"connect ECONNREFUSED {}", "Error", "ECONNREFUSED"},
		.Timed_Out = {"Request timed out.", "Error", ""},
		.Reset = {"read ECONNRESET", "TimeoutError", "ECONNRESET"},
	},
	.Aws_Http2 = {
		.Refused = {
			"The pending stream has been canceled (caused by: connect ECONNREFUSED {})",
			"Error",
			"ERR_HTTP2_STREAM_CANCEL",
		},
		.Timed_Out = {"Request timed out.", "Error", ""},
		.Reset = {"Protocol error", "Error", "ERR_HTTP2_ERROR"},
	},
}

// Bedrock's: an HTTP/2 stream that failed before its answer or within it.
Http2_Failure :: struct {
	cause:   Http2_Cause,
	// The name or number of the code the server sent, for the causes that have one.
	code:    string,
	in_body: bool,
}

Http2_Cause :: enum {
	Stream_Reset,
	Session_Closed,
	Canceled,
	Protocol,
}

@(private = "file", rodata)
HTTP2_WORDS := [Http2_Cause]Connection_Words {
	.Stream_Reset   = {"Stream closed with error code {}", "Error", "ERR_HTTP2_STREAM_ERROR"},
	.Session_Closed = {"Session closed with error code {}", "Error", "ERR_HTTP2_SESSION_ERROR"},
	.Canceled       = {"The pending stream has been canceled", "Error", "ERR_HTTP2_STREAM_CANCEL"},
	.Protocol       = {"Protocol error", "Error", "ERR_HTTP2_ERROR"},
}

@(private = "file")
IN_BODY_HINT :: "\n  Deserialization error: to see the raw response, inspect the hidden field {error}.$response on this object."

// A WebSocket that failed, with the code when it was closed with one.
Socket_Failure :: struct {
	message:    string,
	close_code: Maybe(u16),
}

// All that is known is what it says.
Text_Failure :: distinct string

Abort :: struct {}

@(init, private = "file")
declare_failure_rules :: proc "contextless" () {
	wire.declare(Failure_Kind, {spelling = .Snake})
}

@(private = "file")
Class :: struct {
	kind:     Failure_Kind,
	phrases:  []string,
	statuses: []u16,
}

// The first that fits is taken.
@(private = "file", rodata)
CLASSES := [?]Class {
	{
		.Safety,
		{
			"sensitive",
			"safety",
			"prohibited_content",
			"blocklist",
			"spii",
			"recitation",
			"content?filter",
			"guardrail",
			"flagged",
		},
		{},
	},
	{.Overloaded, {"overloaded"}, {529}},
	// `usage_not_included` is Codex's, for what a plan does not have.
	{.Rate_Limit, {"rate_limit", "usage_limit", "usage_not_included", "throttl"}, {429}},
	{.Auth, {"authentication", "unauthorized"}, {401}},
	{.Permission, {"permission", "forbidden", "access?denied"}, {403}},
	{.Invalid_Request, {"invalid_request", "not_found_error"}, {400, 404}},
	{.Malformed_Response, {"malformed"}, {}},
	{.Server_Error, {"api_error", "server_error", "unavailable"}, {}},
}

// What kind of failure an error of the provider's type and an HTTP status are.
classify_failure :: proc(provider_error_type: string, status: Maybe(u16) = nil) -> Failure_Kind {
	status := status.? or_else 0
	// Whatever the body calls it.
	if status == 402 {
		return .Payment_Required
	}
	type := strings.to_lower(provider_error_type, context.temp_allocator)
	if type == "refusal" {
		return .Refusal
	}
	for class in CLASSES {
		if says_any(type, class.phrases) {
			return class.kind
		}
		for of_class in class.statuses {
			if status == of_class {
				return class.kind
			}
		}
	}
	return .Server_Error if status >= 500 else .Unknown
}

// `Provider overloaded (overloaded_error, 529): slow down [request_id: req_abc]`.
failure_message :: proc(info: Failure_Info, detail: Maybe(string) = nil) -> string {
	b := strings.builder_make()
	strings.write_string(&b, KIND_TEXTS[info.kind])
	type, has_type := info.provider_error_type.?
	status, has_status := info.status.?
	switch {
	case has_type && has_status:
		fmt.sbprintf(&b, " (%s, %d)", type, status)
	case has_type:
		fmt.sbprintf(&b, " (%s)", type)
	case has_status:
		fmt.sbprintf(&b, " (%d)", status)
	}
	if said, has_detail := detail.?; has_detail {
		fmt.sbprintf(&b, ": %s", said)
	}
	if id, has_id := info.request_id.?; has_id {
		fmt.sbprintf(&b, " [request_id: %s]", id)
	}
	return strings.to_string(b)
}

settled_failure :: proc(info: Failure_Info, detail: Maybe(string) = nil) -> Settled_Failure {
	return {failure_message(info, detail), info}
}

// Of a reply that ended for a reason that counts as an error.
stop_reason_failure :: proc(stop_reason, request_id: Maybe(string)) -> Settled_Failure {
	info := Failure_Info {
		provider_error_type = stop_reason,
		request_id          = request_id,
	}
	reason, has_reason := stop_reason.?
	if !has_reason {
		return settled_failure(info, "stream ended with an error and no stop reason")
	}
	info.kind = classify_failure(reason)
	return settled_failure(info)
}

Open_Block :: enum {
	None,
	Thinking,
	Text,
	Tool_Call,
}

@(private = "file", rodata)
DROPPED_TEXTS := [Open_Block]string {
	.None      = "the stream ended before any response content or stop signal",
	.Thinking  = "the stream ended inside a thinking block before the stop signal",
	.Text      = "the stream ended inside a text block before the stop signal",
	.Tool_Call = "the stream ended inside a tool-call block before the stop signal",
}

// Of a stream that ended without its last event, which would else pass for a whole
// reply.
dropped_stream :: proc(open: Open_Block) -> Settled_Failure {
	return settled_failure({kind = .Stream_Drop, provider_error_type = "stream_drop"}, DROPPED_TEXTS[open])
}

// Of an answer with an error status, told by what its body says when that tells its kind.
status_failure :: proc(status: u16, body: string, headers: wire.Texts) -> Http_Failure {
	message := fmt.aprintf("%d %s", status, body) if text.trim(body) != "" else fmt.aprint(status)
	failure := Http_Failure {
		message = message,
		status  = status,
		body    = body,
		headers = headers,
	}
	failure.message = failure_text(failure)
	return failure
}

// The start of what a provider sent, as much as is worth keeping.
shortened_payload :: proc(raw: string) -> string {
	LONGEST :: 2000
	if len(raw) <= LONGEST {
		return raw
	}
	end := LONGEST
	for raw[end] & 0xc0 == 0x80 {
		end -= 1
	}
	return strings.concatenate({raw[:end], "…"})
}

@(private = "file")
info_of_http :: proc(failure: Http_Failure) -> (info: Failure_Info, detail: Maybe(string)) {
	info = {
		provider_error_type = failure.provider_error_type,
		status              = failure.status,
		request_id          = failure.request_id,
		retry_after_ms      = failure.retry_after_ms,
	}
	if info.provider_error_type == nil {
		info.provider_error_type = failure.name
	}
	if body, err := json.parse(failure.body); err == nil {
		if error, is_object := json.get(body, "error").(json.Object); is_object {
			body = error
		}
		type, has_type := json.get(body, "type")
		if !has_type {
			type = json.get(body, "code")
		}
		if name, is_text := type.(string); is_text {
			info.provider_error_type = name
		}
		if message, is_text := json.get(body, "message").(string); is_text {
			detail = message
		}
	}
	if info.request_id == nil {
		if id, has_id := header(failure.headers, "request-id"); has_id {
			info.request_id = id
		} else if id, has_id = header(failure.headers, "x-request-id"); has_id {
			info.request_id = id
		}
	}
	if info.retry_after_ms == nil {
		info.retry_after_ms = retry_after(failure.headers)
	}
	if info.retry_after_ms == nil && failure.status == 429 {
		info.retry_after_ms = limit_reset(failure.headers)
	}
	info.kind = classify_failure(info.provider_error_type.? or_else failure.message, failure.status)
	// Its words alone are too little to blame the key.
	if info.provider_error_type == nil && (info.kind == .Auth || info.kind == .Permission) {
		info.kind = classify_failure("", failure.status)
	}
	return info, detail
}

failure_info :: proc(error: Provider_Error) -> (info: Failure_Info) {
	switch e in error {
	case Settled_Failure:
		return e.info
	case Http_Failure:
		info, _ = info_of_http(e)
	case Connection_Failure:
		if code := CONNECTION_WORDS[e.profile][e.cause].code; code != "" {
			info.provider_error_type = code
		}
	case Http2_Failure:
		info.provider_error_type = HTTP2_WORDS[e.cause].code
	case Socket_Failure:
		if e.close_code != nil {
			info.provider_error_type = CLOSED_SOCKET
		}
	case Text_Failure:
		info.kind = classify_failure(string(e))
	case Abort:
	}
	return info
}

@(private = "file")
CLOSED_SOCKET :: "WebSocketCloseError"

// What the user is told. An error of no known kind is told in its own words, which
// retries match.
failure_text :: proc(error: Provider_Error) -> string {
	if http, is_http := error.(Http_Failure); is_http {
		if info, detail := info_of_http(http); info.kind != .Unknown {
			return failure_message(info, detail)
		}
	}
	return error_text(error)
}

// The error in its own words.
error_text :: proc(error: Provider_Error) -> string {
	switch e in error {
	case Settled_Failure:
		return e.message
	case Http_Failure:
		return e.message
	case Connection_Failure:
		return filled(CONNECTION_WORDS[e.profile][e.cause].text, e.address if e.cause == .Refused else e.detail)
	case Http2_Failure:
		said := filled(HTTP2_WORDS[e.cause].text, e.code)
		return strings.concatenate({said, IN_BODY_HINT}) if e.in_body else said
	case Socket_Failure:
		return e.message
	case Text_Failure:
		return string(e)
	case Abort:
		return "Request was aborted"
	}
	return ""

	filled :: proc(words, with: string) -> string {
		said, _ := strings.replace(words, "{}", with, 1)
		return said
	}
}

@(private)
diagnostic_error :: proc(error: Provider_Error) -> ai.Diagnostic_Error {
	diagnostic := ai.Diagnostic_Error {
		name    = "Error",
		message = error_text(error),
	}
	switch e in error {
	case Settled_Failure:
		diagnostic.name = "StreamFailureError"
	case Http_Failure:
		diagnostic.name = e.name.? or_else "Error"
	case Connection_Failure:
		diagnostic.name = CONNECTION_WORDS[e.profile][e.cause].name
	case Http2_Failure:
	case Socket_Failure:
		if code, was_closed := e.close_code.?; was_closed {
			diagnostic.name = CLOSED_SOCKET
			diagnostic.code = wire.Js_Number(code)
		}
	case Text_Failure:
		diagnostic.name = nil
	case Abort:
		diagnostic.name = "AbortError"
	}
	return diagnostic
}

@(private)
FAILURE_DIAGNOSTIC :: "provider_stream_failure"

// Keeps the failure with the reply it ended, and logs it. The reply has what the user
// is told. An aborted one did not fail.
record_failure :: proc(reply: ^ai.Assistant_Message, error: Provider_Error) {
	if reply.stop_reason != .Error {
		return
	}
	info := failure_info(error)
	before := reply.diagnostics.? or_else nil
	diagnostics := make([]ai.Diagnostic, len(before) + 1)
	copy(diagnostics, before)
	diagnostics[len(before)] = {
		kind      = FAILURE_DIAGNOSTIC,
		timestamp = u64(now_ms()),
		error     = diagnostic_error(error),
		details   = wire.encode(info).(json.Object),
	}
	reply.diagnostics = diagnostics

	Line :: struct {
		ts:                  string,
		level:               string,
		component:           string,
		msg:                 string,
		provider:            string,
		model:               string,
		api:                 string,
		kind:                Failure_Kind,
		provider_error_type: Maybe(string) `wire:",nullable"`,
		status:              Maybe(u16) `wire:",nullable"`,
		request_id:          Maybe(string) `wire:",nullable"`,
		message:             Maybe(string) `wire:",nullable"`,
		// What went wrong in its own words, when the message has others.
		cause:               Maybe(string) `wire:",nullable"`,
	}
	line := Line {
		ts                  = text.time_text(now_ms()),
		level               = "error",
		component           = "ai.provider",
		msg                 = "provider stream failure",
		provider            = reply.provider,
		model               = reply.model,
		api                 = reply.api,
		kind                = info.kind,
		provider_error_type = info.provider_error_type,
		status              = info.status,
		request_id          = info.request_id,
		message             = reply.error_message,
	}
	if cause := error_text(error); cause != (reply.error_message.? or_else "") {
		line.cause = shortened_payload(cause)
	}
	scope.log_line(json.to_string(wire.encode(line)))
}
