/*
Replays, in a package's test, what the Rust release made of the documents of its
types: `testdata/documents.json` has, by type, documents and one letter for each
change of one member of each (`record_documents` in the crate's history made it).

	`=`  read, and written back as it was
	`-`  written back without the member
	`x`  refused
	`~`  written back as the next of `changed` says
*/
package recorded

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

import "pa:json"
import "pa:wire"

Case :: struct {
	document: json.Value,
	// It is there for another value of an enum, and no change of it was tried.
	once:     bool `wire:",omit"`,
	// Left out for a document that was refused.
	written:  Maybe(string),
	// Of each member, what became of each change; of "", of the whole document.
	answers:  json.Value,
	changed:  []json.Value,
}

// Where a type is known to answer otherwise than the Rust release did.
Difference :: struct {
	type:     string,
	// Which of the type's documents, or `ANY` for one or more.
	document: int,
	member:   string,
	// The answers here; `!` is one that is written back as something else than
	// `changed` says. Of the member `written`, the text.
	answers:  string,
}

ANY :: -1

@(private)
REPLACEMENTS := [?]json.Value {
	nil,
	true,
	i64(-1),
	1.5,
	i64(1 << 32),
	"x",
	json.Object{},
}

/*
Reads and writes each document as the type of its name. `types` has one for every
name of the recording; a name's part after `#` tells apart Rust types that are one
type here. Each of `differences` has to be there, and nothing else may differ,
but that the Rust release wrote the documents of the types in `restated` with their
members in another order, or with a member twice, of which a reader takes the last.
*/
replay :: proc(
	t: ^testing.T,
	recording: string,
	types: []typeid,
	differences: []Difference = {},
	restated: []string = {},
	loc := #caller_location,
) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	document, err := json.parse(recording)
	testing.expect_value(t, err, nil, loc)
	met := make([]bool, len(differences))
	for member in document.(json.Object) {
		name, _, _ := strings.partition(member.key, "#")
		type: typeid
		for candidate in types {
			if type_info_of(candidate).variant.(^runtime.Type_Info_Named).name == name {
				type = candidate
			}
		}
		if type == nil {
			testing.expectf(t, false, "%s is not among the types", name, loc = loc)
			continue
		}
		for recorded, index in member.value.(json.Array) {
			answer: Case
			testing.expect(t, wire.decode(recorded, &answer), member.key, loc = loc)
			replay := Replay{t, loc, type, member.key, index, differences, restated, met}
			replay_case(&replay, answer)
		}
	}
	for difference, i in differences {
		testing.expectf(t, met[i], "no longer differs: %v", difference, loc = loc)
	}
}

@(private)
Replay :: struct {
	t:           ^testing.T,
	loc:         runtime.Source_Code_Location,
	type:        typeid,
	name:        string,
	document:    int,
	differences: []Difference,
	restated:    []string,
	met:         []bool,
}

@(private)
replay_case :: proc(replay: ^Replay, answer: Case) {
	written := ""
	if read, is_read := read_as(replay.type, answer.document); is_read {
		written = json.to_string(read)
		if timeless := without_now(read); !json.equal(timeless, read) {
			written = json.to_string(timeless)
		}
	}
	expected := answer.written.? or_else ""
	if slice.contains(replay.restated, replay.name) {
		as_expected, _ := json.parse(expected)
		if as_written, err := json.parse(written); err == nil && same(once_each(as_expected), as_written) {
			written = expected
		}
	}
	compare(replay, "written", expected, written, "")

	changed := answer.changed
	for member in answer.answers.(json.Object) {
		letters := member.value.(string)
		here := make([]byte, len(letters))
		told := strings.builder_make()
		for i in 0 ..< len(letters) {
			document := change(answer.document, member.key, i)
			expected: json.Value
			if letters[i] == '~' {
				expected, changed = changed[0], changed[1:]
			}
			difference: json.Value
			here[i], difference = answer_to(replay.type, member.key, document)
			if here[i] == '~' && letters[i] == '~' && !same(difference, expected) {
				here[i] = '!'
			}
			if here[i] != letters[i] {
				fmt.sbprintf(
					&told,
					"\n  %s\n    becomes %s\n    not     %s",
					json.to_string(document),
					json.to_string(difference),
					json.to_string(expected),
				)
			}
		}
		compare(replay, member.key, letters, string(here), strings.to_string(told))
	}
}

// The `index`th change of a member of the document, or, with no name, of the whole.
@(private)
change :: proc(document: json.Value, member: string, index: int) -> json.Value {
	if member == "" {
		return REPLACEMENTS[index]
	}
	original, was_there := json.get(document, member)
	switch {
	case !was_there:
		return json.with(document, member, json.Object(slice.clone([]json.Member{{"x", i64(1)}})))
	case index == 0:
		return json.without(document, member)
	case index <= len(REPLACEMENTS):
		return json.with(document, member, REPLACEMENTS[index - 1])
	}
	return json.with(document, member, zero_of(original))
}

