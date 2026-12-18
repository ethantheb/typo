package cli

// typo's command line, before SDL starts: its arguments, `typo <files>` and
// `typo ctl` sent to the window of the terminal it runs in, and the console
// they print to. Nothing here opens a window

import "core:os"
import "core:strconv"


Args :: struct {
	paths:      []string, // a folder or files, then more files; the working directory if none
	terminal:   bool,     // start with a terminal filling the window (folders only)
	new_window: bool,     // in a typo terminal, open a new window instead of using that one
	empty:      bool,     // a window with no project: none opened, none restored (New window)
	perf:       bool,     // run the performance suite (perf.odin) and exit
	after:      int,      // a restart: the typo to wait for, whose session is restored
}


// typo [--terminal | -t] [--new | -n] [--empty] [--perf] [--after <pid>]
//      [folder | file] [file...]
parse_args :: proc() -> (args: Args) {
	paths := make([dynamic]string)
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		switch arg {
		case "--terminal", "-t": args.terminal = true
		case "--new", "-n":      args.new_window = true
		case "--empty":          args.empty = true
		case "--perf":           args.perf = true
		case "--after":
			if i + 1 < len(os.args) {
				i += 1
				args.after = strconv.parse_int(os.args[i], 10) or_else 0
			}
		case:
			append(&paths, arg)
		}
	}

	args.paths = paths[:]
	return
}
