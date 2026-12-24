package chez

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"

// The names a session's cells can use, and what the cells define. Nothing else
// is reachable from them: not Chez's other names, by whatever form its reader
// spells them, nor another environment, a library, native code or a file, unless
// a name that gives it was allowed. `eval`, `interpret`, `compile` and
// `top-level-value` are safe to allow: a cell runs with the sandbox as its
// interaction environment.
//
// It stays where it is while a cell runs in it, and runs one at a time, on any
// thread.
Sandbox :: struct {
	environment: Object, // locked
	hosts:       []Host_Function,
	// Its host functions are numbered from here. No number is used twice in the
	// process, so a procedure that got into another sandbox calls nothing there.
	first_host:  uint,
	allocator:   mem.Allocator,
}

// A procedure of the program that cells call as `(name text)`. It answers a text,
// or a problem, which the cell gets as a raised condition.
//
// It runs on the cell's thread, in the context `run_cell` was called in, except
// that `context.temp_allocator` is emptied once the answer was taken: that is
// where an answer belongs. It may block without holding up other threads, but
// its cell stops only once it returned, so what blocks for long observes the
// cell's `stop` itself. It must not call this package; and a panic in it ends
// the process.
Host_Function :: struct {
	name: string,
	call: proc(data: rawptr, input: string) -> (output: string, problem: Problem),
	data: rawptr,
}

// The most steps a cell may take, and how many it took. A step is a tick of
// Chez's timer, about a procedure call or a turn of a loop; a cell that waits in a
// host function takes none. They are counted SLICE_STEPS at a time.
//
// A cell and the threads that look at its budget share it by these procedures.
Step_Budget :: struct {
	limit: u64,
	used:  u64,
}

// As `runtime.ss` has it: how often a cell looks whether it has to stop.
SLICE_STEPS :: 10_000

// Holds from the running cell's next slice, for a host function too.
set_step_limit :: proc(budget: ^Step_Budget, limit: u64) {
	sync.atomic_store(&budget.limit, limit)
}

step_limit :: proc(budget: ^Step_Budget) -> u64 {
	return sync.atomic_load(&budget.limit)
}

// What the running cell took so far, or the last one.
steps_used :: proc(budget: ^Step_Budget) -> u64 {
	return sync.atomic_load(&budget.used)
}

// How a cell ended. The numbers are `runtime.ss`'s.
Ending :: enum {
	// `text` is what `write` makes of the last form's values, a space between.
	Value = 0,
	// `text` is Chez's text for the condition. The forms before it took effect.
	Raised = 1,
	Stopped = 2,
	// `text` says by how much.
	Heap_Cap_Exceeded = 3,
	Steps_Spent = 4,
}

Report :: struct {
	ending:       Ending,
	text:         string,
	// What it wrote to its output and error ports.
	output:       string,
	error_output: string,
}

destroy_report :: proc(report: Report, allocator := context.allocator) {
	delete(report.text, allocator)
	delete(report.output, allocator)
	delete(report.error_output, allocator)
}

// The cell this thread runs, for what `runtime.ss` calls.
@(private)
Running_Cell :: struct {
	sandbox:  ^Sandbox,
	stop:     ^bool,
	steps:    ^Step_Budget,
	context_: runtime.Context,
	// The host functions' `context.temp_allocator`.
	answers:  runtime.Arena,
}

@(private, thread_local)
running: ^Running_Cell

// What the thread's last call of a host function answered, for `take_reply`.
@(private, thread_local)
answer: string

@(private)
hosts_numbered: uint

// Allow the names of Chez's `scheme-environment` in `allow` (one it does not have
// is passed over) and bind `hosts`; one name at least, of either. A name is one
// word. An auxiliary keyword (`else`, `=>`, `_`, `...`) is allowed with the forms
// that read it.
make_sandbox :: proc(
	allow: []string,
	hosts: []Host_Function = nil,
) -> (
	sandbox: Sandbox,
	problem: Problem,
) {
	assert_outside_cells()
	boot() or_return

	spec := strings.builder_make(context.temp_allocator)
	for name in allow {
		check_name(name) or_return
		strings.write_string(&spec, name)
		strings.write_byte(&spec, ' ')
	}
	first_host := sync.atomic_add(&hosts_numbered, len(hosts))
	for host, i in hosts {
		check_name(host.name) or_return
		fmt.sbprintf(&spec, "\n%d %s", first_host + uint(i), host.name)
	}

	enter()
	defer leave()
	reply := Scall1(scheme.runtime.make_sandbox, scheme_string(strings.to_string(spec)))
	if integer(item(reply, 0)) != 0 {
		context.allocator = context.temp_allocator
		return {}, fmt.tprintf("could not build the sandbox: %s", text_of(item(reply, 1)))
	}
	environment := item(reply, 1)
	Slock_object(environment)
	return {environment, slice.clone(hosts), first_host, context.allocator}, nil

	check_name :: proc(name: string) -> Problem {
		// As Unicode and Chez have it; core's `is_space` takes more.
		is_white_space :: proc(r: rune) -> bool {
			switch r {
			case '\t' ..= '\r', ' ', 0x85, 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
				return true
			}
			return false
		}
		if name == "" || strings.index_proc(name, is_white_space) >= 0 {
			return fmt.tprintf("invalid Scheme name %q", name)
		}
		return nil
	}
}

