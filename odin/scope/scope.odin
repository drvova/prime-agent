/*
What is a session's own in a process that hosts many: its environment, its working
directory, its log, and values other packages keep for it. In a session's code
these stand for the process's, which that code never reads itself.

A scope is entered by thread, and a thread a session starts enters the scope it was
started from. A thread in none (a command, the daemon's own) gets the process's.
*/
package scope

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

import "pa:wire"

Scope :: struct {
	id:        string,
	directory: string,
	// Laid over the process's environment. It may hold secrets.
	variables: wire.Texts `fmt:"-"`,
	// The names of the process's variables the session does not see.
	hidden:    []string,
	log:       Maybe(Log),
	lock:      sync.Mutex,
	ended:     bool,
	hooks:     [dynamic]Hook,
	values:    map[typeid]rawptr,
	allocator: runtime.Allocator,
}

// Takes the lines a session's code logs, on whatever thread it runs.
Log :: struct {
	line: proc(data: rawptr, text: string),
	data: rawptr,
}

Hook :: struct {
	run:  proc(data: rawptr),
	data: rawptr,
}

@(thread_local, private = "file")
entered: ^Scope

// Everything given is copied. The scope is freed with `destroy` when no thread is in
// it any more: one whose thread never came back is never freed.
create :: proc(
	id, directory: string,
	variables: wire.Texts,
	hidden: []string,
	log: Maybe(Log) = nil,
	allocator := context.allocator,
) -> ^Scope {
	scope := new(Scope, allocator)
	scope^ = {
		id        = strings.clone(id, allocator),
		directory = strings.clone(directory, allocator),
		variables = wire.clone(variables, allocator),
		hidden    = wire.clone(hidden, allocator),
		log       = log,
		hooks     = make([dynamic]Hook, allocator),
		values    = make(map[typeid]rawptr, allocator),
		allocator = allocator,
	}
	return scope
}

destroy :: proc(scope: ^Scope) {
	allocator := scope.allocator
	delete(scope.id, allocator)
	delete(scope.directory, allocator)
	wire.destroy(&scope.variables, allocator)
	wire.destroy(&scope.hidden, allocator)
	delete(scope.hooks)
	delete(scope.values)
	free(scope, allocator)
}

// The scope this thread is in, or nil.
current :: proc() -> ^Scope {
	return entered
}

// Puts this thread in `scope`, nil for none, until the block it is called in ends.
@(deferred_out = leave)
enter :: proc(scope: ^Scope) -> (before: ^Scope) {
	before = entered
	entered = scope
	return before
}

@(private = "file")
leave :: proc(before: ^Scope) {
	entered = before
}

/*
Ends this lifetime of the session, once its host serves it no more. A thread of it
that still runs is refused every durable write from now on (`live_problem`), so
that nothing is written where the session's next lifetime writes. Then the hooks
run, each until what it stops has stopped.
*/
end :: proc(scope: ^Scope) {
	sync.lock(&scope.lock)
	sync.atomic_store(&scope.ended, true)
	hooks := scope.hooks
	scope.hooks = make([dynamic]Hook, scope.allocator)
	sync.unlock(&scope.lock)
	for hook in hooks {
		hook.run(hook.data)
	}
	delete(hooks)
}

// Runs `hook` when the lifetime ends, at once if it has: for work of the session on
// threads its host does not own.
at_end :: proc(scope: ^Scope, hook: Hook) {
	sync.lock(&scope.lock)
	has_ended := scope.ended
	if !has_ended {
		append(&scope.hooks, hook)
	}
	sync.unlock(&scope.lock)
	if has_ended {
		hook.run(hook.data)
	}
}

// Why this thread may write nothing that lasts, in `context.temp_allocator`; ""
// when it may. Asked before every such write.
live_problem :: proc() -> string {
	if entered == nil || !sync.atomic_load(&entered.ended) {
		return ""
	}
	return fmt.tprintf(
		"session lifetime %s has ended: its remaining threads do not write",
		entered.id,
	)
}

