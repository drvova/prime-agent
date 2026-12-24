package providers

import "core:strings"
import "core:unicode/utf8"

/*
Whether `said` has `phrase` in it. In a phrase

	`#`  stands for a number
	`~`  for a space or an underscore
	`?`  for one character or none
	`*`  for the rest of a line, or some of it

and the rest for itself.
*/
@(private)
says :: proc(said, phrase: string) -> bool {
	for i in 0 ..= len(said) {
		if starts_with(said[i:], phrase) {
			return true
		}
	}
	return false
}

@(private)
says_any :: proc(said: string, phrases: []string) -> bool {
	for phrase in phrases {
		if says(said, phrase) {
			return true
		}
	}
	return false
}

@(private = "file")
starts_with :: proc(said, phrase: string) -> bool {
	said, phrase := said, phrase
	for phrase != "" {
		glyph := phrase[0]
		phrase = phrase[1:]
		switch glyph {
		case '#':
			rest := strings.trim_left(said, "0123456789")
			if len(rest) == len(said) {
				return false
			}
			said = rest
		case '~':
			if said == "" || said[0] != ' ' && said[0] != '_' {
				return false
			}
			said = said[1:]
		case '?':
			if starts_with(said, phrase) {
				return true
			}
			_, size := utf8.decode_rune(said)
			if size == 0 || said[0] == '\n' {
				return false
			}
			said = said[size:]
		case '*':
			line, _, _ := strings.partition(said, "\n")
			return says(line, phrase)
		case:
			if said == "" || said[0] != glyph {
				return false
			}
			said = said[1:]
		}
	}
	return true
}