@(private)
answer_to :: proc(
	type: typeid,
	member: string,
	document: json.Value,
) -> (
	letter: byte,
	difference: json.Value,
) {
	read, is_read := read_as(type, document)
	if !is_read {
		return 'x', nil
	}
	if same(read, document) {
		return '=', nil
	}
	difference = without_now(difference_of(document, read))
	is_dropped := json.equal(difference, json.Array{json.Array{member}})
	return '-' if member != "" && is_dropped else '~', difference
}

@(private)
compare :: proc(replay: ^Replay, member, expected, here, told: string) {
	if here == expected {
		return
	}
	for difference, i in replay.differences {
		is_it := difference.document == ANY || difference.document == replay.document
		if is_it && difference == {replay.name, difference.document, member, here} {
			replay.met[i] = true
			return
		}
	}
	testing.expectf(
		replay.t,
		false,
		"%s %d %q is\n    %s\nnot %s%s",
		replay.name,
		replay.document,
		member,
		here,
		expected,
		told,
		loc = replay.loc,
	)
}

@(private)
zero_of :: proc(value: json.Value) -> json.Value {
	switch v in value {
	case bool:
		return false
	case i64, u64, f64:
		return i64(0)
	case string:
		return ""
	case json.Array:
		return json.Array{}
	case json.Object:
	}
	return json.Object{}
}

@(private)
read_as :: proc(type: typeid, document: json.Value) -> (read: json.Value, ok: bool) {
	info := type_info_of(type)
	data, _ := runtime.mem_alloc_bytes(info.size, info.align)
	value := any{raw_data(data), type}
	wire.decode_any(document, value) or_return
	return wire.encode(value), true
}

// Whether two documents say the same, in whatever order.
@(private)
same :: proc(a, b: json.Value) -> bool {
	#partial switch x in a {
	case json.Array:
		y, is_array := b.(json.Array)
		if !is_array || len(x) != len(y) {
			return false
		}
		for item, i in x {
			if !same(item, y[i]) {
				return false
			}
		}
		return true
	case json.Object:
		y, is_object := b.(json.Object)
		if !is_object || len(x) != len(y) {
			return false
		}
		for member in x {
			other, is_there := json.get(b, member.key)
			if !is_there || !same(member.value, other) {
				return false
			}
		}
		return true
	}
	return json.equal(a, b)
}

// Of members with one name, the last.
@(private)
once_each :: proc(value: json.Value) -> json.Value {
	#partial switch v in value {
	case json.Array:
		items := make([]json.Value, len(v))
		for item, i in v {
			items[i] = once_each(item)
		}
		return json.Array(items)
	case json.Object:
		members := make([dynamic]json.Member)
		for member, i in v {
			is_last := true
			for later in v[i + 1:] {
				is_last &&= later.key != member.key
			}
			if is_last {
				append(&members, json.Member{member.key, once_each(member.value)})
			}
		}
		return json.Object(members[:])
	}
	return value
}

// The members gone from `before`, then those of `after` that are new or others, in
// their order, as the recording has them.
@(private)
difference_of :: proc(before, after: json.Value) -> json.Value {
	old, was_object := before.(json.Object)
	new, is_object := after.(json.Object)
	if !was_object || !is_object {
		return json.Array(slice.clone([]json.Value{json.Array(slice.clone([]json.Value{"", after}))}))
	}
	found := make([dynamic]json.Value)
	for member in old {
		if _, is_there := json.get(after, member.key); !is_there {
			append(&found, json.Array(slice.clone([]json.Value{member.key})))
		}
	}
	for member in new {
		value, was_there := json.get(before, member.key)
		if !was_there || !same(value, member.value) {
			append(&found, json.Array(slice.clone([]json.Value{member.key, member.value})))
		}
	}
	return json.Array(found[:])
}

// Later than every moment in the documents, before any the tests run at.
@(private)
RUN_AFTER_MS :: 1_796_083_200_000

// A type gives a row that has no moment the one it was read at.
@(private)
without_now :: proc(value: json.Value) -> json.Value {
	#partial switch v in value {
	case i64:
		return "now" if v > RUN_AFTER_MS else value
	case json.Array:
		items := make([]json.Value, len(v))
		for item, i in v {
			items[i] = without_now(item)
		}
		return json.Array(items)
	case json.Object:
		members := make([]json.Member, len(v))
		for member, i in v {
			members[i] = {member.key, without_now(member.value)}
		}
		return json.Object(members)
	}
	return value
}
