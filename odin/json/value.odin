/*
JSON as the product's wire and transcripts write it.

A `Value` is one recursive, immutable tree: every operation here builds a new
tree or reads one, and shares the parts it does not change. Objects keep the
order their keys were written in, and an integer stays an integer, because
transcripts and frames are compared byte for byte with what the Rust release
(serde_json with `preserve_order`) writes. `core:encoding/json` keeps objects in
a map, which loses that order.
*/
package json

import "core:strings"

import "pa:text"

// `nil` is JSON's null. A `u64` holds only what an `i64` cannot, so two equal
// integers always have the same variant.
Value :: union {
	bool,
	i64,
	u64,
	f64,
	string,
	Array,
	Object,
}

Array :: distinct []Value
Object :: distinct []Member

Member :: struct {
	key:   string,
	value: Value,
}

// A key's value. A `value` that is no object has no keys.
get :: proc(value: Value, key: string) -> (found: Value, ok: bool) #optional_ok {
	object := value.(Object) or_return
	for member in object {
		if member.key == key {
			return member.value, true
		}
	}
	return nil, false
}

// What the JSON Pointer `at` leads to in `value`.
pointer :: proc(value: Value, at: string) -> (found: Value, ok: bool) {
	if at == "" {
		return value, true
	}
	strings.has_prefix(at, "/") or_return
	found = value
	// Not split by an iterator: an empty last step is one too.
	for steps := at; steps != ""; {
		end := strings.index_byte(steps[1:], '/') + 1
		if end == 0 {
			end = len(steps)
		}
		step, _ := strings.replace_all(steps[1:end], "~1", "/", context.temp_allocator)
		steps = steps[end:]
		step, _ = strings.replace_all(step, "~0", "~", context.temp_allocator)
		#partial switch v in found {
		case Object:
			found = get(v, step) or_return
		case Array:
			index := text.whole_number(step) or_return
			(index < u64(len(v)) && (step == "0" || step[0] != '0')) or_return
			found = v[index]
		case:
			return nil, false
		}
	}
	return found, true
}

// `value` with `key` set to `member`, in its place if it had one. A `value` that is
// no object counts as an empty one. The object is allocated in `context.allocator`
// and shares everything else.
with :: proc(value: Value, key: string, member: Value) -> Value {
	object, _ := value.(Object)
	members := make([dynamic]Member, 0, len(object) + 1)
	append(&members, ..([]Member)(object))
	for &old in members {
		if old.key == key {
			old.value = member
			return Object(members[:])
		}
	}
	append(&members, Member{key, member})
	return Object(members[:])
}

// `value` without the member `key`; allocated as `with` does.
without :: proc(value: Value, key: string) -> Value {
	object, is_object := value.(Object)
	if !is_object {
		return value
	}
	members := make([dynamic]Member, 0, len(object))
	for member in object {
		if member.key != key {
			append(&members, member)
		}
	}
	return Object(members[:])
}

as_f64 :: proc(value: Value) -> (number: f64, ok: bool) {
	#partial switch v in value {
	case i64:
		return f64(v), true
	case u64:
		return f64(v), true
	case f64:
		return v, true
	}
	return 0, false
}

from_u64 :: proc(number: u64) -> Value {
	if number <= u64(max(i64)) {
		return i64(number)
	}
	return number
}

// Same kind and content: `1` is not `1.0`, and objects compare by key, whatever
// their order.
equal :: proc(a, b: Value) -> bool {
	switch x in a {
	case nil:
		return b == nil
	case bool:
		y, ok := b.(bool)
		return ok && x == y
	case i64:
		y, ok := b.(i64)
		return ok && x == y
	case u64:
		y, ok := b.(u64)
		return ok && x == y
	case f64:
		y, ok := b.(f64)
		return ok && x == y
	case string:
		y, ok := b.(string)
		return ok && x == y
	case Array:
		y, ok := b.(Array)
		if !ok || len(x) != len(y) {
			return false
		}
		for item, i in x {
			equal(item, y[i]) or_return
		}
		return true
	case Object:
		y, ok := b.(Object)
		if !ok || len(x) != len(y) {
			return false
		}
		for member in x {
			other := get(b, member.key) or_return
			equal(member.value, other) or_return
		}
		return true
	}
	return false
}
