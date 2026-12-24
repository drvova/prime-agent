package providers

import "core:strings"

import "pa:control"
import "pa:text"
import "pa:wire"

/*
What a response's rate-limit headers say, OpenAI's `x-ratelimit-*` or Anthropic's
`anthropic-ratelimit-*`. Of several token windows it is the one with the smallest
share left, since that one runs out first.
*/
limit_report :: proc(headers: wire.Texts) -> (report: control.Limit_Report) {
	report.requests = limit_window(headers, "x-ratelimit-", "-requests")
	if !control.is_reported(report.requests) {
		report.requests = limit_window(headers, "anthropic-ratelimit-requests-", "")
	}
	TOKEN_WINDOWS := [?][2]string {
		{"x-ratelimit-", "-tokens"},
		{"anthropic-ratelimit-tokens-", ""},
		{"anthropic-ratelimit-input-tokens-", ""},
		{"anthropic-ratelimit-output-tokens-", ""},
	}
	for name in TOKEN_WINDOWS {
		window := limit_window(headers, name[0], name[1])
		is_first := !control.is_reported(report.tokens)
		if control.is_reported(window) && (is_first || share_left(window) < share_left(report.tokens)) {
			report.tokens = window
		}
	}
	report.retry_after_ms = retry_after(headers)
	return report
}

@(private = "file")
limit_window :: proc(headers: wire.Texts, before, after: string) -> control.Limit_Window {
	value :: proc(headers: wire.Texts, before, part, after: string) -> string {
		name := strings.concatenate({before, part, after}, context.temp_allocator)
		return header(headers, name) or_else ""
	}
	return {
		limit = whole(value(headers, before, "limit", after)),
		remaining = whole(value(headers, before, "remaining", after)),
		reset_ms = reset_wait(value(headers, before, "reset", after)),
	}
	whole :: proc(raw: string) -> Maybe(u64) {
		number, ok := text.whole_number(text.trim(raw))
		return number if ok else nil
	}
}

// Of what the window allows; a window that does not say sorts last.
@(private = "file")
share_left :: proc(window: control.Limit_Window) -> f64 {
	limit, has_limit := window.limit.?
	remaining, has_remaining := window.remaining.?
	if !has_limit || !has_remaining || limit == 0 {
		return max(f64)
	}
	return f64(remaining) / f64(limit)
}
