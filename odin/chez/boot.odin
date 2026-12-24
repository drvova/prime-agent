package chez

import "base:runtime"
import "core:c/libc"
import "core:sync"
import "core:thread"

@(private, rodata)
petite_boot := #load("../../target/odin/chez/petite.boot")
@(private, rodata)
scheme_boot := #load("../../target/odin/chez/scheme.boot")

// Why something was refused, for a person. nil is no problem.
Problem :: Maybe(string)

// The procedures `runtime.ss` evaluates to, in its order. They are locked.
@(private)
Runtime :: struct {
	make_sandbox:  Object,
	run_cell:      Object,
	clear_sandbox: Object,
}

@(private)
scheme: struct {
	once:       sync.Once,
	runtime:    Runtime,
	problem:    Problem,
	fatal_exit: proc "contextless" (),
}

// What `runtime.ss` calls, by the names it knows them by.
@(private)
entry_points := [?]struct {
	name:    cstring,
	address: rawptr,
} {
	{"pa_chez_cancel_requested", rawptr(is_stop_requested)},
	{"pa_chez_step_slice", rawptr(count_slice)},
	{"pa_chez_host_call", rawptr(call_host)},
	{"pa_chez_host_reply_take", rawptr(take_reply)},
	{"pa_chez_heap_cap", rawptr(heap_cap)},
	{"pa_chez_generation_bytes", rawptr(generation_bytes)},
	{"pa_chez_collect_young", rawptr(collect_young)},
	{"pa_chez_collect_old", rawptr(collect_old)},
	{"pa_chez_collect_full_done", rawptr(collect_full_done)},
	{"pa_chez_collect_trip_bytes", rawptr(collect_trip_bytes)},
	{"pa_chez_collect_max_generation", rawptr(collect_max_generation)},
}

// Boot the process's one Chez, unless it is booted: 60 to 80 ms and about 20 MB.
// Any thread may call it, at any time; the others wait for the one that boots.
// What needs Chez calls it, so calling it first only moves the wait.
//
// The process's signal handlers are as before when it returns.
boot :: proc() -> Problem {
	sync.once_do(&scheme.once, proc() {
		// The thread that builds the heap is Chez's base thread. Every thread that
		// runs Scheme later starts from a copy of its parameters and timer handler,
		// so it runs no cell, which could change them.
		booting := thread.create_and_start(boot_on_this_thread)
		if booting == nil {
			scheme.problem = "Chez Scheme could not boot: no thread could be started"
			return
		}
		thread.destroy(booting)
	})
	return scheme.problem
}

// Name the procedure called when Chez cannot go on (it is out of memory, or
// found its own state broken), on the thread where that happened, before the
// process aborts. It must not enter Scheme, and should allocate little. Only the
// first is taken; false says there was one.
set_fatal_exit :: proc(hook: proc "contextless" ()) -> bool {
	_, taken := sync.atomic_compare_exchange_strong(&scheme.fatal_exit, nil, hook)
	return taken
}

@(private)
abnormal_exit :: proc "c" () {
	if hook := sync.atomic_load(&scheme.fatal_exit); hook != nil {
		hook()
	}
	libc.abort()
}

@(private)
boot_on_this_thread :: proc() {
	pa_chez_signals_save()
	Sscheme_init(abnormal_exit)
	Sregister_boot_file_bytes("petite", raw_data(petite_boot), len(petite_boot))
	Sregister_boot_file_bytes("scheme", raw_data(scheme_boot), len(scheme_boot))
	Sbuild_heap(nil, nil) // which makes this thread active
	pa_chez_signals_restore()

	for entry in entry_points {
		Sforeign_symbol(entry.name, entry.address)
	}
	procedures := evaluate(#load("runtime.ss", string))
	scheme.runtime = {item(procedures, 0), item(procedures, 1), item(procedures, 2)}
	Slock_object(scheme.runtime.make_sandbox)
	Slock_object(scheme.runtime.run_cell)
	Slock_object(scheme.runtime.clear_sandbox)
	Sdeactivate_thread()
}

// The value of one form in Chez's own environment, which nothing confines. A
// condition the form raises ends the process.
@(private)
evaluate :: proc(source: string) -> Object {
	port := Scall1(top_level("open-input-string"), scheme_string(source))
	Slock_object(port)
	form := Scall1(top_level("read"), port)
	Sunlock_object(port)
	return Scall1(top_level("eval"), form)
}

// Whether Chez keeps a context for this thread, which ends with the thread.
@(private, thread_local)
has_context: bool

@(init, private)
end_contexts_with_their_threads :: proc "contextless" () {
	runtime.add_thread_local_cleaner(proc "contextless" () {
		if has_context {
			Sactivate_thread()
			Sdestroy_thread()
		}
	})
}

// Make the calling thread active, so that it may enter Scheme, until `leave`. A
// collection waits for every active thread to reach it, so a thread is active
// only while it runs Scheme.
@(private)
enter :: proc() {
	if Sactivate_thread() != 0 {
		has_context = true
	}
}

@(private)
leave :: proc() {
	Sdeactivate_thread()
}
