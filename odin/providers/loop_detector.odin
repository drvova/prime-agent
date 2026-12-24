/*
Whether a stream of text only repeats itself.

Adapted from Nodecode's stream loop guard (`src/engine/loop-guard.lisp`, MIT), a port of
oh-my-pi's thinking-loop guard (`packages/ai/src/utils/thinking-loop.ts`, MIT), whose
thresholds were calibrated on what models really wrote. Lengths here are bytes. Data and
structured text, which repeat by design, are left out: digits and hexadecimal literals,
code, lists, tables and headings.
*/
package providers

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

import "pa:text"

// How much of the end of the stream is searched for a cycle, and the longest cycle.
@(private)
TAIL_WINDOW :: 4096
@(private = "file")
MAX_UNIT :: 1024
// How many new bytes there are between two searches: each reads the whole window.
@(private = "file")
SEARCH_STRIDE :: 128
// A unit up to this long has to come four times, a longer one three.
@(private = "file")
SHORT_UNIT :: 60
// How much a cycle has to cover: a short one of words on one line, or any other, since a
// status line that comes a few times is ordinary.
@(private = "file")
SHORT_COVER :: 180
@(private = "file")
LONG_COVER :: 1024

// Where a paragraph that does not end is cut.
@(private = "file")
SEGMENT_CAP :: 700
// The shortest that is judged, by its words.
@(private = "file")
SEGMENT_FLOOR :: 60
// How many paragraphs are judged before any counts.
@(private = "file")
WARMUP :: 8
// How many like the newest one, with itself, make a loop.
@(private = "file")
CLUSTER :: 4
// How many in a row that say nothing new make one.
@(private = "file")
STALL_RUN :: 8

// Hashes of the words of a paragraph, sorted, each once. A word takes two bytes
// of its paragraph at least.
@(private = "file")
Hash_Set :: struct {
	count: int,
	items: [SEGMENT_CAP / 2 + 1]u64,
}

@(private = "file")
Window :: struct($COUNT: int) {
	sets:  [COUNT]Hash_Set,
	// How many were ever put in.
	total: int,
}

@(private)
Loop_Detector :: struct {
	tail:        [2 * TAIL_WINDOW]byte,
	tail_length: int,
	unsearched:  int,

	// The start of a paragraph: after each piece of the stream no more than `SEGMENT_CAP`.
	pending:     [2 * SEGMENT_CAP]byte,
	held:        int,
	// How far of it was searched for its end.
	searched:    int,
	trigrams:    Window(16),
	words:       Window(8),
	// The things a paragraph names.
	anchors:     Window(8),
	judged:      int,
	stall:       int,
}

// Takes what is streamed next: the loop it completes, in words, or "". They are in
// `context.temp_allocator`.
@(private)
feed :: proc(d: ^Loop_Detector, delta: string, is_semantic: bool) -> (loop: string) {
	kept := delta[max(len(delta) - TAIL_WINDOW, 0):]
	if d.tail_length + len(kept) > len(d.tail) {
		copy(d.tail[:], d.tail[d.tail_length - TAIL_WINDOW:d.tail_length])
		d.tail_length = TAIL_WINDOW
	}
	d.tail_length += copy(d.tail[d.tail_length:], kept)
	d.unsearched += len(delta)
	if d.unsearched >= SEARCH_STRIDE {
		d.unsearched = 0
		if loop = cycle_at_end(d); loop != "" {
			return loop
		}
	}
	if !is_semantic {
		return ""
	}
	for rest := delta; rest != ""; {
		taken := copy(d.pending[d.held:], rest)
		d.held += taken
		rest = rest[taken:]
		for {
			end, next := paragraph_end(d) or_break
			loop = judge_paragraph(d, string(d.pending[:end]))
			copy(d.pending[:], d.pending[next:d.held])
			d.held -= next
			d.searched = 0
			if loop != "" {
				return loop
			}
		}
	}
	return ""
}

// At the end of the stream: judges what is still held.
@(private)
finish :: proc(d: ^Loop_Detector, is_semantic: bool) -> (loop: string) {
	if loop = cycle_at_end(d); loop != "" || !is_semantic {
		return loop
	}
	last := string(d.pending[:d.held])
	d.held, d.searched = 0, 0
	return judge_paragraph(d, last)
}

