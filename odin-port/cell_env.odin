package main

// The capability environment of an activated generation (agent/generations.janet). An
// approved cell runs in the host, so what it can name is the boundary: it is compiled
// against a fresh environment holding only the core bindings listed here plus the host
// functions its declared capabilities grant, with no prototype, so nothing reaches the
// host environment (no os/*, file/*, net/*, ffi/*, ev/*, fiber/*, module loading, eval,
// dynamic bindings, printing or native/*).
//   (native/cell-env macros extras) -> a new environment table
//     macros: also bind the allowed macros (used only to expand a form; the form is then
//             compiled against an environment without them, so a macro, which inserts
//             core values into its expansion, is never a value the cell can call; a core
//             value an expansion calls is replaced by the cell core's, native/cell-inserted)
//     extras: {symbol janet-function}, the host functions the capabilities grant; a
//             native or anything but a Janet function is refused, as is a core name.
// The lists are taken from the pristine core environment at startup, before any host
// native or module is defined, so neither host Janet nor a cell can change what they mean.
//
// A cell's code also runs on the host's thread, so each call into it is bounded in running
// time and in memory (agent/generations.janet bounded): it runs in its own fiber, resumed only by
//   (native/cell-resume fiber value raise? seconds bytes &opt charged-since)
//     -> @[signal value spent at allocated]
// which resumes fiber with value (raised in it as an error when raise?) and, unless a
// resume is already running further out on this thread (whose bounds then cover this one),
// has the VM interrupted (janet_interpreter_interrupt) once the fiber has run for seconds
// or allocated more than bytes. at is when it returned (seconds on a monotonic clock);
// charged-since, such an at, charges the time since then (host work done for the cell
// between resumes) first: spent includes it. signal is the keyword of what the fiber stopped
// with: :ok, :error, :user6 (a host call the caller performs, outside the fiber), ...,
// :interrupt when its time ran out, :memory when it allocated more than bytes, or
// :too-large when it built a tuple or struct too large to compare (whatever it stopped
// with). A fiber that stopped otherwise than with :ok, :error or :user6 is marked finished
// with the fibers it was resuming (finish_fiber), never to be resumed. An interrupt is not
// masked by try, protect or defer (they catch errors
// and user signals 0-4), so it reaches this resume, which marks it handled before any other
// Janet code runs; since host code never runs in the fiber, it only ever stops the cell's own
// code. Time between resumes counts only when charged.
//
// Memory: while the fiber runs, Janet's collector is suspended (janet_gclock), so the VM's
// count of bytes allocated since its last collection (next_collection: every GC object, the
// growth of arrays, buffers, tables and fiber stacks) only grows: allocated is its growth
// over the resume, the call's own allocations (host calls, between resumes, run with the
// collector as it was and are not counted). The watchdog compares it with the limit every
// POLL. A native call that never returns to the VM cannot be interrupted, so the core here
// holds none whose time is not about linear in its data (no peg/*: a backtracking grammar
// takes exponential time on a few bytes), and those that can allocate far more than they
// read are guarded (GUARDS): each refuses, stopping the call, a result that would not fit in
// what remains. The compiler's own unguarded ways are refused in a cell's source
// (generations.janet check-values): (set (ds key) v), which grows an array to any index,
// and splices, which copy a value per ; with no check between. Not in the core here:
// put-in, update, update-in and merge-into (they put through the VM's instruction),
// array/ensure (any growth), parse and parse-all (the parser's own stack, uncounted, takes
// 40 bytes per open bracket) and assertf (its expansion calls the core errorf). What one
// instruction or core call does between two checks is then at most a small multiple of the
// largest value it reads (an error message quoting a value escapes each byte to at most 4).
//
// Comparison: one native call compares two tuples or structs (=, compare, sort, a table's
// or struct's key) by walking them together as trees, and a cell could share parts (a DAG
// of n levels is 2^n as a tree). So no tuple or struct a cell can reach is larger than
// CELL_VALUE_NODES as a tree (see there: what builds one is checked, native/cell-value,
// and a cell's compiled code is verified to build none unchecked, native/cell-code); one
// comparison then walks at most that, and one call that inserts many keys (table, struct,
// table/to-struct) at most that in all (check_keys).
//
// Retention: (native/cell-retained roots thunks limit) measures what a generation holds
// between calls (generations.janet check-retained, after each call), walking its objects as
// the collector does, from what the host holds of it and from its compiled code's
// constants, through its and the core's closures and the fibers they reach (their stacks,
// as janet_mark_fiber), to the host's functions, where it stops.
import "base:runtime"
import "core:math"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

@(private = "file")
CELL_FUNCTIONS :: [?]cstring {
	"%", "*", "+", "-", "/", "<", "<=", "=", ">", ">=", "not=", "not",
	"abstract?", "accumulate", "accumulate2", "all", "any?", "apply", "array", "array/clear",
	"array/concat", "array/fill", "array/insert", "array/join", "array/new",
	"array/new-filled", "array/peek", "array/pop", "array/push", "array/remove", "array/slice",
	"array/trim", "array?", "band", "blshift", "bnot", "boolean?", "bor", "brshift", "brushift",
	"buffer", "buffer/bit", "buffer/bit-clear", "buffer/bit-set", "buffer/bit-toggle",
	"buffer/blit", "buffer/clear", "buffer/fill", "buffer/format", "buffer/format-at",
	"buffer/from-bytes", "buffer/new", "buffer/new-filled", "buffer/popn", "buffer/push",
	"buffer/push-at", "buffer/push-byte", "buffer/push-string", "buffer/push-word",
	"buffer/slice", "buffer/trim", "buffer?", "bxor", "bytes?", "cfunction?", "cmp", "comp",
	"compare", "compare<", "compare<=", "compare=", "compare>", "compare>=", "complement", "count",
	"dec", "deep-not=", "deep=", "describe", "dictionary?", "distinct", "div", "drop",
	"drop-until", "drop-while", "empty?", "error", "errorf", "even?", "every?", "extreme",
	"false?", "filter", "find", "find-index", "first", "flatten", "flatten-into",
	"frequencies", "from-pairs", "function?", "gensym", "geomean", "get", "get-in", "group-by",
	"has-key?", "has-value?", "hash", "idempotent?", "identity", "in", "inc", "index-of",
	"indexed?", "int/s64", "int/to-number", "int/u64", "int?", "interleave", "interpose",
	"invert", "juxt*", "keep", "keys", "keyword", "keyword/slice", "keyword?", "kvs", "last",
	"length", "lengthable?", "map", "mapcat", "math/abs", "math/acos", "math/asin", "math/atan",
	"math/atan2", "math/ceil", "math/cos", "math/e", "math/exp", "math/floor", "math/inf",
	"math/int-max", "math/int-min", "math/log", "math/log10", "math/log2", "math/nan", "math/pi",
	"math/pow", "math/random", "math/round", "math/sin", "math/sqrt", "math/tan", "math/trunc",
	"max", "max-of", "mean", "merge", "min", "min-of", "mod", "nan?", "nat?",
	"neg?", "next", "nil?", "number?", "odd?", "one?", "pairs", "partial",
	"partition", "partition-by", "pos?", "product", "put",
	"range", "reduce", "reduce2", "reverse", "reverse!", "scan-number", "slice", "some", "sort",
	"sort-by", "sorted", "sorted-by", "string", "string/ascii-lower", "string/ascii-upper",
	"string/bytes", "string/check-set", "string/find", "string/find-all", "string/format",
	"string/from-bytes", "string/has-prefix?", "string/has-suffix?", "string/join",
	"string/repeat", "string/replace", "string/replace-all", "string/reverse", "string/slice",
	"string/split", "string/trim", "string/triml", "string/trimr", "string?", "struct",
	"struct/to-table", "struct?", "sum", "symbol", "symbol/slice", "symbol?", "table",
	"table/clear", "table/clone", "table/new", "table/to-struct", "table?", "take", "take-until",
	"take-while", "thaw", "true?", "truthy?", "tuple", "tuple/brackets", "tuple/join",
	"tuple/slice", "tuple/type", "tuple?", "type", "values", "zero?", "zipcoll",
}

