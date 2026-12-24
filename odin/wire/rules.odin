package wire

import "base:runtime"

// How an enum's `Tool_Use` is written: `toolUse`, `tool_use` or `tool-use`.
Spelling :: enum {
	Camel,
	Snake,
	Kebab,
}

// What a type's own declaration cannot say of it.
Rule :: struct {
	// Of an enum.
	spelling: Spelling,
	// Another text an enum reads, and the name it stands for.
	also:     string,
	means:    string,
	// Of a distinct string: whether `text` is one.
	check:    proc(text: string) -> bool,
}

// Whole at the start of the program and only read from then on.
@(private = "file")
rules: [512]struct {
	type: typeid,
	rule: Rule,
}

// Gives `type` a rule. Called once for it, in an `@(init)` procedure beside the
// type's declaration.
declare :: proc "contextless" (type: typeid, rule: Rule) {
	slot := slot_of(type)
	if rules[slot].type != nil {
		runtime.panic_contextless("wire: a type has one rule")
	}
	rules[slot] = {type, rule}
}

@(private)
rule_of :: proc "contextless" (type: typeid) -> Rule {
	return rules[slot_of(type)].rule
}

// Where `type` is, or would be.
@(private = "file")
slot_of :: proc "contextless" (type: typeid) -> uint {
	hash := transmute(u64)type
	slot := uint(hash ~ (hash >> 32)) % len(rules)
	for _ in 0 ..< len(rules) {
		if rules[slot].type == nil || rules[slot].type == type {
			return slot
		}
		slot = (slot + 1) % len(rules)
	}
	runtime.panic_contextless("wire: more rules than there is room for")
}

// An Odin name as the wire has it, written into `buffer`, which has room for it.
@(private)
spelled :: proc(name: string, spelling: Spelling, buffer: []byte) -> string {
	count := 0
	upper := false
	for c in transmute([]byte)name {
		if c == '_' && spelling != .Snake {
			if spelling == .Kebab {
				buffer[count] = '-'
				count += 1
			}
			upper = spelling == .Camel
			continue
		}
		switch {
		case upper && c >= 'a' && c <= 'z':
			buffer[count] = c - 32
		case !upper && c >= 'A' && c <= 'Z':
			buffer[count] = c + 32
		case:
			buffer[count] = c
		}
		count += 1
		upper = false
	}
	return string(buffer[:count])
}
