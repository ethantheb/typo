package detached

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"


@(private = "file")
STARTERS :: 8

@(private = "file")
STARTS :: 1500


@(private = "file")
Starter :: struct {
	thread: ^thread.Thread,
	ran:    int, // atomic
}


@(private = "file")
count_run :: proc(ran: ^int) {
	sync.atomic_add(ran, 1)
}


@(private = "file")
start_many :: proc(s: ^Starter) {
	for _ in 0 ..< STARTS do start(&s.ran, count_run)
}


// Threads that end at once, started by several at a time, so each one's memory soon
// is another's: every one runs, and no starter is left stuck. The starters are of low
// priority, so more of what they start ends before they go on
@(test)
test_quick_threads_from_many_starters :: proc(t: ^testing.T) {
	@(static) starters: [STARTERS]Starter
	for &s in starters {
		s.thread = thread.create_and_start_with_poly_data(&s, start_many, priority = .Low)
	}

	began := time.tick_now()
	for &s in starters {
		for !thread.is_done(s.thread) || sync.atomic_load(&s.ran) < STARTS {
			if time.tick_since(began) > 60 * time.Second {
				testing.fail_now(t, "a starter or a thread is stuck")
			}
			time.sleep(time.Millisecond)
		}
		thread.destroy(s.thread)
	}
}


@(private = "file")
Ended :: struct {
	launch: ^Launch(^bool),
	done:   bool, // atomic
}


@(private = "file")
set_ran :: proc(ran: ^bool) {
	sync.atomic_store(ran, true)
}


@(private = "file")
run_to_end :: proc(e: ^Ended) {
	run_launch(e.launch)
	sync.atomic_store(&e.done, true)
}


// A thread whose work is done goes on until its starter has let go of it
@(test)
test_waits_for_its_starter :: proc(t: ^testing.T) {
	ran: bool
	l := new(Launch(^bool), runtime.heap_allocator())
	l^ = {data = &ran, run = set_ran}
	e := Ended{launch = l}

	th := thread.create_and_start_with_poly_data(&e, run_to_end)
	for !sync.atomic_load(&ran) do time.sleep(time.Millisecond)
	time.sleep(20 * time.Millisecond)
	testing.expect(t, !sync.atomic_load(&e.done), "it ended under its starter")

	sync.atomic_store(&l.released, true)
	thread.destroy(th)
	testing.expect(t, e.done)
}