// Free what the sandbox's cells defined. Chez never frees an environment itself,
// which is a few kilobytes; this clears every binding it can.
destroy_sandbox :: proc(sandbox: ^Sandbox) {
	assert_outside_cells()
	if sandbox.environment == nil {
		return
	}
	enter()
	Scall1(scheme.runtime.clear_sandbox, sandbox.environment)
	Sunlock_object(sandbox.environment)
	leave()
	delete(sandbox.hosts, sandbox.allocator)
	sandbox^ = {}
}

// Read the forms of `source` and evaluate them in turn, on this thread. What
// they define stays in the sandbox, whatever ends the cell. Its output ports are
// its own, and its input is empty.
//
// It ends at the first slice after `stop` was set (atomically, by any thread),
// `steps` ran out, or the heap went over its cap. It then runs nothing more, the
// `after` thunks of its `dynamic-wind`s included. Without `stop` or `steps`
// nothing of the kind ends it.
run_cell :: proc(
	sandbox: ^Sandbox,
	source: string,
	stop: ^bool = nil,
	steps: ^Step_Budget = nil,
) -> (
	report: Report,
) {
	assert_outside_cells()
	assert(sandbox.environment != nil, "the sandbox was not made")
	if steps != nil {
		sync.atomic_store(&steps.used, 0)
	}
	cell := Running_Cell {
		sandbox  = sandbox,
		stop     = stop,
		steps    = steps,
		context_ = context,
	}
	cell.answers.backing_allocator = context.allocator
	cell.context_.temp_allocator = runtime.arena_allocator(&cell.answers)
	defer runtime.arena_destroy(&cell.answers)
	running = &cell
	defer running = nil

	enter()
	defer leave()
	reply := Scall2(scheme.runtime.run_cell, sandbox.environment, scheme_string(source))
	return {
		ending = Ending(integer(item(reply, 0))),
		text = text_of(item(reply, 1)),
		output = text_of(item(reply, 2)),
		error_output = text_of(item(reply, 3)),
	}
}

// Chez's thread is not active in a host function, and would be corrupted.
@(private)
assert_outside_cells :: proc(loc := #caller_location) {
	assert(running == nil, "a host function called Scheme", loc)
}

@(private)
is_stop_requested :: proc "c" () -> c.int {
	is_requested := running != nil && running.stop != nil && sync.atomic_load(running.stop)
	return c.int(is_requested)
}

// Whether the running cell has now taken more steps than it may.
@(private)
count_slice :: proc "c" (steps: uint) -> c.int {
	if running == nil || running.steps == nil {
		return 0
	}
	budget := running.steps
	used := sync.atomic_add(&budget.used, u64(steps)) + u64(steps)
	return c.int(used > sync.atomic_load(&budget.limit))
}

// Call a host function; the answer waits for `take_reply`. The result is its
// length, or -1 less it for a problem.
@(private)
call_host :: proc "c" (number: uint, text: [^]byte, length: uint) -> int {
	cell := running
	if cell == nil || number - cell.sandbox.first_host >= uint(len(cell.sandbox.hosts)) {
		answer = "this host function is of another sandbox"
		return -1 - len(answer)
	}
	context = cell.context_
	host := cell.sandbox.hosts[number - cell.sandbox.first_host]
	output, problem := host.call(host.data, string(text[:length]))
	refusal, is_refused := problem.?
	answer = refusal if is_refused else output
	return -1 - len(answer) if is_refused else len(answer)
}

// Copy the waiting answer to `into`, which has its length.
@(private)
take_reply :: proc "c" (into: [^]byte) {
	copy(into[:len(answer)], answer)
	answer = ""
	if running != nil {
		context = running.context_
		free_all(context.temp_allocator)
	}
}
