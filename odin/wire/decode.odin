package wire

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:time"

import "pa:json"

// Reads `document` into `into`; false when it is not a document of that type,
// and `into` then holds no particular value. The result shares the strings of
// `document` and allocates its slices in `context.allocator`.
decode :: proc(document: json.Value, into: ^$T) -> bool {
	return decode_any(document, any{into, typeid_of(T)})
}

// `decode` into a value whose type is known only at run time.
decode_any :: proc(document: json.Value, into: any) -> bool {
	switch &v in into {
	case json.Value:
		v = document
		return true
	case json.Object:
		v = document.(json.Object) or_return
		return true
	case Null:
		return document == nil
	case Texts:
		v = decode_texts(document) or_return
		return true
	}
	type := type_info_of(into.id)
	info := runtime.type_info_base(type)
	mem.zero(into.data, type.size)
	#partial switch v in info.variant {
	case ^runtime.Type_Info_Boolean:
		(^bool)(into.data)^ = document.(bool) or_return
		return true
	case ^runtime.Type_Info_Integer:
		return decode_integer(document, into.data, type.size, v.signed)
	case ^runtime.Type_Info_Float:
		(^f64)(into.data)^ = json.as_f64(document) or_return
		return true
	case ^runtime.Type_Info_String:
		text := document.(string) or_return
		(^string)(into.data)^ = text
		check := rule_of(into.id).check
		return check == nil || check(text)
	case ^runtime.Type_Info_Enum:
		value := enum_value(type, document.(string) or_return) or_return
		mem.copy(into.data, &value, type.size)
		return true
	case ^runtime.Type_Info_Enumerated_Array:
		for member in document.(json.Object) or_return {
			index := int((enum_value(v.index, member.key) or_return) - v.min_value)
			at := rawptr(uintptr(into.data) + uintptr(index * v.elem_size))
			decode_any(member.value, any{at, v.elem.id}) or_return
		}
		return true
	case ^runtime.Type_Info_Slice:
		items := document.(json.Array) or_return
		return decode_items(([]json.Value)(items), into, v)
	case ^runtime.Type_Info_Union:
		return decode_union(document, into, v)
	case ^runtime.Type_Info_Struct:
		return decode_struct(document, into.data, v, v, .Itself)
	}
	fmt.panicf("wire: %v is not a wire type", into.id)
}

@(private = "file")
decode_items :: proc(items: []json.Value, into: any, type: ^runtime.Type_Info_Slice) -> bool {
	data, _ := mem.alloc(len(items) * type.elem_size, type.elem.align)
	for item, i in items {
		at := rawptr(uintptr(data) + uintptr(i * type.elem_size))
		decode_any(item, any{at, type.elem.id}) or_return
	}
	(^runtime.Raw_Slice)(into.data)^ = {data, len(items)}
	return true
}

// Sorted by name, as the Rust release's maps are.
@(private = "file")
decode_texts :: proc(document: json.Value) -> (texts: Texts, ok: bool) {
	object := document.(json.Object) or_return
	texts = make(Texts, len(object))
	for member, i in object {
		texts[i] = {member.key, member.value.(string) or_return}
	}
	slice.sort_by(([]Text)(texts), proc(a, b: Text) -> bool {return a.name < b.name})
	return texts, true
}

@(private = "file")
enum_value :: proc(
	type: ^runtime.Type_Info,
	text: string,
) -> (
	value: runtime.Type_Info_Enum_Value,
	ok: bool,
) {
	rule := rule_of(type.id)
	name := rule.means if rule.also != "" && rule.also == text else text
	info := runtime.type_info_base(type).variant.(^runtime.Type_Info_Enum)
	for candidate, i in info.names {
		buffer: [128]byte
		if spelled(candidate, rule.spelling, buffer[:]) == name {
			return info.values[i], true
		}
	}
	return 0, false
}

