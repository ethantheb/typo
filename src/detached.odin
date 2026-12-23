package editor

// Threads nobody waits for: they free themselves as they end

import "base:runtime"
import "core:thread"


// Runs `run` with `data` on a thread that frees itself, which may be after the
// caller's allocator is gone (a test's): the thread is the heap's, as what
// `data` holds for it to free must be. The caller's context isn't passed on,
// so the thread's temp memory is freed as it ends
start_detached :: proc(data: $T, run: proc(data: T)) {
	context.allocator = runtime.heap_allocator()
	thread.create_and_start_with_poly_data(data, run, self_cleanup = true)
}