// Macros whose expansions only call allowed functions or insert core values for their own
// control flow (try, defer, ...). Excluded: anything evaluating at compile time, defining
// macros, touching dynamic bindings, fibers' signals (label, prompt, generate) or ev.
// as-macro calls the macro an allowed macro's expansion inserts as a value (repeat's --,
// seq's loop, a loop's :when; each one listed here); in a cell's own code its first
// argument is a form (a symbol, a tuple), which calling only indexes.
@(private = "file")
CELL_MACROS :: [?]cstring {
	"%=", "*=", "++", "+=", "--", "-=", "->", "->>", "-?>", "-?>>", "/=", "and", "as->", "as?->",
	"as-macro", "assert", "case", "catseq", "comment", "cond", "def-", "default", "defer", "defn",
	"defn-", "each", "eachk", "eachp", "edefer", "for", "forever", "forv", "if-let", "if-not",
	"if-with", "juxt", "let", "loop", "match", "or", "protect", "repeat", "seq", "short-fn",
	"tabseq", "toggle", "try", "unless", "var-", "when", "when-let", "when-with", "with",
}

@(private = "file")
cell_functions: Janet
@(private = "file")
cell_macros: Janet

jsymbol :: proc(name: cstring) -> Janet {
	return janet_wrap_symbol(janet_csymbol(name))
}

// Called once per VM right after janet_core_env, before anything else is defined.
snapshot_cell_core :: proc(core: ^Janet_Table) {
	take :: proc(core: ^Janet_Table, names: []cstring) -> Janet {
		t := janet_wrap_table(janet_table(i32(len(names))))
		for name in names {
			value := jfield(janet_get(janet_wrap_table(core), jsymbol(name)), "value")
			assert(janet_type(value) != .Nil, string(name))
			janet_table_put(janet_unwrap_table(t), jsymbol(name), value)
		}
		janet_gcroot(t)
		return t
	}
	check_vm_head(core)
	functions := CELL_FUNCTIONS
	macros := CELL_MACROS
	cell_functions = take(core, functions[:])
	cell_macros = take(core, macros[:])
	for guard, g in GUARDS {
		name := jsymbol(guard.name)
		original := janet_get(cell_functions, name)
		assert(janet_type(original) != .Nil, string(guard.name))
		if jis(original, .CFunction) do core_function[g] = janet_unwrap_cfunction(original)
		assert(core_function[g] != nil || g == .Put || g == .Errorf, string(guard.name))
		janet_table_put(janet_unwrap_table(cell_functions), name, janet_wrap_cfunction(guard.wrapper))
	}
	// Each of the core's Janet functions that builds tuples of what it is given returns them
	// checked: (fn checked [& args] (native/cell-value (f ;args))), f the core's.
	maker: Janet
	if janet_dostring(core, "(fn [check f] (fn checked [& args] (check (f ;args))))", "cell_env.odin", &maker) != 0 {
		panic("cell_env.odin: cannot make the checked constructors")
	}
	for name in VALUE_CHECKED {
		key := jsymbol(name)
		args := [2]Janet{janet_wrap_cfunction(native_cell_value), janet_get(cell_functions, key)}
		assert(janet_type(args[1]) != .Nil, string(name))
		checked: Janet
		if janet_pcall(janet_unwrap_function(maker), 2, &args[0], &checked, nil) != 0 do panic("cell_env.odin: cannot check a constructor")
		janet_table_put(janet_unwrap_table(cell_functions), key, checked)
	}
	// What a cell calls in place of each core value an allowed macro inserts (native/cell-inserted).
	inserted := janet_table(i32(len(functions) + len(INSERTED_CONTROL)))
	for name in functions {
		key := jsymbol(name)
		janet_table_put(inserted, jfield(janet_get(janet_wrap_table(core), key), "value"), janet_get(cell_functions, key))
	}
	for name in INSERTED_CONTROL {
		value := jfield(janet_get(janet_wrap_table(core), jsymbol(name)), "value")
		assert(janet_type(value) != .Nil, string(name))
		janet_table_put(inserted, value, value)
	}
	cell_inserted = janet_wrap_struct(janet_table_to_struct(inserted))
	janet_gcroot(cell_inserted)
	// The core's function definitions (the cell core's and all they reach): a closure of one
	// (partial's, a checked constructor) holds what a cell gave it, and the walk of what a
	// cell retains goes through it; it stops at any other function that is not the cell's.
	values: [^]Janet_KV
	count, capacity: i32
	janet_dictionary_view(cell_functions, &values, &count, &capacity)
	for kv in values[:capacity] do if jis(kv.value, .Function) do add_core_def((^Function)(janet_unwrap_pointer(kv.value)).def)
	check_fiber_status()
}

// The core's Janet functions that return tuples they build of the values they are given (a
// slice of an array, its pairs, ...): each result is checked (native/cell-value), as the
// guards of the native ones are (VALUE_GUARDS). freeze, walk, postwalk and prewalk are not
// in the cell core: they compare, or hand a cell, structures they built unchecked.
@(private = "file")
VALUE_CHECKED :: [?]cstring {"drop", "drop-until", "drop-while", "juxt*", "pairs", "partition", "take", "take-until", "take-while"}

@(private = "file")
core_defs: map[^Func_Def]bool

// Inserted values: an allowed macro's expansion holds core values it calls (try's fiber/new,
// match's slice for [a & rest], seq's put, ...), which the compiler calls as they are. So
// in a cell's code (generations.janet check-values and construct-checked) such a value may
// stand only at the head of a call, and is replaced there by what native/cell-inserted maps
// it to: the cell core's binding of the same name (the guarded or checked one), or itself for
// the fiber control of try, protect, defer and edefer (INSERTED_CONTROL: the fiber it makes
// runs the cell's own code within the same call's bounds, and its status and signal are what
// the expansion reads and passes on). Any other inserted value is refused. Which values the
// allowed macros insert must be rechecked on a Janet upgrade (a new one is refused, not run).
//   (native/cell-inserted) -> {core-value value-the-cell-calls}
@(private = "file")
INSERTED_CONTROL :: [?]cstring{"fiber/new", "fiber/status", "propagate", "resume"}
@(private = "file")
cell_inserted: Janet

native_cell_inserted :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	janet_fixarity(argc, 0)
	return cell_inserted
}

@(private = "file")
add_core_def :: proc(def: ^Func_Def) {
	if def == nil || def in core_defs do return
	core_defs[def] = true
	for sub in def.defs[:def.defs_length] do add_core_def(sub)
	for x in def.constants[:def.constants_length] do if jis(x, .Function) do add_core_def((^Function)(janet_unwrap_pointer(x)).def)
}

@(private = "file")
bind :: proc(env: ^Janet_Table, name, value: Janet, macro: bool) {
	binding := janet_table(2)
	janet_table_put(binding, jkeyword("value"), value)
	if macro do janet_table_put(binding, jkeyword("macro"), janet_wrap_boolean(1))
	janet_table_put(env, name, janet_wrap_table(binding))
}

@(private = "file")
bind_all :: proc(env: ^Janet_Table, from: Janet, macro: bool) {
	entries: [^]Janet_KV
	count, capacity: i32
	janet_dictionary_view(from, &entries, &count, &capacity)
	for i in 0 ..< capacity {
		if janet_type(entries[i].key) == .Symbol do bind(env, entries[i].key, entries[i].value, macro)
	}
}

