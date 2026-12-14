#+build windows
package plugins

// A plugin's thread on Windows: CreateThread with its stack reserved
// (stack.odin)

import win "core:sys/windows"


Os_Thread :: struct {
	handle: win.HANDLE,
}


// Starts the plugin's thread; false if the system couldn't
@(private)
thread_start :: proc(p: ^Plugin) -> bool {
	flags := win.STACK_SIZE_PARAM_IS_A_RESERVATION
	p.thread.handle = win.CreateThread(nil, PLUGIN_STACK, thread_entry, p, flags, nil)
	return p.thread.handle != nil
}


@(private = "file")
thread_entry :: proc "system" (data: rawptr) -> win.DWORD {
	thread_body((^Plugin)(data))
	return 0
}


// Waits for the thread to end
@(private)
thread_join :: proc(t: ^Os_Thread) {
	if t.handle == nil do return

	win.WaitForSingleObject(t.handle, win.INFINITE)
	win.CloseHandle(t.handle)
	t.handle = nil
}


// Lets the thread end on its own, nobody waiting for it
@(private)
thread_detach :: proc(t: ^Os_Thread) {
	if t.handle == nil do return

	win.CloseHandle(t.handle)
	t.handle = nil
}


// Whether the thread was started and not yet joined or let go
@(private)
thread_started :: proc(t: Os_Thread) -> bool {
	return t.handle != nil
}
