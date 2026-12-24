/*
The commands a user types after a slash: one table for everything that offers or
runs them, and how a typed line is read against it.
*/
package commands

import "core:strings"
import "core:unicode/utf8"

import "pa:text"

// The custom rows a command that ran in a session leaves in its transcript.
COMMAND_CUSTOM_TYPE :: "session_slash_command"
COMMAND_RESULT_CUSTOM_TYPE :: "session_slash_command_result"

Runs_In :: enum {
	// The client the user is typing in.
	Client,
	// The session itself, in its order with what else it was sent.
	Session,
}

Command :: struct {
	name:           string,
	// Another name; "" when there is none.
	alias:          string,
	description:    string,
	// "" when it takes nothing.
	argument_hint:  string,
	runs_in:        Runs_In,
	// Completing the name leaves the line open for more.
	takes_argument: bool,
}

// The command called `name` or known by it, or nil.
find :: proc(name: string) -> ^Command {
	for &command in BUILTIN {
		if command.name == name || command.alias != "" && command.alias == name {
			return &command
		}
	}
	return nil
}

takes_argument :: proc(name: string) -> bool {
	command := find(name)
	// `/clear` is `/new` and nothing more.
	return command != nil && command.takes_argument && name != "clear"
}

// A typed line: `/name arguments`. The name may be no command's. Both share
// `line`.
parse_line :: proc(line: string) -> (name, arguments: string, ok: bool) {
	if !strings.has_prefix(line, "/") {
		return "", "", false
	}
	rest := line[1:]
	for r, i in rest {
		if text.is_space(r) {
			return rest[:i], text.trim(rest[i + utf8.rune_size(r):]), true
		}
	}
	return rest, "", true
}

// The name in `candidates` most like `input`, if any is like it at all.
suggestion :: proc(input: string, candidates: []string) -> (closest: string, ok: bool) {
	threshold := 1 if len(input) <= 3 else max(2, len(input) / 3)
	least := threshold + 1
	for candidate in candidates {
		if distance := edit_distance(input, candidate); distance < least {
			closest, least = candidate, distance
		}
	}
	return closest, least <= threshold
}

@(private = "file")
edit_distance :: proc(left, right: string) -> int {
	target := utf8.string_to_runes(right, context.temp_allocator)
	row := make([]int, len(target) + 1, context.temp_allocator)
	for &distance, j in row {
		distance = j
	}
	for from in left {
		diagonal := row[0]
		row[0] += 1
		for to, j in target {
			substitution := diagonal + int(from != to)
			diagonal = row[j + 1]
			row[j + 1] = min(diagonal + 1, row[j] + 1, substitution)
		}
	}
	return row[len(target)]
}

// Every name and alias, in the table's order.
names :: proc(allocator := context.allocator) -> []string {
	all := make([dynamic]string, allocator)
	for command in BUILTIN {
		append(&all, command.name)
		if command.alias != "" {
			append(&all, command.alias)
		}
	}
	return all[:]
}
