package events

import "core:fmt"
import "core:slice"
import "core:testing"

import "pa:json"
import "pa:wire"
import "pa:wire/recorded"

@(private = "file")
FUNCTIONS := []recorded.Function {
	{"topic_problem", proc(given: json.Value) -> json.Value {
			return topic_problem(given.(string))
		}},
	{"filter_problem", proc(given: json.Value) -> json.Value {
			return filter_problem(given.(string))
		}},
	{"is_live_only", proc(given: json.Value) -> json.Value {
			return is_live_only(Topic(given.(string)))
		}},
	{"filters", proc(given: json.Value) -> json.Value {
			filters := recorded.as([]Topic_Filter, recorded.item(given, 0))
			topics := recorded.as([]Topic, recorded.item(given, 1))
			trie: Topic_Trie(int)
			for filter, i in filters {
				trie_insert(&trie, filter, i)
			}
			found :: proc(trie: Topic_Trie(int), topics: []Topic) -> json.Value {
				told := make([dynamic]json.Value)
				for topic in topics {
					values := trie_matches(trie, topic)
					slice.sort(values)
					append(&told, wire.encode(values))
				}
				return json.Array(told[:])
			}
			all := found(trie, topics)
			alone := make([dynamic]json.Value)
			for topic in topics {
				values := make([dynamic]int)
				for filter, i in filters {
					if filter_matches(filter, topic) {
						append(&values, i)
					}
				}
				append(&alone, wire.encode(values))
			}
			removed := make([dynamic]bool)
			for pair in recorded.item(given, 2).(json.Array) {
				filter := recorded.as(Topic_Filter, recorded.item(pair, 0))
				value := recorded.as(int, recorded.item(pair, 1))
				append(&removed, trie_remove(&trie, filter, value))
			}
			return recorded.list(
				all,
				json.Array(alone[:]),
				removed,
				trie.count,
				found(trie, topics),
			)
		}},
	{"holds", proc(given: json.Value) -> json.Value {
			return holds(recorded.as(Predicate, recorded.item(given, 0)), recorded.item(given, 1))
		}},
	{"hops_of", proc(given: json.Value) -> json.Value {
			return i64(hops_of(recorded.as(Event, given)))
		}},
	{"caused_by", proc(given: json.Value) -> json.Value {
			caused := New_Event {
				topic   = recorded.as(Topic, recorded.item(given, 1)),
				source  = recorded.item(given, 2).(string),
				payload = recorded.item(given, 3),
				trust   = recorded.as(Trust, recorded.item(given, 4)),
			}
			event := recorded.as(Event, recorded.item(given, 0))
			return recorded.when_ok(caused_by(event, caused))
		}},
}

@(test)
functions_answer_as_the_rust_release_did :: proc(t: ^testing.T) {
	// The release escaped every character that has no form of its own in the text of a
	// refusal; here only the control characters are.
	INVISIBLE := [?]string{"\u200b", "\u00ad", "\u0301x", "\U000e0001", "\u2028"}
	others: [dynamic]recorded.Other_Answer
	defer delete(others)
	for level in INVISIBLE {
		topic := fmt.tprintf("a/%s", level)
		answer := fmt.tprintf(
			"topic level \"%s\" of \"%s\" is not letters, digits, `-`, `_`, `.`, `:`, `@` and `~`",
			level,
			topic,
		)
		context.allocator = context.temp_allocator
		given, told := json.to_string(topic), json.to_string(answer)
		append(&others, recorded.Other_Answer{"topic_problem", given, told})
		append(&others, recorded.Other_Answer{"filter_problem", given, told})
	}
	recorded.replay_calls(t, #load("testdata/calls.json"), FUNCTIONS, others[:])
}

@(test)
a_trie_gives_back_what_it_holds :: proc(t: ^testing.T) {
	trie: Topic_Trie(string)
	defer trie_destroy(&trie)
	filters := []Topic_Filter{"a/+/c", "a/b/#", "#", "a/b/c", "a/b/c"}
	for filter in filters {
		trie_insert(&trie, filter, "one")
	}
	matched := trie_matches(trie, "a/b/c")
	defer delete(matched)
	testing.expect_value(t, len(matched), len(filters))
	testing.expect(t, trie_remove(&trie, "a/b/#", "one"))
	testing.expect(t, !trie_remove(&trie, "a/b/#", "one"))
	testing.expect_value(t, trie.count, len(filters) - 1)
}
