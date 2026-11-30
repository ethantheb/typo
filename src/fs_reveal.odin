package editor

import "base:runtime"
import "core:os"
import "core:strings"
import "core:thread"

// "Open in Explorer" (the tree's menu): shows a file or folder in the system's
// file manager, from a thread of its own, as the shell may take a while to
// answer. A file is shown selected in its folder, a folder opens


// The menu item that does it
REVEAL_LABEL :: "Open in Explorer" when ODIN_OS == .Windows else "Open in file manager"

// Set by the perf suite: gets the path in place of the file manager
reveal_hook: proc(path: string)

@(private = "file")
Reveal :: struct {
	path: string, // owned, on the heap
}


// Shows a file or folder in the file manager. Returns at once
reveal_path :: proc(path: string) {
	if path == "" do return
	if reveal_hook != nil {
		reveal_hook(path)
		return
	}

	heap := runtime.heap_allocator()
	r := new(Reveal, heap)
	r.path = strings.clone(path, heap)
	thread.create_and_start_with_poly_data(r, reveal_proc, self_cleanup = true)
}


// On the reveal's thread: whether it is a folder, then the file manager
@(private = "file")
reveal_proc :: proc(r: ^Reveal) {
	reveal_in_file_manager(r.path, os.is_dir(r.path))

	heap := runtime.heap_allocator()
	delete(r.path, heap)
	free(r, heap)
}
