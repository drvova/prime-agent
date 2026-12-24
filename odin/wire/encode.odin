package wire

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"

import "pa:json"

// The document of `value`: a tree allocated in `context.allocator` that shares
// the strings of `value`. Give it an arena: the tree is not freed piece by piece.
encode :: proc(value: any) -> json.Value {
	switch v in value {
	case json.Value:
		return v
	case json.Object:
		return v
	case Null:
		return nil
	case Js_Number:
		whole := i64(v) if abs(v) < 1 << 53 else 0
		return whole if Js_Number(whole) == v else f64(v)
	case Texts:
		members := make([]json.Member, len(v))
		for text, i in v {
			members[i] = {text.name, text.value}
		}
		return json.Object(members)
	}
	info := runtime.type_info_base(type_info_of(value.id))
	#partial switch v in info.variant {
	case ^runtime.Type_Info_Boolean:
		return (^bool)(value.data)^
	case ^runtime.Type_Info_Integer:
		if v.signed {
			number, _ := reflect.as_i64(value)
			return number
		}
		number, _ := reflect.as_u64(value)
		return json.from_u64(number)
	case ^runtime.Type_Info_Float:
		number, _ := reflect.as_f64(value)
		return number
	case ^runtime.Type_Info_String:
		return (^string)(value.data)^
	case ^runtime.Type_Info_Enum:
		return name_of(value)
	case ^runtime.Type_Info_Enumerated_Array:
		return encode_table(value.data, v)
	case ^runtime.Type_Info_Slice:
		raw := (^runtime.Raw_Slice)(value.data)
		return encode_items(raw.data, raw.len, v.elem)
	case ^runtime.Type_Info_Dynamic_Array:
		raw := (^runtime.Raw_Dynamic_Array)(value.data)
		return encode_items(raw.data, raw.len, v.elem)
	case ^runtime.Type_Info_Union:
		variant := reflect.get_union_variant(value)
		if variant == nil {
			return nil
		}
		// `Null` is a struct to Odin alone.
		info, is_struct := struct_info(variant.id)
		if is_struct && variant.id != Null && len(v.variants) > 1 {
			return encode_struct(variant.data, info, .Variant)
		}
		return encode(variant)
	case ^runtime.Type_Info_Struct:
		return encode_struct(value.data, v, .Itself)
	}
	fmt.panicf("wire: %v is not a wire type", value.id)
}

// The text of an enum's value, allocated in `context.allocator`.
name_of :: proc(value: any) -> string {
	name, _ := reflect.enum_name_from_value_any(value)
	return spelled(name, rule_of(value.id).spelling, make([]byte, len(name)))
}

@(private = "file")
encode_items :: proc(data: rawptr, count: int, elem: ^runtime.Type_Info) -> json.Value {
	items := make([]json.Value, count)
	for &item, i in items {
		item = encode(any{rawptr(uintptr(data) + uintptr(i * elem.size)), elem.id})
	}
	return json.Array(items)
}

@(private = "file")
encode_table :: proc(data: rawptr, type: ^runtime.Type_Info_Enumerated_Array) -> json.Value {
	members := make([dynamic]json.Member)
	names := runtime.type_info_base(type.index).variant.(^runtime.Type_Info_Enum)
	for i in 0 ..< type.count {
		elem := any{rawptr(uintptr(data) + uintptr(i * type.elem_size)), type.elem.id}
		if reflect.union_variant_typeid(elem) != nil {
			value := names.values[i]
			append(
				&members,
				json.Member{name_of(any{&value, type.index.id}), encode(elem)},
			)
		}
	}
	return json.Object(members[:])
}

@(private = "file")
encode_struct :: proc(at: rawptr, type: ^runtime.Type_Info_Struct, role: Role) -> json.Value {
	members := make([dynamic]json.Member, 0, int(type.field_count))
	unlisted: json.Object
	encode_fields(at, type, role, &members, &unlisted)
	append(&members, ..([]json.Member)(unlisted))
	return json.Object(members[:])
}

@(private = "file")
encode_fields :: proc(
	at: rawptr,
	type: ^runtime.Type_Info_Struct,
	role: Role,
	members: ^[dynamic]json.Member,
	unlisted: ^json.Object,
) {
	for i in 0 ..< type.field_count {
		field := field_of(at, type, i, make([]byte, len(type.names[i])))
		switch {
		case .Marks in field.options:
		case .Constant in field.options:
			if role == .Variant {
				append(members, json.Member{field.key, field.constant})
			}
		case .Flatten in field.options:
			if embedded, is_struct := struct_info(field.value.id); is_struct {
				encode_fields(field.value.data, embedded, role, members, unlisted)
			} else if field.value.id == json.Value {
				unlisted^, _ = (^json.Value)(field.value.data)^.(json.Object)
			} else {
				own, _ := encode(field.value).(json.Object)
				append(members, ..([]json.Member)(own))
			}
		case .Omit in field.options && is_zero(field.value):
		case .Single in field.options:
			items, _ := encode(field.value).(json.Array)
			append(members, json.Member{field.key, items[0]})
		case:
			append(members, json.Member{field.key, encode(field.value)})
		}
	}
}

@(private = "file")
is_zero :: proc(value: any) -> bool {
	type := type_info_of(value.id)
	#partial switch _ in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Slice:
		return (^runtime.Raw_Slice)(value.data).len == 0
	}
	return mem.check_zero_ptr(value.data, type.size)
}
