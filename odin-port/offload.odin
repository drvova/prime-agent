package main

// Native work that waits (an eval cell and the requests it makes, a helper process's
// reply) runs on its own thread while the calling fiber is suspended, so the event loop
// keeps serving other fibers. The thread never calls the Janet API: it works on native
// state its caller handed over (and nobody else touches until it finishes); `finish`
// then runs on the main thread, from the event loop, and its value resumes the fiber
// (raised as an error if finish sets offload_raise).
// Every in-flight piece of work counts as active for SIGINT (transport.odin), except a
// wait for the user (busy = false).
import "base:runtime"
import "core:sync"

@(private = "file")
Offload :: struct {
	work:   proc(data: rawptr),
	finish: proc(data: rawptr, resumed: bool) -> Janet, // resumed: the fiber still waits for the value
	data:   rawptr,
	sched:  u32, // the waiting fiber's schedule count when it began to wait
	busy:   bool,
}

// The leading fields of Janet's JanetFiber (janet.h, built with JANET_EV) up to sched_id,
// which Janet increments whenever the fiber is scheduled: a fiber resumed meanwhile (an
// ev/cancel, say) is no longer waiting for this work, even if it waits for something else.
@(private = "file")
Fiber_Head :: struct {
	gc_flags:   i32,
	gc_data:    rawptr,
	flags:      i32,
	frame:      i32,
	stackstart: i32,
	stacktop:   i32,
	capacity:   i32,
	maxstack:   i32,
	env:        rawptr,
	data:       rawptr,
	child:      rawptr,
	last_value: Janet,
	sched_id:   u32,
}
#assert(offset_of(Fiber_Head, sched_id) == 72)

@(private = "file")
sched_id :: proc(fiber: rawptr) -> u32 {
	return sync.atomic_load(&(^Fiber_Head)(fiber).sched_id)
}

// Set by work whose owner can abandon it (a session closed while its cell runs).
@(thread_local)
work_abort: ^bool

// Set by work that can be cancelled on its own (a session's cells: native/session-cancel).
@(thread_local)
work_cancel: ^bool

// Set by cleanup work that must finish even after a cancel or SIGINT (it has its own bound).
@(thread_local)
work_uncancellable: bool

// Whether work on this thread should stop: SIGINT, its own cancel, or its owner abandoned it.
interrupted :: proc "contextless" () -> bool {
	if work_uncancellable do return work_abort != nil && sync.atomic_load(work_abort)
	return sync.atomic_load(&cancel_requested) || work_abort != nil && sync.atomic_load(work_abort) ||
		work_cancel != nil && sync.atomic_load(work_cancel)
}

// Work in progress on threads; with transfers, what SIGINT cancels instead of exiting.
natives_busy: i32

// Set by a finish (main thread) whose value is an error to raise in the fiber.
offload_raise: bool

// Suspends the calling fiber until work(data), on a new thread, and finish(data), on the
// main thread, are done; the call returns finish's value. Call it last: no deferred code
// of the caller runs.
// Work that only waits for the user (busy = false) is not something SIGINT cancels.
await_thread :: proc(work: proc(data: rawptr), finish: proc(data: rawptr, resumed: bool) -> Janet, data: rawptr, busy := true) -> ! {
	o := new(Offload, runtime.heap_allocator())
	fiber := janet_root_fiber()
	o^ = {work, finish, data, sched_id(fiber), busy}
	janet_gcroot(janet_wrap_fiber(fiber))
	if busy do sync.atomic_add(&natives_busy, 1)
	janet_ev_threaded_call(offload_run, {argp = o, fiber = fiber}, offload_done)
	janet_await()
}

@(private = "file")
TEMP_BLOCK_SIZE :: 64 * 1024

@(private = "file")
offload_run :: proc "c" (msg: Janet_EV_Message) -> Janet_EV_Message {
	context = runtime.default_context()
	o := (^Offload)(msg.argp)
	// The thread's temporary memory starts small and grows in blocks as needed: the
	// default first block (4 MiB, zeroed) per thread would be resident memory times the
	// number of cells running at once.
	runtime.default_temp_allocator_init(&runtime.global_default_temp_allocator_data, TEMP_BLOCK_SIZE, runtime.heap_allocator())
	o.work(o.data)
	// The thread's temporary memory goes with it.
	runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
	return msg
}

@(private = "file")
offload_done :: proc "c" (msg: Janet_EV_Message) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	o := (^Offload)(msg.argp)
	if o.busy do sync.atomic_sub(&natives_busy, 1)
	// A fiber cancelled while it waited no longer takes the value, even if it now waits
	// for something else; finish still cleans up.
	resumed := janet_fiber_can_resume(msg.fiber) != 0 && sched_id(msg.fiber) == o.sched
	offload_raise = false
	value := o.finish(o.data, resumed)
	if resumed do janet_schedule_signal(msg.fiber, value, 1 if offload_raise else 0) // JANET_SIGNAL_ERROR / OK
	offload_raise = false
	janet_gcunroot(janet_wrap_fiber(msg.fiber))
	free(o, runtime.heap_allocator())
}