@(private = "file")
decode_integer :: proc(document: json.Value, into: rawptr, size: int, signed: bool) -> bool {
	number: i128
	#partial switch v in document {
	case i64:
		number = i128(v)
	case u64:
		number = i128(v)
	case:
		return false
	}
	bits := uint(size * 8)
	low := -(i128(1) << (bits - 1)) if signed else 0
	high := i128(1) << (bits - 1 if signed else bits)
	#assert(ODIN_ENDIAN == .Little)
	mem.copy(into, &number, size)
	return low <= number && number < high
}

@(private = "file")
decode_union :: proc(
	document: json.Value,
	into: any,
	type: ^runtime.Type_Info_Union,
) -> bool {
	if document == nil && is_maybe(type_info_of(into.id)) {
		return true
	}
	claimed := false
	for variant in type.variants {
		is_tagged, fits, takes_failures := claim(document, variant.id)
		if is_tagged && !fits || claimed && !takes_failures {
			continue
		}
		read: bool
		if info, is_struct := struct_info(variant.id); is_struct && variant.id != Null {
			read = decode_struct(document, into.data, info, info, .Variant)
		} else {
			read = decode_any(document, any{into.data, variant.id})
		}
		if read {
			reflect.set_union_variant_type_info(into, variant)
			return true
		}
		claimed |= fits
	}
	return false
}

// What `variant`'s blank fields say of a document.
@(private = "file")
claim :: proc(
	document: json.Value,
	variant: typeid,
) -> (
	is_tagged, fits, takes_failures: bool,
) {
	info, is_struct := struct_info(variant)
	if !is_struct {
		return
	}
	marks, _ := marks_of(info)
	takes_failures = marks.takes_failures
	for i in 0 ..< info.field_count {
		if info.names[i] != "_" {
			continue
		}
		field := field_of(nil, info, i, nil)
		if .Constant in field.options {
			text, _ := json.get(document, field.key).(string)
			is_tagged = true
			fits = text == field.constant
		}
	}
	return
}

// `root` is the struct that `type` is, or is flattened into.
@(private = "file")
decode_struct :: proc(
	document: json.Value,
	at: rawptr,
	type, root: ^runtime.Type_Info_Struct,
	role: Role,
) -> bool {
	object := document.(json.Object) or_return
	for i in 0 ..< type.field_count {
		buffer: [128]byte
		field := field_of(at, type, i, buffer[:])
		if .Flatten in field.options {
			if field.value.id == json.Value {
				(^json.Value)(field.value.data)^ = others(object, root, role)
			} else if embedded, is_struct := struct_info(field.value.id); is_struct {
				decode_struct(document, field.value.data, embedded, root, role) or_return
			} else {
				decode_any(document, field.value) or_return
			}
			continue
		}
		if .Constant in field.options {
			// The union has looked at it.
			continue
		}
		if .Marks in field.options {
			marks, _ := marks_of(type)
			(!marks.is_closed || len(others(object, root, role).(json.Object)) == 0) or_return
			continue
		}
		value, found := json.get(document, field.key)
		switch {
		case value == nil && .Omit in field.options && reflect.is_union(type.types[i]):
			// As if left out.
		case !found:
			(field.options & MAY_BE_MISSING != {}) or_return
			if .Clock in field.options {
				(^u64)(field.value.data)^ = u64(time.time_to_unix_nano(time.now()) / 1e6)
			}
		case .Lenient in field.options:
			if !decode_any(value, field.value) {
				mem.zero(field.value.data, type.types[i].size)
			}
		case .Single in field.options:
			info := type_info_of(field.value.id)
			items := []json.Value{value}
			decode_items(
				items,
				field.value,
				runtime.type_info_base(info).variant.(^runtime.Type_Info_Slice),
			) or_return
		case:
			decode_any(value, field.value) or_return
		}
	}
	return true
}

// The members of `object` that no field of `type` names.
@(private = "file")
others :: proc(object: json.Object, type: ^runtime.Type_Info_Struct, role: Role) -> json.Value {
	rest: [dynamic]json.Member
	for member in object {
		if !names_member(type, member.key, role) {
			append(&rest, member)
		}
	}
	return json.Object(rest[:])
}
