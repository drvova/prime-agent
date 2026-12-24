package wire

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:strings"

import "pa:json"

// Reads an object of options over `into`, which holds the defaults: an option
// left out keeps its own. For what a person or a model wrote, so unlike
// `decode` it refuses a member no field takes, and says what is wrong ("" when
// nothing is). The answer is in `context.temp_allocator` and names options, not
// their values, which may be secrets.
decode_options :: proc(document: json.Value, into: ^$T) -> (problem: string) {
	info := runtime.type_info_base(type_info_of(T)).variant.(^runtime.Type_Info_Struct)
	return decode_fields(document, into, info)
}

@(private = "file")
decode_fields :: proc(
	document: json.Value,
	at: rawptr,
	type: ^runtime.Type_Info_Struct,
) -> (
	problem: string,
) {
	object, is_object := document.(json.Object)
	if !is_object {
		return "expected an object of options"
	}
	buffer: [128]byte
	members: for member in object {
		for i in 0 ..< type.field_count {
			field := field_of(at, type, i, buffer[:])
			if field.key != member.key {
				continue
			}
			if !decode_any(member.value, field.value) {
				return fmt.tprintf("`%s`: expected %s", field.key, expectation(type.types[i]))
			}
			continue members
		}
		known := make([]string, type.field_count, context.temp_allocator)
		for &key, i in known {
			key = fmt.tprintf("`%s`", field_of(at, type, i32(i), buffer[:]).key)
		}
		return fmt.tprintf(
			"unknown field `%s`, expected one of %s",
			member.key,
			strings.join(known, ", ", context.temp_allocator),
		)
	}
	for i in 0 ..< type.field_count {
		field := field_of(at, type, i, buffer[:])
		if _, found := json.get(document, field.key); !found && field.options & MAY_BE_MISSING == {} {
			return fmt.tprintf("missing field `%s`", field.key)
		}
	}
	return ""
}

@(private = "file")
expectation :: proc(type: ^runtime.Type_Info) -> string {
	#partial switch v in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String:
		return "a string"
	case ^runtime.Type_Info_Boolean:
		return "true or false"
	case ^runtime.Type_Info_Integer:
		return v.signed ? "a whole number" : "a whole number, 0 or more"
	case ^runtime.Type_Info_Enum:
		names := make([]string, len(v.names), context.temp_allocator)
		for &name, i in names {
			buffer: [128]byte
			name = fmt.tprintf("`%s`", spelled(v.names[i], rule_of(type.id).spelling, buffer[:]))
		}
		return strings.join(names, " or ", context.temp_allocator)
	case ^runtime.Type_Info_Union:
		return expectation(v.variants[0])
	}
	return reflect.is_struct(type) ? "an object" : "another kind of value"
}
