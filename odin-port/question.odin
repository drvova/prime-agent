package main

// A cell's `ask` (Rust's kernel `ask` and `question`/`choice`: pa-core interaction/question.rs,
// host_api/interaction.scm): one question or a form of several, each typed text, one or any of
// its choices (the user may type their own answer beside them), yes/no, or a deck of cards
// answered yes, no or skip each, with recommended answers, notes on options, context and a
// timeout. Everything is parsed and checked here, natively, wherever the question is asked:
//   on the terminal under run/chat (ask_terminal, questions_to_terminal);
//   through a daemon client (questions_to_host): the question goes to host Janet in its
//   normalized form (question_json), the client's answer comes back through
//   native/session-answer as a settlement {status, answer?, more?, notes?} and settle_ask
//   checks it against the question the cell asked (kept in the session, never the host's
//   copy) before the cell reads it;
//   nowhere: no_user, with the recommended answers.
// The cell reads {status, answer, more, notes}: answer the first question's values, more the
// others' in order, notes [{item, choice, note}] (a note names one of its question's
// choices). timed_out and no_user carry the recommended answers.
//   (native/ask-parse question index line) -> {:answer [..] :note s?} | {:error s}: one typed
//     line as the answer to question index (the clients' and the TUI's line syntax)
//   (native/ask-check question reply) -> nil | error text: whether a client's reply fits
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

MAX_CHOICES :: 20
MAX_ITEMS :: 20
MAX_CARDS :: 50
MAX_QUESTION_CHARS :: 2_000
MAX_CONTEXT_CHARS :: 20_000
MAX_NOTE_CHARS :: 2_000
MAX_NOTES :: MAX_ITEMS * MAX_CHOICES
MAX_TIMEOUT_SECONDS :: 86_400

// The terminal's bounds on one question's wait (the daemon has its own).
MIN_ASK_SECONDS :: 5
MAX_ASK_SECONDS :: 300

// Set at startup for `run` and `chat`, whose human is this process's terminal: a cell's
// `ask` is asked there (ask_terminal) instead of answering no_user.
questions_to_terminal: bool

Question_Kind :: enum {
	Text, Single, Multi, Yes_No, Deck,
}

KIND_NAMES := [Question_Kind]string {
	.Text   = "text",
	.Single = "single",
	.Multi  = "multi",
	.Yes_No = "yes_no",
	.Deck   = "deck",
}

Choice :: struct {
	value, label, description: string,
}

Question_Item :: struct {
	key, text: string,
	kind:      Question_Kind,
	choices:   []Choice,
	cards:     []string,
	default:   []string, // the recommended answer (may be empty)
}

Question :: struct {
	items:   []Question_Item,
	background: string, // the context shown above the questions
	timeout: f64, // seconds; 0 when the cell set none
}

Note :: struct {
	item:         int,
	choice, note: string,
}

// One value list per question (empty: unanswered) and the notes.
Form_Values :: struct {
	answers: [][]string,
	notes:   []Note,
}

@(private = "file")
checked_text :: proc(value: json.Value, what: string, limit: int) -> (string, string) {
	s, ok := value.(json.String)
	text := strings.trim_space(string(s))
	if !ok || text == "" do return "", fmt.tprintf("ask requires a non-empty %s", what)
	if utf8.rune_count_in_string(text) > limit do return "", fmt.tprintf("a %s is at most %d characters", what, limit)
	return text, ""
}

@(private = "file")
string_list :: proc(value: json.Value, field: string) -> ([]string, string) {
	#partial switch v in value {
	case nil, json.Null: return nil, ""
	case json.Array:
		out := make([]string, len(v), context.temp_allocator)
		for e, i in v {
			s, ok := e.(json.String)
			if !ok do return nil, fmt.tprintf("ask %s must be strings", field)
			out[i] = string(s)
		}
		return out, ""
	}
	return nil, fmt.tprintf("ask %s must be a list of strings", field)
}

