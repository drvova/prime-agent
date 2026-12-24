/*
Odin types as the product's JSON documents, both ways, by reflection.

A type is its own declaration of the wire: one recursive walk encodes any of
them and one decodes them, so no type has a serializer of its own.

	a field        its name in camelCase, or the tag's: `wire:"base_url"`
	`optional`     a document may leave the field out; it then reads as zero
	`omit`         `optional`, and a zero value is left out when written. A union
	               reads null as if it were left out
	`flatten`      the field's members are this object's own. On a `json.Value`:
	               the members no other field names, kept so that a newer
	               release's document survives being read and written.
	               They come last
	`using`        a struct field declared so is flattened
	Maybe(T)       left out when nil; a missing or null member reads as nil
	`nullable`     a Maybe that is written as null when nil
	`lenient`      `omit`, and a value the type does not have reads as zero
	`single`       a slice that holds one element and is written as that element:
	               how a type holds itself once
	`clock`        a missing one is the time it was read, in Unix milliseconds
	an enum        its name in camelCase, or as its `Rule` spells it
	a distinct string, refused when its `Rule` has a check it does not pass
	`Js_Number`    a float written as JavaScript does: `1`, never `1.0`
	`Texts`        an object whose values are all strings
	[Enum]T        an object with the enum's names as its keys, nil ones left out
	a union        the value of its variant; read as the first variant that fits
	a blank field  `_: struct{} `wire:"type,const=text"``: a member with that one
	               value, which the struct has as a variant of a union and only
	               there. An object that has it is that variant or none

Field options follow the name and a comma: `wire:",optional"`.

A struct says of itself, in the options of a blank first field:

	`snake`, `kebab`  its fields are spelled so
	`optional`        so is every field of it
	`closed`          a document has no members but its fields'
	`fallback`        as a union's last variant, it takes what an earlier one
	                  claimed and could not read
*/
package wire

import "base:runtime"
import "core:reflect"
import "core:strings"

Js_Number :: distinct f64

// Where a union has it, null is a value of its own.
Null :: struct {}

Texts :: distinct []Text

Text :: struct {
	name:  string,
	value: string,
}

// The value of `name`.
text_of :: proc(texts: Texts, name: string) -> (value: string, ok: bool) {
	for text in texts {
		if text.name == name {
			return text.value, true
		}
	}
	return "", false
}

@(private)
Option :: enum {
	Optional,
	Omit,
	Flatten,
	Lenient,
	Single,
	Clock,
	Constant,
	// Of the struct, not a member.
	Marks,
}

@(private)
Field :: struct {
	key:      string,
	options:  bit_set[Option],
	constant: string,
	value:    any,
}

// What a struct is where it is read or written: only a union's variant has the
// constant that tells it from the others.
@(private)
Role :: enum {
	Itself,
	Variant,
}

@(private)
MAY_BE_MISSING :: bit_set[Option]{.Optional, .Omit, .Lenient, .Clock}

// What a struct says of itself.
@(private)
Marks :: struct {
	spelling:       Spelling,
	all_optional:   bool,
	is_closed:      bool,
	takes_failures: bool,
}

@(private)
marks_of :: proc(type: ^runtime.Type_Info_Struct) -> (marks: Marks, any_said: bool) {
	if type.field_count == 0 || type.names[0] != "_" {
		return
	}
	tag, _ := reflect.struct_tag_lookup(reflect.Struct_Tag(type.tags[0]), "wire")
	if !strings.has_prefix(tag, ",") {
		return
	}
	options := tag[1:]
	for option in strings.split_iterator(&options, ",") {
		switch option {
		case "snake":
			marks.spelling = .Snake
		case "kebab":
			marks.spelling = .Kebab
		case "optional":
			marks.all_optional = true
		case "closed":
			marks.is_closed = true
		case "fallback":
			marks.takes_failures = true
		case:
			panic("wire: unknown struct option")
		}
	}
	return marks, true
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
		field.options = {.Omit}
	}
	marks, are_marks := marks_of(type)
	if are_marks && index == 0 {
		field.options = {.Marks}
		return field
	}
	tag, _ := reflect.struct_tag_lookup(reflect.Struct_Tag(type.tags[index]), "wire")
	name, _, option := strings.partition(tag, ",")
	switch {
	case option == "":
	case option == "optional":
		field.options = {.Optional}
	case option == "omit":
		field.options = {.Omit}
	case option == "nullable":
		field.options = {.Optional}
	case option == "lenient":
		field.options = {.Omit, .Lenient}
	case option == "flatten":
		field.options = {.Flatten}
	case option == "single":
		field.options = {.Single}
	case option == "clock":
		field.options = {.Clock}
	case strings.has_prefix(option, "const="):
		field.options = {.Constant}
		field.constant = option[len("const="):]
	case:
		panic("wire: unknown field option")
	}
	if .Using in type.field_flags[index] {
		field.options = {.Flatten}
	}
	if marks.all_optional {
		field.options |= {.Optional}
	}
	field.key = name != "" ? name : spelled(type.names[index], marks.spelling, buffer)
	return field
}

// Whether a field of `type`, or of a struct flattened into it, has this key.
@(private)
names_member :: proc(type: ^runtime.Type_Info_Struct, key: string, role: Role) -> bool {
	for i in 0 ..< type.field_count {
		buffer: [128]byte
		field := field_of(nil, type, i, buffer[:])
		if .Flatten in field.options {
			embedded, is_struct := struct_info(field.value.id)
			if is_struct && names_member(embedded, key, role) {
				return true
			}
		} else if field.key == key && .Marks not_in field.options {
			return .Constant not_in field.options || role == .Variant
		}
	}
	return false
}

@(private)
struct_info :: proc(id: typeid) -> (info: ^runtime.Type_Info_Struct, ok: bool) {
	return runtime.type_info_base(type_info_of(id)).variant.(^runtime.Type_Info_Struct)
}

@(private)
is_maybe :: proc(type: ^runtime.Type_Info) -> bool {
	info, is_union := runtime.type_info_base(type).variant.(^runtime.Type_Info_Union)
	return is_union && !info.no_nil && len(info.variants) == 1
}

// The constant that says which variant of its union `value` is: `prompt` for a
// union that holds a `struct {_: struct{} `wire:"type,const=prompt"`, ...}`.
tag_of :: proc(value: any) -> string {
	variant := value
	if reflect.is_union(runtime.type_info_base(type_info_of(value.id))) {
		variant = reflect.get_union_variant(value)
	}
	info, is_struct := struct_info(variant.id)
	if !is_struct {
		return ""
	}
	for i in 0 ..< info.field_count {
		if info.names[i] == "_" {
			if field := field_of(variant.data, info, i, nil); .Constant in field.options {
				return field.constant
			}
		}
	}
	return ""
}
