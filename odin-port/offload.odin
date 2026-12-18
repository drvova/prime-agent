package main

// Native work that waits (an eval cell and the requests it makes, a helper process's
// reply) runs on its own thread while the calling fiber is suspended, so the event loop
// keeps serving other fibers. The thread never calls the Janet API: it works on native
// state its caller handed over (and nobody else touches until it finishes); `finish`
// then runs on the main thread, from the event loop, and its value resumes the fiber.
// Every in-flight piece of work counts as active for SIGINT (transport.odin).
import "base:runtime"
import "core:sync"

@(private = "file")
Offload :: struct {
	work:   proc(data: rawptr),
	finish: proc(data: rawptr, resumed: bool) -> Janet, // resumed: the fiber still waits for the value
	data:   rawptr,
}

// Set by work whose owner can abandon it (a session closed while its cell runs).
@(thread_local)
work_abort: ^bool

// Set by work that can be cancelled on its own (a session's cells: native/session-cancel).
@(thread_local)
work_cancel: ^bool

// Whether work on this thread should stop: SIGINT, its own cancel, or its owner abandoned it.
interrupted :: proc "contextless" () -> bool {
	return sync.atomic_load(&cancel_requested) || work_abort != nil && sync.atomic_load(work_abort) ||
		work_cancel != nil && sync.atomic_load(work_cancel)
}

// Work in progress on threads; with transfers, what SIGINT cancels instead of exiting.
natives_busy: i32

// Suspends the calling fiber until work(data), on a new thread, and finish(data), on the
// main thread, are done; the call returns finish's value. Call it last: no deferred code
// of the caller runs.
await_thread :: proc(work: proc(data: rawptr), finish: proc(data: rawptr, resumed: bool) -> Janet, data: rawptr) -> ! {
	o := new(Offload, runtime.heap_allocator())
	o^ = {work, finish, data}
	fiber := janet_root_fiber()
	janet_gcroot(janet_wrap_fiber(fiber))
	sync.atomic_add(&natives_busy, 1)
	janet_ev_threaded_call(offload_run, {argp = o, fiber = fiber}, offload_done)
	janet_await()
}

@(private = "file")
offload_run :: proc "c" (msg: Janet_EV_Message) -> Janet_EV_Message {
	context = runtime.default_context()
	o := (^Offload)(msg.argp)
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
	sync.atomic_sub(&natives_busy, 1)
	// A fiber cancelled while it waited no longer takes the value; finish still cleans up.
	resumed := janet_fiber_can_resume(msg.fiber) != 0
	value := o.finish(o.data, resumed)
	if resumed do janet_schedule(msg.fiber, value)
	janet_gcunroot(janet_wrap_fiber(msg.fiber))
	free(o, runtime.heap_allocator())
}