@(private = "file")
parse_choice :: proc(value: json.Value) -> (Choice, string) {
	#partial switch v in value {
	case json.String:
		if strings.trim_space(string(v)) != "" do return {value = string(v)}, ""
	case json.Object:
		c: Choice
		failure: string
		if c.value, failure = checked_text(v["value"], "choice value", MAX_QUESTION_CHARS); failure != "" do return {}, failure
		for field in ([]string{"label", "description"}) {
			given := v[field]
			if given == nil do continue
			if _, null := given.(json.Null); null do continue
			text, why := checked_text(given, fmt.tprintf("choice %s", field), MAX_QUESTION_CHARS)
			if why != "" do return {}, why
			if field == "label" do c.label = text
			else do c.description = text
		}
		return c, ""
	}
	return {}, "an ask choice is a non-empty string or a choice with a value"
}

has_choice :: proc(item: Question_Item, value: string) -> bool {
	for c in item.choices do if c.value == value do return true
	return false
}

// Whether answer fits item (Rust's check_answer): a choice question also takes one typed
// answer of the user's own.
check_answer :: proc(item: Question_Item, answer: []string) -> string {
	typed := 0
	typed_fits := true
	for value in answer {
		if has_choice(item, value) do continue
		typed += 1
		if strings.trim_space(value) == "" do typed_fits = false
	}
	typed_fits = typed_fits && typed <= 1 && (item.kind == .Single || item.kind == .Multi)
	switch item.kind {
	case .Text:
		if len(answer) != 1 do return "a text answer is exactly one string"
	case .Single:
		if len(answer) != 1 || !(typed == 0 || typed_fits) do return "a single-choice answer is exactly one of the choices or one typed answer"
	case .Multi:
		if typed > 0 && !typed_fits do return "a multi-choice answer is any of the choices and at most one typed answer"
		for value, i in answer do for other in answer[:i] do if other == value do return "a multi-choice answer names each value once"
	case .Yes_No:
		if len(answer) != 1 || (answer[0] != "yes" && answer[0] != "no") do return `a yes/no answer is "yes" or "no"`
	case .Deck:
		if len(answer) != len(item.cards) do return `a deck answer is "yes", "no" or "skip" for each card`
		for value in answer do if value != "yes" && value != "no" && value != "skip" do return `a deck answer is "yes", "no" or "skip" for each card`
	}
	return ""
}

@(private = "file")
parse_item :: proc(value: json.Value) -> (item: Question_Item, failure: string) {
	data, ok := value.(json.Object)
	if !ok do return {}, "each question is an object"
	if key := data["key"]; key != nil {
		if _, null := key.(json.Null); !null {
			if item.key, failure = checked_text(key, "question key", 200); failure != "" do return
		}
	}
	if item.text, failure = checked_text(data["text"], "question", MAX_QUESTION_CHARS); failure != "" do return
	kind, _ := data["kind"].(json.String)
	found := false
	for name, k in KIND_NAMES {
		if string(kind) == name do item.kind, found = k, true
	}
	if !found do return {}, "question kind must be text, single, multi, yes_no, or deck"
	#partial switch v in data["choices"] {
	case nil, json.Null:
	case json.Array:
		if len(v) > MAX_CHOICES do return {}, fmt.tprintf("a question offers at most %d choices", MAX_CHOICES)
		choices := make([]Choice, len(v), context.temp_allocator)
		for e, i in v do if choices[i], failure = parse_choice(e); failure != "" do return
		item.choices = choices
	case: return {}, "ask choices must be a list"
	}
	if item.cards, failure = string_list(data["cards"], "cards"); failure != "" do return
	switch item.kind {
	case .Single, .Multi:
		if len(item.choices) < 2 do return {}, "a choice question needs at least two choices"
		if len(item.cards) > 0 do return {}, "only a deck has cards"
	case .Text, .Yes_No:
		if len(item.choices) > 0 do return {}, "only a choice question has choices"
		if len(item.cards) > 0 do return {}, "only a deck has cards"
	case .Deck:
		if len(item.choices) > 0 do return {}, "only a choice question has choices"
		if len(item.cards) == 0 || len(item.cards) > MAX_CARDS do return {}, fmt.tprintf("a deck holds 1 to %d cards", MAX_CARDS)
	}
	for card in item.cards {
		if strings.trim_space(card) == "" || utf8.rune_count_in_string(card) > MAX_QUESTION_CHARS {
			return {}, fmt.tprintf("a deck card is 1 to %d characters", MAX_QUESTION_CHARS)
		}
	}
	for c, i in item.choices do for other in item.choices[:i] do if other.value == c.value do return {}, "ask choices must be distinct"
	if item.default, failure = string_list(data["default"], "default"); failure != "" do return
	if len(item.default) > 0 {
		if why := check_answer(item, item.default); why != "" do return {}, fmt.tprintf("ask default does not fit the question: %s", why)
	}
	return
}

