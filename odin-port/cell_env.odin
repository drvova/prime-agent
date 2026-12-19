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
//
// A cell's code also runs on the host's thread, so each call into it is bounded in running
// time (agent/generations.janet bounded): it runs in its own fiber, resumed only by
//   (native/cell-resume fiber value raise? seconds &opt charged-since) -> @[signal value spent at]
// which resumes fiber with value (raised in it as an error when raise?) and, unless a
// resume is already running further out on this thread (whose bound then covers this one),
// has the VM interrupted (janet_interpreter_interrupt) once the fiber has run for seconds.
// at is when it returned (seconds on a monotonic clock); charged-since, such an at, charges
// the time since then (host work done for the cell between resumes) first: spent includes it.
// signal is the keyword of what the fiber stopped with: :ok, :error, :user6 (a host call
// the caller performs, outside the fiber), ... or :interrupt when its time ran out. An
// interrupt is not masked by try, protect or defer (they catch errors and user signals
// 0-4), so it reaches this resume, which marks it handled before any other Janet code
// runs; since host code never runs in the fiber, it only ever stops the cell's own code.
// Time between resumes counts only when charged. A native call that never returns to the VM
// cannot be interrupted, so the core here holds none whose time is not about linear in
// its data (no peg/*: a backtracking grammar takes exponential time on a few bytes); one
// over huge data (a string/repeat of gigabytes) still runs to its end.
import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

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
	"partition", "partition-by", "pos?", "postwalk", "prewalk", "product", "put", "put-in",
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
@(private = "file")
CELL_MACROS :: [?]cstring {
	"%=", "*=", "++", "+=", "--", "-=", "->", "->>", "-?>", "-?>>", "/=", "and", "as->", "as?->",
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

// The one watchdog: armed by the outermost native/cell-resume on its thread, it interrupts
// that thread's VM at the deadline, once; disarming under the mutex means no interrupt
// arrives after the resume has returned.
@(private = "file")
Watchdog :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	vm:       rawptr,
	deadline: time.Time,
	armed:    bool,
	fired:    bool,
	thread:   ^thread.Thread,
}
@(private = "file")
watchdog: Watchdog
@(private = "file", thread_local)
resume_depth: int

@(private = "file")
watch :: proc() {
	w := &watchdog
	sync.mutex_lock(&w.mutex)
	for {
		if !w.armed || w.fired {
			sync.cond_wait(&w.cond, &w.mutex)
			continue
		}
		if left := time.diff(time.now(), w.deadline); left > 0 {
			sync.cond_wait_with_timeout(&w.cond, &w.mutex, left)
			continue
		}
		janet_interpreter_interrupt(w.vm)
		w.fired = true
	}
}

@(private = "file")
SIGNAL_NAMES :: [?]cstring{"ok", "error", "debug", "yield", "user0", "user1", "user2", "user3", "user4", "user5", "user6", "user7", "interrupt", "await"}

native_cell_resume :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_arity(argc, 4, 5)
	if !jis(argv[0], .Fiber) || !jis(argv[3], .Number) || argc == 5 && !jis(argv[4], .Number) && !jis(argv[4], .Nil) {
		janet_panic("native/cell-resume: expected (fiber value raise? seconds &opt charged-since)")
	}
	@(static) origin: time.Tick
	if origin == {} do origin = time.tick_now()
	charged: f64
	if argc == 5 && jis(argv[4], .Number) do charged = max(time.duration_seconds(time.tick_since(origin)) - janet_unwrap_number(argv[4]), 0)
	budget := janet_unwrap_number(argv[3]) - charged
	fiber := janet_unwrap_fiber(argv[0])
	if janet_fiber_can_resume(fiber) == 0 do janet_panic("native/cell-resume: the fiber cannot be resumed")
	outermost := resume_depth == 0
	w := &watchdog
	if outermost {
		sync.mutex_lock(&w.mutex)
		if w.armed {
			sync.mutex_unlock(&w.mutex)
			janet_panic("native/cell-resume: another thread's cell is running")
		}
		if w.thread == nil do w.thread = thread.create_and_start(watch)
		w.vm = janet_local_vm()
		w.deadline = time.time_add(time.now(), time.Duration(max(budget, 0) * f64(time.Second)))
		w.armed, w.fired = true, false
		sync.cond_signal(&w.cond)
		sync.mutex_unlock(&w.mutex)
	}
	started := time.now()
	out: Janet
	resume_depth += 1
	sig := janet_continue_signal(fiber, argv[1], &out, 1 if janet_truthy(argv[2]) != 0 else 0)
	resume_depth -= 1
	spent := time.duration_seconds(time.since(started)) + charged
	if outermost {
		sync.mutex_lock(&w.mutex)
		if w.fired do janet_interpreter_interrupt_handled(w.vm)
		w.armed, w.fired = false, false
		sync.mutex_unlock(&w.mutex)
	}
	names := SIGNAL_NAMES
	result := janet_array(4)
	janet_array_push(result, jkeyword(names[sig] if int(sig) < len(names) else "error"))
	janet_array_push(result, out)
	janet_array_push(result, janet_wrap_number(spent))
	janet_array_push(result, janet_wrap_number(time.duration_seconds(time.tick_since(origin))))
	return janet_wrap_array(result)
}
