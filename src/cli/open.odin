package cli

// `typo <files>` run in one of typo's terminals sends the files to that window
// (the window's side is ipc_open.odin), prints what it answers and exits

import "core:fmt"
import "core:os"
import "core:strings"

import "../ipc"


// `typo <files>` run in a typo terminal: sends the files to that window,
// prints its answer and returns the exit code. Not forwarded (a new window
// starts) when there is no endpoint or it doesn't answer, with --new,
// --terminal, --empty or --perf, or when a path is a folder
forward_to_window :: proc(args: Args) -> (exit_code: int, forwarded: bool) {
	starts_window := args.new_window || args.terminal || args.empty || args.perf
	if starts_window || len(args.paths) == 0 {
		return 0, false
	}
	endpoint := os.get_env(ipc.ENV_NAME, context.temp_allocator)
	if endpoint == "" do return 0, false

	// Paths are relative to where typo was started
	paths := make([]string, len(args.paths), context.temp_allocator)
	for arg, i in args.paths {
		path, err := os.get_absolute_path(arg, context.temp_allocator)
		if err != nil do return 0, false
		if os.is_dir(path) || ends_in_separator(arg) {
			return 0, false
		}
		paths[i] = path
	}
	if len(paths) > ipc.MAX_PATHS {
		print_error(fmt.tprintf("at most %d files at once", ipc.MAX_PATHS))
		return 1, true
	}

	// A project's name: the windows showing it, newest first
	endpoints := []string{endpoint}
	project := strings.has_prefix(endpoint, ipc.PROJECT_PREFIX)
	if project do endpoints = ipc.project_endpoints(endpoint)

	for e in endpoints {
		reply, err := ipc.send(e, {command = .Open, paths = paths})
		switch err {
		case .Not_Running:
			if project do ipc.project_forget(endpoint, e)
			continue
		case .Failed:
			print_error("the typo window did not answer")
			return 1, true
		case .None:
		}

		for m in reply.messages do print_error(m)
		return reply.ok ? 0 : 1, true
	}
	return 0, false
}


// Whether a path names a folder by its form ("notes/")
ends_in_separator :: proc(path: string) -> bool {
	return strings.has_suffix(path, "/") || strings.has_suffix(path, `\`)
}


// Prints to the terminal typo was started from (a release build has no
// console of its own)
@(private = "file")
print_error :: proc(message: string) {
	attach_console()
	fmt.eprintfln("typo: %s", message)
}
