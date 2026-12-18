package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "cli"


// Leaving the launch folder: the command line's relative paths and the
// variables naming files are made absolute in it first, a folder's trailing
// separator kept; launch_folder is where it was. Here it stays put ("")
@(test)
test_launch_folder_paths :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	cwd := os.get_working_directory(context.temp_allocator) or_else ""
	saved_folder := launch_folder
	saved_settings := os.get_env("TYPO_SETTINGS", context.temp_allocator)
	defer {
		delete(launch_folder)
		launch_folder = saved_folder
		if saved_settings != "" {
			_ = os.set_env("TYPO_SETTINGS", saved_settings)
		} else {
			_ = os.unset_env("TYPO_SETTINGS")
		}
	}

	paths := []string{`notes\`, "a.txt", `C:\elsewhere\b.txt`}
	args := cli.Args{paths = paths}
	_ = os.set_env("TYPO_SETTINGS", `scratch\settings.toml`)
	launch_folder_move(&args, "")
	defer {
		for path in paths do delete(path)
	}

	testing.expect_value(t, launch_folder, cwd)
	testing.expect_value(t, paths[0], strings.concatenate({cwd, `\notes\`}, context.temp_allocator))
	testing.expect_value(t, paths[1], strings.concatenate({cwd, `\a.txt`}, context.temp_allocator))
	testing.expect_value(t, paths[2], `C:\elsewhere\b.txt`)

	settings := os.get_env("TYPO_SETTINGS", context.temp_allocator)
	want := strings.concatenate({cwd, `\scratch\settings.toml`}, context.temp_allocator)
	testing.expect_value(t, settings, want)
	testing.expect_value(t, os.get_working_directory(context.temp_allocator) or_else "", cwd)
}


// A terminal's shell starts in its own folder, else the project's, else (an
// empty window) the user's home folder: never typo's own, the system folder
@(test)
test_terminal_folder :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_root := g.workspace.root
	defer g.workspace.root = saved_root

	shell: Terminal
	g.workspace.root = ""
	home, _ := os.user_home_dir(context.temp_allocator)
	testing.expect(t, home != "")
	testing.expect_value(t, terminal_cwd(&shell), home)

	g.workspace.root = `C:\project`
	testing.expect_value(t, terminal_cwd(&shell), `C:\project`)

	shell.cwd = `C:\own`
	testing.expect_value(t, terminal_cwd(&shell), `C:\own`)
}
