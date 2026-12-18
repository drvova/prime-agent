package main

// .gitignore rules for checkpoint captures, with git's semantics (dir.c, wildmatch.c):
// the root's .git/info/exclude, then every .gitignore from the root down to an entry's
// directory, the deepest deciding first and the last matching line of a file winning.
// "!" re-includes, a trailing "/" matches only directories, a "/" elsewhere anchors the
// pattern to its file's directory (otherwise it matches a name at any depth), and
// "*", "?", "[...]" (ranges, "!"/"^", [:class:]) and "**" match as wildmatch with
// WM_PATHNAME. A walk does not enter an ignored directory, so nothing beneath one is
// re-included, as in git.
//
// Ignore files are untrusted (a cell or a cloned repository writes them), so their size and
// pattern count are capped (checkpoints.odin) and matching is bounded: as in git, a "*"
// whose following literal is absent gives up instead of retrying every position, and the
// matcher stops when the capture it serves is cancelled or out of time (match_limits).
import "core:strings"
import "core:time"

MAX_IGNORE_PATTERN :: 4096 // bytes in one pattern line

// The limits of the matching done on this thread (one capture at a time per thread):
// matching stops, with stopped set, on cancellation (interrupted()), after deadline (when
// set) or after steps steps of the matcher.
@(thread_local)
match_limits: struct {
	deadline: time.Time,
	steps:    int,
	stopped:  bool,
}

// Charges one step of matching; whether matching must stop.
@(private = "file")
tick :: proc() -> bool {
	if match_limits.stopped do return true
	match_limits.steps -= 1
	if match_limits.steps <= 0 do match_limits.stopped = true
	else if match_limits.steps & 1023 == 0 {
		if interrupted() || match_limits.deadline != {} && time.diff(time.now(), match_limits.deadline) <= 0 do match_limits.stopped = true
	}
	return match_limits.stopped
}

Ignore_Pattern :: struct {
	pattern:  string, // without "!", a leading "/" or a trailing "/"
	negated:  bool,
	dir_only: bool,
	basename: bool, // no "/": matches an entry's name at any depth below the file
}

Ignore_List :: struct {
	base:     string, // the file's directory relative to the root, "" at the root
	patterns: []Ignore_Pattern,
	text:     string, // the file's text the patterns point into
}

// The patterns of one ignore file's text (git's add_patterns_from_buffer); ok is false
// when a pattern is longer than MAX_IGNORE_PATTERN or there are more than max_patterns.
parse_ignore :: proc(text: string, max_patterns: int, allocator := context.temp_allocator) -> (patterns: []Ignore_Pattern, ok: bool) {
	out := make([dynamic]Ignore_Pattern, allocator)
	rest := strings.trim_prefix(text, "\xef\xbb\xbf")
	for line in strings.split_lines_iterator(&rest) {
		if line == "" || line[0] == '#' do continue
		if len(line) > MAX_IGNORE_PATTERN || len(out) >= max_patterns {
			delete(out)
			return nil, false
		}
		// Trailing spaces go unless escaped with a backslash.
		end, last_space := len(line), -1
		for i := 0; i < len(line); i += 1 {
			switch line[i] {
			case ' ': if last_space < 0 do last_space = i
			case '\\':
				i += 1 // an escaped character; a final backslash keeps every space
				last_space = -1
			case: last_space = -1
			}
		}
		if last_space >= 0 do end = last_space
		p := Ignore_Pattern{pattern = line[:end]}
		if strings.has_prefix(p.pattern, "!") {
			p.negated = true
			p.pattern = p.pattern[1:]
		}
		if strings.has_suffix(p.pattern, "/") {
			p.dir_only = true
			p.pattern = p.pattern[:len(p.pattern) - 1]
		}
		p.basename = strings.index_byte(p.pattern, '/') < 0
		p.pattern = strings.trim_prefix(p.pattern, "/")
		if p.pattern != "" do append(&out, p)
	}
	return out[:], true
}

// Whether path (relative to the root; name is its last element) is ignored by the
// lists in effect for its directory, outermost first.
ignored :: proc(lists: []Ignore_List, path, name: string, is_dir: bool) -> bool {
	#reverse for list in lists {
		#reverse for p in list.patterns {
			if tick() do return false
			if p.dir_only && !is_dir do continue
			matched: bool
			if p.basename do matched = wildmatch(p.pattern, name, false)
			else do matched = wildmatch(p.pattern, path if list.base == "" else path[len(list.base) + 1:], true)
			if matched do return !p.negated
		}
	}
	return false
}

@(private = "file")
Wild :: enum {
	Match,
	No_Match,
	Abort_All,
	Abort_To_Starstar,
}

wildmatch :: proc(pattern, text: string, pathname: bool) -> bool {
	return wild(pattern, text, pathname) == .Match
}

@(private = "file")
at :: proc(s: string, i: int) -> u8 {
	return s[i] if i >= 0 && i < len(s) else 0
}

