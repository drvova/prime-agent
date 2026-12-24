package providers

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:time"

import "pa:ai"
import "pa:json"
import "pa:scope"
import "pa:text"

// What the recording cannot have: a moment that is still to come.
@(test)
a_moment_to_come_is_waited_for :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	at := now_ms() / 1000 * 1000 + 3_600_000
	year, month, day := time.date(time.unix(at / 1000, 0))
	names := [?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	written := text.time_text(at)
	date := fmt.tprintf("Sun, %02d %s %d %s GMT", day, names[int(month) - 1], year, written[11:19])
	waits := [?]Maybe(u64) {
		retry_after({{"Retry-After", date}}),
		reset_wait(written),
		reset_wait(fmt.tprint(at)),
		reset_wait(fmt.tprint(at / 1000)),
		limit_reset({{"x-ratelimit-reset", "1s"}, {"x-ratelimit-reset-tokens", written}}),
	}
	for wait, i in waits {
		ms := wait.? or_else 0
		testing.expectf(t, 3_590_000 < ms && ms <= 3_600_000, "%d: %v", i, wait)
	}
}

@(test)
a_failure_is_logged_once_with_what_it_was :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	lines: [dynamic]string
	log := scope.Log {
		line = proc(data: rawptr, text: string) {
			append((^[dynamic]string)(data), strings.clone(text))
		},
		data = &lines,
	}
	session := scope.create("s", "/", {}, {}, log)
	scope.enter(session)
	failure := status_failure(529, `{"error":{"type":"overloaded_error","message":"busy"}}`, {})
	reply := ai.Assistant_Message {
		provider      = "p",
		model         = "m",
		api           = "a",
		stop_reason   = .Error,
		error_message = "told otherwise",
	}
	record_failure(&reply, failure)
	testing.expect_value(t, len(reply.diagnostics.?), 1)
	if testing.expect_value(t, len(lines), 1) {
		line, err := json.parse(lines[0])
		testing.expect_value(t, err, nil)
		testing.expect_value(
			t,
			json.to_string(json.without(line, "ts")),
			`{"level":"error","component":"ai.provider","msg":"provider stream failure","provider":"p","model":"m","api":"a","kind":"overloaded","providerErrorType":"overloaded_error","status":529,"requestId":null,"message":"told otherwise","cause":"Provider overloaded (overloaded_error, 529): busy"}`,
		)
	}
	// The user's own doing is no failure.
	reply.stop_reason = .Aborted
	record_failure(&reply, Abort{})
	testing.expect_value(t, len(lines), 1)
}

// The caller has aborted the request, and what still comes of it is not looked at.
@(test)
a_reply_is_cut_once :: proc(t: ^testing.T) {
	guard := new(Loop_Guard)
	defer free(guard)
	context.allocator = context.temp_allocator
	guard.level = .Exact
	session := scope.create("s", "/", {}, {}, scope.Log{line = proc(data: rawptr, text: string) {}})
	scope.enter(session)
	event := ai.Text_Delta{block = {delta = strings.repeat("the same again. ", 100)}}
	_, is_cut := screen(guard, event)
	testing.expect(t, is_cut)
	_, is_cut = screen(guard, event)
	testing.expect(t, !is_cut)
}

// Each search takes one pass over its window, also where every byte is like the next:
// comparing them anew for every length would take minutes.
@(test)
a_uniform_stream_is_searched_in_linear_time :: proc(t: ^testing.T) {
	guard := new(Loop_Guard)
	defer free(guard)
	started := time.now()
	for _ in 0 ..< 1 << 16 {
		feed(&guard.text, "00000000", true)
	}
	testing.expect(t, time.since(started) < 10 * time.Second)
}

// The detector's buffers have fixed sizes, whatever is streamed in whatever pieces.
@(test)
a_guard_takes_any_stream :: proc(t: ^testing.T) {
	PIECES := [?]string {
		"\n",
		"\n\n",
		" ",
		"\t",
		"é",
		"a",
		"x_1",
		"`q`",
		"`",
		"a/b/c",
		"main.rs",
		"\u20ac",
		"-",
		"*",
		"|",
		"\xff",
		"0",
		"word",
		".",
	}
	guard := new(Loop_Guard)
	defer free(guard)
	defer free_all(context.temp_allocator)
	for _ in 0 ..< 300 {
		guard^ = {
			level = .Semantic,
		}
		b := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< rand.int_max(6000) {
			strings.write_string(&b, rand.choice(PIECES[:]))
		}
		for rest := strings.to_string(b); rest != ""; {
			size := min(1 + rand.int_max(1 << rand.uint_max(14)), len(rest))
			feed(&guard.text, rest[:size], true)
			rest = rest[size:]
		}
		finish(&guard.text, true)
	}
}
