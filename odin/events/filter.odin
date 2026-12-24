package events

import "base:runtime"
import "core:fmt"
import "core:strings"

// Which topics are meant: a topic whose level `+` stands for any one level, and
// whose last level `#` for whatever levels follow, none included.
Topic_Filter :: distinct string

// Why `text` is no filter, in `context.temp_allocator`; "" when it is one.
filter_problem :: proc(text: string) -> (problem: string) {
	if problem = levels_problem(text); problem != "" {
		return problem
	}
	before_last := text[:max(strings.last_index_byte(text, '/'), 0)]
	for level in strings.split_iterator(&before_last, "/") {
		if level == "#" {
			return fmt.tprintf("`#` is only a filter's last level: %s", quoted(text))
		}
	}
	return ""
}

filter_matches :: proc(filter: Topic_Filter, topic: Topic) -> bool {
	wanted, levels := string(filter), string(topic)
	for level in strings.split_iterator(&wanted, "/") {
		if level == "#" {
			return true
		}
		found, any_left := strings.split_iterator(&levels, "/")
		if !any_left || level != "+" && level != found {
			return false
		}
	}
	return levels == ""
}

// Named here because -vet does not see an import that only a generic type uses.
@(private = "file")
Allocator :: runtime.Allocator

// Values by topic filter, found by topic without trying every filter. What it
// holds is allocated in `allocator`, which is the context's of the first insert
// when nil.
Topic_Trie :: struct($V: typeid) {
	root:      Trie_Node(V),
	count:     int,
	allocator: Allocator,
}

@(private)
Trie_Node :: struct($V: typeid) {
	exact: map[string]^Trie_Node(V),
	any:   ^Trie_Node(V),
	// Of the filters that end here, and with `#` here.
	here:  [dynamic]V,
	rest:  [dynamic]V,
}

trie_insert :: proc(trie: ^Topic_Trie($V), filter: Topic_Filter, value: V) {
	if trie.allocator.procedure == nil {
		trie.allocator = context.allocator
	}
	context.allocator = trie.allocator
	trie.count += 1
	node := &trie.root
	levels := string(filter)
	for level in strings.split_iterator(&levels, "/") {
		switch level {
		case "#":
			append(&node.rest, value)
			return
		case "+":
			if node.any == nil {
				node.any = new(Trie_Node(V))
			}
			node = node.any
		case:
			next, known := node.exact[level]
			if !known {
				next = new(Trie_Node(V))
				node.exact[strings.clone(level)] = next
			}
			node = next
		}
	}
	append(&node.here, value)
}

// Takes out one value equal to `value` that was put in under `filter`.
trie_remove :: proc(trie: ^Topic_Trie($V), filter: Topic_Filter, value: V) -> bool {
	node := &trie.root
	held: ^[dynamic]V
	levels := string(filter)
	for level in strings.split_iterator(&levels, "/") {
		switch level {
		case "#":
			held = &node.rest
		case "+":
			node = node.any
		case:
			node = node.exact[level]
		}
		if node == nil {
			return false
		}
	}
	if held == nil {
		held = &node.here
	}
	for other, i in held {
		if other == value {
			unordered_remove(held, i)
			trie.count -= 1
			return true
		}
	}
	return false
}

// The values whose filter `topic` matches, one for each time it was put in, in
// no particular order.
trie_matches :: proc(
	trie: Topic_Trie($V),
	topic: Topic,
	allocator := context.allocator,
) -> []V {
	found := make([dynamic]V, allocator)
	root := trie.root
	collect(&root, string(topic), true, &found)
	return found[:]

	collect :: proc(node: ^Trie_Node(V), topic: string, more: bool, found: ^[dynamic]V) {
		append(found, ..node.rest[:])
		if !more {
			append(found, ..node.here[:])
			return
		}
		level, slash, rest := strings.partition(topic, "/")
		if node.any != nil {
			collect(node.any, rest, slash != "", found)
		}
		if next, known := node.exact[level]; known {
			collect(next, rest, slash != "", found)
		}
	}
}

trie_destroy :: proc(trie: ^Topic_Trie($V)) {
	context.allocator = trie.allocator
	clear_node(&trie.root)
	trie^ = {}

	clear_node :: proc(node: ^Trie_Node(V)) {
		for level, next in node.exact {
			clear_node(next)
			free(next)
			delete(level)
		}
		if node.any != nil {
			clear_node(node.any)
			free(node.any)
		}
		delete(node.exact)
		delete(node.here)
		delete(node.rest)
	}
}
