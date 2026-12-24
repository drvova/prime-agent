package wire

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"

import "pa:json"

// The document of `value`: a tree allocated in `context.allocator` that shares
// the strings of `value`. Give it an arena: the tree is not freed piece by piece.
encode :: proc(value: any) -> json.Value {
	type := type_info_of(value.id)
	if value.id == json.Value {
		return (^json.Value)(value.data)^
	}
	info := runtime.type_info_base(type)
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
		name, _ := reflect.enum_name_from_value_any(value)
		return camel_case(name, make([]byte, len(name)))
	case ^runtime.Type_Info_Slice:
		raw := (^runtime.Raw_Slice)(value.data)
		return encode_items(raw.data, raw.len, v.elem)
	case ^runtime.Type_Info_Dynamic_Array:
		raw := (^runtime.Raw_Dynamic_Array)(value.data)
		return encode_items(raw.data, raw.len, v.elem)
	case ^runtime.Type_Info_Union:
		variant := reflect.get_union_variant(value)
		return variant == nil ? nil : encode(variant)
	case ^runtime.Type_Info_Struct:
		return encode_struct(value.data, v)
	}
	fmt.panicf("wire: %v is not a wire type", value.id)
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
encode_struct :: proc(at: rawptr, type: ^runtime.Type_Info_Struct) -> json.Value {
	members := make([dynamic]json.Member, 0, int(type.field_count))
	for i in 0 ..< type.field_count {
		field := field_of(at, type, i, make([]byte, len(type.names[i])))
		switch field.presence {
		case .Constant:
			append(&members, json.Member{field.key, field.constant})
			continue
		case .Flatten:
			rest, _ := (^json.Value)(field.value.data).(json.Object)
			append(&members, ..([]json.Member)(rest))
			continue
		case .Omit:
			if mem.check_zero_ptr(field.value.data, type.types[i].size) {
				continue
			}
		case .Required, .Optional:
		}
		append(&members, json.Member{field.key, encode(field.value)})
	}
	return json.Object(members[:])
}