native_cell_env :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	extras: [^]Janet_KV
	count, capacity: i32
	if janet_dictionary_view(argv[1], &extras, &count, &capacity) == 0 do janet_panic("native/cell-env: expected (macros extras)")
	for i in 0 ..< capacity {
		key, value := extras[i].key, extras[i].value
		if janet_type(key) == .Nil do continue
		if janet_type(key) != .Symbol do janet_panic("native/cell-env: extras are named by symbols")
		if janet_type(value) != .Function do janet_panic("native/cell-env: an extra must be a Janet function")
		if janet_type(janet_get(cell_functions, key)) != .Nil || janet_type(janet_get(cell_macros, key)) != .Nil {
			janet_panic("native/cell-env: an extra cannot replace a core binding")
		}
	}
	env := janet_table(256)
	bind_all(env, cell_functions, false)
	if janet_truthy(argv[0]) != 0 do bind_all(env, cell_macros, true)
	for i in 0 ..< capacity {
		if janet_type(extras[i].key) == .Symbol do bind(env, extras[i].key, extras[i].value, false)
	}
	return janet_wrap_table(env)
}

// The core functions that can allocate far more than they read: a size, count or index
// taken from an argument (array/new, put at a far index, range, string/repeat, ...), many
// references to one value made into text or one array (string, string/join, array/concat,
// a format's %s, ...), or a result that is a multiple of its text (string/bytes,
// string/split, string/find-all: a value or a string per byte). One native call cannot be
// interrupted, so in a cell each is bound to a guard that computes its result's size from
// its arguments first and stops the call (as the watchdog does) when it would not fit in
// what remains of the call's memory. put and errorf are the core's Janet functions, done
// here with janet_put and the core string/format. The other core functions allocate at most
// a small multiple of what they read (a table or struct of n arguments, an escaped error
// message), or loop in Janet, where the watchdog sees them. table, struct and
// table/to-struct are guarded for their time (KEY_GUARDS).
@(private = "file")
Guard :: enum {
	Array_Concat, Array_Join, Array_New, Array_New_Filled, Buffer, Buffer_Format, Buffer_Format_At,
	Buffer_New, Buffer_New_Filled, Buffer_Push, Buffer_Push_At, Buffer_Push_String, Describe,
	Errorf, Keyword, Put, Range, Slice, String, String_Bytes, String_Find_All, String_Format,
	String_Join, String_Repeat, String_Replace_All, String_Split, Struct, Symbol, Table, Table_New,
	Table_To_Struct, Tuple, Tuple_Brackets, Tuple_Join, Tuple_Slice,
}

// The guarded core functions that build tuples or structs of the values they are given:
// each result is checked (check_value).
@(private = "file")
VALUE_GUARDS :: bit_set[Guard]{.Slice, .Struct, .Table_To_Struct, .Tuple, .Tuple_Brackets, .Tuple_Join, .Tuple_Slice}

// The guarded core functions that insert many keys in one call (see Comparison: each
// insertion compares its key with those of the same hash, an equal one always): the keys'
// summed size as trees is checked first (check_keys). The core's other ways of making a
// table or struct insert one key per instruction (put, the Janet loops of merge, zipcoll,
// from-pairs, ...), copy one (table/clone) or, struct/to-table, take the keys of a struct,
// already bounded so as a value.
@(private = "file")
KEY_GUARDS :: bit_set[Guard]{.Struct, .Table, .Table_To_Struct}

@(private = "file")
GUARDS := [Guard]struct {
	name:    cstring,
	wrapper: Janet_CFunction,
}{
	.Array_Concat       = {"array/concat", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Array_Concat, n, a)}},
	.Array_Join         = {"array/join", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Array_Join, n, a)}},
	.Array_New          = {"array/new", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Array_New, n, a)}},
	.Array_New_Filled   = {"array/new-filled", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Array_New_Filled, n, a)}},
	.Buffer             = {"buffer", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer, n, a)}},
	.Buffer_Format      = {"buffer/format", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_Format, n, a)}},
	.Buffer_Format_At   = {"buffer/format-at", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_Format_At, n, a)}},
	.Buffer_New         = {"buffer/new", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_New, n, a)}},
	.Buffer_New_Filled  = {"buffer/new-filled", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_New_Filled, n, a)}},
	.Buffer_Push        = {"buffer/push", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_Push, n, a)}},
	.Buffer_Push_At     = {"buffer/push-at", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_Push_At, n, a)}},
	.Buffer_Push_String = {"buffer/push-string", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Buffer_Push_String, n, a)}},
	.Describe           = {"describe", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Describe, n, a)}},
	.Errorf             = {"errorf", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Errorf, n, a)}},
	.Keyword            = {"keyword", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Keyword, n, a)}},
	.Put                = {"put", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Put, n, a)}},
	.Range              = {"range", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Range, n, a)}},
	.Slice              = {"slice", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Slice, n, a)}},
	.String             = {"string", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String, n, a)}},
	.String_Bytes       = {"string/bytes", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Bytes, n, a)}},
	.String_Find_All    = {"string/find-all", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Find_All, n, a)}},
	.String_Format      = {"string/format", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Format, n, a)}},
	.String_Join        = {"string/join", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Join, n, a)}},
	.String_Repeat      = {"string/repeat", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Repeat, n, a)}},
	.String_Replace_All = {"string/replace-all", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Replace_All, n, a)}},
	.String_Split       = {"string/split", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.String_Split, n, a)}},
	.Struct             = {"struct", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Struct, n, a)}},
	.Symbol             = {"symbol", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Symbol, n, a)}},
	.Table              = {"table", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Table, n, a)}},
	.Table_New          = {"table/new", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Table_New, n, a)}},
	.Table_To_Struct    = {"table/to-struct", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Table_To_Struct, n, a)}},
	.Tuple              = {"tuple", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Tuple, n, a)}},
	.Tuple_Brackets     = {"tuple/brackets", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Tuple_Brackets, n, a)}},
	.Tuple_Join         = {"tuple/join", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Tuple_Join, n, a)}},
	.Tuple_Slice        = {"tuple/slice", proc "c" (n: i32, a: [^]Janet) -> Janet {return guarded(.Tuple_Slice, n, a)}},
}

// The core's own functions the guards call (all but put and errorf, which are Janet's).
@(private = "file")
core_function: [Guard]Janet_CFunction

@(private = "file")
guarded :: proc "c" (g: Guard, argc: i32, argv: [^]Janet) -> Janet {
	charge(result_size(g, argv[:max(argc, 0)]))
	if g in KEY_GUARDS {
		context = runtime.default_context()
		check_keys(g, argv[:max(argc, 0)])
	}
	#partial switch g {
	case .Put:
		janet_fixarity(argc, 3)
		janet_put(argv[0], argv[1], argv[2])
		return argv[0]
	case .Errorf:
		janet_panicv(core_function[.String_Format](argc, argv))
	}
	result := core_function[g](argc, argv)
	if g in VALUE_GUARDS {
		context = runtime.default_context()
		check_value(result)
	}
	return result
}

// Bytes as Janet counts them: a value, a table slot, a string's header (and its final 0).
@(private = "file")
VALUE :: 8
@(private = "file")
KV :: 16
@(private = "file")
STRING_HEAD :: 25
// At most what a format item other than %s, or the text of a number, nil, a boolean, a
// cfunction, an abstract value or a reference (<table 0x...>), takes.
@(private = "file")
SHORT_TEXT :: 256

