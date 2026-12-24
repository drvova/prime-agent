package agent

import "base:runtime"
import "core:thread"

// Run `body(data)` on a thread of its own, under the caller's context: it
// allocates where the caller does. `thread.destroy` joins it, and its starter
// always does, so nothing a run started outlives the run. Nil when the system
// has no thread to give.
@(private)
start_thread :: proc(data: $T, body: proc(data: T)) -> ^thread.Thread {
	return thread.create_and_start_with_poly_data2(data, body, proc(data: T, body: proc(data: T)) {
			body(data)
			free_thread_temp_allocator()
		}, init_context = context)
}

// A thread that starts with a given context keeps its temp allocator until told.
@(private)
free_thread_temp_allocator :: proc() {
	if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
}
