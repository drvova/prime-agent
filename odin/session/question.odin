package session

import "core:fmt"
import "core:strings"

import "pa:wire"

QUESTION_OPEN_EVENT :: "question_open"
QUESTION_CLOSED_EVENT :: "question_closed"
// What a client that can answer questions says it can do.
QUESTIONS_CAPABILITY :: "user_questions"

// The answers of a yes-or-no question and of a card, which may also be skipped.
YES :: "yes"
NO :: "no"
SKIP :: "skip"

Question_Kind :: enum {
	Text,
	Single,
	Multi,
	Yes_No,
	// Cards, each answered yes, no or skip.
	Deck,
}

// A choice with nothing beside its value is given as the value alone.
Choice :: union {
	string,
	Described_Choice,
}

Described_Choice :: struct {
	value:       string,
	label:       Maybe(string),
	description: Maybe(string),
}

described :: proc(choice: Choice) -> Described_Choice {
	switch c in choice {
	case string:
		return {value = c}
	case Described_Choice:
		return c
	}
	return {}
}

Question_Item :: struct {
	key:         Maybe(string),
	text:        string,
	kind:        Question_Kind,
	choices:     []Choice `wire:",omit"`,
	default:     []string `wire:",omit"`,
	allow_other: bool `wire:",omit"`,
	cards:       []string `wire:",omit"`,
}

// A form. Its first question's fields are the form's own, so a form of one is
// written as the single question an earlier release knows.
Question :: struct {
	id:              string,
	using first:     Question_Item,
	more:            []Question_Item `wire:",omit"`,
	// Why it is asked.
	question_context: Maybe(string) `wire:"context"`,
	timeout_seconds: Maybe(u64),
	expires_at_ms:   Maybe(u64),
}

// The question at `index`, or nil.
question_item :: proc(question: ^Question, index: int) -> ^Question_Item {
	switch {
	case index == 0:
		return &question.first
	case 0 < index && index <= len(question.more):
		return &question.more[index - 1]
	}
	return nil
}

has_choice :: proc(item: Question_Item, value: string) -> bool {
	for choice in item.choices {
		if described(choice).value == value {
			return true
		}
	}
	return false
}

// `data` is base64.
Note_Image :: struct {
	mime_type: string,
	data:      string,
}

// What the user wrote on a choice.
Choice_Note :: struct {
	item:          u64,
	choice:        string,
	note:          string,
	images:        []Note_Image `wire:",omit"`,
	// In a draft: images sent before, by the handle they were sent with.
	image_handles: []string `wire:"image_handles,omit"`,
}

Form_Values :: struct {
	answer: []string,
	// The answers of the form's other questions.
	more:   [][]string `wire:",omit"`,
	notes:  []Choice_Note `wire:",omit"`,
}

form_answer :: proc(values: Form_Values, index: int) -> []string {
	switch {
	case index == 0:
		return values.answer
	case 0 < index && index <= len(values.more):
		return values.more[index - 1]
	}
	return nil
}

Question_Reply :: union {
	Answered,
	Declined,
	Interrupted,
	Draft,
	Attach_Note_Image,
	Release_Note_Image,
}

Answered :: struct {
	_:            struct {} `wire:"status,const=answered"`,
	using values: Form_Values,
}

Declined :: struct {
	_: struct {} `wire:"status,const=declined"`,
}

// The user stopped the turn instead, with this filled in.
Interrupted :: struct {
	_:            struct {} `wire:"status,const=interrupted"`,
	using values: Form_Values,
}

// What is filled in so far of a form whose time may run out.
Draft :: struct {
	_:            struct {} `wire:"status,const=draft"`,
	using values: Form_Values,
}

// An image, sent once as it is attached, that later drafts name by its handle.
Attach_Note_Image :: struct {
	_:      struct {} `wire:"status,const=attach_note_image"`,
	handle: string,
	image:  Note_Image,
}

Release_Note_Image :: struct {
	_:      struct {} `wire:"status,const=release_note_image"`,
	handle: string,
}

// How a question ended.
Question_Status :: enum {
	Answered,
	Declined,
	Timed_Out,
	No_User,
	Cancelled,
	Interrupted,
}

// The most an image the user attaches may hold, in bytes.
MAX_ATTACHED_IMAGE_BYTES :: 20 * 1024 * 1024

// How many bytes `image` holds, told by the length of its text.
image_bytes :: proc(image: Note_Image) -> int {
	padding := len(image.data) - len(strings.trim_right(image.data, "="))
	return max(len(image.data) / 4 * 3 - padding, 0)
}

image_size_text :: proc(bytes: u64, allocator := context.allocator) -> string {
	KB :: 1024
	MB :: 1024 * KB
	if bytes < MB {
		return fmt.aprintf("%d KB", (bytes + KB - 1) / KB, allocator = allocator)
	}
	tenths := bytes * 10 / MB
	return fmt.aprintf("%d.%d MB", tenths / 10, tenths % 10, allocator = allocator)
}

image_too_large :: proc(bytes: u64, allocator := context.allocator) -> string {
	return fmt.aprintf(
		"Image too large: %s (limit %s).",
		image_size_text(bytes, context.temp_allocator),
		image_size_text(MAX_ATTACHED_IMAGE_BYTES, context.temp_allocator),
		allocator = allocator,
	)
}

NOTIFICATION_EVENT :: "kernel_notification"

// What a session tells its user without waiting for an answer.
Notification :: struct {
	message: string,
	level:   enum {
		Info,
		Success,
		Warning,
		Error,
	},
}

@(init, private)
declare_question_rules :: proc "contextless" () {
	wire.declare(Question_Kind, {spelling = .Snake})
	wire.declare(Question_Status, {spelling = .Snake})
}
