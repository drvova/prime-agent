package main

// Native errors Janet branches on, by kind: (native/error-kind err) -> :refused, :cancelled,
// :timeout, :browser, :url-refused, :credential-unbound, :credential-unset,
// :address-refused, or :other (any other error, or a value that is not text).
//
// A native error stays the text users and models read: a cell sees it as its error, it
// crosses the worker channel as text (session.odin), and every `try` that words it on
// keeps working. Its kind is how that text starts, declared once here; the natives build
// these messages from the constants below, so Janet decides on the kind, never on wording
// (tests/capabilities.janet and others assert the kinds of the natives' real errors). The
// function is pure: workers have it too (worker_vm), for agent/cell-api.janet.
import "base:runtime"
import "core:strings"

// A cell's capability refused by the session's policy (capabilities.odin, worktree.odin).
REFUSED_SESSION :: "refused: this session "
REFUSED_UNTRUSTED :: "refused for an untrusted turn: "
// Ctrl-C, a session's cancel or the closing of what was waited on (offload.odin interrupted).
CANCELLED :: "cancelled"
// A shell command stopped (capabilities.odin run_shell); its output follows.
COMMAND_CANCELLED :: "command cancelled:\n"
COMMAND_TIMED_OUT :: "command timed out:\n"
// A web fetch stopped by the cell's deadline (web.odin).
CELL_TIME_RAN_OUT :: "the cell's time ran out"
// The browser is missing or no longer usable (browser.odin): its messages start so.
NO_BROWSER :: "no browser"
THE_BROWSER :: "the browser"
// native/http-open's refusals (transport.odin refuse; the reason, a colon, then details)
// and native/http-read's address refusal.
URL_NOT_ALLOWED :: "URL not allowed"
CREDENTIAL_NOT_BOUND :: "credential is not bound to origin"
CREDENTIAL_NOT_SET :: "credential is not set"
ADDRESS_NOT_ALLOWED :: "address not allowed"

@(private = "file")
Error_Kind :: struct {
	kind:  cstring,
	start: string,
	whole: bool, // the message is exactly start
}

@(private = "file")
ERROR_KINDS :: [?]Error_Kind {
	{"refused", REFUSED_SESSION, false},
	{"refused", REFUSED_UNTRUSTED, false},
	{"cancelled", CANCELLED, true},
	{"cancelled", COMMAND_CANCELLED, false},
	{"timeout", COMMAND_TIMED_OUT, false},
	{"timeout", CELL_TIME_RAN_OUT, true},
	{"browser", NO_BROWSER, false},
	{"browser", THE_BROWSER, false},
	{"url-refused", URL_NOT_ALLOWED, false},
	{"credential-unbound", CREDENTIAL_NOT_BOUND, false},
	{"credential-unset", CREDENTIAL_NOT_SET, false},
	{"address-refused", ADDRESS_NOT_ALLOWED, false},
}

native_error_kind :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	text, ok := jbytes(argv[0])
	if ok && (jis(argv[0], .String) || jis(argv[0], .Buffer)) {
		for k in ERROR_KINDS {
			if text == k.start || (!k.whole && strings.has_prefix(text, k.start)) do return jkeyword(k.kind)
		}
	}
	return jkeyword("other")
}