// The bytes a guarded call's result takes, from its arguments (0 where the core function
// refuses them itself): what it allocates beyond that (a buffer's doubling, the copy into a
// string) is a small multiple, which the watchdog and the resume's own count see.
@(private = "file")
result_size :: proc "contextless" (g: Guard, args: []Janet) -> f64 {
	number :: proc "contextless" (args: []Janet, i: int) -> f64 {
		return janet_unwrap_number(args[i]) if i < len(args) && jis(args[i], .Number) else 0
	}
	text :: proc "contextless" (args: []Janet, i: int) -> string {
		s: string
		if i < len(args) do s, _ = jbytes(args[i])
		return s
	}
	length :: proc "contextless" (x: Janet) -> f64 {
		s, _ := jbytes(x)
		return f64(len(s))
	}
	items :: proc "contextless" (x: Janet) -> f64 {
		data: [^]Janet
		n: i32
		return f64(n) if janet_indexed_view(x, &data, &n) != 0 else 1
	}
	// A start index as the core takes it (else none).
	from :: proc "contextless" (args: []Janet, i: int, s: string) -> string {
		start := number(args, i)
		return s[int(start):] if start > 0 && start <= f64(len(s)) else s
	}
	size: f64
	switch g {
	case .Array_New, .Array_New_Filled:
		size = number(args, 0) * VALUE
	case .Buffer_New, .Buffer_New_Filled:
		size = number(args, 0)
	case .Table_New:
		size = number(args, 0) * 2 * KV
	case .Range:
		size = range_count(args) * VALUE
	case .String_Repeat:
		size = f64(len(text(args, 0))) * number(args, 1)
	case .String_Bytes:
		size = f64(len(text(args, 0))) * VALUE
	case .Array_Concat, .Array_Join:
		for x in args[min(1, len(args)):] do size += items(x) * VALUE
	case .Tuple_Join:
		for x in args do size += items(x) * VALUE
	case .String_Join:
		parts: [^]Janet
		n: i32
		if len(args) > 0 && janet_indexed_view(args[0], &parts, &n) != 0 {
			for x in parts[:n] do size += length(x)
			size += f64(n) * f64(len(text(args, 1)))
		}
	case .String, .Buffer, .Keyword, .Symbol:
		for x in args do size += text_size(x, false)
	case .Describe:
		for x in args do size += text_size(x, true)
	case .Buffer_Push, .Buffer_Push_String:
		for x in args[min(1, len(args)):] do size += 1 if jis(x, .Number) else length(x)
	case .Buffer_Push_At:
		for x in args[min(2, len(args)):] do size += 1 if jis(x, .Number) else length(x)
	case .String_Format, .Errorf:
		size = format_size(args, 0)
	case .Buffer_Format:
		size = format_size(args, 1)
	case .Buffer_Format_At:
		size = format_size(args, 2)
	case .String_Split:
		// (string/split sep str &opt start limit): a string per piece, in an array.
		s := text(args, 1)
		pieces := f64(occurrences(from(args, 2, s), text(args, 0), false) + 1)
		if limit := number(args, 3); limit >= 1 do pieces = min(pieces, limit)
		size = pieces * (STRING_HEAD + 2 * VALUE) + f64(len(s))
	case .String_Find_All:
		// (string/find-all patt str &opt start): an index per match, overlapping ones too.
		size = f64(occurrences(from(args, 2, text(args, 1)), text(args, 0), true)) * 2 * VALUE
	case .String_Replace_All:
		// (string/replace-all patt subst str &opt start)
		if len(args) > 1 && (jis(args[1], .Function) || jis(args[1], .CFunction)) {
			janet_panic("string/replace-all: in a cell, the substitute is text (a function's results are not bounded)")
		}
		s := text(args, 2)
		matches := occurrences(from(args, 3, s), text(args, 0), false)
		size = f64(len(s)) + f64(matches) * max(f64(len(text(args, 1)) - len(text(args, 0))), 0)
	case .Slice, .Struct, .Table, .Table_To_Struct, .Tuple, .Tuple_Brackets, .Tuple_Slice:
		// At most what they read (a struct about 4 times): their result is checked after.
	case .Put:
		// An array or a buffer grows to hold the index.
		if len(args) == 3 && jis(args[1], .Number) && (jis(args[0], .Array) || jis(args[0], .Buffer)) {
			size = (janet_unwrap_number(args[1]) + 1 - f64(janet_length(args[0]))) * (VALUE if jis(args[0], .Array) else 1)
		}
	}
	return size
}

// How many elements range makes of its arguments, as the core counts them.
@(private = "file")
range_count :: proc "contextless" (args: []Janet) -> f64 {
	for x in args do if !jis(x, .Number) do return 0
	start, stop, step: f64 = 0, 0, 1
	switch len(args) {
	case 1:
		stop = janet_unwrap_number(args[0])
	case 2:
		start, stop = janet_unwrap_number(args[0]), janet_unwrap_number(args[1])
	case 3:
		start, stop, step = janet_unwrap_number(args[0]), janet_unwrap_number(args[1]), janet_unwrap_number(args[2])
	case:
		return 0
	}
	count := (stop - start) / step if step != 0 else 0
	return math.ceil(count) if count > 0 else 0
}

// The bytes x adds to text made of it (string, describe, %v, ...): its own, escaped (at most
// 4 per byte, with quotes) or a short description. A Janet function's description carries
// its name, which can be as long as the cell's source: refused rather than measured.
@(private = "file")
text_size :: proc "contextless" (x: Janet, escaped: bool) -> f64 {
	#partial switch janet_type(x) {
	case .String, .Symbol, .Keyword, .Buffer, .Abstract:
		if s, ok := jbytes(x); ok do return f64(len(s)) * (4 if escaped else 1) + 3
	case .Function:
		janet_panic("in a cell, a function is not made into text")
	}
	return SHORT_TEXT
}

// The bytes string/format (and buffer/format, errorf) adds for format args[at] and the
// values after it, item by item as the core's janet_buffer_format reads them.
@(private = "file")
format_size :: proc "contextless" (args: []Janet, at: int) -> f64 {
	if at >= len(args) do return 0
	format, ok := jbytes(args[at])
	if !ok do return 0
	values := args[at + 1:]
	size: f64
	next := 0
	for i := 0; i < len(format); {
		c := format[i]
		i += 1
		if c != '%' || i < len(format) && format[i] == '%' {
			if c == '%' do i += 1
			size += 1
			continue
		}
		if next >= len(values) do break // the core refuses: not enough values
		x := values[next]
		next += 1
		for i < len(format) && strings.index_byte("-+ #0", format[i]) >= 0 do i += 1
		for i < len(format) && (format[i] == '.' || format[i] >= '0' && format[i] <= '9') do i += 1
		if i >= len(format) do break
		conversion := format[i]
		i += 1
		switch conversion {
		case 's':
			s, _ := jbytes(x)
			size += f64(len(s)) + SHORT_TEXT
		case 'V':
			size += text_size(x, false)
		case 'v':
			size += text_size(x, true)
		case 'j', 'p', 'P', 'q', 'Q', 'm', 'M', 'n', 'N':
			// These print a structure's contents: in a cell, only of what is not one, whose
			// text is a value's description (an array's would repeat a shared part each time).
			if jis(x, .Array) || jis(x, .Tuple) || jis(x, .Table) || jis(x, .Struct) {
				janet_panic("in a cell, %j, %p, %q, %m and %n format text, numbers, keywords and symbols, not structures")
			}
			size += text_size(x, true) + SHORT_TEXT
		case:
			size += SHORT_TEXT
		}
	}
	return size
}

// How many times pattern occurs in text, by KMP (linear in both): overlapping ones too, or
// each after the end of the one before, as string/split and string/replace-all take them.
@(private = "file")
occurrences :: proc "contextless" (text, pattern: string, overlapping: bool) -> int {
	m := len(pattern)
	if m == 0 || m > len(text) do return 0
	context = runtime.default_context()
	fail := make([]i32, m) // as Janet's own search table, 4 bytes per pattern byte
	defer delete(fail)
	for i, k := 1, i32(0); i < m; i += 1 {
		for k > 0 && pattern[i] != pattern[k] do k = fail[k - 1]
		if pattern[i] == pattern[k] do k += 1
		fail[i] = k
	}
	n := 0
	for i, k := 0, i32(0); i < len(text); i += 1 {
		for k > 0 && text[i] != pattern[k] do k = fail[k - 1]
		if text[i] == pattern[k] do k += 1
		if int(k) == m {
			n += 1
			k = fail[m - 1] if overlapping else 0
		}
	}
	return n
}

