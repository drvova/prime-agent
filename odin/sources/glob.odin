#+private
package sources

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

/*
A path pattern, matched against a whole path. `*` and `?` stay within one level,
`**` as a whole level spans any number, `[a-z]` and `[!a-z]` are one of a set,
`{a,b}` is either (an empty branch counts for nothing), and `\` takes the next
character as it is, except on Windows, where it separates levels as `/` does.
Sets and `?` match one byte.

A glob is a sequence of tokens, and an alternative holds globs. Matching follows
that shape: a token turns the set of places a match may have reached in the path
into the set it may reach next, so the time a pattern takes grows with its
length and the path's, never with the ways to match.
*/
Glob :: distinct []Glob_Token

Glob_Token :: union {
	Literal,
	Wildcard,
	Byte_Set,
	Alternatives,
}

Literal :: distinct string

Wildcard :: enum {
	// `?`
	One,
	// `*`
	Some,
	// `**/` at the start
	Any_Parents,
	// `/**/`
	Any_Between,
	// `/**` at the end
	Any_Below,
}

Byte_Set :: [4]bit_set[0 ..< 64;u64]

Alternatives :: distinct []Glob

@(private = "file")
Glob_Parser :: struct {
	pattern: string,
	at:      int,
	// The character before the one last taken; 0 at the start.
	before:  rune,
	last:    rune,
	depth:   int,
	// What ended the last branch: `,` or `}`.
	ended:   rune,
}

// The pattern read, in many small pieces of `allocator` that share the memory of
// `pattern`; `wire.clone` makes one that can be freed. A refusal is in
// `context.temp_allocator`.
parse_glob :: proc(
	pattern: string,
	allocator := context.allocator,
) -> (
	glob: Glob,
	problem: string,
) {
	context.allocator = allocator
	parser := Glob_Parser {
		pattern = pattern,
	}
	glob, problem = parse_branch(&parser)
	if problem != "" {
		problem = fmt.tprintf("error parsing glob '%s': %s", pattern, problem)
	}
	return glob, problem
}

@(private = "file")
take :: proc(p: ^Glob_Parser) -> (c: rune, ok: bool) {
	if p.at == len(p.pattern) {
		return 0, false
	}
	size: int
	c, size = utf8.decode_rune(p.pattern[p.at:])
	p.at += size
	p.before, p.last = p.last, c
	return c, true
}

@(private = "file")
peek :: proc(p: ^Glob_Parser) -> (c: rune, ok: bool) {
	c, _ = utf8.decode_rune(p.pattern[p.at:])
	return c, p.at < len(p.pattern)
}

@(private = "file")
separates :: proc(c: rune) -> bool {
	return c == '/' || (ODIN_OS == .Windows && c == '\\')
}

// Tokens up to the end, or up to the `,` or `}` that ends an alternative's
// branch.
@(private = "file")
parse_branch :: proc(p: ^Glob_Parser) -> (glob: Glob, problem: string) {
	tokens: [dynamic]Glob_Token
	for {
		start := p.at
		c, more := take(p)
		if !more {
			if p.depth > 0 {
				return nil, "unclosed alternate group; missing '}' (maybe escape '{' with '[{]'?)"
			}
			return Glob(tokens[:]), ""
		}
		switch c {
		case '?':
			append(&tokens, Wildcard.One)
		case '*':
			parse_star(p, &tokens)
		case '[':
			set: Byte_Set
			if set, problem = parse_set(p); problem != "" {
				return nil, problem
			}
			append(&tokens, set)
		case '{':
			p.depth += 1
			branches: [dynamic]Glob
			for len(branches) == 0 || p.ended == ',' {
				branch: Glob
				if branch, problem = parse_branch(p); problem != "" {
					return nil, problem
				}
				append(&branches, branch)
			}
			p.depth -= 1
			append(&tokens, Alternatives(branches[:]))
		case '}':
			if p.depth == 0 {
				return nil, "unopened alternate group; missing '{' (maybe escape '}' with '[}]'?)"
			}
			p.ended = c
			return Glob(tokens[:]), ""
		case ',':
			if p.depth > 0 {
				p.ended = c
				return Glob(tokens[:]), ""
			}
			append(&tokens, Literal(p.pattern[start:p.at]))
		case '\\':
			if separates('\\') {
				append(&tokens, Literal("/"))
				continue
			}
			start = p.at
			if _, escaped := take(p); !escaped {
				return nil, "dangling '\\'"
			}
			append(&tokens, Literal(p.pattern[start:p.at]))
		case:
			append(&tokens, Literal(p.pattern[start:p.at]))
		}
	}
}

