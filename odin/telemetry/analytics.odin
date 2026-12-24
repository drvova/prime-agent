package telemetry

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:time"
import "pa:json"
import "vendor:curl"

// The one destination of product telemetry.
ANALYTICS_ENDPOINT :: "https://api.primeintellect.ai/api/v1/agent-analytics/events"

// How long one batch may take, from the connection to the reply.
ANALYTICS_TIMEOUT :: 1500 * time.Millisecond

/*
Posts batches to the analytics endpoint, without credentials. A batch is taken
by a 2xx reply, unless the reply says `{"accepted": 0}`: the backend answers so
when it could not pass the batch on. A redirect is not followed. The proxy comes
from the environment, as curl reads it.
*/
Analytics :: struct {
	handle:  ^curl.CURL,
	headers: ^curl.slist,
}

// Sends as `prime-agent/<version>`. `ca_file` names a PEM file of the
// certificate authorities to trust in place of curl's own; "" keeps those.
// False when curl does not start. `analytics_destroy` ends it, after the client.
analytics_init :: proc(
	analytics: ^Analytics,
	endpoint, version: string,
	ca_file := "",
	timeout := ANALYTICS_TIMEOUT,
) -> bool {
	@(static) started: sync.Once
	sync.once_do(&started, proc() {
		curl.global_init(curl.GLOBAL_DEFAULT)
	})
	analytics.handle = curl.easy_init()
	(analytics.handle != nil) or_return
	analytics.headers = curl.slist_append(nil, "content-type: application/json")

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text :: proc(value: string) -> cstring {
		return strings.clone_to_cstring(value, context.temp_allocator)
	}
	// curl keeps copies of these texts, but not of the headers.
	set :: curl.easy_setopt
	set(analytics.handle, .URL, text(endpoint))
	set(analytics.handle, .USERAGENT, text(fmt.tprintf("prime-agent/%s", version)))
	if ca_file != "" {
		set(analytics.handle, .CAINFO, text(ca_file))
	}
	set(analytics.handle, .HTTPHEADER, analytics.headers)
	set(analytics.handle, .TIMEOUT_MS, c.long(time.duration_milliseconds(timeout)))
	// Without this, curl times a lookup out with a signal to the whole process.
	set(analytics.handle, .NOSIGNAL, c.long(1))
	set(analytics.handle, .WRITEFUNCTION, take_reply)
	return true
}

analytics_destroy :: proc(analytics: ^Analytics) {
	curl.easy_cleanup(analytics.handle)
	curl.slist_free_all(analytics.headers)
	analytics^ = {}
}

analytics_sink :: proc(analytics: ^Analytics) -> Sink {
	return {proc(data: rawptr, install_id: string, events: []Event) -> Outcome {
			return post((^Analytics)(data), install_id, events)
		}, analytics}
}

// The body of the request for one batch.
@(private)
batch_document :: proc(install_id: string, events: []Event) -> json.Object {
	documents := make([]json.Value, len(events))
	for event, i in events {
		documents[i] = event_document(event)
	}
	members := make([]json.Member, 2)
	members[0] = {"installation_id", install_id}
	members[1] = {"events", json.Array(documents)}
	return json.Object(members)
}

@(private = "file")
Reply :: struct {
	body: [dynamic]byte,
}

@(private = "file")
take_reply :: proc "c" (
	buffer: [^]byte,
	size, count: c.size_t,
	reply: rawptr,
) -> c.size_t {
	context = runtime.default_context()
	append(&(^Reply)(reply).body, ..buffer[:size * count])
	return size * count
}

@(private = "file")
post :: proc(analytics: ^Analytics, install_id: string, events: []Event) -> Outcome {
	body := json.to_string(batch_document(install_id, events))
	reply: Reply
	reply.body.allocator = context.allocator
	curl.easy_setopt(analytics.handle, .POSTFIELDSIZE, c.long(len(body)))
	curl.easy_setopt(analytics.handle, .POSTFIELDS, raw_data(body))
	curl.easy_setopt(analytics.handle, .WRITEDATA, &reply)
	if code := curl.easy_perform(analytics.handle); code != .E_OK {
		log.debugf("telemetry: %d events not sent: %s", len(events), curl.easy_strerror(code))
		return .Dropped
	}
	status: c.long
	curl.easy_getinfo(analytics.handle, .RESPONSE_CODE, &status)
	if status < 200 || status > 299 {
		log.debugf("telemetry: %d events refused with status %d", len(events), status)
		return .Dropped
	}
	answer, _ := json.parse(string(reply.body[:]))
	if accepted, told := json.get(answer, "accepted").(i64); told && accepted == 0 {
		log.debugf("telemetry: none of %d events accepted", len(events))
		return .Dropped
	}
	return .Sent
}