// Keeps `value` as the session's one value of its type. It stays its giver's, to
// outlive the scope.
set_value :: proc(scope: ^Scope, value: ^$T) {
	sync.guard(&scope.lock)
	scope.values[T] = value
}

// The session's value of type `T`, or nil.
value_of :: proc(scope: ^Scope, $T: typeid) -> ^T {
	sync.guard(&scope.lock)
	return (^T)(scope.values[T])
}

// Logs a line: a session's to its own log, any other to standard error.
log_line :: proc(text: string) {
	if entered != nil {
		if log, has_log := entered.log.?; has_log {
			log.line(log.data, text)
			return
		}
	}
	fmt.eprintln(text)
}

// The variable's value, allocated in `allocator`. One that is not UTF-8 counts as
// not set.
variable :: proc(name: string, allocator := context.allocator) -> (value: string, ok: bool) {
	if entered != nil {
		if own, is_own := wire.text_of(entered.variables, name); is_own {
			return strings.clone(own, allocator), true
		}
		if slice.contains(entered.hidden, name) {
			return "", false
		}
	}
	value = os.lookup_env(name, allocator) or_return
	if !utf8.valid_string(value) {
		delete(value, allocator)
		return "", false
	}
	return value, true
}

// Every variable by its name, in the names' order, without those that are not UTF-8.
variables :: proc(allocator := context.allocator) -> wire.Texts {
	found := make([dynamic]wire.Text, allocator)
	for entry in environment() {
		name, equals, value := split_variable(entry)
		if equals && utf8.valid_string(entry) {
			append(&found, wire.Text{strings.clone(name, allocator), strings.clone(value, allocator)})
		}
	}
	slice.sort_by(found[:], proc(a, b: wire.Text) -> bool {return a.name < b.name})
	return wire.Texts(found[:])
}

// A Windows variable's name may start with `=`.
@(private = "file")
split_variable :: proc(entry: string) -> (name: string, ok: bool, value: string) {
	equals := strings.index_byte(entry[min(1, len(entry)):], '=') + 1
	if equals == 0 {
		return "", false, ""
	}
	return entry[:equals], true, entry[equals + 1:]
}

// The environment as a process is given it, in `context.temp_allocator`.
@(private = "file")
environment :: proc() -> []string {
	context.allocator = context.temp_allocator
	entries, _ := os.environ(context.temp_allocator)
	if entered == nil {
		return entries
	}
	merged := make([dynamic]string, 0, len(entries) + len(entered.variables))
	for entry in entries {
		name, _, _ := split_variable(entry)
		_, is_own := wire.text_of(entered.variables, name)
		if !is_own && !slice.contains(entered.hidden, name) {
			append(&merged, entry)
		}
	}
	for own in entered.variables {
		if !slice.contains(entered.hidden, own.name) {
			append(&merged, strings.concatenate({own.name, "=", own.value}))
		}
	}
	return merged[:]
}

// The working directory, allocated in `allocator`.
directory :: proc(allocator := context.allocator) -> (path: string, err: os.Error) {
	if entered != nil {
		return strings.clone(entered.directory, allocator), nil
	}
	return os.get_working_directory(allocator)
}

// `process` with the session's environment, `changes` laid over it, and its working
// directory where that is still there and `process` names none. What it adds is in
// `context.temp_allocator`.
process_in_scope :: proc(process: os.Process_Desc, changes: ..wire.Text) -> os.Process_Desc {
	process := process
	env := make([dynamic]string, context.temp_allocator)
	next: for entry in environment() {
		name, _, _ := split_variable(entry)
		for change in changes {
			if change.name == name {
				continue next
			}
		}
		append(&env, entry)
	}
	for change in changes {
		append(&env, fmt.tprintf("%s=%s", change.name, change.value))
	}
	process.env = env[:]
	if process.working_dir == "" && entered != nil && os.is_directory(entered.directory) {
		process.working_dir = entered.directory
	}
	return process
}
