package main

// The native ABI with the embedded Janet VM: only exported functions, no macros.
import c "core:c"
import "core:strings"
import "core:sys/posix"

foreign import janet "libjanet.a"

// JANET_NANBOX_64 (the default on 64-bit Linux and macOS): a Janet value is one
// 64-bit word, passed in an integer register under the SysV ABI.
Janet :: distinct u64
Janet_Table :: struct {}
Janet_Function :: struct {}
Janet_KV :: struct {
	key:   Janet,
	value: Janet,
}
// JanetEVGenericMessage: carried to a thread and back to the event loop.
Janet_EV_Message :: struct {
	tag:   c.int,
	argi:  c.int,
	argp:  rawptr,
	argj:  Janet,
	fiber: rawptr,
}
Janet_CFunction :: #type proc "c" (argc: i32, argv: [^]Janet) -> Janet
// JanetMethod: one entry of an abstract type's method table, ended by {nil, nil}.
Janet_Method :: struct {
	name: cstring,
	cfun: Janet_CFunction,
}

Janet_Type :: enum c.int {
	Number, Nil, Boolean, Fiber, String, Symbol, Keyword, Array, Tuple,
	Table, Struct, Buffer, Function, CFunction, Abstract, Pointer,
}

@(default_calling_convention = "c")
foreign janet {
	janet_init :: proc() -> c.int ---
	janet_deinit :: proc() ---
	janet_core_env :: proc(replacements: ^Janet_Table) -> ^Janet_Table ---
	janet_dostring :: proc(env: ^Janet_Table, source, path: cstring, out: ^Janet) -> c.int ---
	janet_loop :: proc() ---
	janet_def :: proc(env: ^Janet_Table, name: cstring, value: Janet, doc: cstring) ---

	janet_type :: proc(x: Janet) -> Janet_Type ---
	janet_get :: proc(ds: Janet, key: Janet) -> Janet ---
	janet_bytes_view :: proc(x: Janet, data: ^[^]u8, len: ^i32) -> c.int ---
	janet_indexed_view :: proc(x: Janet, data: ^[^]Janet, len: ^i32) -> c.int ---
	janet_dictionary_view :: proc(x: Janet, data: ^[^]Janet_KV, len, cap: ^i32) -> c.int ---
	janet_pcall :: proc(fun: ^Janet_Function, argc: i32, argv: [^]Janet, out: ^Janet, fiber: rawptr) -> c.int ---

	janet_string :: proc(data: [^]u8, len: i32) -> [^]u8 ---
	janet_pointer_buffer_unsafe :: proc(memory: rawptr, capacity, count: i32) -> rawptr ---
	janet_wrap_buffer :: proc(x: rawptr) -> Janet ---
	janet_csymbol :: proc(s: cstring) -> [^]u8 ---
	janet_table :: proc(capacity: i32) -> ^Janet_Table ---
	janet_table_put :: proc(t: ^Janet_Table, key, value: Janet) ---
	janet_table_clone :: proc(t: ^Janet_Table) -> ^Janet_Table ---
	janet_array :: proc(capacity: i32) -> rawptr ---
	janet_array_push :: proc(array: rawptr, x: Janet) ---
	janet_wrap_array :: proc(x: rawptr) -> Janet ---
	janet_unwrap_function :: proc(x: Janet) -> ^Janet_Function ---
	janet_gcroot :: proc(root: Janet) ---
	janet_gcunroot :: proc(root: Janet) -> c.int ---
	janet_root_fiber :: proc() -> rawptr ---
	janet_wrap_fiber :: proc(fiber: rawptr) -> Janet ---
	janet_fiber_can_resume :: proc(fiber: rawptr) -> c.int ---
	janet_schedule_signal :: proc(fiber: rawptr, value: Janet, signal: c.int) ---
	janet_await :: proc() -> ! ---
	janet_ev_threaded_call :: proc(work: proc "c" (msg: Janet_EV_Message) -> Janet_EV_Message, msg: Janet_EV_Message, done: proc "c" (msg: Janet_EV_Message)) ---

	janet_unwrap_number :: proc(x: Janet) -> f64 ---
	janet_wrap_nil :: proc() -> Janet ---
	janet_wrap_number :: proc(x: f64) -> Janet ---
	janet_truthy :: proc(x: Janet) -> c.int ---
	janet_wrap_boolean :: proc(x: c.int) -> Janet ---
	janet_wrap_integer :: proc(x: i32) -> Janet ---
	janet_wrap_string :: proc(x: [^]u8) -> Janet ---
	janet_wrap_keyword :: proc(x: [^]u8) -> Janet ---
	janet_wrap_symbol :: proc(x: [^]u8) -> Janet ---
	janet_unwrap_table :: proc(x: Janet) -> ^Janet_Table ---
	janet_unwrap_cfunction :: proc(x: Janet) -> Janet_CFunction ---
	janet_unwrap_abstract :: proc(x: Janet) -> rawptr ---
	janet_wrap_abstract :: proc(x: rawptr) -> Janet ---
	janet_checkabstract :: proc(x: Janet, at: rawptr) -> rawptr ---
	janet_resolve_core :: proc(name: cstring) -> Janet ---
	janet_stream :: proc(handle: c.int, flags: u32, methods: [^]Janet_Method) -> rawptr ---
	janet_stream_type: [1]u8 // the JanetAbstractType of core streams (compared by address)
	janet_unwrapfile :: proc(x: Janet, flags: ^i32) -> ^posix.FILE ---
	janet_checkfile :: proc(x: Janet) -> c.int ---
	janet_wrap_table :: proc(x: ^Janet_Table) -> Janet ---
	janet_wrap_cfunction :: proc(x: Janet_CFunction) -> Janet ---

	janet_fixarity :: proc(argc, arity: i32) ---
	janet_arity :: proc(argc, min, max: i32) ---
	janet_sandbox :: proc(flags: u32) ---
	janet_panic :: proc(message: cstring) -> ! ---
	janet_panicv :: proc(message: Janet) -> ! ---
}

jkeyword :: proc(name: cstring) -> Janet {
	return janet_wrap_keyword(janet_csymbol(name))
}

jstring :: proc(s: string) -> Janet {
	return janet_wrap_string(janet_string(raw_data(s), i32(len(s))))
}

// Borrowed view of a string-like value; valid while the value is reachable.
jbytes :: proc(x: Janet) -> (string, bool) {
	data: [^]u8
	n: i32
	if janet_bytes_view(x, &data, &n) == 0 do return "", false
	return string(data[:n]), true
}

jfield :: proc(ds: Janet, name: cstring) -> Janet {
	return janet_get(ds, jkeyword(name))
}

jis :: proc(x: Janet, t: Janet_Type) -> bool {
	return janet_type(x) == t
}

// JSON text that natives hand back (and OMP's rows): a string as JSON.stringify writes it,
// byte for byte (the one JSON string writer of the host).
write_json_string :: proc(b: ^strings.Builder, s: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for ch in transmute([]u8)s {
		switch ch {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case 0x08: strings.write_string(b, `\b`)
		case 0x0c: strings.write_string(b, `\f`)
		case:
			if ch < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, digits[ch >> 4])
				strings.write_byte(b, digits[ch & 15])
			} else do strings.write_byte(b, ch)
		}
	}
	strings.write_byte(b, '"')
}

json_quote :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	write_json_string(&b, s)
	return strings.to_string(b)
}