// The leading fields of Janet's JanetVM (src/core/state.h of 1.43.1, the same for every
// build option) up to gc_suspend: Janet does not publish next_collection, its count of the
// bytes allocated since its last collection. check_vm_head verifies the layout against the
// published janet_gclock, janet_gcpressure and gcinterval when each VM starts.
@(private = "file")
VM_Head :: struct {
	user, top_dyns, core_env:                   rawptr,
	stackn, auto_suspend:                       i32,
	fiber, root_fiber, signal_buf, return_reg:  rawptr,
	coerce_error:                               i32,
	registry:                                   rawptr,
	registry_cap, registry_count:               uint,
	registry_dirty:                             i32,
	abstract_registry, cache:                   rawptr,
	cache_capacity, cache_count, cache_deleted: u32,
	gensym_counter:                             [8]u8,
	blocks, weak_blocks:                        rawptr,
	gc_interval, next_collection, block_count:  uint,
	gc_suspend:                                 i32,
}
#assert(offset_of(VM_Head, next_collection) == 168)

@(private = "file")
vm_head :: proc "contextless" () -> ^VM_Head {
	return (^VM_Head)(janet_local_vm())
}

@(private = "file")
check_vm_head :: proc(core: ^Janet_Table) {
	vm := vm_head()
	handle := janet_gclock()
	locked := vm.gc_suspend == handle + 1
	janet_gcunlock(handle)
	before := vm.next_collection
	janet_gcpressure(4096)
	gcinterval := janet_unwrap_cfunction(jfield(janet_get(janet_wrap_table(core), jsymbol("gcinterval")), "value"))
	if !locked || vm.gc_suspend != handle || vm.next_collection != before + 4096 || f64(vm.gc_interval) != janet_unwrap_number(gcinterval(0, nil)) {
		panic("cell_env.odin: Janet's JanetVM is not laid out as VM_Head says")
	}
}

// The one watchdog: armed by the outermost native/cell-resume on its thread, it interrupts
// that thread's VM once, at the deadline or as soon as it finds the VM's count of allocated
// bytes past the call's limit (it looks every POLL); disarming under the mutex means no
// interrupt arrives after the resume has returned. A guard that refuses an allocation, or a
// value too large to compare (check_value), stops the call the same way (stop_call).
@(private = "file")
Watchdog :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	vm:       rawptr,
	deadline: time.Time,
	limit:    uint, // the VM's next_collection past which the call is over its memory
	armed:    bool,
	fired:    bool,
	stop:     Stop, // why the call was stopped, but for its time
	thread:   ^thread.Thread,
}
@(private = "file")
Stop :: enum u8 {
	None,
	Memory, // it went over its memory
	Value, // it built a tuple or struct larger than CELL_VALUE_NODES
}
@(private = "file")
watchdog: Watchdog
@(private = "file", thread_local)
resume_depth: int
// The running call's memory on this thread: the VM's next_collection past which it is over.
@(private = "file", thread_local)
cell_call: struct {
	vm:    ^VM_Head, // nil outside a call
	limit: uint,
}
@(private = "file")
POLL :: time.Millisecond

@(private = "file")
watch :: proc() {
	w := &watchdog
	sync.mutex_lock(&w.mutex)
	for {
		if !w.armed || w.fired {
			sync.cond_wait(&w.cond, &w.mutex)
			continue
		}
		// Written by the VM's thread as it allocates: an aligned word, read whole.
		if sync.atomic_load_explicit(&(^VM_Head)(w.vm).next_collection, .Relaxed) > w.limit {
			w.stop = .Memory
		} else if left := time.diff(time.now(), w.deadline); left > 0 {
			sync.cond_wait_with_timeout(&w.cond, &w.mutex, min(left, POLL))
			continue
		}
		janet_interpreter_interrupt(w.vm)
		w.fired = true
	}
}

@(private = "file")
stop_call :: proc "contextless" (why: Stop) {
	w := &watchdog
	sync.mutex_lock(&w.mutex)
	if w.stop == .None do w.stop = why
	if w.armed && !w.fired {
		janet_interpreter_interrupt(w.vm)
		w.fired = true
	}
	sync.mutex_unlock(&w.mutex)
}

// Refuses an allocation of need bytes that would take the running cell call past its
// memory: the call is stopped, and the cell gets this error, which it cannot outlive.
@(private = "file")
charge :: proc "contextless" (need: f64) {
	if cell_call.vm == nil || !(f64(cell_call.vm.next_collection) + need > f64(cell_call.limit)) do return
	stop_call(.Memory)
	janet_panic("an activated cell would allocate more than its memory and was stopped")
}

// Values: comparing two tuples or structs (=, compare, a table's or struct's key) walks
// them together as trees inside one native call, and a cell can share parts (a DAG,
// (set t [t t]) 40 times is 2^40 as a tree). So no tuple or struct a cell can reach is
// larger than CELL_VALUE_NODES as a tree (each value counted at each reference; a string,
// which compares by its bytes, as one per STRING_NODE_BYTES too; a table, array or other
// value is one, as comparison does not enter it): such a value costs at most that much to
// compare with any other. One call that inserts many keys (table, struct, table/to-struct)
// compares each with those of the same hash, so their summed size is bounded the same way
// (check_keys). The ways a cell gets one, each bounded:
//   its source's constants (checked as it is loaded: generations.janet check-compiled),
//   its own instructions (none builds one: a tuple or struct in its code is a call of the
//     checked constructor, and the compiled code is verified to hold no mktup, mkbtp or
//     mkstu: a quasiquote or a destructuring (def [a & r] x) that would build one is refused),
//   its functions' rest arguments (& xs and &keys k: checked first, also verified;
//     &named's struct is not reachable),
//   the core functions (those that build them of what they are given are checked,
//     VALUE_CHECKED, and the rest return what they were given or tables, arrays and text),
//   the host (cell-data: at most cell-data-max-nodes values, shared parts counted each time).
CELL_VALUE_NODES :: 1_000_000
// About what comparing this many bytes of two strings costs (memcmp) against a node's step.
@(private = "file")
STRING_NODE_BYTES :: 128

// A leaf as a comparison counts it: one, a string one per STRING_NODE_BYTES too.
@(private = "file")
leaf_size :: proc "contextless" (x: Janet) -> int {
	if !jis(x, .String) do return 1
	s, _ := jbytes(x)
	return 1 + len(s) / STRING_NODE_BYTES
}

// The size as a tree of each tuple or struct a cell builds, by its address: kept for one
// resume, while the collector is locked, so building on a checked value costs its width.
@(private = "file", thread_local)
value_sizes: map[rawptr]int
@(private = "file", thread_local)
tree_stack: [dynamic]Tree_Frame

// Smaller trees are walked again rather than kept: a reference to one costs at most this.
@(private = "file")
MEMO_MIN :: 64

@(private = "file")
Tree_Frame :: struct {
	node:  rawptr,
	items: [^]Janet, // a tuple's elements, a struct's keys and values
	n, i:  i32,
	pairs: bool,
	size:  int,
}

// x as Janet's comparison walks it: (node, items) of a tuple or struct, else ok = false.
@(private = "file")
open_tree :: proc "contextless" (x: Janet) -> (frame: Tree_Frame, ok: bool) {
	#partial switch janet_type(x) {
	case .Tuple:
		data: [^]Janet
		n: i32
		janet_indexed_view(x, &data, &n)
		return {node = rawptr(data), items = data, n = n, size = 1}, true
	case .Struct:
		kvs: [^]Janet_KV
		count, capacity: i32
		janet_dictionary_view(x, &kvs, &count, &capacity)
		return {node = rawptr(kvs), items = ([^]Janet)(kvs), n = 2 * capacity, pairs = true, size = 1}, true
	}
	return {}, false
}

