/*
Product telemetry: the events the product may send, the client that delivers
them, and where they go.

The catalog is the privacy contract. It declares every event with every
property it may carry, and `sanitize` puts each event through its declaration
before any sink sees it: a property nobody declared is dropped, and a value
outside its kind is replaced or dropped. A `Value` holds primitives only, so no
prompt, path or tool text has a way in.
*/
package telemetry

import "core:fmt"
import "core:log"
import "core:strings"
import "core:unicode/utf8"

// The version of the events, sent with each. An added property does not raise it.
SCHEMA_VERSION :: 2
// Raised by an added or changed property rule.
SCHEMA_REVISION :: 3

// What `sanitize` makes of a null.
Null :: enum {
	Dropped,
	Kept,
}

// One of `words` (separated by spaces); anything else reads as `fallback`.
Choice :: struct {
	words:    string,
	fallback: string,
}

// A `Choice` that keeps a null.
Nullable_Choice :: distinct Choice

// An integer of at least 0, lowered to `max`. A fraction is dropped.
Whole :: struct {
	max:  i64,
	null: Null,
}

// A number of at least 0, lowered to `max`. A negative fraction reads as 0.
Percent :: struct {
	max: i64,
}

// US dollars: a number of at least 0, or null when unknown.
Cost :: struct {}

Boolean :: struct {}

Uuid :: struct {}

Version :: struct {}

// Text cut to `max` bytes, never inside a character.
Text :: struct {
	max: int,
}

Timings_Map :: struct {}

Kind :: union {
	Choice,
	Nullable_Choice,
	Whole,
	Percent,
	Cost,
	Boolean,
	Uuid,
	Version,
	Text,
	Timings_Map,
}

COUNT :: Whole{1_000_000, .Dropped}
TOKENS :: Whole{1_000_000_000_000, .Dropped}
// Milliseconds, up to a year; null when the span never ended.
DURATION :: Whole{31_536_000_000, .Kept}

@(private = "file")
COST_MAX :: 1_000_000.0
@(private = "file")
VERSION_MAX :: 64

// `Required` says an event without the property is malformed. `sanitize`
// reports that to the log and invents nothing.
Presence :: enum {
	Optional,
	Required,
}

Property_Rule :: struct {
	key:      string,
	kind:     Kind,
	presence: Presence,
}

// The keys that `pattern` spells when each `*` stands for any word of the
// vocabulary at its place in `words`.
Family :: struct {
	pattern: string,
	words:   []string,
	kind:    Kind,
}

Event_Rule :: struct {
	name:       string,
	properties: []Property_Rule,
	families:   []Family,
}

FEATURE_KEY :: "feature_*_*_count"
INPUT_KEY :: "input_*"

// The properties every event carries (`base_properties`).
@(rodata)
base_rules := []Property_Rule {
	{"version", Version{}, .Optional},
	{"schema_version", COUNT, .Required},
	{"schema_revision", Whole{10_000, .Dropped}, .Optional},
	{"build_channel", Choice{BUILD_CHANNELS, "unknown"}, .Optional},
	{"workload_origin", Choice{WORKLOAD_ORIGINS, "unknown"}, .Optional},
	{"os_family", Text{32}, .Optional},
	{"architecture", Text{32}, .Optional},
	{"install_method", Text{32}, .Optional},
	{"execution_mode", Text{32}, .Optional},
	{"libc", Choice{"glibc musl none unknown", "unknown"}, .Optional},
	{"libc_version", Text{32}, .Optional},
	{
		"cpu_baseline",
		Choice{"avx2 no_avx2 avx2_assumed not_applicable unknown", "unknown"},
		.Optional,
	},
	{"os_release", Text{64}, .Optional},
	{"os_product_version", Text{32}, .Optional},
}

// The declaration of the event `name`.
lookup :: proc(name: string) -> (rule: ^Event_Rule, ok: bool) {
	groups := [?][]Event_Rule {
		session_events,
		lifecycle_events,
		client_events,
		capability_events_before_session_end,
		capability_events_after_session_end,
	}
	for group in groups {
		for &event in group {
			if event.name == name {
				return &event, true
			}
		}
	}
	return nil, false
}

// The counter for one outcome of one feature, which `pattern` and vocabularies
// of `FEATURE_KEY` spell; false for a feature or an outcome they do not name.
feature_outcome_key :: proc(
	feature, outcome: string,
	allocator := context.allocator,
) -> (
	key: string,
	ok: bool,
) {
	(has_word(FEATURE_NAMES, feature) && has_word(FEATURE_OUTCOMES, outcome)) or_return
	return fmt.aprintf("feature_%s_%s_count", feature, outcome, allocator = allocator), true
}

