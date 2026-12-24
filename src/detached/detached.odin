package detached

// Threads nobody waits for: they free themselves as they end

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"


// What a thread runs. Its own to free, once its starter has let go of it
@(private)
Launch :: struct($T: typeid) {
	data:     T,
	run:      proc(data: T),
	released: bool, // atomic: the starter touches neither this nor the thread again
}


// Runs `run` with `data` on a thread that frees itself, which may be after the
// caller's allocator is gone (a test's): the thread is the heap's, as what `data`
// holds for it to free must be. The caller's context isn't passed on, so the
// thread's temp memory is freed as it ends.
//
// Not core:thread's `self_cleanup` alone: `thread.start` still unlocks the thread's
// mutex once it runs, by when a quick one has freed itself. On Windows that breaks
// what has the memory by then: the lock of a thread being started, stuck for good
start :: proc(data: $T, run: proc(data: T)) {
	context.allocator = runtime.heap_allocator()

	l := new(Launch(T))
	l.data = data
	l.run = run

	t := thread.create_and_start_with_poly_data(l, run_launch, self_cleanup = true)
	if t == nil {
		free(l)
		return
	}
	sync.atomic_store(&l.released, true)
}


@(private)
run_launch :: proc(l: ^Launch($T)) {
	l.run(l.data)

	// Nearly always so by now
	for !sync.atomic_load(&l.released) {
		time.sleep(time.Millisecond)
	}
	free(l, runtime.heap_allocator())
}
