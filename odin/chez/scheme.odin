package chez

import "core:c"
import "core:strings"

// Built from `vendor/chez-scheme` and `shim.c` by the Makefile.
when ODIN_OS == .Windows {
	foreign import library {
		"../../target/odin/chez/shim.lib",
		"../../target/odin/chez/libkernel.lib",
		"../../target/odin/chez/libz.lib",
		"../../target/odin/chez/liblz4.lib",
		"system:shell32.lib",
		"system:user32.lib",
		"system:ole32.lib",
		"system:rpcrt4.lib",
		"system:uuid.lib",
	}
} else when ODIN_OS == .Darwin {
	foreign import library {
		"../../target/odin/chez/shim.a",
		"../../target/odin/chez/libkernel.a",
		"../../target/odin/chez/libz.a",
		"../../target/odin/chez/liblz4.a",
		"system:iconv",
		"system:m",
	}
} else {
	foreign import library {
		"../../target/odin/chez/shim.a",
		"../../target/odin/chez/libkernel.a",
		"../../target/odin/chez/libz.a",
		"../../target/odin/chez/liblz4.a",
		"system:m",
		"system:dl",
		"system:rt",
		"system:pthread",
	}
}

// A Scheme object. The collector moves one that is not locked, so an unlocked
// object is used up before the next call that may allocate (`Scall*`,
// `Sstring_utf8`): what is wanted of a result is copied out first.
Object :: distinct rawptr

// `scheme.h` and `shim.c`. Scheme is entered from an active thread only, which
// `enter` makes the calling one.
@(default_calling_convention = "c", private)
foreign library {
	Sscheme_init :: proc(abnormal_exit: proc "c" ()) ---
	Sregister_boot_file_bytes :: proc(name: cstring, data: rawptr, len: int) ---
	Sbuild_heap :: proc(exec: cstring, custom_init: proc "c" ()) ---
	Sforeign_symbol :: proc(name: cstring, address: rawptr) ---

	Sactivate_thread :: proc() -> c.int ---
	Sdeactivate_thread :: proc() ---
	Sdestroy_thread :: proc() -> c.int ---

	Sstring_utf8 :: proc(text: [^]byte, len: int) -> Object ---
	Sstring_to_symbol :: proc(name: cstring) -> Object ---
	Stop_level_value :: proc(symbol: Object) -> Object ---
	Slock_object :: proc(object: Object) ---
	Sunlock_object :: proc(object: Object) ---
	Scall1 :: proc(procedure, argument: Object) -> Object ---
	Scall2 :: proc(procedure, first, second: Object) -> Object ---

	pa_chez_is_fixnum :: proc(object: Object) -> c.int ---
	pa_chez_fixnum_value :: proc(object: Object) -> int ---
	pa_chez_is_vector :: proc(object: Object) -> c.int ---
	pa_chez_vector_length :: proc(object: Object) -> int ---
	pa_chez_vector_ref :: proc(object: Object, index: int) -> Object ---
	pa_chez_is_bytevector :: proc(object: Object) -> c.int ---
	pa_chez_bytevector_length :: proc(object: Object) -> int ---
	pa_chez_bytevector_data :: proc(object: Object) -> [^]byte ---
	pa_chez_signals_save :: proc() ---
	pa_chez_signals_restore :: proc() ---
}

// A new, unlocked Scheme string.
@(private)
scheme_string :: proc(text: string) -> Object {
	return Sstring_utf8(raw_data(text), len(text))
}

// The value a name has in Chez's own environment.
@(private)
top_level :: proc(name: cstring) -> Object {
	return Stop_level_value(Sstring_to_symbol(name))
}

// The item of a vector `runtime.ss` returned. A reply of another shape is a
// mistake in this package.
@(private)
item :: proc(vector: Object, index: int, loc := #caller_location) -> Object {
	assert(pa_chez_is_vector(vector) != 0, "Scheme did not answer a vector", loc)
	assert(index < pa_chez_vector_length(vector), "Scheme answered a short vector", loc)
	return pa_chez_vector_ref(vector, index)
}

@(private)
integer :: proc(object: Object, loc := #caller_location) -> int {
	assert(pa_chez_is_fixnum(object) != 0, "Scheme did not answer an integer", loc)
	return pa_chez_fixnum_value(object)
}

// A copy of a bytevector's text.
@(private)
text_of :: proc(bytevector: Object, loc := #caller_location) -> string {
	assert(pa_chez_is_bytevector(bytevector) != 0, "Scheme did not answer a text", loc)
	length := pa_chez_bytevector_length(bytevector)
	return strings.clone(string(pa_chez_bytevector_data(bytevector)[:length]))
}