// The size of x as a tree, or more than limit (then not all of it is walked): each distinct
// tuple or struct is walked once, its size kept in sizes.
@(private = "file")
tree_size :: proc(x: Janet, sizes: ^map[rawptr]int, limit: int) -> int {
	root, ok := open_tree(x)
	if !ok do return leaf_size(x)
	flat, count := true, 1
	for item, i in root.items[:root.n] {
		if jis(item, .Tuple) || jis(item, .Struct) do flat = false
		if !root.pairs || !jis(root.items[i - i % 2], .Nil) do count += leaf_size(item)
	}
	if flat do return count // nothing nested: no walk
	if size, known := sizes[root.node]; known do return size
	stack := &tree_stack
	clear(stack)
	append(stack, root)
	for {
		top := &stack[len(stack) - 1]
		if top.i < top.n {
			child := top.items[top.i]
			if top.pairs && top.i % 2 == 0 && jis(child, .Nil) {
				top.i += 2 // an empty slot of a struct
				continue
			}
			top.i += 1
			frame, nested := open_tree(child)
			size := leaf_size(child)
			if nested {
				known: bool
				if size, known = sizes[frame.node]; !known {
					append(stack, frame)
					continue
				}
			}
			top.size += size
			if top.size > limit do return limit + 1
			continue
		}
		done := pop(stack)
		if done.size > MEMO_MIN do sizes[done.node] = done.size
		if len(stack) == 0 do return done.size
		parent := &stack[len(stack) - 1]
		parent.size += done.size
		if parent.size > limit do return limit + 1
	}
}

// Stops the running cell call (or, outside one, refuses) when x, or an element of x if it
// is an array (the pairs of pairs, the slices of partition), is a tuple or struct larger
// than CELL_VALUE_NODES as a tree.
@(private = "file")
check_value :: proc(x: Janet) {
	over :: proc(x: Janet, sizes: ^map[rawptr]int) -> bool {
		if !jis(x, .Array) do return tree_size(x, sizes, CELL_VALUE_NODES) > CELL_VALUE_NODES
		data: [^]Janet
		n: i32
		janet_indexed_view(x, &data, &n)
		for item in data[:n] do if tree_size(item, sizes, CELL_VALUE_NODES) > CELL_VALUE_NODES do return true
		return false
	}
	too_large: bool
	if cell_call.vm != nil {
		if len(value_sizes) > 4 * CELL_VALUE_NODES do clear(&value_sizes)
		too_large = over(x, &value_sizes)
	} else {
		// Not kept: the collector may run before the next check.
		sizes: map[rawptr]int
		too_large = over(x, &sizes)
		delete(sizes)
	}
	if too_large do too_large_value()
}

@(private = "file")
too_large_value :: proc "contextless" () -> ! {
	if cell_call.vm != nil do stop_call(.Value)
	janet_panic("an activated cell built a tuple or struct of more than 1000000 values, or a table or struct whose keys are as many together (shared parts counted each time), and was stopped")
}

// Stops the running cell call (or, outside one, refuses) when the keys a guarded call
// inserts (KEY_GUARDS: table's and struct's arguments k v ..., table/to-struct's table's
// keys) are more than CELL_VALUE_NODES together as trees. table/to-struct's prototype is
// refused: a chain of them would put many keys in one struct/proto-flatten (thaw).
@(private = "file")
check_keys :: proc(g: Guard, args: []Janet) {
	sizes := &value_sizes
	local: map[rawptr]int
	defer delete(local)
	if cell_call.vm == nil {
		sizes = &local // not kept: the collector may run before the next check
	} else if len(value_sizes) > 4 * CELL_VALUE_NODES {
		clear(&value_sizes)
	}
	total := 0
	add :: proc(key: Janet, total: ^int, sizes: ^map[rawptr]int) {
		total^ += tree_size(key, sizes, CELL_VALUE_NODES)
		if total^ > CELL_VALUE_NODES do too_large_value()
	}
	#partial switch g {
	case .Table, .Struct:
		for i := 0; i < len(args); i += 2 do add(args[i], &total, sizes)
	case .Table_To_Struct:
		if len(args) > 1 do janet_panic("table/to-struct: in a cell, a struct has no prototype")
		if len(args) == 1 && jis(args[0], .Table) {
			t := (^Table)(janet_unwrap_pointer(args[0]))
			for kv in t.data[:t.capacity] do if !jis(kv.key, .Nil) do add(kv.key, &total, sizes)
		}
	}
}

//   (native/cell-value x) -> x, or the call is stopped (see check_value)
native_cell_value :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	check_value(argv[0])
	return argv[0]
}

//   (native/cell-code thunk) -> thunk
// Refuses a cell's compiled form (thunk, its definitions nested ones included) that could
// build a tuple or struct unchecked, or a table without check_keys: an instruction that makes
// one (JOP_MAKE_TUPLE, _BRACKET_TUPLE, _STRUCT, _TABLE: a bracket, struct or table literal left
// in its code, a quasiquote, a destructuring (def [a & r] x)), a constant larger than check_value allows, or a function
// whose named rest parameter (& xs, &keys k: the call frame makes it of the arguments) is
// not checked first, as generations.janet construct-checked compiles it:
// (push rest) (ldc f native/cell-value) (call _ f). &named's struct has no name.
native_cell_code :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	if !jis(argv[0], .Function) do janet_panic("native/cell-code: expected a function")
	verify :: proc(def: ^Func_Def) {
		code := def.bytecode[:def.bytecode_length]
		for instruction in code {
			switch instruction & 0xFF {
			case JOP_MAKE_STRUCT, JOP_MAKE_TABLE, JOP_MAKE_TUPLE, JOP_MAKE_BRACKET_TUPLE:
				janet_panic("generation: a cell builds tuples, structs and tables with tuple, struct, table and the like, not a quasiquote or a destructuring with &")
			}
		}
		for constant in def.constants[:def.constants_length] do check_value(constant)
		if def.flags & FUNCDEF_VARARG != 0 {
			rest := u32(def.arity)
			named := def.flags & FUNCDEF_HASSYMBOLMAP == 0
			for symbol in ([^]Symbol_Map)(def.symbolmap)[:def.symbolmap_length] do named ||= symbol.slot_index == rest
			check := janet_wrap_cfunction(native_cell_value)
			checked :=
				len(code) >= 3 &&
				code[0] & 0xFF == JOP_PUSH && code[0] >> 8 == rest &&
				code[1] & 0xFF == JOP_LOAD_CONSTANT && code[1] >> 16 < u32(def.constants_length) && def.constants[code[1] >> 16] == check &&
				code[2] & 0xFF == JOP_CALL && code[2] >> 16 == (code[1] >> 8) & 0xFF
			if named && !checked do janet_panic("generation: a cell's function checks its rest parameter first (so it cannot destructure its parameters)")
		}
		for sub in def.defs[:def.defs_length] do verify(sub)
	}
	verify((^Function)(janet_unwrap_pointer(argv[0])).def)
	return argv[0]
}

// janet.h's opcodes (enum JanetOpCode; an instruction's low byte) and definition flags.
@(private = "file")
JOP_LOAD_CONSTANT :: 44
@(private = "file")
JOP_PUSH :: 49
@(private = "file")
JOP_CALL :: 53
@(private = "file")
JOP_MAKE_STRUCT :: 67
@(private = "file")
JOP_MAKE_TABLE :: 68
@(private = "file")
JOP_MAKE_TUPLE :: 69
@(private = "file")
JOP_MAKE_BRACKET_TUPLE :: 70
@(private = "file")
FUNCDEF_VARARG :: 0x10000
@(private = "file")
FUNCDEF_HASSYMBOLMAP :: 0x40000