// The cell's question (or a client's copy of the normalized form), checked as Rust's
// parse_question checks it.
parse_question :: proc(text: string) -> (q: Question, failure: string) {
	parsed, err := json.parse_string(text, .JSON, allocator = context.temp_allocator)
	if err != nil do return {}, "malformed question"
	data, ok := parsed.(json.Object)
	if !ok do return {}, "malformed question"
	listed, listed_ok := data["items"].(json.Array)
	if !listed_ok || len(listed) == 0 do return {}, "ask requires at least one question"
	if len(listed) > MAX_ITEMS do return {}, fmt.tprintf("an ask holds at most %d questions", MAX_ITEMS)
	items := make([]Question_Item, len(listed), context.temp_allocator)
	for e, i in listed do if items[i], failure = parse_item(e); failure != "" do return
	if len(items) > 1 {
		for item, i in items {
			if item.key == "" do return {}, "each question of a form has a key"
			for other in items[:i] do if other.key == item.key do return {}, fmt.tprintf("a form's question keys must be distinct; %q repeats", item.key)
		}
	}
	q.items = items
	if given := data["context"]; given != nil {
		if _, null := given.(json.Null); !null {
			if q.background, failure = checked_text(given, "context", MAX_CONTEXT_CHARS); failure != "" do return
		}
	}
	#partial switch t in data["timeout"] {
	case nil, json.Null:
	case json.Float:
		if !(0 < t && t <= MAX_TIMEOUT_SECONDS) do return {}, fmt.tprintf("ask timeout must be 1 to %d seconds", MAX_TIMEOUT_SECONDS)
		q.timeout = f64(t)
	case json.Integer:
		if !(0 < t && t <= MAX_TIMEOUT_SECONDS) do return {}, fmt.tprintf("ask timeout must be 1 to %d seconds", MAX_TIMEOUT_SECONDS)
		q.timeout = f64(t)
	case: return {}, "ask timeout is a number of seconds"
	}
	return
}

@(private = "file")
write_strings :: proc(b: ^strings.Builder, values: []string) {
	strings.write_byte(b, '[')
	for v, i in values {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, json_text(v))
	}
	strings.write_byte(b, ']')
}

// The normalized question host Janet relays to a client.
question_json :: proc(q: Question) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"items":[`)
	for item, i in q.items {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"text":`)
		strings.write_string(&b, json_text(item.text))
		fmt.sbprintf(&b, `,"kind":"%s"`, KIND_NAMES[item.kind])
		if item.key != "" {
			strings.write_string(&b, `,"key":`)
			strings.write_string(&b, json_text(item.key))
		}
		if len(item.choices) > 0 {
			strings.write_string(&b, `,"choices":[`)
			for c, k in item.choices {
				if k > 0 do strings.write_byte(&b, ',')
				strings.write_string(&b, `{"value":`)
				strings.write_string(&b, json_text(c.value))
				if c.label != "" {
					strings.write_string(&b, `,"label":`)
					strings.write_string(&b, json_text(c.label))
				}
				if c.description != "" {
					strings.write_string(&b, `,"description":`)
					strings.write_string(&b, json_text(c.description))
				}
				strings.write_byte(&b, '}')
			}
			strings.write_byte(&b, ']')
		}
		if len(item.cards) > 0 {
			strings.write_string(&b, `,"cards":`)
			write_strings(&b, item.cards)
		}
		if len(item.default) > 0 {
			strings.write_string(&b, `,"default":`)
			write_strings(&b, item.default)
		}
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, ']')
	if q.background != "" {
		strings.write_string(&b, `,"context":`)
		strings.write_string(&b, json_text(q.background))
	}
	if q.timeout > 0 do fmt.sbprintf(&b, `,"timeout":%v`, q.timeout)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// What the cell reads: {status, answer, more, notes}.
