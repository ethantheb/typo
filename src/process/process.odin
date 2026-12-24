package process

// Child processes with their stdin, stdout and stderr on pipes, started without
// a console window, and programs looked up on PATH. Language servers (package
// lsp), the git command line (package git) and herdr-core's `hc connect`
// (package herdr) run this way. Nothing here waits on the UI thread's behalf:
// the callers run it on their own threads

import "core:strings"


Stream :: enum {
	Stdout,
	Stderr,
}

// How a process is started, beyond its command and folder
Spawn_Options :: struct {
	// Variables added to the inherited environment ("NAME=value"), replacing
	// any of the same name
	env:            []string,
	// Its stderr goes nowhere, so there is no pipe to read
	discard_stderr: bool,
	// What it starts may outlive typo: on Windows no job object of its own
	// (which ends everything in it with typo), and out of typo's job when that
	// allows it
	detached:       bool,
	// Programs it starts by name may come from its current folder, as in the
	// user's own shells: on Windows its environment doesn't get
	// NO_CWD_PROGRAMS. For herdr-core, which runs the user's terminals
	search_cwd:     bool,
}


// Whether the process that had an id and a start (process_running's) runs still:
// ids come again, not with the same start. While a start isn't known (0) it is
// taken to
still_runs :: proc(pid: int, started: u64) -> bool {
	now, running := process_running(pid)
	return running && (now == started || now == 0 || started == 0)
}


// The environment's entries, each "NAME=value", with `extra` in place of the
// ones they name (temp)
merged_env :: proc(inherited, extra: []string) -> []string {
	out := make([dynamic]string, 0, len(inherited) + len(extra), context.temp_allocator)

	// What is inherited and not replaced
	for entry in inherited {
		if !replaced(entry, extra) do append(&out, entry)
	}
	append(&out, ..extra)
	return out[:]
}


// Whether `extra` sets the variable `entry` names
@(private = "file")
replaced :: proc(entry: string, extra: []string) -> bool {
	name := env_name(entry)
	for e in extra {
		if same_name(env_name(e), name) do return true
	}
	return false
}


// The part of "NAME=value" before the '='. Windows keeps entries such as
// "=C:=C:\dir", whose name starts with '='
@(private = "file")
env_name :: proc(entry: string) -> string {
	for i in 1 ..< len(entry) {
		if entry[i] == '=' do return entry[:i]
	}
	return entry
}


// Windows compares variable names ignoring case, Unicode's included
@(private = "file")
same_name :: proc(a, b: string) -> bool {
	return ODIN_OS == .Windows ? strings.equal_fold(a, b) : a == b
}
