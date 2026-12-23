package herdr

// Finding herdr-core's command line, `hc`, and starting `hc connect`: the
// client's line to the core, with stdin and stdout on pipes and stderr
// discarded. It is started detached (package process): a core it starts
// inherits its job, and must outlive typo. If typo dies, its end of stdin
// closes and `hc connect` exits; the core and its terminals go on

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../process"


// Where hc is: on PATH (as hc or herdr-core), else where its installer puts
// it. "" if not found
find_hc :: proc(allocator := context.allocator) -> string {
	for name in ([]string{"hc", "herdr-core"}) {
		if path := process.find_executable(name, allocator); path != "" {
			return path
		}
	}

	for full in install_places() {
		if os.is_file(full) do return strings.clone(full, allocator)
	}
	return ""
}


// Starts `hc connect` for the session `session` names (session_env). False if
// it can't be started. The core it may start runs the user's terminals, so it
// keeps the user's environment. Not once this process's environment names
// another session (a sandbox began or ended since): with the one it had gone,
// it would start a core nobody stops
@(private)
connect_start :: proc(p: ^process.Process, hc: string, session: []string) -> bool {
	if !slice.equal(session_env(context.temp_allocator), session) do return false

	options := process.Spawn_Options {
		env            = session,
		discard_stderr = true,
		detached       = true,
		search_cwd     = true,
	}
	ok, _ := process.process_spawn(p, {hc, "connect"}, "", options)
	return ok
}


// The variables hc takes its session from: which core it reaches, and where
// that core keeps its state
@(private)
SESSION_VARS :: [?]string{"HC_SESSION", "XDG_STATE_HOME", "XDG_CONFIG_HOME"}


// The session this process's environment names: "NAME=value" for each of
// SESSION_VARS that is set
@(private)
session_env :: proc(allocator: runtime.Allocator) -> []string {
	env := make([dynamic]string, allocator)
	for name in SESSION_VARS {
		value := os.get_env(name, context.temp_allocator)
		if value != "" {
			append(&env, strings.concatenate({name, "=", value}, allocator))
		}
	}
	return env[:]
}


// Where herdr-core's installer puts hc (temp)
@(private = "file")
install_places :: proc() -> []string {
	places := make([dynamic]string, context.temp_allocator)
	when ODIN_OS == .Windows {
		local := os.get_env("LOCALAPPDATA", context.temp_allocator)
		if local != "" {
			append(&places, join({local, "Programs", "herdr-core", "hc.exe"}))
		}
	} else {
		home := os.get_env("HOME", context.temp_allocator)
		if home != "" {
			append(&places, join({home, ".local", "bin", "hc"}))
			append(&places, join({home, ".cargo", "bin", "hc"}))
		}
	}
	return places[:]
}


@(private = "file")
join :: proc(parts: []string) -> string {
	path, _ := filepath.join(parts, context.temp_allocator)
	return path
}