// git's dowild: pathname is WM_PATHNAME ("*" and "?" stop at "/", "**" spans them).
@(private = "file")
wild :: proc(p, t: string, pathname: bool) -> Wild {
	pi, ti := 0, 0
	for ; pi < len(p); pi, ti = pi + 1, ti + 1 {
		if tick() do return .Abort_All
		p_ch, t_ch := p[pi], at(t, ti)
		if t_ch == 0 && p_ch != '*' do return .Abort_All
		switch p_ch {
		case '\\':
			pi += 1
			if t_ch != at(p, pi) do return .No_Match
		case '?':
			if pathname && t_ch == '/' do return .No_Match
		case '*':
			match_slash := !pathname
			pi += 1
			if at(p, pi) == '*' {
				prev := pi - 2 // before the first star
				for at(p, pi) == '*' do pi += 1
				next := at(p, pi)
				if !pathname {
					match_slash = true
				} else if (prev < 0 || p[prev] == '/') && (next == 0 || next == '/' || next == '\\' && at(p, pi + 1) == '/') {
					// "**/" also matches no directory at all.
					if next == '/' && wild(p[pi + 1:], t[ti:], pathname) == .Match do return .Match
					match_slash = true
				} else {
					match_slash = false
				}
			}
			if pi >= len(p) {
				// A trailing "**" matches everything, a trailing "*" up to a "/".
				if !match_slash && strings.index_byte(t[ti:], '/') >= 0 do return .No_Match
				return .Match
			} else if !match_slash && p[pi] == '/' {
				// One "*" then "/": the rest of this directory name.
				slash := strings.index_byte(t[ti:], '/')
				if slash < 0 do return .No_Match
				ti += slash
				continue
			}
			for t_ch != 0 {
				if tick() do return .Abort_All
				// Skip ahead to the literal that follows the star.
				if next := p[pi]; !(next == '*' || next == '?' || next == '[' || next == '\\') {
					for {
						if tick() do return .Abort_All
						t_ch = at(t, ti)
						if t_ch == 0 || !match_slash && t_ch == '/' || t_ch == next do break
						ti += 1
					}
					// Absent here, so absent for every later start too (git's dowild):
					// give up instead of retrying each position.
					if t_ch != next do return .Abort_All if match_slash else .Abort_To_Starstar
				}
				matched := wild(p[pi:], t[ti:], pathname)
				if matched != .No_Match {
					if !match_slash || matched != .Abort_To_Starstar do return matched
				} else if !match_slash && t_ch == '/' {
					return .Abort_To_Starstar
				}
				ti += 1
				t_ch = at(t, ti)
			}
			return .Abort_All
		case '[':
			pi += 1
			c := at(p, pi)
			if c == '^' do c = '!'
			negated := c == '!'
			if negated {
				pi += 1
				c = at(p, pi)
			}
			prev_c: u8 = 0
			matched := false
			for {
				if c == 0 do return .Abort_All
				if c == '\\' {
					pi += 1
					c = at(p, pi)
					if c == 0 do return .Abort_All
					if t_ch == c do matched = true
				} else if c == '-' && prev_c != 0 && at(p, pi + 1) != 0 && at(p, pi + 1) != ']' {
					pi += 1
					c = p[pi]
					if c == '\\' {
						pi += 1
						c = at(p, pi)
						if c == 0 do return .Abort_All
					}
					if t_ch <= c && t_ch >= prev_c do matched = true
					c = 0
				} else if c == '[' && at(p, pi + 1) == ':' {
					start := pi + 2
					pi = start
					for at(p, pi) != 0 && p[pi] != ']' do pi += 1
					if at(p, pi) == 0 do return .Abort_All
					if pi - start - 1 < 0 || p[pi - 1] != ':' {
						// No ":]": an ordinary "[".
						pi = start - 2
						c = '['
						if t_ch == c do matched = true
					} else {
						is, known := char_class(p[start:pi - 1], t_ch)
						if !known do return .Abort_All
						if is do matched = true
						c = 0
					}
				} else if t_ch == c {
					matched = true
				}
				prev_c = c
				pi += 1
				c = at(p, pi)
				if c == ']' do break
			}
			if matched == negated || pathname && t_ch == '/' do return .No_Match
		case:
			if t_ch != p_ch do return .No_Match
		}
	}
	return .Match if ti >= len(t) else .No_Match
}

@(private = "file")
char_class :: proc(name: string, c: u8) -> (is: bool, known: bool) {
	lower := c >= 'a' && c <= 'z'
	upper := c >= 'A' && c <= 'Z'
	digit := c >= '0' && c <= '9'
	graph := c > ' ' && c < 0x7f
	switch name {
	case "alnum": return lower || upper || digit, true
	case "alpha": return lower || upper, true
	case "blank": return c == ' ' || c == '\t', true
	case "cntrl": return c < ' ' || c == 0x7f, true
	case "digit": return digit, true
	case "graph": return graph, true
	case "lower": return lower, true
	case "print": return graph || c == ' ', true
	case "punct": return graph && !(lower || upper || digit), true
	case "space": return c == ' ' || c >= '\t' && c <= '\r', true
	case "upper": return upper, true
	case "xdigit": return digit || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F', true
	}
	return false, false
}
