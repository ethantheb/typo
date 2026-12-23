package cli

// `typo <files>` run in one of typo's terminals sends the files to that window
// (the window's side is ipc_open.odin), prints what it answers and exits.
// With --reuse-window, from anywhere, they go to the window showing their
// project. With --wait the answer comes once their panes have closed

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "../ipc"


// `typo <files>` run in a typo terminal: sends the files to that window,
// prints its answer and returns the exit code. Not forwarded (a new window
// starts) when there is no endpoint or it doesn't answer, with --new,
// --terminal, --empty or --perf, or when a path is a folder
forward_to_window :: proc(args: Args) -> (exit_code: int, forwarded: bool) {
	if starts_window(args) || len(args.paths) == 0 {
		return 0, false
	}
	endpoint := os.get_env(ipc.ENV_NAME, context.temp_allocator)
	if endpoint == "" do return 0, false

	req, ok := open_request(args)
	if !ok do return 0, false
	if len(req.paths) > ipc.MAX_PATHS {
		print_error(fmt.tprintf("at most %d files at once", ipc.MAX_PATHS))
		return 1, true
	}

	// A project's name: the windows showing it, newest first
	if strings.has_prefix(endpoint, ipc.PROJECT_PREFIX) {
		return send_to_project(endpoint, req)
	}
	return send_to(endpoint, req)
}


// --reuse-window: files go to the window showing the project they are in (the
// nearest folder above the first one that a window shows), a folder brings
// the window showing it to the front. Not forwarded when no window does
reuse_window :: proc(args: Args) -> (exit_code: int, forwarded: bool) {
	if !args.reuse_window || starts_window(args) || len(args.paths) == 0 {
		return 0, false
	}

	// A folder: its window to the front (it can't be waited for)
	first := absolute(args.paths[0]) or_return
	if os.is_dir(first) || ends_in_separator(args.paths[0]) {
		if args.wait do return 0, false
		return 0, ipc.raise_project_window(first)
	}

	req, ok := open_request(args)
	if !ok || len(req.paths) > ipc.MAX_PATHS {
		return 0, false
	}

	// From the file's folder up
	dir := filepath.dir(first)
	for {
		code, sent := send_to_project(ipc.project_name(dir), req)
		if sent do return code, true

		parent := filepath.dir(dir)
		if parent == dir do break
		dir = parent
	}
	return 0, false
}


// Whether the arguments ask for a window of typo's own, whatever runs
@(private = "file")
starts_window :: proc(args: Args) -> bool {
	return args.new_window || args.terminal || args.empty || args.perf
}


// The request for the arguments' files, their paths absolute; false if one is
// a folder (which opens in a new window) or can't be made absolute
@(private)
open_request :: proc(args: Args) -> (req: ipc.Request, ok: bool) {
	paths := make([]string, len(args.paths), context.temp_allocator)
	for arg, i in args.paths {
		path := absolute(arg) or_return
		if os.is_dir(path) || ends_in_separator(arg) {
			return {}, false
		}
		paths[i] = path
	}

	req = {command = .Open, paths = paths, wait = args.wait}
	if len(args.places) == len(paths) do req.places = args.places
	return req, true
}


// Sends to each window listed under the project, newest first, until one
// answers; windows that exited are forgotten
@(private = "file")
send_to_project :: proc(name: string, req: ipc.Request) -> (exit_code: int, sent: bool) {
	for e in ipc.project_endpoints(name) {
		code, answered := send_to(e, req)
		if answered do return code, true

		ipc.project_forget(name, e)
	}
	return 0, false
}


// Sends the request and prints the answer; false if nothing answers there
@(private)
send_to :: proc(endpoint: string, req: ipc.Request) -> (exit_code: int, sent: bool) {
	reply, err := ipc.send(endpoint, req)
	switch err {
	case .Not_Running:
		return 0, false
	case .Failed:
		print_error("the typo window did not answer")
		return 1, true
	case .None:
	}

	for m in reply.messages {
		// A window from before places and --wait knows only "open"
		if strings.has_prefix(m, "typo could not read the request (Bad_Command)") {
			print_error("this window's typo is older: it takes no line or --wait (restart it)")
			continue
		}
		print_error(m)
	}
	return reply.ok ? 0 : 1, true
}


// Whether a path names a folder by its form ("notes/")
ends_in_separator :: proc(path: string) -> bool {
	return strings.has_suffix(path, "/") || strings.has_suffix(path, `\`)
}


// A path made absolute from where typo was started (temp)
@(private)
absolute :: proc(path: string) -> (abs: string, ok: bool) {
	result, err := os.get_absolute_path(path, context.temp_allocator)
	return result, err == nil
}


// Prints to the terminal typo was started from (a release build has no
// console of its own)
@(private)
print_error :: proc(message: string) {
	attach_console()
	fmt.eprintfln("typo: %s", message)
}