/*
The cycle the stream ends in. `same[i]` is for how many bytes the end is the same as
what is `i` bytes before it, so a unit of `i` bytes comes `1 + same[i] / i` times. All of
them take one pass over the window (the Z algorithm, on the window read backwards).
*/
@(private = "file")
cycle_at_end :: proc(d: ^Loop_Detector) -> string {
	window := d.tail[max(d.tail_length - TAIL_WINDOW, 0):d.tail_length]
	if len(window) < SHORT_COVER {
		return ""
	}
	last := len(window) - 1
	longest := min(MAX_UNIT, len(window) / 3)
	same: [MAX_UNIT + 1]int = ---
	left, right := 0, 0
	for i in 1 ..= longest {
		length := min(right + 1 - i, same[i - left]) if i <= right else 0
		for i + length <= last && window[last - length] == window[last - i - length] {
			length += 1
		}
		same[i] = length
		if i + length > right + 1 {
			left, right = i, i + length - 1
		}
	}
	// What the unit has: it grows by the byte before it.
	is_data, has_words, has_break := true, false, false
	for size in 1 ..= longest {
		switch window[len(window) - size] {
		case '\n':
			has_break = true
		case '0' ..= '9', ' ', '\t', '\f', '\r', ',', ';', ':', '.':
		case 'a' ..= 'f', 'A' ..= 'F', 'x', 'X':
			has_words = true
		case 'g' ..= 'w', 'y', 'z', 'G' ..= 'W', 'Y', 'Z', 0x80 ..= 0xff:
			has_words, is_data = true, false
		case:
			is_data = false
		}
		times := 1 + same[size] / size
		if size == 1 || is_data || times < (4 if size <= SHORT_UNIT else 3) {
			continue
		}
		is_short_line := has_words && size <= SHORT_UNIT && !has_break
		if size * times >= (SHORT_COVER if is_short_line else LONG_COVER) {
			return fmt.tprintf("repeated a %d-byte passage %d times in a row", size, times)
		}
	}
	return ""
}

// Where the first paragraph held ends and the next one starts: at a blank line, or after
// `SEGMENT_CAP` bytes.
@(private = "file")
paragraph_end :: proc(d: ^Loop_Detector) -> (end, next: int, ok: bool) {
	held := d.pending[:d.held]
	i := d.searched
	for i < len(held) {
		if held[i] != '\n' {
			i += 1
			continue
		}
		after := i + 1
		last_break := 0
		for after < len(held) && strings.index_byte(" \t\n\f\r", held[after]) >= 0 {
			if held[after] == '\n' {
				last_break = after
			}
			after += 1
		}
		if last_break > 0 {
			return i, last_break + 1, true
		}
		if after == len(held) {
			// More of the blank line may follow.
			break
		}
		i = after
	}
	d.searched = i
	if len(held) <= SEGMENT_CAP {
		return 0, 0, false
	}
	cut := character_start(held, SEGMENT_CAP)
	return cut, cut, true
}

// The start of the character that the byte at `at` is of.
@(private = "file")
character_start :: proc(bytes: []byte, at: int) -> int {
	start := at
	for start > max(at - utf8.UTF_MAX, 0) && bytes[start] & 0xc0 == 0x80 {
		start -= 1
	}
	return start
}

@(private = "file")
judge_paragraph :: proc(d: ^Loop_Detector, paragraph: string) -> (loop: string) {
	for rest := paragraph; rest != "" && loop == ""; {
		cut := len(rest)
		if cut > SEGMENT_CAP {
			cut = character_start(transmute([]byte)rest, SEGMENT_CAP)
		}
		loop = judge_segment(d, rest[:cut])
		rest = rest[cut:]
	}
	return loop
}

