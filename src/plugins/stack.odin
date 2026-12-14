package plugins

// A plugin's thread, on a native stack of its own size. Lua's C functions (a
// gsub's callback, a sort's comparator, a coroutine's resume) recurse on the
// native stack, and LuaJIT doesn't bound how deep: on a default 1 MB stack a
// plugin's recursion would end typo. So the stack is large (PLUGIN_STACK, only
// reserved: committed as it is used), and the instruction hook ends a
// callback once it uses more than NATIVE_STACK_LIMIT of it, which leaves room
// for what can run between two of the hook's checks. The system's side is in
// stack_windows.odin and stack_unix.odin

import "base:runtime"


// The native stack a plugin's thread reserves
@(private)
PLUGIN_STACK :: 512 * 1024 * 1024

// The most of it a callback may use
@(private)
NATIVE_STACK_LIMIT :: 64 * 1024 * 1024

// Where the plugin's thread's stack started (its first frame)
@(private = "file", thread_local)
stack_start: uintptr


// How much of the native stack the calling thread uses, about; 0 outside a
// plugin's thread
@(private)
native_stack_used :: proc "contextless" () -> int {
	if stack_start == 0 do return 0

	here: u8
	return int(stack_start) - int(uintptr(&here))
}


// What a plugin's thread runs, from its first frame: the plugin's work, then
// what the thread's context leaves behind
@(private)
thread_body :: proc "contextless" (p: ^Plugin) {
	context = runtime.default_context()
	start: u8
	stack_start = uintptr(&start)

	plugin_thread(p)

	runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
	runtime.run_thread_local_cleaners()
}
