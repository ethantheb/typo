package editor

// typo leaves the folder it was started in, which can hold a cloned
// repository: on Windows a program started by name is looked for in the
// current folder before the system folder and PATH (CreateProcessW), and a DLL
// before PATH, so whatever typo or a library it uses starts or loads by name
// could come from the repository. The command line's paths, and variables
// naming files, are made absolute first

import "core:os"

import "cli"
import "process"


// The folder typo was started in (absolute), which the command line's
// relative paths were in
launch_folder: string

// Variables naming a file or folder that typo reads after it left the folder
@(private = "file")
PATH_VARIABLES := [?]string{"TYPO_SETTINGS", "TYPO_TERM_TRACE", "TYPO_PERF_SHOTS"}


// Makes the command line's paths absolute, then (on Windows) the system folder
// the current one, along with PATH_VARIABLES' paths, so children started from
// here see the same files. Before SDL starts
launch_folder_leave :: proc(args: ^cli.Args) {
	when ODIN_OS == .Windows {
		// System32 holds nothing a project put there
		launch_folder_move(args, process.system_folder())
	} else {
		launch_folder = os.get_working_directory(context.allocator) or_else "."
	}
}


// Records the current folder as launch_folder, makes the command line's
// paths and PATH_VARIABLES' absolute in it, then makes `folder` the current
// one ("" stays)
@(private)
launch_folder_move :: proc(args: ^cli.Args, folder: string) {
	launch_folder = os.get_working_directory(context.allocator) or_else "."

	// GetFullPathNameW keeps a trailing separator ("notes\" makes a folder)
	for &path in args.paths {
		path = os.get_absolute_path(path, context.allocator) or_else path
	}

	for name in PATH_VARIABLES {
		value := os.get_env(name, context.temp_allocator)
		if value == "" do continue

		full := os.get_absolute_path(value, context.temp_allocator) or_else value
		_ = os.set_env(name, full)
	}

	if folder != "" do _ = os.set_working_directory(folder)
}
