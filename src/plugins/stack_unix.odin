#+build !windows
package plugins

// A plugin's thread elsewhere: a pthread with its stack's size set
// (stack.odin)

import "core:sys/posix"


Os_Thread :: struct {
	handle:  posix.pthread_t,
	started: bool,
}


// Starts the plugin's thread; false if the system couldn't
@(private)
thread_start :: proc(p: ^Plugin) -> bool {
	attr: posix.pthread_attr_t
	if posix.pthread_attr_init(&attr) != .NONE do return false
	defer posix.pthread_attr_destroy(&attr)

	posix.pthread_attr_setstacksize(&attr, PLUGIN_STACK)
	started := posix.pthread_create(&p.thread.handle, &attr, thread_entry, p) == .NONE
	p.thread.started = started
	return started
}


@(private = "file")
thread_entry :: proc "c" (data: rawptr) -> rawptr {
	thread_body((^Plugin)(data))
	return nil
}


// Waits for the thread to end
@(private)
thread_join :: proc(t: ^Os_Thread) {
	if !t.started do return

	posix.pthread_join(t.handle)
	t.started = false
}


// Lets the thread end on its own, nobody waiting for it
@(private)
thread_detach :: proc(t: ^Os_Thread) {
	if !t.started do return

	posix.pthread_detach(t.handle)
	t.started = false
}


// Whether the thread was started and not yet joined or let go
@(private)
thread_started :: proc(t: Os_Thread) -> bool {
	return t.started
}
