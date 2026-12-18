package main

// Regular expressions for behaviour that needs them (stream rules, agent/ttsr.janet):
//   (native/regex-find pattern text &opt flags) -> [start end] byte offsets of the first
//   match, or nil. flags is "i" (case-insensitive) or empty. An invalid pattern raises.
//   The dialect is core:text/regex: classes, \d\s\w, \b, groups, alternation, lazy and
//   bounded repeats; no lookarounds or backreferences. Its multiline mode misplaces ^ and $
//   after line breaks, so it is not offered; its optimizer drops matches of some
//   case-insensitive alternations, so patterns compile unoptimized.
import "base:runtime"
import "core:text/regex"

native_regex_find :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 2, 3)
	pattern, pattern_ok := jbytes(argv[0])
	text, text_ok := jbytes(argv[1])
	if !pattern_ok || !text_ok do janet_panic("native/regex-find: expected a pattern and a text")
	flags := regex.Flags{.Unicode, .No_Optimization}
	if argc == 3 && !jis(argv[2], .Nil) {
		letters, ok := jbytes(argv[2])
		if !ok do janet_panic("native/regex-find: flags must be a string")
		for letter in letters {
			switch letter {
			case 'i': flags += {.Case_Insensitive}
			case: janet_panic("native/regex-find: unknown flag")
			}
		}
	}
	start, end, found, valid := regex_find(pattern, text, flags)
	if !valid do janet_panic("native/regex-find: invalid pattern")
	if !found do return janet_wrap_nil()
	pair := janet_array(2)
	janet_array_push(pair, janet_wrap_number(f64(start)))
	janet_array_push(pair, janet_wrap_number(f64(end)))
	return janet_wrap_array(pair)
}

// Kept apart so every allocation is released before a caller may panic (longjmp).
@(private = "file")
regex_find :: proc(pattern, text: string, flags: regex.Flags) -> (start, end: int, found, valid: bool) {
	defer free_all(context.temp_allocator)
	compiled, err := regex.create(pattern, flags, context.temp_allocator, context.temp_allocator)
	if err != nil do return 0, 0, false, false
	capture, matched := regex.match(compiled, text, context.temp_allocator, context.temp_allocator)
	if !matched || len(capture.pos) == 0 do return 0, 0, false, true
	return capture.pos[0][0], capture.pos[0][1], true, true
}
