#+private
package sqlite

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:reflect"
import "core:strings"
import "core:unicode/utf8"

import "pa:json"
import "pa:wire"

// Whether a type is a struct of columns: `json.Value` is none, it is one value.
is_record :: proc(id: typeid) -> bool {
	_, is_struct := runtime.type_info_base(type_info_of(id)).variant.(^runtime.Type_Info_Struct)
	return is_struct
}

// SQLite reads a nil pointer as NULL, so what is empty points here.
@(rodata)
EMPTY := [1]byte{0}

pointer_to :: proc(bytes: []byte) -> [^]byte {
	return len(bytes) == 0 ? raw_data(EMPTY[:]) : raw_data(bytes)
}

// Gives parameter `index` a value. A `status` other than OK is SQLite's own
// refusal, which the connection describes.
bind_value :: proc(
	statement: ^Statement,
	index: c.int,
	value: any,
) -> (
	status: c.int,
	problem: Problem,
) {
	bind_text :: proc(statement: ^Statement, index: c.int, text: string) -> (c.int, Problem) {
		// Every reader of the database, the Rust release too, takes text as UTF-8.
		if !utf8.valid_string(text) {
			return OK, "the text is not UTF-8"
		}
		bytes := transmute([]byte)text
		return bind_text64(statement, index, pointer_to(bytes), u64(len(bytes)), nil, UTF8), nil
	}

	if value.id == json.Value {
		context.allocator = context.temp_allocator
		return bind_text(statement, index, json.to_string((^json.Value)(value.data)^))
	}
	info := runtime.type_info_base(type_info_of(value.id))
	#partial switch v in info.variant {
	case ^runtime.Type_Info_Boolean:
		return bind_int64(statement, index, i64((^bool)(value.data)^)), nil
	case ^runtime.Type_Info_Integer:
		if v.signed {
			number, _ := reflect.as_i64(value)
			return bind_int64(statement, index, number), nil
		}
		number, _ := reflect.as_u64(value)
		if number > u64(max(i64)) {
			return OK, "the number is past the largest a database holds"
		}
		return bind_int64(statement, index, i64(number)), nil
	case ^runtime.Type_Info_String:
		return bind_text(statement, index, (^string)(value.data)^)
	case ^runtime.Type_Info_Enum:
		name, _ := reflect.enum_name_from_value_any(value)
		return bind_text(statement, index, strings.to_lower(name, context.temp_allocator))
	case ^runtime.Type_Info_Slice:
		assert(v.elem.id == byte, "sqlite: only a slice of bytes is a value")
		bytes := (^[]byte)(value.data)^
		return bind_blob64(statement, index, pointer_to(bytes), u64(len(bytes)), nil), nil
	case ^runtime.Type_Info_Union:
		variant := reflect.get_union_variant(value)
		if variant == nil {
			return bind_null(statement, index), nil
		}
		return bind_value(statement, index, variant)
	case ^runtime.Type_Info_Struct:
		context.allocator = context.temp_allocator
		return bind_text(statement, index, json.to_string(wire.encode(value)))
	}
	fmt.panicf("sqlite: %v is no column's type", value.id)
}

// Reads column `index` of the row at hand into `into`. A problem says what the
// column holds instead.
read_value :: proc(statement: ^Statement, index: c.int, into: any) -> (problem: Problem) {
	expect :: proc(statement: ^Statement, index: c.int, type: Column_Type) -> (problem: Problem) {
		held := column_type(statement, index)
		if held != type {
			return fmt.tprintf("%v, not %v", held, type)
		}
		return nil
	}
	read_text :: proc(statement: ^Statement, index: c.int) -> (text: string, problem: Problem) {
		expect(statement, index, .Text) or_return
		data := column_text(statement, index)
		text = string(data[:column_bytes(statement, index)])
		if !utf8.valid_string(text) {
			return "", "text that is not UTF-8"
		}
		return text, nil
	}

	if into.id == json.Value {
		text := read_text(statement, index) or_return
		value, err := json.parse(text)
		if err != nil {
			return fmt.tprintf("text that is not JSON (%v)", err)
		}
		(^json.Value)(into.data)^ = value
		return nil
	}
	type := type_info_of(into.id)
	info := runtime.type_info_base(type)
	#partial switch v in info.variant {
	case ^runtime.Type_Info_Boolean:
		expect(statement, index, .Integer) or_return
		(^bool)(into.data)^ = column_int64(statement, index) != 0
		return nil
	case ^runtime.Type_Info_Integer:
		expect(statement, index, .Integer) or_return
		number := column_int64(statement, index)
		if !v.signed && number < 0 {
			return fmt.tprintf("%d, which is below 0", number)
		}
		// The sign takes one of a signed number's bits.
		bits := uint(type.size) * 8 - uint(v.signed)
		if bits < 63 && (number >= i64(1) << bits || number < -(i64(1) << bits)) {
			return fmt.tprintf("%d, which %v cannot hold", number, into.id)
		}
		// The low bytes, which come first on every system the product runs on.
		runtime.mem_copy(into.data, &number, type.size)
		return nil
	case ^runtime.Type_Info_String:
		(^string)(into.data)^ = read_text(statement, index) or_return
		return nil
	case ^runtime.Type_Info_Enum:
		word := read_text(statement, index) or_return
		for name, i in v.names {
			if strings.to_lower(name, context.temp_allocator) == word {
				value := v.values[i]
				runtime.mem_copy(into.data, &value, type.size)
				return nil
			}
		}
		return fmt.tprintf("%q, which is no %v", word, into.id)
	case ^runtime.Type_Info_Slice:
		expect(statement, index, .Blob) or_return
		data := column_blob(statement, index)
		(^[]byte)(into.data)^ = data[:column_bytes(statement, index)]
		return nil
	case ^runtime.Type_Info_Union:
		if column_type(statement, index) == .Null {
			runtime.mem_zero(into.data, type.size)
			return nil
		}
		read_value(statement, index, any{into.data, v.variants[0].id}) or_return
		reflect.set_union_variant_type_info(into, v.variants[0])
		return nil
	case ^runtime.Type_Info_Struct:
		text := read_text(statement, index) or_return
		document, err := json.parse(text)
		if err != nil || !wire.decode_any(document, into) {
			return fmt.tprintf("text that is no JSON of a %v", into.id)
		}
		return nil
	}
	fmt.panicf("sqlite: %v is no column's type", into.id)
}