@(private = "file")
reply_json :: proc(status: string, values: Form_Values) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"status":"%s","answer":`, status)
	write_strings(&b, values.answers[0] if len(values.answers) > 0 else nil)
	strings.write_string(&b, `,"more":[`)
	for i in 1 ..< max(1, len(values.answers)) {
		if i > 1 do strings.write_byte(&b, ',')
		write_strings(&b, values.answers[i])
	}
	strings.write_string(&b, `],"notes":[`)
	for n, i in values.notes {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"item":%d,"choice":`, n.item)
		strings.write_string(&b, json_text(n.choice))
		strings.write_string(&b, `,"note":`)
		strings.write_string(&b, json_text(n.note))
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
refused_json :: proc(error: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"status":"refused","error":`)
	strings.write_string(&b, json_text(error))
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// Every question's recommended answer.
@(private = "file")
defaults :: proc(q: Question) -> Form_Values {
	answers := make([][]string, len(q.items), context.temp_allocator)
	for item, i in q.items do answers[i] = item.default
	return {answers = answers}
}

@(private = "file")
answer_values :: proc(value: json.Value) -> ([]string, bool) {
	#partial switch v in value {
	case nil, json.Null: return nil, true
	case json.String:
		out := make([]string, 1, context.temp_allocator)
		out[0] = string(v)
		return out, true
	case json.Array:
		values, failure := string_list(v, "answer")
		return values, failure == ""
	}
	return nil, false
}

// A client's reply {answer, more?, notes?}: answer and each of more a string, a list of
// strings or null.
@(private = "file")
decode_values :: proc(q: Question, data: json.Object) -> (values: Form_Values, failure: string) {
	answers := make([][]string, len(q.items), context.temp_allocator)
	ok: bool
	if answers[0], ok = answer_values(data["answer"]); !ok do return {}, "an answer is a string or a list of strings"
	#partial switch more in data["more"] {
	case nil, json.Null:
	case json.Array:
		if len(more) > len(q.items) - 1 do return {}, "the reply answers more questions than the form asks"
		for e, i in more do if answers[i + 1], ok = answer_values(e); !ok do return {}, "an answer is a string or a list of strings"
	case: return {}, "more is a list of answers"
	}
	#partial switch notes in data["notes"] {
	case nil, json.Null:
	case json.Array:
		if len(notes) > MAX_NOTES do return {}, "too many notes"
		out := make([]Note, len(notes), context.temp_allocator)
		for e, i in notes {
			n, is_object := e.(json.Object)
			choice, choice_ok := n["choice"].(json.String)
			note, note_ok := n["note"].(json.String)
			item := -1
			#partial switch at in n["item"] {
			case json.Float: if at == f64(int(at)) do item = int(at)
			case json.Integer: item = int(at)
			}
			if !is_object || !choice_ok || !note_ok || item < 0 do return {}, "a note is {item, choice, note}"
			out[i] = {item, string(choice), string(note)}
		}
		values.notes = out
	case: return {}, "notes is a list"
	}
	values.answers = answers
	return
}

// Whether values answer every question of q and their notes fit (Rust's check_values).
@(private = "file")
check_values :: proc(q: Question, values: Form_Values) -> string {
	for item, i in q.items do if why := check_answer(item, values.answers[i]); why != "" {
		return why if len(q.items) == 1 else fmt.tprintf("question %d: %s", i + 1, why)
	}
	for n in values.notes {
		if n.item >= len(q.items) do return fmt.tprintf("a note names question %d the form does not ask", n.item)
		if !has_choice(q.items[n.item], n.choice) do return fmt.tprintf("a note names %q, which is not one of the choices", n.choice)
		if strings.trim_space(n.note) == "" || utf8.rune_count_in_string(n.note) > MAX_NOTE_CHARS {
			return fmt.tprintf("a note is 1 to %d characters", MAX_NOTE_CHARS)
		}
	}
	return ""
}

// The client's reply checked against the question: "" when it fits.
check_reply :: proc(q: Question, reply: string) -> string {
	parsed, err := json.parse_string(reply, .JSON, allocator = context.temp_allocator)
	data, ok := parsed.(json.Object)
	if err != nil || !ok do return "malformed answer"
	values, failure := decode_values(q, data)
	if failure != "" do return failure
	return check_values(q, values)
}

// How a question asked through the host settled, as the cell reads it. Only an answered
// settlement that fits the question the cell asked carries the client's values; timed_out
// and no_user carry the recommended answers; anything else is declined.
settle_ask :: proc(q: Question, settlement: string) -> string {
	parsed, err := json.parse_string(settlement, .JSON, allocator = context.temp_allocator)
	data, ok := parsed.(json.Object)
	if err != nil || !ok do return reply_json("declined", {})
	status, _ := data["status"].(json.String)
	switch string(status) {
	case "answered":
		if answer := data["answer"]; answer == nil do return reply_json("declined", {})
		else if _, null := answer.(json.Null); null do return reply_json("declined", {})
		values, failure := decode_values(q, data)
		if failure != "" || check_values(q, values) != "" do return reply_json("declined", {})
		return reply_json("answered", values)
	case "timed_out", "no_user": return reply_json(string(status), defaults(q))
	case "cancelled", "interrupted": return reply_json(string(status), {})
	case "refused":
		why, _ := data["error"].(json.String)
		return refused_json(string(why) if why != "" else "refused")
	}
	return reply_json("declined", {})
}

// When nobody can be asked.
no_user_reply :: proc(q: Question) -> string {
	return reply_json("no_user", defaults(q))
}

// One typed line as the answer to item (the terminal's, the line client's and the TUI's
// syntax): a choice by its number, value or label, or the user's own words; several choices
// separated by commas; y/n for yes/no; y, n or s per card for a deck. Text after '#' on a
// choice question is a note on the (first) choice answered.
parse_line :: proc(item: Question_Item, line: string) -> (answer: []string, note: string, failure: string) {
	text := strings.trim_space(line)
	if item.kind == .Single || item.kind == .Multi {
		if at := strings.index_byte(text, '#'); at >= 0 {
			note = strings.trim_space(text[at + 1:])
			text = strings.trim_space(text[:at])
		}
	}
	pick :: proc(item: Question_Item, token: string) -> string {
		if n, ok := strconv.parse_int(token, 10); ok && 1 <= n && n <= len(item.choices) do return item.choices[n - 1].value
		for c in item.choices do if c.value == token do return c.value
		for c in item.choices {
			if strings.equal_fold(c.value, token) || (c.label != "" && strings.equal_fold(c.label, token)) do return c.value
		}
		return token
	}
	tokens :: proc(text: string) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		for t in strings.fields(strings.trim_space(text), context.temp_allocator) {
			for part in strings.split(t, ",", context.temp_allocator) do if part != "" do append(&out, part)
		}
		return out[:]
	}
	out := make([dynamic]string, context.temp_allocator)
	switch item.kind {
	case .Text: append(&out, text)
	case .Single: append(&out, pick(item, text))
	case .Multi:
		for part in strings.split(text, ",", context.temp_allocator) {
			value := pick(item, strings.trim_space(part))
			if strings.trim_space(part) == "" do continue
			seen := false
			for v in out do seen = seen || v == value
			if !seen do append(&out, value)
		}
	case .Yes_No:
		switch strings.to_lower(text, context.temp_allocator) {
		case "y", "yes": append(&out, "yes")
		case "n", "no": append(&out, "no")
		case: return nil, "", "answer yes or no"
		}
	case .Deck:
		for t in tokens(text) {
			switch strings.to_lower(t, context.temp_allocator) {
			case "y", "yes": append(&out, "yes")
			case "n", "no": append(&out, "no")
			case "s", "skip": append(&out, "skip")
			case: return nil, "", "answer y, n or s for each card"
			}
		}
		if len(out) != len(item.cards) do return nil, "", fmt.tprintf("answer y, n or s for each of the %d cards", len(item.cards))
	}
	if note != "" && (len(out) == 0 || !has_choice(item, out[0])) do return nil, "", "a note (after #) goes with one of the choices"
	if why := check_answer(item, out[:]); why != "" do return nil, "", why
	return out[:], note, ""
}

// The lines that show item i of q (agent text escaped by the caller).
@(private = "file")
item_text :: proc(b: ^strings.Builder, q: Question, i: int) {
	item := q.items[i]
	if len(q.items) > 1 do fmt.sbprintf(b, "  (%d/%d)\n", i + 1, len(q.items))
	for line in strings.split_lines(printable(item.text), context.temp_allocator) do fmt.sbprintf(b, "  | %s\n", line)
	for c, k in item.choices {
		fmt.sbprintf(b, "  %d) %s", k + 1, one_line(printable(c.label if c.label != "" else c.value)))
		if c.description != "" do fmt.sbprintf(b, " - %s", one_line(printable(c.description)))
		strings.write_byte(b, '\n')
	}
	for card, k in item.cards do fmt.sbprintf(b, "  card %d: %s\n", k + 1, one_line(printable(card)))
	if len(item.default) > 0 {
		shown := make([]string, len(item.default), context.temp_allocator)
		for v, k in item.default do shown[k] = one_line(printable(v))
		fmt.sbprintf(b, "  (recommended: %s)\n", strings.join(shown, ", ", context.temp_allocator))
	}
}

@(private = "file")
item_hint :: proc(item: Question_Item) -> string {
	empty := "empty takes the recommended answer" if len(item.default) > 0 else "empty declines"
	switch item.kind {
	case .Text: return fmt.tprintf("Answer (%s): ", empty)
	case .Single: return fmt.tprintf("Answer with a number or your own words, '# note' adds a note (%s): ", empty)
	case .Multi: return fmt.tprintf("Answer with numbers separated by commas, '# note' adds a note (%s): ", empty)
	case .Yes_No: return fmt.tprintf("Answer yes or no (%s): ", empty)
	case .Deck: return fmt.tprintf("Answer y, n or s for each card, in order (%s): ", empty)
	}
	return ""
}

// A cell's `ask` on the terminal (questions_to_terminal): each question in turn, under a
// header and with the agent's text escaped and indented so it cannot pass for the host's
// own prompts; a line that does not fit is asked again. The whole form shares one wait.
ask_terminal :: proc(q: Question) -> string {
	seconds := clamp(q.timeout if q.timeout > 0 else MAX_ASK_SECONDS, MIN_ASK_SECONDS, MAX_ASK_SECONDS)
	deadline := time.time_add(time.now(), time.Duration(seconds * f64(time.Second)))
	values := Form_Values{answers = make([][]string, len(q.items), context.temp_allocator)}
	notes := make([dynamic]Note, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\n[question from the agent]\n")
	if q.background != "" {
		for line in strings.split_lines(printable(q.background), context.temp_allocator) do fmt.sbprintf(&b, "  | %s\n", line)
	}
	for item, i in q.items {
		item_text(&b, q, i)
		strings.write_string(&b, item_hint(item))
		for {
			left := time.diff(time.now(), deadline)
			if left <= 0 do return reply_json("timed_out", defaults(q))
			line, status := terminal_line(strings.to_string(b), 4096, left)
			strings.builder_reset(&b)
			switch status {
			case .No_Terminal: return no_user_reply(q)
			case .Timed_Out: return reply_json("timed_out", defaults(q))
			case .Cancelled: return reply_json("cancelled", {})
			case .Answered:
			}
			if line == "" {
				if len(item.default) == 0 do return reply_json("declined", {})
				values.answers[i] = item.default
				break
			}
			answer, note, failure := parse_line(item, line)
			if failure == "" {
				values.answers[i] = answer
				if note != "" do append(&notes, Note{i, answer[0], note})
				break
			}
			fmt.sbprintf(&b, "  (%s)\n%s", failure, item_hint(item))
		}
	}
	values.notes = notes[:]
	if check_values(q, values) != "" do return reply_json("declined", {})
	return reply_json("answered", values)
}

// A cell may ask the user this many questions, and the time they take to answer is given
// back to its wall clock up to this much: asking cannot keep a cell alive indefinitely.
MAX_CELL_QUESTIONS :: 16
MAX_QUESTION_CREDIT :: 15 * time.Minute

// A cell's questions to the user so far, kept by its session across its requests, and the
// one a request is waiting on when it is asked through the host.
Asking :: struct {
	answer:   Maybe(string), // in: the user's answer through the host, on the request's second performance
	digest:   string,        // in: what that question showed; out: what a question to relay shows
	kind:     string,        // out: "confirm" (only "yes" approves) or "ask", when the host must ask
	question: string,        // out: the text the host relays
	asked:    int,           // in/out: questions this cell has asked
	credited: time.Duration, // in/out: answering time given back to this cell's clock
	asked_at: time.Time,     // in: when the host relayed the question being answered
}

// One question a request puts to the user: what the host relays, what it pins, and how it
// is asked on the terminal (returning the answer in the host's words).
User_Question :: struct {
	kind:     string, // "ask" (answered by a settlement, settle_ask) or "confirm"
	shown:    string,
	digest:   string, // a host answer applies only while the request still shows this
	changed:  string, // the refusal when it no longer does
	anywhere: bool,   // asked on the terminal outside run/chat too (a checkpoint restore)
	terminal: proc(data: rawptr) -> string,
	data:     rawptr,
}

Asked :: enum {
	Answered, Waiting, Nobody, Refused,
}

// The one way a cell's request asks the user (a cell's ask, a checkpoint restore's
// confirmation, an MCP login): through a daemon client (questions_to_host: the request
// waits, returns Waiting, and is performed again with the answer), on the terminal (under
// run/chat, or anywhere for a question that says so), or nobody. Every question the user
// is put counts against MAX_CELL_QUESTIONS, and the time spent answering is given back to
// the cell's clock up to MAX_QUESTION_CREDIT, wherever it was asked.
ask_user :: proc(asking: ^Asking, clock: ^time.Time, q: User_Question) -> (answer: string, asked: Asked, refusal: string) {
	credit :: proc(asking: ^Asking, clock: ^time.Time, since: time.Time) {
		given := clamp(time.diff(since, time.now()), 0, MAX_QUESTION_CREDIT - asking.credited)
		asking.credited += given
		clock^ = time.time_add(clock^, given)
	}
	if given, answered := asking.answer.?; answered {
		credit(asking, clock, asking.asked_at)
		if asking.digest != q.digest do return "", .Refused, q.changed
		return given, .Answered, ""
	}
	to_terminal := !questions_to_host && (questions_to_terminal || q.anywhere)
	if !questions_to_host && !to_terminal do return "", .Nobody, ""
	if asking.asked >= MAX_CELL_QUESTIONS do return "", .Refused, "too many questions to the user in one cell"
	asking.asked += 1
	if !to_terminal {
		asking.kind, asking.question, asking.digest = q.kind, q.shown, q.digest
		return "", .Waiting, ""
	}
	started := time.now()
	answer = q.terminal(q.data)
	credit(asking, clock, started)
	return answer, .Answered, ""
}

// The capability "ask": the question is checked here wherever it is asked; an answer through
// the host is checked against this question, the one the cell asked. The cell reads the
// settled reply.
ask_perform :: proc(text: string, clock: ^time.Time, asking: ^Asking) -> (bool, string) {
	q, failure := parse_question(text)
	if failure != "" do return false, failure
	terminal :: proc(data: rawptr) -> string {return ask_terminal((^Question)(data)^)}
	answer, asked, refusal := ask_user(asking, clock, {kind = "ask", shown = question_json(q), terminal = terminal, data = &q})
	switch asked {
	case .Refused: return false, refusal
	case .Waiting: return true, ""
	case .Nobody: return true, no_user_reply(q)
	case .Answered:
	}
	return true, settle_ask(q, answer)
}

// (native/ask-parse question index line) -> {:answer [..] :note s?} or {:error s}
native_ask_parse :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 3)
	text, text_ok := jbytes(argv[0])
	line, line_ok := jbytes(argv[2])
	index := int(janet_unwrap_number(argv[1])) if janet_type(argv[1]) == .Number else -1
	result := janet_table(2)
	q: Question
	failure := "malformed question"
	if text_ok do q, failure = parse_question(text)
	if failure == "" && !line_ok do failure = "an answer is a string"
	if failure == "" && !(0 <= index && index < len(q.items)) do failure = "no such question"
	if failure != "" {
		janet_table_put(result, jkeyword("error"), jstring(failure))
		return janet_wrap_table(result)
	}
	answer, note, why := parse_line(q.items[index], line)
	if why != "" {
		janet_table_put(result, jkeyword("error"), jstring(why))
		return janet_wrap_table(result)
	}
	values := janet_array(i32(len(answer)))
	for v in answer do janet_array_push(values, jstring(v))
	janet_table_put(result, jkeyword("answer"), janet_wrap_array(values))
	if note != "" do janet_table_put(result, jkeyword("note"), jstring(note))
	return janet_wrap_table(result)
}

// (native/ask-check question reply) -> nil when reply fits question, else why not
native_ask_check :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	janet_fixarity(argc, 2)
	text, text_ok := jbytes(argv[0])
	reply, reply_ok := jbytes(argv[1])
	if !text_ok || !reply_ok do return jstring("malformed answer")
	q, failure := parse_question(text)
	if failure == "" do failure = check_reply(q, reply)
	return janet_wrap_nil() if failure == "" else jstring(failure)
}
