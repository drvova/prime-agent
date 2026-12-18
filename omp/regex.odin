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
import "core:text/regex/parser"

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

// core:text/regex parses (and optimizes) recursively, a level per group, alternative and
// repeat: a few thousand of them overflow the stack and crash the host (patterns come from
// cells, the model and project rules). Patterns with more such operators than this are
// refused as invalid; the optimizer, the deepest recursion (and one that drops matches,
// above), is never used.
MAX_PATTERN_OPERATORS :: 1000
// The compiler writes e{N} as N copies of e (nested repeats multiply) before it checks the
// program's size, so "x{9000000000}" would take all memory: patterns whose expansion
// exceeds this many nodes are refused before compiling (the program limit is 32767 bytes).
MAX_PATTERN_EXPANSION :: 1 << 15

// Compiles pattern with temporary memory; false for an invalid or too complex pattern.
regex_compile :: proc(pattern: string, flags: regex.Flags) -> (compiled: regex.Regular_Expression, ok: bool) {
	context.allocator = context.temp_allocator
	operators := 0
	for ch in transmute([]u8)pattern {
		switch ch {
		case '(', '|', '*', '+', '?', '{': operators += 1
		}
	}
	if operators > MAX_PATTERN_OPERATORS do return {}, false
	tree, parse_err := parser.parse(pattern, flags)
	if parse_err != nil || pattern_expansion(tree) > MAX_PATTERN_EXPANSION do return {}, false
	err: regex.Error
	compiled, err = regex.create(pattern, flags + {.No_Optimization}, context.temp_allocator, context.temp_allocator)
	return compiled, err == nil
}

// Nodes the compiler emits for tree, saturating just above MAX_PATTERN_EXPANSION.
@(private = "file")
pattern_expansion :: proc(tree: parser.Node) -> int {
	LIMIT :: MAX_PATTERN_EXPANSION + 1
	switch n in tree {
	case ^parser.Node_Concatenation:
		total := 0
		for child in n.nodes do total = min(total + pattern_expansion(child), LIMIT)
		return total
	case ^parser.Node_Alternation: return min(pattern_expansion(n.left) + pattern_expansion(n.right) + 1, LIMIT)
	case ^parser.Node_Repeat_Zero: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Repeat_Zero_Non_Greedy: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Repeat_One: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Repeat_One_Non_Greedy: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Optional: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Optional_Non_Greedy: return min(pattern_expansion(n.inner) + 1, LIMIT)
	case ^parser.Node_Group: return pattern_expansion(n.inner)
	case ^parser.Node_Repeat_N:
		// The parser casts counts from u64: a huge one wraps negative, which the compiler
		// panics on (aborting the host) rather than reports.
		if n.lower < -1 || n.upper < -1 || n.lower == -1 && n.upper <= 0 do return LIMIT
		copies := max(n.lower, n.upper) + 1
		if copies > LIMIT do return LIMIT
		return min(pattern_expansion(n.inner) * copies, LIMIT)
	case ^parser.Node_Rune, ^parser.Node_Rune_Class, ^parser.Node_Wildcard, ^parser.Node_Anchor, ^parser.Node_Word_Boundary, ^parser.Node_Match_All_And_Escape:
		return 1
	}
	return 1
}

// Kept apart so every allocation is released before a caller may panic (longjmp).
@(private = "file")
regex_find :: proc(pattern, text: string, flags: regex.Flags) -> (start, end: int, found, valid: bool) {
	defer free_all(context.temp_allocator)
	compiled, compiled_ok := regex_compile(pattern, flags)
	if !compiled_ok do return 0, 0, false, false
	capture, matched := regex.match(compiled, text, context.temp_allocator, context.temp_allocator)
	if !matched || len(capture.pos) == 0 do return 0, 0, false, true
	return capture.pos[0][0], capture.pos[0][1], true, true
}
