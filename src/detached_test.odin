package editor

// Threads that free themselves take nothing from their starter's allocator

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"


@(private = "file")
Ran :: struct {
	done: sync.Sema,
}


@(private = "file")
run_it :: proc(r: ^Ran) {
	sync.sema_post(&r.done)
}


@(test)
test_detached_thread_is_the_heaps :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)

	r: Ran
	{
		context.allocator = mem.tracking_allocator(&tracker)
		start_detached(&r, run_it)
	}
	testing.expect(t, sync.sema_wait_with_timeout(&r.done, 10 * time.Second), "it didn't run")
	testing.expect_value(t, tracker.total_allocation_count, 0)
}


// A large index is freed on such a thread: its list and paths are the heap's
@(test)
test_large_index_is_the_heaps :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)

	heap := runtime.heap_allocator()
	files := make([dynamic]string, heap)
	defer delete(files)
	for _ in 0 ..= FREE_ON_THREAD do append(&files, strings.clone("a", heap))
	{
		context.allocator = mem.tracking_allocator(&tracker)
		free_files(&files)
	}
	testing.expect_value(t, len(files), 0)
	testing.expect_value(t, tracker.total_allocation_count, 0)
}
