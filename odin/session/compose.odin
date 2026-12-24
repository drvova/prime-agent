package session

import "core:strings"

import "pa:json"
import "pa:text"
import "pa:wire"

// A run beside the session's own turns.
Side_Run_Kind :: enum {
	// Answers the user.
	Question,
	// Rewrites what the user has written, before it is sent.
	Better,
}

// What became of a rewrite.
Composer_Outcome :: enum {
	Sent_As_Is,
	Edited,
	Discarded,
}

// `composer` is what the user was given to edit, which holds `rewrite`; `submitted`
// what they sent, nil when they sent nothing. An edit keeps at least half of the
// rewrite's lines.
composer_outcome :: proc(rewrite, composer: string, submitted: Maybe(string)) -> Composer_Outcome {
	sent, was_sent := submitted.?
	if !was_sent {
		return .Discarded
	}
	if text.trim(sent) == text.trim(composer) {
		return .Sent_As_Is
	}
	lines, kept := 0, 0
	rest := rewrite
	for line in strings.split_lines_iterator(&rest) {
		wanted := text.trim(line)
		if wanted == "" {
			continue
		}
		lines += 1
		sent_rest := sent
		for other in strings.split_lines_iterator(&sent_rest) {
			if text.trim(other) == wanted {
				kept += 1
				break
			}
		}
	}
	return .Edited if lines > 0 && kept * 2 >= lines else .Discarded
}

// A message that asks for a skill, as it is sent: the skill's text, and what the
// user wrote with it.
Skill_Block :: struct {
	name:         string,
	location:     string,
	content:      string,
	user_message: Maybe(string),
}

// The parts are slices of `message`.
parse_skill_block :: proc(message: string) -> (block: Skill_Block, ok: bool) {
	CLOSE :: "\n</skill>"
	rest := after(message, "<skill name=\"") or_return
	quote := strings.index_byte(rest, '"')
	(quote >= 0) or_return
	block.name = rest[:quote]
	rest = after(rest[quote + 1:], " location=\"") or_return
	quote = strings.index_byte(rest, '"')
	(quote >= 0) or_return
	block.location = rest[:quote]
	body := after(rest[quote + 1:], ">\n") or_return
	// The skill's own text may hold the closing line too.
	for from := 0;; from += 1 {
		found := strings.index(body[from:], CLOSE)
		(found >= 0) or_return
		from += found
		tail := body[from + len(CLOSE):]
		block.content = body[:from]
		if tail == "" {
			return block, true
		}
		if written, follows := after(tail, "\n\n"); follows && written != "" {
			if written = text.trim(written); written != "" {
				block.user_message = written
			}
			return block, true
		}
	}

	after :: proc(text, prefix: string) -> (rest: string, ok: bool) {
		return strings.trim_prefix(text, prefix), strings.has_prefix(text, prefix)
	}
}

TRAFFIC_PREVIEW_CHARACTERS :: 240
// How many entries of a family's traffic are kept.
TRAFFIC_KEPT :: 200

// A message between agents, as it is shown.
Traffic_Entry :: struct {
	root_active_session_id: string `wire:",optional"`,
	from:                   string,
	from_active_session_id: Maybe(string),
	to:                     string,
	to_active_session_id:   string,
	// Of the sender to the receiver.
	relationship:           Maybe(string),
	kind:                   string,
	outcome:                string,
	// Of the whole message.
	chars:                  u64,
	preview:                string,
	timestamp_ms:           u64,
	rest:                   json.Value `wire:",flatten"`,
}

// `body` on one line, without control characters, and no longer than a preview.
traffic_preview :: proc(body: string, allocator := context.allocator) -> string {
	line := strings.builder_make(allocator)
	count, end := 0, 0
	pending_space := false
	for c in body {
		if text.is_space(c) {
			pending_space = strings.builder_len(line) > 0
			continue
		}
		if c < 0x20 || 0x7f <= c && c < 0xa0 {
			continue
		}
		if pending_space {
			pending_space = false
			write(&line, ' ', &count, &end)
		}
		write(&line, c, &count, &end)
	}
	if count > TRAFFIC_PREVIEW_CHARACTERS {
		resize(&line.buf, end)
		strings.write_rune(&line, '…')
	}
	return strings.to_string(line)

	// `end` is where the text is cut when it proves too long.
	write :: proc(line: ^strings.Builder, c: rune, count, end: ^int) {
		strings.write_rune(line, c)
		count^ += 1
		if count^ == TRAFFIC_PREVIEW_CHARACTERS - 1 {
			end^ = strings.builder_len(line^)
		}
	}
}

@(init, private)
declare_composer_rules :: proc "contextless" () {
	wire.declare(Composer_Outcome, {spelling = .Snake})
}