// janet.h's (1.43.1) object layouts, as the collector reads them: what the walk of what a
// cell retains reads (native/cell-retained).
@(private = "file")
GC_Head :: struct {
	flags: i32,
	next:  rawptr,
}
@(private = "file")
Fiber :: struct {
	gc:                                                   GC_Head,
	flags, frame, stackstart, stacktop, capacity, maxstack: i32,
	env:                                                  rawptr,
	data:                                                 [^]Janet,
	child:                                                ^Fiber,
	last_value:                                           Janet,
}
// A call's frame on a fiber's stack: JANET_FRAME_SIZE values just below its slots.
@(private = "file")
Stack_Frame :: struct {
	func:             ^Function,
	pc:               rawptr,
	env:              ^Func_Env,
	prevframe, flags: i32,
}
@(private = "file")
FRAME_SIZE :: 4
@(private = "file")
Array :: struct {
	gc:              GC_Head,
	count, capacity: i32,
	data:            [^]Janet,
}
@(private = "file")
Buffer :: struct {
	gc:              GC_Head,
	count, capacity: i32,
	data:            [^]u8,
}
@(private = "file")
Table :: struct {
	gc:                       GC_Head,
	count, capacity, deleted: i32,
	data:                     [^]Janet_KV,
	proto:                    ^Table,
}
@(private = "file")
Tuple_Head :: struct {
	gc:                                GC_Head,
	length, hash, sm_line, sm_column: i32,
}
@(private = "file")
Struct_Head :: struct {
	gc:                     GC_Head,
	length, hash, capacity: i32,
	proto:                  [^]Janet_KV,
}
@(private = "file")
String_Head :: struct {
	gc:           GC_Head,
	length, hash: i32,
}
@(private = "file")
Abstract_Head :: struct {
	gc:   GC_Head,
	type: rawptr,
	size: uint,
}
@(private = "file")
Func_Def :: struct {
	gc:                                                       GC_Head,
	environments:                                             [^]i32,
	constants:                                                [^]Janet,
	defs:                                                     [^]^Func_Def,
	bytecode, closure_bitset:                                 [^]u32,
	sourcemap, source, name, symbolmap:                       rawptr,
	flags, slotcount, arity, min_arity, max_arity:            i32,
	constants_length, bytecode_length, environments_length:  i32,
	defs_length, symbolmap_length, named_args_count:          i32,
}
@(private = "file")
Symbol_Map :: struct {
	birth_pc, death_pc, slot_index: u32,
	symbol:                         rawptr,
}
@(private = "file")
Func_Env :: struct {
	gc:             GC_Head,
	as:             rawptr, // the fiber while offset > 0, else the values
	length, offset: i32,
}
@(private = "file")
Function :: struct {
	gc:  GC_Head,
	def: ^Func_Def,
	// envs: [def.environments_length]^Func_Env follow
}
#assert(size_of(Tuple_Head) == 32 && size_of(Struct_Head) == 40 && size_of(String_Head) == 24)
#assert(size_of(Abstract_Head) == 32 && size_of(Table) == 48 && size_of(Array) == 32)
#assert(offset_of(Fiber, data) == 48 && offset_of(Fiber, child) == 56 && offset_of(Fiber, last_value) == 64)
#assert(size_of(Stack_Frame) == FRAME_SIZE * size_of(Janet) && size_of(Func_Env) == 32 && size_of(Function) == 24)
#assert(offset_of(Func_Def, flags) == 88 && offset_of(Func_Def, named_args_count) == 128)

// A fiber's status bits (src/core/fiber.h: JANET_FIBER_STATUS_MASK, _OFFSET) and the status a
// stopped cell's fiber is given: JANET_STATUS_ERROR, finished, so the collector copies out
// the frames closures still hold (janet_env_maybe_detach) instead of keeping its stack.
@(private = "file")
STATUS_MASK :: 0x3F0000
@(private = "file")
STATUS_ERROR :: 1

// Marks fiber finished, with the fibers it was resuming (a try's, nested: its child chain,
// which the VM keeps to continue them), each let go of its child: never to be resumed.
@(private = "file")
finish_fiber :: proc "contextless" (fiber: rawptr) {
	for f := (^Fiber)(fiber); f != nil; {
		f.flags = (f.flags & ~i32(STATUS_MASK)) | (STATUS_ERROR << 16)
		next := f.child
		f.child = nil
		f = next
	}
}

// Whether the collector copies out of fiber the frames closures hold (janet_env_maybe_detach:
// dead, error, user0-4) rather than keeping it whole.
@(private = "file")
fiber_finished :: proc "contextless" (fiber: ^Fiber) -> bool {
	s := janet_fiber_status(fiber)
	return s == 0 || s == STATUS_ERROR || s >= 4 && s <= 8
}

// Verifies the status bits and the child link where cell_env.odin reads and sets them: a
// fiber that resumed one which yielded holds it as its child.
@(private = "file")
check_fiber_status :: proc() {
	pair: Janet
	source :: "(def c (fiber/new (fn [] (yield 1)) :e)) (def p (fiber/new (fn [] (resume c)) :y)) (resume p) [p c]"
	if janet_dostring(janet_core_env(nil), source, "cell_env.odin", &pair) != 0 do panic("cell_env.odin: no fiber")
	data: [^]Janet
	n: i32
	janet_indexed_view(pair, &data, &n)
	parent, child := (^Fiber)(janet_unwrap_fiber(data[0])), (^Fiber)(janet_unwrap_fiber(data[1]))
	if parent.child != child do panic("cell_env.odin: Janet's fiber child is not where cell_env.odin reads it")
	finish_fiber(parent)
	if janet_fiber_status(parent) != STATUS_ERROR || janet_fiber_status(child) != STATUS_ERROR || parent.child != nil {
		panic("cell_env.odin: Janet's fiber status is not where cell_env.odin sets it")
	}
}

// The walk's own: kept from one walk to the next (unless one was large).
@(private = "file", thread_local)
walk_seen: map[rawptr]bool
@(private = "file", thread_local)
walk_defs: map[^Func_Def]bool
@(private = "file", thread_local)
walk_stack: [dynamic]Janet

