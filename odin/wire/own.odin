package wire

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

@(private = "file")
Ownership :: enum {
	Take,
	Drop,
}

// A deep copy whose strings and slices belong to `allocator`. Pointers and
// procedures are copied as they are: a hook or a tool keeps its data.
clone :: proc(value: $T, allocator := context.allocator) -> T {
	copy := value
	walk(&copy, type_info_of(T), .Take, allocator)
	return copy
}

// Frees a value `clone` made, with the allocator it was made with, and zeroes it.
destroy :: proc(value: ^$T, allocator := context.allocator) {
	walk(value, type_info_of(T), .Drop, allocator)
	value^ = {}
}

// Visits everything the value at `at` holds, giving each string and slice
// memory of its own or freeing it.
@(private = "file")
walk :: proc(at: rawptr, type: ^runtime.Type_Info, op: Ownership, allocator: mem.Allocator) {
	elements :: proc(
		data: rawptr,
		count: int,
		elem: ^runtime.Type_Info,
		op: Ownership,
		allocator: mem.Allocator,
	) {
		for i in 0 ..< count {
			walk(rawptr(uintptr(data) + uintptr(i * elem.size)), elem, op, allocator)
		}
	}

	info := runtime.type_info_base(type)
	#partial switch v in info.variant {
	case ^runtime.Type_Info_String:
		fmt.assertf(info.id == string, "wire: %v is not a wire type", type.id)
		text := (^string)(at)
		switch op {
		case .Take:
			text^ = strings.clone(text^, allocator)
		case .Drop:
			delete(text^, allocator)
		}
	case ^runtime.Type_Info_Slice:
		raw := (^runtime.Raw_Slice)(at)
		switch op {
		case .Take:
			size := raw.len * v.elem_size
			copy, _ := mem.alloc(size, v.elem.align, allocator)
			raw.data = mem.copy(copy, raw.data, size)
			elements(raw.data, raw.len, v.elem, op, allocator)
		case .Drop:
			elements(raw.data, raw.len, v.elem, op, allocator)
			mem.free(raw.data, allocator)
		}
	case ^runtime.Type_Info_Dynamic_Array:
		raw := (^runtime.Raw_Dynamic_Array)(at)
		switch op {
		case .Take:
			size := raw.len * v.elem_size
			copy, _ := mem.alloc(size, v.elem.align, allocator)
			raw^ = {mem.copy(copy, raw.data, size), raw.len, raw.len, allocator}
			elements(raw.data, raw.len, v.elem, op, allocator)
		case .Drop:
			elements(raw.data, raw.len, v.elem, op, allocator)
			mem.free(raw.data, allocator)
		}
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< v.field_count {
			walk(rawptr(uintptr(at) + v.offsets[i]), v.types[i], op, allocator)
		}
	case ^runtime.Type_Info_Union:
		if variant := reflect.union_variant_type_info(any{at, type.id}); variant != nil {
			walk(at, variant, op, allocator)
		}
	case ^runtime.Type_Info_Map:
		fmt.panicf("wire: %v is not a wire type", type.id)
	}
}
