package term

// The shell typo's terminals start, with its program's full path, so neither
// pty_spawn nor herdr-core looks for it in a folder (Windows): looked up on a
// thread of its own when the setting changes (shell_prefetch) and kept, so a
// terminal starting reads it from here, not PATH's folders on the UI thread

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"


// Each shell setting looked up, kept for the process (the heap allocator)
@(private = "file")
shells: struct {
	mutex:   sync.Mutex,
	lines:   map[string]string, // setting -> its command line, resolved
	pending: map[string]bool,   // settings a thread looks up
}


// The shell setting's command line ("" for the default shell) with its
// program by its full path (temp). Looked up at once if shell_prefetch hasn't
// done it, as right after the setting changed, or if it wasn't found (it may
// be installed since); as it is then
shell_resolved :: proc(shell: string) -> string {
	if sync.guard(&shells.mutex) {
		if line, found := shells.lines[shell]; found {
			return strings.clone(line, context.temp_allocator)
		}
	}

	line, found := shell_line_resolved(shell)
	if found do keep(shell, line)
	return line
}


// The shell setting's command line for a shell started here, never looking for
// its program: resolved if that is kept, else as written (the default shell's
// for ""), as pty_spawn finds it on the shell's thread by the same rules (temp)
shell_for_spawn :: proc(shell: string) -> string {
	if shell_known(shell) do return shell_resolved(shell)
	return shell != "" ? shell : default_shell()
}


// Whether a thread is looking the shell setting's program up (shell_prefetch)
shell_pending :: proc(shell: string) -> bool {
	sync.guard(&shells.mutex)
	return shell in shells.pending
}


// Whether the shell setting's line is kept, so shell_resolved looks nothing up
@(private)
shell_known :: proc(shell: string) -> bool {
	sync.guard(&shells.mutex)
	return shell in shells.lines
}


// Looks up the shell setting's program on a thread of its own, unless it is
// known or under way
shell_prefetch :: proc(shell: string) {
	heap := runtime.heap_allocator()
	if sync.guard(&shells.mutex) {
		if shell in shells.lines || shell in shells.pending {
			return
		}
		if shells.pending == nil do shells.pending = make(map[string]bool, heap)
		shells.pending[strings.clone(shell, heap)] = true
	}

	// The thread frees itself, maybe after the caller's allocator is gone
	context.allocator = heap
	thread.run_with_poly_data(strings.clone(shell), prefetch_proc)
}


@(private = "file")
prefetch_proc :: proc(shell: string) {
	heap := runtime.heap_allocator()
	line, found := shell_line_resolved(shell)
	if found do keep(shell, line)

	if sync.guard(&shells.mutex) {
		key, _ := delete_key(&shells.pending, shell)
		delete(key, heap)
	}
	delete(shell, heap)
}


// The shell setting's line, the default shell's for "", resolved (temp);
// false if its program isn't found
@(private = "file")
shell_line_resolved :: proc(shell: string) -> (line: string, found: bool) {
	return line_resolved(shell != "" ? shell : default_shell())
}


// Keeps a setting's resolved line, unless one is kept
@(private = "file")
keep :: proc(shell, line: string) {
	heap := runtime.heap_allocator()
	sync.guard(&shells.mutex)
	if shell in shells.lines do return

	if shells.lines == nil do shells.lines = make(map[string]string, heap)
	shells.lines[strings.clone(shell, heap)] = strings.clone(line, heap)
}
