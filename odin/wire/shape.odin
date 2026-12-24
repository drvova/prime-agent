/*
Odin types as the product's JSON documents, both ways, by reflection.

A type is its own declaration of the wire: one recursive walk encodes any of
them and one decodes them, so no type has a serializer of its own.

	a field        its name in camelCase, or the tag's: `wire:"base_url"`
	`optional`     a document may leave the field out; it then reads as zero
	`omit`         `optional`, and a zero value is left out when written
	`flatten`      a `json.Value` field that holds the object's other members
	Maybe(T)       left out when nil; a missing or null member reads as nil
	an enum        its name in camelCase
	a union        the value of its variant; read as the first variant that fits
	a blank field  `_: struct{} `wire:"type,const=text"``: a member with that one
	               value, which says which variant of a union an object is

Field options follow the name and a comma: `wire:",optional"`.
*/
package wire

import "base:runtime"
import "core:reflect"
import "core:strings"

@(private)
Presence :: enum {
	Required,
	Optional,
	Omit,
	Constant,
	Flatten,
}

@(private)
Field :: struct {
	key:      string,
	presence: Presence,
	constant: string,
	value:    any,
}

// The `index`th field of the struct at `at`. Its key is written into `buffer`
// when its Odin name is not already the wire's.
@(private)
field_of :: proc(
	at: rawptr,
	type: ^runtime.Type_Info_Struct,
	index: i32,
	buffer: []byte,
) -> (
	field: Field,
) {
	member := type.types[index]
	field.value = any{rawptr(uintptr(at) + type.offsets[index]), member.id}
	if is_maybe(member) {
		field.presence = .Omit
	}
	tag, _ := reflect.struct_tag_lookup(reflect.Struct_Tag(type.tags[index]), "wire")
	name, _, options := strings.partition(tag, ",")
	switch {
	case options == "":
	case options == "optional":
		field.presence = .Optional
	case options == "omit":
		field.presence = .Omit
	case options == "flatten":
		field.presence = .Flatten
	case strings.has_prefix(options, "const="):
		field.presence = .Constant
		field.constant = options[len("const="):]
	case:
		panic("wire: unknown field option")
	}
	field.key = name != "" ? name : camel_case(type.names[index], buffer)
	return field
}

@(private)
is_maybe :: proc(type: ^runtime.Type_Info) -> bool {
	info, is_union := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union)
	return is_union && !info.no_nil && len(info.variants) == 1
}

// `tool_call_id` and `Tool_Use` as `toolCallId` and `toolUse`.
@(private)
camel_case :: proc(name: string, buffer: []byte) -> string {
	count := 0
	upper := false
	for c in transmute([]byte)name {
		if c == '_' {
			upper = true
			continue
		}
		switch {
		case upper && c >= 'a' && c <= 'z':
			buffer[count] = c - 32
		case !upper && c >= 'A' && c <= 'Z':
			buffer[count] = c + 32
		case:
			buffer[count] = c
		}
		count += 1
		upper = false
	}
	return string(buffer[:count])
}
