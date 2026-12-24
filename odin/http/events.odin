package http

import "core:strings"

// A server-sent event. It stays until the next is asked for.
Event :: struct {
	// Its `event:` field.
	name: Maybe(string),
	// Its `data:` fields, a line each.
	data: string,
}

/*
Cuts a stream of text into its events. Give it a piece with `add_text`, or `end_text` once
there is no more, then take events with `next_event` until there is none.
*/
Events :: struct {
	buffer:   [dynamic]byte,
	// Where the event being read starts, its next line, and how far that was looked at.
	first:    int,
	line:     int,
	seen:     int,
	// Where its name is; 0 when it has none.
	name_at:  [2]int,
	data:     [dynamic]byte,
	has_data: bool,
	is_given: bool,
	is_ended: bool,
}

destroy_events :: proc(events: ^Events) {
	delete(events.buffer)
	delete(events.data)
}

add_text :: proc(events: ^Events, piece: string) {
	if events.is_given {
		begin_event(events)
	}
	remove_range(&events.buffer, 0, events.first)
	events.line -= events.first
	events.seen -= events.first
	if events.name_at != 0 {
		events.name_at -= events.first
	}
	events.first = 0
	append(&events.buffer, piece)
}

// What is left without a line's end is a line, and without a blank line an event.
end_text :: proc(events: ^Events) {
	events.is_ended = true
}

next_event :: proc(events: ^Events) -> (event: Event, ok: bool) {
	if events.is_given {
		begin_event(events)
	}
	for {
		line := next_line(events) or_break
		if line[0] == line[1] {
			if event, ok = event_so_far(events); ok {
				return event, true
			}
			continue
		}
		read_field(events, line)
	}
	if events.is_ended {
		return event_so_far(events)
	}
	return {}, false
}

// The lines that are not empty of the event given last, in `context.temp_allocator`.
event_lines :: proc(events: ^Events) -> string {
	lines := strings.fields_proc(string(events.buffer[events.first:events.line]), proc(r: rune) -> bool {
			return r == '\r' || r == '\n'
		}, context.temp_allocator)
	return strings.join(lines, "\n", context.temp_allocator)
}

@(private = "file")
begin_event :: proc(events: ^Events) {
	events.first = events.line
	events.name_at = 0
	events.has_data = false
	events.is_given = false
	clear(&events.data)
}

// The next line, from where to where. It ends in LF, CR LF or CR; a CR that is the last
// yet may be either.
@(private = "file")
next_line :: proc(events: ^Events) -> (line: [2]int, ok: bool) {
	bytes := events.buffer[:]
	for events.seen < len(bytes) {
		b := bytes[events.seen]
		if b != '\n' && b != '\r' {
			events.seen += 1
			continue
		}
		after := events.seen + 1
		if b == '\r' {
			if after == len(bytes) && !events.is_ended {
				return {}, false
			}
			if after < len(bytes) && bytes[after] == '\n' {
				after += 1
			}
		}
		line = {events.line, events.seen}
		events.line, events.seen = after, after
		return line, true
	}
	if events.is_ended && events.line < len(bytes) {
		line = {events.line, len(bytes)}
		events.line = len(bytes)
		return line, true
	}
	return {}, false
}

@(private = "file")
read_field :: proc(events: ^Events, line: [2]int) {
	said := string(events.buffer[line[0]:line[1]])
	field, colon, value := strings.partition(said, ":")
	value = strings.trim_prefix(value, " ")
	switch field {
	case "event":
		events.name_at = {line[1] - len(value), line[1]}
		if colon == "" {
			events.name_at[0] = line[1]
		}
	case "data":
		if events.has_data {
			append(&events.data, '\n')
		}
		events.has_data = true
		append(&events.data, value)
	}
}

@(private = "file")
event_so_far :: proc(events: ^Events) -> (event: Event, ok: bool) {
	has_name := events.name_at != 0
	if !has_name && !events.has_data {
		return {}, false
	}
	events.is_given = true
	return {
			name = string(events.buffer[events.name_at[0]:events.name_at[1]]) if has_name else nil,
			data = string(events.data[:]),
		},
		true
}
