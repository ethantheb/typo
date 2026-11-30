#+build !windows
package editor

import "core:path/filepath"

import "process"


// The file manager: on macOS Finder with a file selected, elsewhere the folder
// it is in through xdg-open. On the reveal's thread, which waits for the
// launcher to end
reveal_in_file_manager :: proc(path: string, is_dir: bool) {
	command := make([dynamic]string, context.temp_allocator)
	when ODIN_OS == .Darwin {
		append(&command, "open")
		if !is_dir do append(&command, "-R")
		append(&command, path)
	} else {
		folder := is_dir ? path : filepath.dir(path)
		append(&command, "xdg-open", folder)
	}

	p: process.Process
	options := process.Spawn_Options{discard_stderr = true, detached = true}
	if ok, _ := process.process_spawn(&p, command[:], "", options); ok {
		process.process_close(&p)
	}
	free_all(context.temp_allocator)
}
