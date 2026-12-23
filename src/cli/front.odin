package cli

// What `typo` does before it is a window, shared by typo.exe and typo.com (the
// console front of a release build, src/console): help, the version, bad
// arguments, files sent to a window that is already there, and a window of
// its own waited for (--wait)

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import "../ipc"


// How long --wait gives a window it started to list its endpoint
@(private = "file")
WINDOW_WAIT :: 60 * time.Second

@(private = "file")
WINDOW_POLL :: 50 * time.Millisecond

// Exit code for arguments typo doesn't take, as typo ctl's
@(private = "file")
EXIT_USAGE :: 2


// Everything before a window: returns done with the exit code when this
// process has nothing more to do (help, the version, a problem with the
// arguments, files sent to a window, a window started and waited for), else
// it becomes the window. Paths are still relative to where typo started
before_window :: proc(args: ^Args, problem: string) -> (exit_code: int, done: bool) {
	switch {
	case problem != "":
		print_error(fmt.tprintf("%s (typo --help lists the options)", problem))
		return EXIT_USAGE, true
	case args.help:
		print_help()
		return 0, true
	case args.version:
		print_version()
		return 0, true
	}

	resolve_places(args)

	// In one of typo's terminals, or --reuse-window
	if code, forwarded := forward_to_window(args^); forwarded {
		return code, true
	}
	if code, forwarded := reuse_window(args^); forwarded {
		return code, true
	}

	// A window waited for is another process: the waiting one ends while
	// the window stays (only Windows holds connections for it so far)
	if args.wait && !args.perf && ipc.HOLDS_CONNECTIONS {
		exe, found := window_program()
		if !found {
			print_error(fmt.tprintf("%s isn't there", exe))
			return 1, true
		}
		return start_window(args^, exe, wait = true), true
	}
	return 0, false
}


// Starts `exe` as a window of its own, for what the arguments name. With
// `wait`, returns once the files have closed (without files, once the window
// has); else at once. Returns the exit code
start_window :: proc(args: Args, exe: string, wait: bool) -> int {
	p, err := os.process_start({command = window_command(args, exe)})
	if err != nil {
		print_error(fmt.tprintf("can't start %s (%v)", exe, err))
		return 1
	}
	// Its handle is closed as this process ends, or by process_wait
	allow_foreground(p.pid)
	if !wait do return 0

	// Without files, the window itself
	req, has_files := wait_request(args)
	if !has_files {
		_, _ = os.process_wait(p)
		return 0
	}

	// Its endpoint, once it lists it; the window opens the files from its
	// command line, and is asked again only to say when they close
	for waited: time.Duration; waited < WINDOW_WAIT; waited += WINDOW_POLL {
		// Each try's temp memory goes, the request's (made before) stays
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

		for e in ipc.process_endpoints(p.pid) {
			code, sent := send_to(e, req)
			if sent do return code
		}

		_, wait_err := os.process_wait(p, WINDOW_POLL)
		if wait_err != os.General_Error.Timeout do return 0 // closed already
	}

	print_error("the new window didn't come up in time to wait for its files")
	return 1
}


// The command line that makes the arguments' window as a window of its own:
// --new-window, so it doesn't send the files on, and each path with its place
@(private)
window_command :: proc(args: Args, exe: string) -> []string {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, exe, "--new-window")
	if args.terminal do append(&command, "--terminal")
	if args.empty do append(&command, "--empty")
	if args.perf do append(&command, "--perf")
	if args.after > 0 do append(&command, "--after", fmt.tprint(args.after))

	append(&command, "--")
	for path, i in args.paths {
		place := i < len(args.places) ? args.places[i] : {}
		append(&command, place_text(path, place))
	}
	return command[:]
}


// "path:line:column", "path:line" or the path (temp)
@(private = "file")
place_text :: proc(path: string, place: ipc.Place) -> string {
	switch {
	case place.column > 0: return fmt.tprintf("%s:%d:%d", path, place.line, place.column)
	case place.line > 0:   return fmt.tprintf("%s:%d", path, place.line)
	}
	return path
}


// The arguments' files as a request that waits for them, their places left
// out (the window has them from its command line); false if there are none.
// A first folder is the project, and other folders are left out, as the
// window does
@(private = "file")
wait_request :: proc(args: Args) -> (req: ipc.Request, ok: bool) {
	paths := make([dynamic]string, context.temp_allocator)
	for arg in args.paths {
		path := absolute(arg) or_continue
		if os.is_dir(path) || ends_in_separator(arg) {
			continue
		}
		append(&paths, path)
	}
	if len(paths) == 0 || len(paths) > ipc.MAX_PATHS {
		return {}, false
	}

	return {command = .Open, paths = paths[:], wait = true}, true
}


// typo.com, the console front of a release build (src/console): cmd and
// PowerShell run it before typo.exe and wait for it, so what it prints comes
// before their prompt and its exit code counts. It does what needs no window
// and starts typo.exe beside it for the rest. Returns the exit code
console_main :: proc() -> int {
	argv := command_line()
	if len(argv) > 1 && argv[1] == CONTROL_WORD {
		return control_main(argv[2:])
	}

	args, problem := parse_args(argv[1:])
	if code, done := before_window(&args, problem); done {
		return code
	}

	exe, found := window_program()
	if !found {
		print_error(fmt.tprintf("%s isn't there", exe))
		return 1
	}
	return start_window(args, exe, wait = false)
}


// The program that is a window (temp): this one, or typo.exe beside the
// console front (typo.com)
@(private)
window_program :: proc() -> (exe: string, ok: bool) {
	own, err := os.get_executable_path(context.temp_allocator)
	if err != nil do return "typo", false
	if !strings.has_suffix(strings.to_lower(own, context.temp_allocator), ".com") {
		return own, true
	}

	exe = strings.concatenate({own[:len(own) - len(".com")], ".exe"}, context.temp_allocator)
	return exe, os.exists(exe)
}