@(private = "file")
judge_segment :: proc(d: ^Loop_Detector, raw: string) -> string {
	prose_buffer: [SEGMENT_CAP + 1]byte
	prose := strings.builder_from_bytes(prose_buffer[:])
	lines := raw
	for line in strings.split_lines_iterator(&lines) {
		if !is_structured_line(line) {
			strings.write_string(&prose, line)
			strings.write_byte(&prose, '\n')
		}
	}
	segment := strings.to_string(prose)

	words, trigrams, anchors: Hash_Set
	length := -1
	before: [2]u64
	for rest := segment; rest != ""; {
		size := 0
		for size < len(rest) && is_word_byte(rest[size]) {
			size += 1
		}
		if size == 0 {
			rest = rest[1:]
			continue
		}
		word := rest[:size]
		rest = rest[size:]
		// Numbers count for nothing.
		if strings.trim_left(word, "0123456789") == "" {
			continue
		}
		length += 1 + size
		hash := hash_folded(word)
		put(&words, hash)
		if words.count > 2 {
			put(&trigrams, hash_of(before[0], before[1], hash))
		}
		before = {before[1], hash}
	}
	if length < SEGMENT_FLOOR {
		return ""
	}
	if trigrams.count == 0 {
		put(&trigrams, hash_of(before[0], before[1]))
	}
	for rest, last := segment, rune(0); rest != ""; {
		anchor, size := anchor_at(rest, last)
		if anchor != "" {
			put(&anchors, hash_folded(anchor))
		}
		last, _ = utf8.decode_last_rune(rest[:size])
		rest = rest[size:]
	}
	settle(&words)
	settle(&trigrams)
	settle(&anchors)

	// The same paragraph with small changes has four of five trigrams in common.
	alike := 1
	for &earlier in held_sets(&d.trigrams) {
		shared := trigrams.count - count_missing(&trigrams, slice.from_ptr(&earlier, 1))
		if 5 * shared >= 4 * (trigrams.count + earlier.count - shared) {
			alike += 1
		}
	}
	// One that says nothing new has four of five words from the last ones, and names
	// nothing they did not. Naming another file is progress, whatever is said of it.
	is_recycled := d.words.total > 0 && 5 * count_missing(&words, held_sets(&d.words)) <= words.count
	names_new := count_missing(&anchors, held_sets(&d.anchors)) > 0
	d.stall = d.stall + 1 if is_recycled && !names_new else 0
	remember(&d.trigrams, trigrams)
	remember(&d.words, words)
	remember(&d.anchors, anchors)
	d.judged += 1
	switch {
	case d.judged < WARMUP:
	case alike >= CLUSTER:
		return fmt.tprintf("wrote %d near-identical paragraphs within its last %d", alike, len(d.trigrams.sets))
	case d.stall >= STALL_RUN:
		return fmt.tprintf("wrote %d paragraphs in a row that only reshuffle its recent wording", d.stall)
	}
	return ""
}

@(private = "file")
is_word_byte :: proc(c: byte) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		return true
	}
	return false
}

@(private = "file")
put :: proc(set: ^Hash_Set, hash: u64) {
	set.items[set.count] = hash
	set.count += 1
}

// Sorts what was put in, and drops what is there twice.
@(private = "file")
settle :: proc(set: ^Hash_Set) {
	slice.sort(set.items[:set.count])
	set.count = len(slice.unique(set.items[:set.count]))
}

@(private = "file")
held_sets :: proc(window: ^Window($COUNT)) -> []Hash_Set {
	return window.sets[:min(window.total, COUNT)]
}

@(private = "file")
remember :: proc(window: ^Window($COUNT), set: Hash_Set) {
	window.sets[window.total % COUNT] = set
	window.total += 1
}

// How many of `set` are in none of `earlier`.
@(private = "file")
count_missing :: proc(set: ^Hash_Set, earlier: []Hash_Set) -> (missing: int) {
	next_hash: for hash in set.items[:set.count] {
		for &other in earlier {
			if _, is_there := slice.binary_search(other.items[:other.count], hash); is_there {
				continue next_hash
			}
		}
		missing += 1
	}
	return missing
}

@(private = "file")
FNV_START: u64 : 0xcbf29ce484222325
@(private = "file")
FNV_PRIME: u64 : 0x100000001b3

// Of the text without its case or its backticks.
@(private = "file")
hash_folded :: proc(text: string) -> u64 {
	hash := FNV_START
	for c in transmute([]byte)text {
		if c != '`' {
			hash = (hash ~ u64(c | 0x20 if 'A' <= c && c <= 'Z' else c)) * FNV_PRIME
		}
	}
	return hash
}

@(private = "file")
hash_of :: proc(hashes: ..u64) -> u64 {
	hash := FNV_START
	for part in hashes {
		for byte in transmute([8]byte)part {
			hash = (hash ~ u64(byte)) * FNV_PRIME
		}
	}
	return hash
}