//   (native/cell-retained roots thunks limit) -> bytes
// What a generation holds between calls, as Janet counts memory: everything reachable from
// roots (and the constants of its code: thunks are its compiled top-level forms, and their
// definitions, nested ones included, are the cell's), counting each object once, until more
// than limit bytes are found. A function is entered (its closure environments) when its
// definition is the cell's or the core's (partial's closure holds what a cell gave it);
// any other (a host-call stub, the scope handle) is the host's and ends the walk there. A
// fiber (a try's, which `([e f] ...)` hands the cell, or one a closure's environment is on)
// is walked as the collector marks it (janet_mark_fiber): its last value, its argument
// stack, each frame's function, environment and values, and the fiber it is resuming; but
// the values of a host function's frame (run-fiber's own, a host-call stub's: what the host
// passes or is passed while the call runs) and its environment table, which the host sets
// (the cell's own, whose bindings are its compiled forms' constants, or the host's: a cell
// cannot set one, and a try's fiber inherits it). A closure's environment still on a finished
// fiber's stack is the values of its frame the closure uses (the collector copies them out,
// janet_env_detach); on any other fiber, that whole fiber.
native_cell_retained :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 3)
	limit := janet_unwrap_number(argv[2]) if jis(argv[2], .Number) else 0
	seen, cell_defs, stack := &walk_seen, &walk_defs, &walk_stack
	defer if len(seen) > 1 << 16 {
		delete(seen^)
		seen^ = {}
		shrink(stack, 0)
	}
	clear(seen)
	clear(cell_defs)
	clear(stack)
	add_def :: proc(def: ^Func_Def, defs: ^map[^Func_Def]bool, stack: ^[dynamic]Janet) {
		if def == nil || def in defs do return
		defs[def] = true
		append(stack, ..def.constants[:def.constants_length])
		for sub in def.defs[:def.defs_length] do add_def(sub, defs, stack)
	}
	thunks: [^]Janet
	n: i32
	if janet_indexed_view(argv[1], &thunks, &n) != 0 {
		for thunk in thunks[:n] do if jis(thunk, .Function) do add_def((^Function)(janet_unwrap_pointer(thunk)).def, cell_defs, stack)
	}
	append(stack, argv[0])
	bytes: f64
	for len(stack) > 0 && bytes <= limit {
		x := pop(stack)
		t := janet_type(x)
		#partial switch t {
		case .Number, .Nil, .Boolean, .CFunction, .Pointer:
			continue
		}
		p := janet_unwrap_pointer(x)
		if t == .String || t == .Symbol || t == .Keyword {
			// A short one is counted at each reference (a keyword is short), a long one once.
			length := ((^String_Head)(uintptr(p) - size_of(String_Head))).length
			if length > 64 {
				if p in seen do continue
				seen[p] = true
			}
			bytes += f64(size_of(String_Head)) + f64(length) + 1
			continue
		}
		if p in seen do continue
		seen[p] = true
		#partial switch t {
		case .Buffer:
			bytes += f64(size_of(Buffer)) + f64((^Buffer)(p).capacity)
		case .Array:
			a := (^Array)(p)
			bytes += f64(size_of(Array)) + f64(a.capacity) * size_of(Janet)
			append(stack, ..a.data[:a.count])
		case .Table:
			tb := (^Table)(p)
			bytes += f64(size_of(Table)) + f64(tb.capacity) * size_of(Janet_KV)
			for kv in tb.data[:tb.capacity] do if !jis(kv.key, .Nil) do append(stack, kv.key, kv.value)
			if tb.proto != nil do append(stack, janet_wrap_table((^Janet_Table)(tb.proto)))
		case .Tuple:
			head := (^Tuple_Head)(uintptr(p) - size_of(Tuple_Head))
			bytes += f64(size_of(Tuple_Head)) + f64(head.length) * size_of(Janet)
			append(stack, ..([^]Janet)(p)[:head.length])
		case .Struct:
			head := (^Struct_Head)(uintptr(p) - size_of(Struct_Head))
			bytes += f64(size_of(Struct_Head)) + f64(head.capacity) * size_of(Janet_KV)
			for kv in ([^]Janet_KV)(p)[:head.capacity] do if !jis(kv.key, .Nil) do append(stack, kv.key, kv.value)
			if head.proto != nil do append(stack, janet_wrap_struct(head.proto))
		case .Abstract:
			bytes += f64(size_of(Abstract_Head)) + f64(((^Abstract_Head)(uintptr(p) - size_of(Abstract_Head))).size)
		case .Fiber:
			fiber := (^Fiber)(p)
			bytes += f64(size_of(Fiber)) + f64(fiber.capacity) * size_of(Janet)
			append(stack, fiber.last_value)
			if fiber.stacktop > fiber.stackstart do append(stack, ..fiber.data[fiber.stackstart:fiber.stacktop])
			for i, j := fiber.frame, fiber.stackstart - FRAME_SIZE; i > 0; {
				frame := (^Stack_Frame)(&fiber.data[i - FRAME_SIZE])
				if frame.func != nil do append(stack, janet_wrap_function(frame.func))
				if env := frame.env; env != nil && !(env in seen) {
					// Its values are this frame's (below), or a copy of them once detached.
					seen[env] = true
					bytes += f64(size_of(Func_Env)) + (f64(env.length) * size_of(Janet) if env.offset == 0 else 0)
				}
				if j > i && (frame.func == nil || frame.func.def in cell_defs || frame.func.def in core_defs) {
					append(stack, ..fiber.data[i:j])
				}
				j = i - FRAME_SIZE
				i = frame.prevframe
			}
			if fiber.child != nil do append(stack, janet_wrap_fiber(fiber.child))
		case .Function:
			f := (^Function)(p)
			if f.def == nil do continue
			envs := ([^]^Func_Env)(uintptr(p) + size_of(Function))[:f.def.environments_length]
			bytes += f64(size_of(Function)) + f64(len(envs)) * size_of(rawptr)
			if !(f.def in cell_defs) && !(f.def in core_defs) do continue
			for env in envs {
				if env == nil || env in seen do continue
				seen[env] = true
				bytes += f64(size_of(Func_Env)) + f64(env.length) * size_of(Janet)
				if env.offset < 0 do continue // only unmarshalling makes one
				if env.offset == 0 {
					if env.as != nil do append(stack, ..([^]Janet)(env.as)[:env.length])
					continue
				}
				fiber := (^Fiber)(env.as)
				if !fiber_finished(fiber) {
					append(stack, janet_wrap_fiber(fiber))
					continue
				}
				// What janet_env_detach copies: the frame's values its function's closures use.
				values := fiber.data[env.offset:][:env.length]
				used := (^Stack_Frame)(&fiber.data[env.offset - FRAME_SIZE]).func.def.closure_bitset
				for value, k in values do if used == nil || used[k >> 5] & (1 << (u32(k) & 31)) != 0 do append(stack, value)
			}
		}
	}
	return janet_wrap_number(bytes)
}

@(private = "file")
SIGNAL_NAMES :: [?]cstring{"ok", "error", "debug", "yield", "user0", "user1", "user2", "user3", "user4", "user5", "user6", "user7", "interrupt", "await"}
@(private = "file")
SIGNAL_OK :: 0
@(private = "file")
SIGNAL_ERROR :: 1
@(private = "file")
SIGNAL_HOST_CALL :: 10 // user6

native_cell_resume :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 5, 6)
	if !jis(argv[0], .Fiber) || !jis(argv[3], .Number) || !jis(argv[4], .Number) || argc == 6 && !jis(argv[5], .Number) && !jis(argv[5], .Nil) {
		janet_panic("native/cell-resume: expected (fiber value raise? seconds bytes &opt charged-since)")
	}
	@(static) origin: time.Tick
	if origin == {} do origin = time.tick_now()
	charged: f64
	if argc == 6 && jis(argv[5], .Number) do charged = max(time.duration_seconds(time.tick_since(origin)) - janet_unwrap_number(argv[5]), 0)
	budget := janet_unwrap_number(argv[3]) - charged
	bytes := clamp(janet_unwrap_number(argv[4]), 0, 1 << 52)
	fiber := janet_unwrap_fiber(argv[0])
	if janet_fiber_can_resume(fiber) == 0 do janet_panic("native/cell-resume: the fiber cannot be resumed")
	vm := vm_head()
	start := vm.next_collection
	limit := start + uint(bytes)
	outermost := resume_depth == 0
	w := &watchdog
	if outermost {
		sync.mutex_lock(&w.mutex)
		if w.armed {
			sync.mutex_unlock(&w.mutex)
			janet_panic("native/cell-resume: another thread's cell is running")
		}
		if w.thread == nil do w.thread = thread.create_and_start(watch)
		w.vm = vm
		w.deadline = time.time_add(time.now(), time.Duration(max(budget, 0) * f64(time.Second)))
		w.limit = limit
		w.armed, w.fired, w.stop = true, false, .None
		sync.cond_signal(&w.cond)
		sync.mutex_unlock(&w.mutex)
	}
	// No collection while the fiber runs, so next_collection only grows (and the sizes of
	// the values checked stay valid); host calls (between resumes) run with the collector as
	// it was.
	gc := janet_gclock()
	clear(&value_sizes)
	outer := cell_call
	cell_call = {vm, min(limit, outer.limit) if outer.vm != nil else limit}
	started := time.now()
	out: Janet
	resume_depth += 1
	sig := janet_continue_signal(fiber, argv[1], &out, 1 if janet_truthy(argv[2]) != 0 else 0)
	resume_depth -= 1
	spent := time.duration_seconds(time.since(started)) + charged
	allocated := vm.next_collection - start
	cell_call = outer
	janet_gcunlock(gc)
	sync.mutex_lock(&w.mutex)
	stop := w.stop
	if stop == .None && f64(allocated) > bytes do stop = .Memory
	if outermost {
		if w.fired do janet_interpreter_interrupt_handled(w.vm)
		w.armed, w.fired, w.stop = false, false, .None
	}
	sync.mutex_unlock(&w.mutex)
	// A fiber that stopped otherwise than by returning, an error or a host call is never
	// resumed: finished, with the fibers it was resuming, so each holds only what closures
	// made in it still reach.
	if stop != .None || !(sig == SIGNAL_OK || sig == SIGNAL_ERROR || sig == SIGNAL_HOST_CALL) do finish_fiber(fiber)
	names := SIGNAL_NAMES
	signal: cstring = "memory" if stop == .Memory else "too-large" if stop == .Value else names[sig] if int(sig) < len(names) else "error"
	result := janet_array(5)
	janet_array_push(result, jkeyword(signal))
	janet_array_push(result, out)
	janet_array_push(result, janet_wrap_number(spent))
	janet_array_push(result, janet_wrap_number(time.duration_seconds(time.tick_since(origin))))
	janet_array_push(result, janet_wrap_number(f64(allocated)))
	return janet_wrap_array(result)
}