// What the keys for one input stage begin with; false for a stage that
// `INPUT_STAGES` does not name.
input_stage_key :: proc(
	stage: string,
	allocator := context.allocator,
) -> (
	key: string,
	ok: bool,
) {
	has_word(INPUT_STAGES, stage) or_return
	return strings.concatenate({"input_", stage}, allocator), true
}

// `properties` as the event `name` may carry them, in a slice of its own that
// shares their text. An event the catalog does not have keeps its properties.
sanitize :: proc(
	name: string,
	properties: []Property,
	allocator := context.allocator,
) -> []Property {
	kept := make([dynamic]Property, 0, len(properties), allocator)
	rule, known := lookup(name)
	for property in properties {
		if !known {
			append(&kept, property)
			continue
		}
		kind, declared := kind_of(rule, property.key)
		value, valid := normalize(kind, property.value)
		if declared && valid {
			append(&kept, Property{property.key, value})
		} else {
			log.debugf("telemetry: %q may not carry this %q", name, property.key)
		}
	}
	if known {
		rules: for required in rule.properties {
			if required.presence == .Optional {
				continue
			}
			for property in kept {
				if property.key == required.key {
					continue rules
				}
			}
			log.debugf("telemetry: %q lacks %q", name, required.key)
		}
	}
	return kept[:]
}

// How the event may carry `key`. A base property keeps its own rule, whatever
// the event says of it.
@(private)
kind_of :: proc(rule: ^Event_Rule, key: string) -> (kind: Kind, ok: bool) {
	for rules in ([?][]Property_Rule{base_rules, rule.properties}) {
		for property in rules {
			if property.key == key {
				return property.kind, true
			}
		}
	}
	for family in rule.families {
		if spells(family.pattern, family.words, key) {
			return family.kind, true
		}
	}
	return nil, false
}

@(private = "file")
spells :: proc(pattern: string, words: []string, key: string) -> bool {
	if len(words) == 0 {
		return pattern == key
	}
	head, _, tail := strings.partition(pattern, "*")
	strings.has_prefix(key, head) or_return
	rest := key[len(head):]
	vocabulary := words[0]
	for word in strings.fields_iterator(&vocabulary) {
		if strings.has_prefix(rest, word) && spells(tail, words[1:], rest[len(word):]) {
			return true
		}
	}
	return false
}

@(private = "file")
has_word :: proc(words, word: string) -> bool {
	words := words
	for candidate in strings.fields_iterator(&words) {
		if candidate == word {
			return true
		}
	}
	return false
}

// `value` as `kind` allows it; false when the property must go.
@(private = "file")
normalize :: proc(kind: Kind, value: Value) -> (kept: Value, ok: bool) {
	switch k in kind {
	case nil:
		return nil, false
	case Choice:
		word, is_text := value.(string)
		return is_text && has_word(k.words, word) ? word : k.fallback, true
	case Nullable_Choice:
		if value == nil {
			return nil, true
		}
		return normalize(Choice(k), value)
	case Whole:
		if value == nil {
			return nil, k.null == .Kept
		}
		number := value.(i64) or_return
		return min(number, k.max), number >= 0
	case Percent:
		if number, whole := value.(i64); whole {
			return min(number, k.max), number >= 0
		}
		number := value.(f64) or_return
		return clamp_fraction(number, f64(k.max)), true
	case Cost:
		#partial switch number in value {
		case nil:
			return nil, true
		case i64:
			return clamp_fraction(f64(number), COST_MAX), true
		case f64:
			return clamp_fraction(number, COST_MAX), true
		}
		return nil, false
	case Boolean:
		return value.(bool)
	case Uuid:
		text := value.(string) or_return
		return text, is_uuid(text)
	case Version:
		text := value.(string) or_return
		return cut(text, VERSION_MAX), true
	case Text:
		text := value.(string) or_return
		return cut(text, k.max), true
	case Timings_Map:
		return value.(Timings)
	}
	return nil, false
}

// Not a number and the infinities read as 0, as a negative number does.
@(private = "file")
clamp_fraction :: proc(number, limit: f64) -> f64 {
	return number >= 0 && number - number == 0 ? min(number, limit) : 0
}

@(private = "file")
cut :: proc(text: string, limit: int) -> string {
	if len(text) <= limit {
		return text
	}
	end := limit
	for end > 0 && !utf8.rune_start(text[end]) {
		end -= 1
	}
	return text[:end]
}

// Whether `text` is written as a UUID is: 32 hex digits, dashed 8-4-4-4-12.
@(private)
is_uuid :: proc(text: string) -> bool {
	(len(text) == 36) or_return
	for c, i in transmute([]byte)text {
		switch i {
		case 8, 13, 18, 23:
			(c == '-') or_return
		case:
			switch c {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
			case:
				return false
			}
		}
	}
	return true
}
