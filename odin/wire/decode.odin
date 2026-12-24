package wire

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"

import "pa:json"

// Reads `document` into `into`; false when it is not a document of that type,
// and `into` then holds no particular value. The result shares the strings of
// `document` and allocates its slices in `context.allocator`.
decode :: proc(document: json.Value, into: ^$T) -> bool {
	return decode_any(document, any{into, typeid_of(T)})
}

// `decode` into a value whose type is known only at run time.
decode_any :: proc(document: json.Value, into: any) -> bool {
	if into.id == json.Value {
		(^json.Value)(into.data)^ = document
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
		return decode_integer(document, into)
	case ^runtime.Type_Info_Float:
		(^f64)(into.data)^ = json.as_f64(document) or_return
		return true
	case ^runtime.Type_Info_String:
		(^string)(into.data)^ = document.(string) or_return
		return true
	case ^runtime.Type_Info_Enum:
		name := document.(string) or_return
		for candidate, i in v.names {
			buffer: [128]byte
			if camel_case(candidate, buffer[:]) == name {
				value := v.values[i]
				mem.copy(into.data, &value, type.size)
				return true
			}
		}
		return false
	case ^runtime.Type_Info_Slice:
		items := document.(json.Array) or_return
		data, _ := mem.alloc(len(items) * v.elem_size, v.elem.align)
		for item, i in items {
			decode_any(
				item,
				any{rawptr(uintptr(data) + uintptr(i * v.elem_size)), v.elem.id},
			) or_return
		}
		(^runtime.Raw_Slice)(into.data)^ = {data, len(items)}
		return true
	case ^runtime.Type_Info_Union:
		if document == nil && is_maybe(type) {
			return true
		}
		for variant in v.variants {
			if decode_any(document, any{into.data, variant.id}) {
				reflect.set_union_variant_type_info(into, variant)
				return true
			}
		}
		return false
	case ^runtime.Type_Info_Struct:
		return decode_struct(document, into.data, v)
	}
	fmt.panicf("wire: %v is not a wire type", into.id)
}

@(private = "file")
decode_integer :: proc(document: json.Value, into: any) -> bool {
	#partial switch number in document {
	case i64:
		if into.id == u64 {
			(^u64)(into.data)^ = u64(number)
			return number >= 0
		}
		(^i64)(into.data)^ = number
		return true
	case u64:
		(^u64)(into.data)^ = number
		return into.id == u64
	}
	return false
}

@(private = "file")
decode_struct :: proc(document: json.Value, at: rawptr, type: ^runtime.Type_Info_Struct) -> bool {
	object := document.(json.Object) or_return
	for i in 0 ..< type.field_count {
		buffer: [128]byte
		field := field_of(at, type, i, buffer[:])
		if field.presence == .Flatten {
			// Declared last: every member no field before it names.
			rest: [dynamic]json.Member
			members: for member in object {
				for named in 0 ..< i {
					name_buffer: [128]byte
					if field_of(at, type, named, name_buffer[:]).key == member.key {
						continue members
					}
				}
				append(&rest, member)
			}
			(^json.Value)(field.value.data)^ = json.Object(rest[:])
			continue
		}
		value, found := json.get(document, field.key)
		switch {
		case field.presence == .Constant:
			constant := value.(string) or_return
			if constant != field.constant {
				return false
			}
		case found:
			decode_any(value, field.value) or_return
		case field.presence == .Required:
			return false
		}
	}
	return true
}
