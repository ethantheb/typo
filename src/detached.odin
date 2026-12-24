package editor

// Threads nobody waits for, and threads waited for only so long

import "core:thread"
import "core:time"

import "detached"


// Runs a proc with its data, the heap's, on a thread that frees itself
start_detached :: detached.start


// How long a thread has to end once the file calls it is blocked in are cancelled
@(private = "file")
THREAD_CANCEL_WAIT :: 1 * time.Second


// Waits for a thread told to stop, `wait` at most, then cancels the file calls it is
// blocked in (a drive that went away) for a moment more. False if it still runs: all
// it uses must be left as it is, and it ends with the process
thread_ended :: proc(t: ^thread.Thread, wait: time.Duration) -> bool {
	start := time.tick_now()
	for !thread.is_done(t) {
		waited := time.tick_since(start)
		if waited > wait + THREAD_CANCEL_WAIT do return false
		if waited > wait do platform_interrupt(t)
		time.sleep(time.Millisecond)
	}
	return true
}
