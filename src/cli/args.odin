package cli

// typo's command line, before SDL starts: its arguments, `typo <files>` and
// `typo ctl` sent to the window of the terminal it runs in, and the console
// they print to. Nothing here opens a window

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../ipc"


Args :: struct {
	paths:        []string,    // a folder or files, then more files; the working directory if none
	places:       []ipc.Place, // where each path opens (file:line:column); zero for none
	typed:        []string,    // the paths as typed, places included
	terminal:     bool,        // start with a terminal filling the window (folders only)
	new_window:   bool,        // in a typo terminal, open a new window instead of using that one
	reuse_window: bool,        // outside typo, open in the window showing the files' project
	wait:         bool,        // return once the files are closed (without files, the window)
	empty:        bool,        // a window with no project: none opened, none restored (New window)
	help:         bool,
	version:      bool,
	perf:         bool, // run the performance suite (perf.odin) and exit
	after:        int,  // a restart: the typo to wait for, whose session is restored
}


// typo [options] [folder | file[:line[:column]]] [file[:line[:column]]...],
// options as HELP lists them, "--" ending them. `problem` is what's wrong
// with the arguments (an unknown option, a missing value), or ""
parse_args :: proc(argv: []string) -> (args: Args, problem: string) {
	paths := make([dynamic]string)
	places := make([dynamic]ipc.Place)
	typed := make([dynamic]string)

	options := true
	for i := 0; i < len(argv); i += 1 {
		arg := argv[i]

		// A path, with its place if it names one
		if !options || !strings.has_prefix(arg, "-") {
			path, line, column := split_place(arg)
			append(&paths, path)
			append(&places, ipc.Place{line, column})
			append(&typed, arg)
			continue
		}

		switch arg {
		case "--":                          options = false
		case "--help", "-h":                args.help = true
		case "--version", "-v":             args.version = true
		case "--terminal", "-t":            args.terminal = true
		case "--new-window", "--new", "-n": args.new_window = true
		case "--reuse-window", "-r":        args.reuse_window = true
		case "--wait", "-w":                args.wait = true
		case "--empty":                     args.empty = true
		case "--perf":                      args.perf = true
		case "--after":
			pid, ok := 0, false
			if i + 1 < len(argv) {
				i += 1
				pid, ok = strconv.parse_int(argv[i], 10)
			}
			if !ok || pid <= 0 {
				problem = first_problem(problem, "--after takes a process id")
			}
			args.after = pid
		case "-":
			problem = first_problem(problem, "reading a file from stdin (-) isn't supported")
		case:
			problem = first_problem(problem, fmt.tprintf("unknown option %s", arg))
		}
	}

	if args.new_window && args.reuse_window {
		problem = first_problem(problem, "--new-window and --reuse-window don't go together")
	}

	args.paths = paths[:]
	args.places = places[:]
	args.typed = typed[:]
	return
}


@(private = "file")
first_problem :: proc(problem, next: string) -> string {
	return problem != "" ? problem : next
}


args_destroy :: proc(args: ^Args) {
	delete(args.paths)
	delete(args.places)
	delete(args.typed)
	args^ = {}
}
