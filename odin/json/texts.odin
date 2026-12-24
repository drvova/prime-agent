package json

// A member of an object that is wanted, and its text: nil when the object leaves
// it out or has null.
Text_Member :: struct {
	key:  string,
	text: Maybe(string),
}

/*
Reads the texts of some members of the object that `document` is, and passes over
its other members without building them, however long or deep they are. False when
`document` is no JSON object, has a wanted member twice, or has one that is neither
text nor null; the texts are then no particular ones. They are in
`context.allocator`.

What it passes over must be JSON, but as serde_json skips it: its strings need not
be UTF-8 nor its escaped surrogates paired, because the transcripts' lines are
indexed as the Rust release indexed them.
*/
read_texts :: proc(document: string, members: []Text_Member) -> bool {
	s := Scanner{document, 0}
	seen: bit_set[0 ..< 64;u64]
	assert(len(members) <= 64)
	take_byte(&s, '{') or_return
	if !take_byte(&s, '}') {
		for {
			key := read_string(&s) or_return
			defer delete(key)
			take_byte(&s, ':') or_return
			wanted := -1
			for member, i in members {
				if member.key == key {
					wanted = i
				}
			}
			switch {
			case wanted < 0:
				skip_value(&s) or_return
			case wanted in seen:
				return false
			case peek(&s) == '"':
				members[wanted].text = read_string(&s) or_return
			case:
				skip_word(&s, "null") or_return
			}
			if wanted >= 0 {
				seen += {wanted}
			}
			if !take_byte(&s, ',') {
				break
			}
		}
		take_byte(&s, '}') or_return
	}
	return peek(&s) == 0 && s.at == len(s.text)
}

@(private = "file")
Scanner :: struct {
	text: string,
	at:   int,
}

// The next byte that is no space; 0 at the end.
@(private = "file")
peek :: proc(s: ^Scanner) -> byte {
	for s.at < len(s.text) {
		switch c := s.text[s.at]; c {
		case ' ', '\t', '\r', '\n':
			s.at += 1
		case:
			return c
		}
	}
	return 0
}

@(private = "file")
take_byte :: proc(s: ^Scanner, c: byte) -> bool {
	if peek(s) != c {
		return false
	}
	s.at += 1
	return true
}

// Passes one value. What is open is a stack, not a recursion: a line may be nested
// deeper than a thread's stack is.
@(private = "file")
skip_value :: proc(s: ^Scanner) -> bool {
	closers: [dynamic]byte
	defer delete(closers)
	for {
		opened := false
		switch c := peek(s); c {
		case '[', '{':
			s.at += 1
			append(&closers, c + 2)
			opened = true
		case '"':
			skip_string(s) or_return
		case 't':
			skip_word(s, "true") or_return
		case 'f':
			skip_word(s, "false") or_return
		case 'n':
			skip_word(s, "null") or_return
		case:
			skip_number(s) or_return
		}
		// After a value come the ends of what it is the last of, then a comma.
		for {
			if len(closers) == 0 {
				return true
			}
			closer := closers[len(closers) - 1]
			if take_byte(s, closer) {
				pop(&closers)
				opened = false
				continue
			}
			if !opened {
				take_byte(s, ',') or_return
			}
			if closer == '}' {
				peek(s)
				skip_string(s) or_return
				take_byte(s, ':') or_return
			}
			break
		}
	}
}

@(private = "file")
skip_word :: proc(s: ^Scanner, word: string) -> bool {
	peek(s)
	rest := s.text[s.at:]
	if len(rest) < len(word) || rest[:len(word)] != word {
		return false
	}
	s.at += len(word)
	return true
}

@(private = "file")
skip_number :: proc(s: ^Scanner) -> bool {
	digits :: proc(s: ^Scanner) -> (count: int) {
		for s.at < len(s.text) && s.text[s.at] >= '0' && s.text[s.at] <= '9' {
			s.at += 1
			count += 1
		}
		return count
	}
	one_of :: proc(s: ^Scanner, a, b: byte) -> bool {
		if s.at < len(s.text) && (s.text[s.at] == a || s.text[s.at] == b) {
			s.at += 1
			return true
		}
		return false
	}

	one_of(s, '-', '-')
	first := s.at
	whole := digits(s)
	if whole == 0 || (whole > 1 && s.text[first] == '0') {
		return false
	}
	if one_of(s, '.', '.') && digits(s) == 0 {
		return false
	}
	if one_of(s, 'e', 'E') {
		one_of(s, '+', '-')
		return digits(s) > 0
	}
	return true
}

// Passes the string that starts here.
@(private = "file")
skip_string :: proc(s: ^Scanner) -> bool {
	if s.at >= len(s.text) || s.text[s.at] != '"' {
		return false
	}
	s.at += 1
	for s.at < len(s.text) {
		c := s.text[s.at]
		s.at += 1
		switch c {
		case '"':
			return true
		case '\\':
			if s.at >= len(s.text) {
				return false
			}
			escape := s.text[s.at]
			s.at += 1
			switch escape {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
			case 'u':
				for _ in 0 ..< 4 {
					if s.at >= len(s.text) {
						return false
					}
					switch s.text[s.at] {
					case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
						s.at += 1
					case:
						return false
					}
				}
			case:
				return false
			}
		case 0 ..< ' ':
			return false
		}
	}
	return false
}

// The string that starts here, which is wanted and so must be text.
@(private = "file")
read_string :: proc(s: ^Scanner) -> (text: string, ok: bool) {
	peek(s)
	first := s.at
	skip_string(s) or_return
	err: Error
	text, err = parse_string({text = s.text[first:s.at], kind = .String})
	return text, err == nil
}