/*
The thing `rest` starts with the name of, "" when it starts with none; `size` is how far
to go on either way. `last` is the character before. A name is

  - code in backticks
  - a file or member: `main.rs`, `self.x`
  - a path of three parts or more
  - an identifier in snake, camel or Pascal case
*/
@(private = "file")
anchor_at :: proc(rest: string, last: rune) -> (anchor: string, size: int) {
	first, first_size := utf8.decode_rune(rest)
	if first == '`' {
		if end := strings.index_byte(rest[1:], '`'); end > 0 {
			return rest[:end + 2], end + 2
		}
		return "", 1
	}
	if !is_word_rune(first) && first != '-' {
		return "", first_size
	}
	word := word_length(rest)
	is_start := word > 0 && !is_word_rune(last)
	if is_start && word > first_size && word < len(rest) && rest[word] == '.' {
		member := rest[word + 1:]
		length := word_length(member)
		if length > 0 && utf8.rune_count(member[:length]) <= 5 && unicode.is_alpha(rune(member[0])) && member[0] < 0x80 {
			return rest[:word + 1 + length], word + 1 + length
		}
	}
	if path := path_length(rest); path > 0 {
		return rest[:path], path
	}
	if is_start && is_identifier(rest[:word]) {
		return rest[:word], word
	}
	return "", max(word, first_size)
}

@(private = "file")
is_word_rune :: proc(r: rune) -> bool {
	return r == '_' || unicode.is_letter(r) || unicode.is_digit(r) || unicode.is_combining(r)
}

@(private = "file")
word_length :: proc(rest: string) -> int {
	for r, i in rest {
		if !is_word_rune(r) {
			return i
		}
	}
	return len(rest)
}

// Of the path of three parts or more that `rest` starts with, or 0.
@(private = "file")
path_length :: proc(rest: string) -> int {
	parts, end := 0, 0
	for {
		part := end + (1 if parts > 0 else 0)
		length := 0
		for r, i in rest[min(part, len(rest)):] {
			if !is_word_rune(r) && r != '-' {
				break
			}
			length = i + utf8.rune_size(r)
		}
		if length == 0 {
			break
		}
		parts += 1
		end = part + length
		if end == len(rest) || rest[end] != '/' {
			break
		}
	}
	return end if parts >= 3 else 0
}

@(private = "file")
is_identifier :: proc(word: string) -> bool {
	if at := strings.index_byte(word[1:], '_'); at >= 0 && at + 2 < len(word) {
		return true
	}
	rest := word
	if 'A' <= rest[0] && rest[0] <= 'Z' {
		rest = rest[1:]
	}
	after := strings.trim_left(rest, "abcdefghijklmnopqrstuvwxyz")
	return len(after) < len(rest) && after != "" && 'A' <= after[0] && after[0] <= 'Z'
}

/*
Whether the line repeats its shape by design: code, by its fence, its indentation or
how it ends; a heading, or a title in bold, which summaries of thinking change with
every thought; an item of a list; a row of a table; and data, of which less than half
are words.
*/
@(private = "file")
is_structured_line :: proc(line: string) -> bool {
	body := strings.trim_left(line, " \t")
	trimmed := strings.trim_right(body, " \t")
	is_indented := strings.has_prefix(line, "  ") || strings.has_prefix(line, "\t")
	if is_indented ||
	   is_list_item(body) ||
	   strings.has_prefix(body, "```") ||
	   strings.has_prefix(body, "|") ||
	   trimmed != "" && strings.index_byte("{}[](;,>", trimmed[len(trimmed) - 1]) >= 0 {
		return true
	}
	after_hashes := strings.trim_left(body, "#")
	level := len(body) - len(after_hashes)
	if 1 <= level && level <= 6 && starts_with_blank(after_hashes) {
		return true
	}
	if len(trimmed) >= 5 && strings.has_prefix(trimmed, "**") && strings.has_suffix(trimmed, "**") {
		return true
	}
	tokens, words := 0, 0
	for rest := body; rest != ""; {
		size := strings.index_proc(rest, text.is_space)
		token := rest if size < 0 else rest[:size]
		rest = strings.trim_left_proc(rest[len(token):], text.is_space)
		if token != "" {
			tokens += 1
			words += int(strings.index_any(token, "0123456789") < 0)
		}
	}
	return tokens >= 4 && 2 * words < tokens
}

@(private = "file")
is_list_item :: proc(body: string) -> bool {
	if body == "" {
		return false
	}
	if strings.index_byte("-*+", body[0]) >= 0 {
		return starts_with_blank(body[1:])
	}
	rest := strings.trim_left(body, "0123456789")
	has_marker := len(rest) < len(body) && rest != "" && (rest[0] == '.' || rest[0] == ')')
	return has_marker && starts_with_blank(rest[1:])
}

@(private = "file")
starts_with_blank :: proc(rest: string) -> bool {
	return rest != "" && (rest[0] == ' ' || rest[0] == '\t')
}
