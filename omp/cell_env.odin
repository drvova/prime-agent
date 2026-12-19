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
//             core values into its expansion, is never a value the cell can call)
//     extras: {symbol janet-function}, the host functions the capabilities grant; a
//             native or anything but a Janet function is refused, as is a core name.
// The lists are taken from the pristine core environment at startup, before any host
// native or module is defined, so neither host Janet nor a cell can change what they mean.
import "base:runtime"

@(private = "file")
CELL_FUNCTIONS :: [?]cstring {
	"%", "*", "+", "-", "/", "<", "<=", "=", ">", ">=", "not=", "not",
	"abstract?", "accumulate", "accumulate2", "all", "any?", "apply", "array", "array/clear",
	"array/concat", "array/ensure", "array/fill", "array/insert", "array/join", "array/new",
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
	"false?", "filter", "find", "find-index", "first", "flatten", "flatten-into", "freeze",
	"frequencies", "from-pairs", "function?", "gensym", "geomean", "get", "get-in", "group-by",
	"has-key?", "has-value?", "hash", "idempotent?", "identity", "in", "inc", "index-of",
	"indexed?", "int/s64", "int/to-number", "int/u64", "int?", "interleave", "interpose",
	"invert", "juxt*", "keep", "keys", "keyword", "keyword/slice", "keyword?", "kvs", "last",
	"length", "lengthable?", "map", "mapcat", "math/abs", "math/acos", "math/asin", "math/atan",
	"math/atan2", "math/ceil", "math/cos", "math/e", "math/exp", "math/floor", "math/inf",
	"math/int-max", "math/int-min", "math/log", "math/log10", "math/log2", "math/nan", "math/pi",
	"math/pow", "math/random", "math/round", "math/sin", "math/sqrt", "math/tan", "math/trunc",
	"max", "max-of", "mean", "merge", "merge-into", "min", "min-of", "mod", "nan?", "nat?",
	"neg?", "next", "nil?", "number?", "odd?", "one?", "pairs", "parse", "parse-all", "partial",
	"partition", "partition-by", "peg/compile", "peg/find", "peg/find-all", "peg/match",
	"peg/replace", "peg/replace-all", "pos?", "postwalk", "prewalk", "product", "put", "put-in",
	"range", "reduce", "reduce2", "reverse", "reverse!", "scan-number", "slice", "some", "sort",
	"sort-by", "sorted", "sorted-by", "string", "string/ascii-lower", "string/ascii-upper",
	"string/bytes", "string/check-set", "string/find", "string/find-all", "string/format",
	"string/from-bytes", "string/has-prefix?", "string/has-suffix?", "string/join",
	"string/repeat", "string/replace", "string/replace-all", "string/reverse", "string/slice",
	"string/split", "string/trim", "string/triml", "string/trimr", "string?", "struct",
	"struct/to-table", "struct?", "sum", "symbol", "symbol/slice", "symbol?", "table",
	"table/clear", "table/clone", "table/new", "table/to-struct", "table?", "take", "take-until",
	"take-while", "thaw", "true?", "truthy?", "tuple", "tuple/brackets", "tuple/join",
	"tuple/slice", "tuple/type", "tuple?", "type", "update", "update-in", "values", "walk",
	"zero?", "zipcoll",
}

// Macros whose expansions only call allowed functions or insert core values for their own
// control flow (try, defer, ...). Excluded: anything evaluating at compile time, defining
// macros, touching dynamic bindings, fibers' signals (label, prompt, generate) or ev.
// as-macro is the one exception: seq, tabseq, when-let, repeat, -?> and loop's :let/:when
// expand to (as-macro <core macro> ...), so without it they cannot be used. It calls only
// its first element, and source text cannot hold a function value: there it is a symbol,
// keyword or tuple (a lookup at most); only an allowed macro's expansion inserts one.
@(private = "file")
CELL_MACROS :: [?]cstring {
	"%=", "*=", "++", "+=", "--", "-=", "->", "->>", "-?>", "-?>>", "/=", "and", "as->", "as?->", "as-macro",
	"assert", "assertf", "case", "catseq", "comment", "cond", "def-", "default", "defer", "defn",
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
	functions := CELL_FUNCTIONS
	macros := CELL_MACROS
	cell_functions = take(core, functions[:])
	cell_macros = take(core, macros[:])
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