// After a `*`. A second one spans levels only when it is a whole level itself;
// otherwise it is one more `*`.
@(private = "file")
parse_star :: proc(p: ^Glob_Parser, tokens: ^[dynamic]Glob_Token) {
	before := p.before
	next, more := peek(p)
	if !more || next != '*' {
		append(tokens, Wildcard.Some)
		return
	}
	take(p)
	next, more = peek(p)
	ends_branch := !more || (p.depth > 0 && (next == ',' || next == '}'))
	switch {
	case len(tokens) == 0 && (!more || separates(next)):
		take(p)
		append(tokens, Wildcard.Any_Parents)
	case len(tokens) > 0 && separates(before) && (ends_branch || separates(next)):
		if !ends_branch {
			take(p)
		}
		// It takes the place of the separator before it, or adds nothing to a
		// wildcard that took that already.
		last := &tokens[len(tokens) - 1]
		if spans, is_wildcard := last.(Wildcard);
		   !is_wildcard || (spans != .Any_Parents && spans != .Any_Below) {
			last^ = ends_branch ? Wildcard.Any_Below : Wildcard.Any_Between
		}
	case:
		append(tokens, Wildcard.Some)
	}
}

// After a `[`.
@(private = "file")
parse_set :: proc(p: ^Glob_Parser) -> (set: Byte_Set, problem: string) {
	negated := false
	if c, _ := peek(p); c == '!' || c == '^' {
		take(p)
		negated = true
	}
	ranges := make([dynamic][2]rune, context.temp_allocator)
	in_range := false
	for {
		c, more := take(p)
		if !more {
			return {}, "unclosed character class; missing ']'"
		}
		first := len(ranges) == 0
		if c == ']' && !first {
			break
		}
		switch {
		case in_range:
			range := &ranges[len(ranges) - 1]
			range[1] = c
			if range[1] < range[0] {
				return {}, fmt.tprintf("invalid range; '%v' > '%v'", range[0], range[1])
			}
			in_range = false
		case c == '-' && !first:
			in_range = true
		case:
			append(&ranges, [2]rune{c, c})
		}
	}
	if in_range {
		append(&ranges, [2]rune{'-', '-'})
	}
	add :: proc(set: ^Byte_Set, first, last: byte) {
		for value in int(first) ..= int(last) {
			set[value / 64] += {value % 64}
		}
	}
	for range in ranges {
		// A character of several bytes stands for each of them.
		first, first_size := utf8.encode_rune(range[0])
		last, last_size := utf8.encode_rune(range[1])
		for value in first[:first_size] {
			add(&set, value, value)
		}
		for value in last[:last_size] {
			add(&set, value, value)
		}
		if range[0] != range[1] {
			add(&set, first[first_size - 1], last[0])
		}
	}
	if negated {
		for &part in set {
			part = ~part
		}
	}
	return set, ""
}

glob_matches :: proc(glob: Glob, path: string) -> bool {
	if len(glob) == 1 {
		// `**` alone is every path.
		if only, _ := glob[0].(Wildcard); only == .Any_Parents {
			return true
		}
	}
	from := make([]bool, len(path) + 1, context.temp_allocator)
	from[0] = true
	return follow(glob, path, from)[len(path)]
}

// Where in `path` a match of `glob` may end that began at one of `from`.
@(private = "file")
follow :: proc(glob: Glob, path: string, from: []bool) -> (reached: []bool) {
	reached = from
	for token in glob {
		reached = step(token, path, reached)
	}
	return reached
}

@(private = "file")
step :: proc(token: Glob_Token, path: string, from: []bool) -> (to: []bool) {
	to = make([]bool, len(from), context.temp_allocator)
	switch t in token {
	case Literal:
		for start, i in from {
			if start && strings.has_prefix(path[i:], string(t)) {
				to[i + len(t)] = true
			}
		}
	case Byte_Set:
		for c, i in transmute([]byte)path {
			to[i + 1] = from[i] && int(c % 64) in t[c / 64]
		}
	case Wildcard:
		// Whether a match that is still inside the wildcard has come this far.
		inside := false
		for start, i in from {
			separator := i > 0 && path[i - 1] == '/'
			switch t {
			case .One:
				to[i] = i > 0 && from[i - 1] && !separator
			case .Some:
				inside = start || (inside && !separator)
				to[i] = inside
			case .Any_Parents:
				to[i] = start || (inside && separator)
				inside ||= start
			case .Any_Between:
				inside ||= separator && from[i - 1]
				to[i] = inside && separator
			case .Any_Below:
				inside ||= separator && from[i - 1]
				to[i] = inside
			}
		}
	case Alternatives:
		any := false
		for branch in t {
			if matches_nothing(branch) {
				continue
			}
			any = true
			for reached, i in follow(branch, path, from) {
				to[i] ||= reached
			}
		}
		if !any {
			return from
		}
	}
	return to
}

@(private = "file")
matches_nothing :: proc(glob: Glob) -> bool {
	for token in glob {
		branches, is_alternatives := token.(Alternatives)
		if !is_alternatives {
			return false
		}
		for branch in branches {
			matches_nothing(branch) or_return
		}
	}
	return true
}
