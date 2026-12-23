#+build windows
package editor

// Commands typo writes for a terminal (an install, a git command run again):
// the program by its full path, its arguments quoted for the shell, and
// nothing found by name in the terminal's folder (a cloned repository's)

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "langs"
import "term"


// A git command run again in cmd, in the repository's folder: git by its
// path, not the repository's own program of its name, and a branch named
// "a&echo.>injected" one argument, not a command
@(test)
test_git_rerun_runs_by_path :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := folders(t, "rerun")
	defer os.remove_all(dir.root)
	saved := in_cmd(dir.project)
	defer put_back(saved)

	d := Git_Remote_Failed {
		line = "typo_probe push origin a&echo.>injected",
		run  = {program = dir.probe, args = {"push", "origin", "a&echo.>injected"}},
		cwd  = dir.project,
	}
	git_remote_failed_answer(d, run = true)
	run_focused(t, dir)

	testing.expect(t, os.exists(in_dir(dir.tools, "real.txt")), "the program didn't run")
	testing.expect(t, !os.exists(in_dir(dir.project, "planted.txt")), "the planted one ran")
	testing.expect(t, !os.exists(in_dir(dir.project, "injected")), "the branch's name ran")
}


// What a command typo wrote runs finds nothing by name in the terminal's
// folder either: npm.cmd starting node, here a batch file calling a name
@(test)
test_typed_command_finds_nothing_in_its_folder :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := folders(t, "nested")
	defer os.remove_all(dir.root)
	saved := in_cmd(dir.project)
	defer put_back(saved)

	launcher := in_dir(dir.tools, "launcher.cmd")
	batch := "@call typo_inner\r\n@echo real> \"%~dp0real.txt\"\r\n"
	_ = os.write_entire_file(launcher, transmute([]u8)batch)
	planted := "@echo planted> \"%~dp0planted.txt\"\r\n"
	_ = os.write_entire_file(in_dir(dir.project, "typo_inner.cmd"), transmute([]u8)planted)

	panes_run_program("launcher", {program = launcher}, dir.project)
	run_focused(t, dir)

	testing.expect(t, os.exists(in_dir(dir.tools, "real.txt")), "the program didn't run")
	testing.expect(t, !os.exists(in_dir(dir.project, "planted.txt")), "the planted one ran")
}


// Install runs its program by the path the lookup found, in the user's home
// folder: never the project's, whose programs or rust-toolchain.toml would
// apply
@(test)
test_install_runs_in_home :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := folders(t, "install")
	defer os.remove_all(dir.root)
	saved := in_cmd(dir.project)
	defer put_back(saved)

	// A server installed by typo_probe, found where the lookup found it
	server := langs.Server {
		spec = {
			name    = "typo-install-test",
			command = {"typo-no-such-server"},
			install = {"typo_probe install -g x"},
		},
	}
	append(&langs.state.servers, server)
	answer := langs.Answer{value = strings.clone(dir.probe), known = true}
	langs.state.programs[strings.clone("typo_probe")] = answer
	defer lsp_destroy()

	lsp_install("typo-install-test")
	testing.expect_value(t, len(g.lsp.installs), 1)
	testing.expect(t, g.panes.focused != nil, "no terminal")
	if g.panes.focused == nil do return

	tm, is_terminal := g.panes.focused.content.(^Terminal)
	testing.expect(t, is_terminal, "no terminal")
	if !is_terminal do return

	home, _ := os.user_home_dir(context.temp_allocator)
	testing.expect_value(t, tm.cwd, home)
	testing.expect_value(t, tm.run.program, dir.probe)
	testing.expect_value(t, tm.run.words, " install -g x")
	run_focused(t, dir)
	testing.expect(t, os.exists(in_dir(dir.tools, "real.txt")), "the install didn't run")
}


// herdr-core gets a batch file shell as its path and arguments, as its
// command line has them: never cmd's line around it, which a path with
// spaces would split wrongly
@(test)
test_batch_shell_for_herdr :: proc(t: ^testing.T) {
	dir := folders(t, "herdr shell")
	defer os.remove_all(dir.root)
	shell := in_dir(dir.tools, "my shell.cmd")
	_ = os.write_entire_file(shell, transmute([]u8)string("@echo off\r\n"))

	argv := command_argv(term.shell_resolved(fmt.tprintf(`"%s" -x "a b"`, shell)))
	testing.expect_value(t, len(argv), 3)
	if len(argv) != 3 do return

	testing.expect(t, strings.equal_fold(argv[0], shell), argv[0])
	testing.expect_value(t, argv[1], "-x")
	testing.expect_value(t, argv[2], "a b")
}


// --- Helpers -----------------------------------------------------------------------

// A test's folders: a project holding programs named as typo_probe and the
// tools folder holding the real one
@(private = "file")
Test_Folders :: struct {
	root:    string,
	project: string,
	tools:   string,
	probe:   string, // tools\typo_probe.cmd, writing real.txt beside it
}


@(private = "file")
folders :: proc(t: ^testing.T, name: string) -> (f: Test_Folders) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	f.root = fmt.tprintf(`%s\typo-typed-%s-%d`, tmp, name, os.get_pid())
	f.project = in_dir(f.root, "project")
	f.tools = in_dir(f.root, "tools")
	f.probe = in_dir(f.tools, "typo_probe.cmd")
	_ = os.remove_all(f.root)
	_ = os.make_directory_all(f.project)
	_ = os.make_directory_all(f.tools)

	real := "@echo real> \"%~dp0real.txt\"\r\n"
	planted := "@echo planted> \"%~dp0planted.txt\"\r\n"
	shim := in_dir(f.project, "typo_probe.cmd")
	ok := os.write_entire_file(f.probe, transmute([]u8)real) == nil
	ok &&= os.write_entire_file(shim, transmute([]u8)planted) == nil
	testing.expect(t, ok, "can't write the programs")
	return
}


// What in_cmd changed, to put back
@(private = "file")
Saved :: struct {
	shell:  string,
	root:   string,
	no_cwd: string,
}


// Terminals run cmd, and the project is `project`, so a command run by name
// would find the planted program there. The variable that would stop that,
// fix or not, is unset, as the shell running the tests may set it
@(private = "file")
in_cmd :: proc(project: string) -> Saved {
	saved := Saved {
		shell  = g.settings.terminal_shell,
		root   = g.workspace.root,
		no_cwd = os.get_env("NoDefaultCurrentDirectoryInExePath", context.temp_allocator),
	}
	g.settings.terminal_shell = "cmd.exe"
	g.workspace.root = project
	_ = os.unset_env("NoDefaultCurrentDirectoryInExePath")
	return saved
}


@(private = "file")
put_back :: proc(saved: Saved) {
	panes_destroy()
	term.shells_wait(10 * time.Second)
	g.settings.terminal_shell = saved.shell
	g.workspace.root = saved.root
	if saved.no_cwd != "" {
		_ = os.set_env("NoDefaultCurrentDirectoryInExePath", saved.no_cwd)
	}
}


// Starts the focused terminal's shell and waits for its command to leave a
// mark: real.txt beside the real program or planted.txt in the project
@(private = "file")
run_focused :: proc(t: ^testing.T, dir: Test_Folders) {
	testing.expect(t, g.panes.focused != nil, "no terminal")
	if g.panes.focused == nil do return

	tm, is_terminal := g.panes.focused.content.(^Terminal)
	testing.expect(t, is_terminal, "no terminal")
	if !is_terminal do return
	terminal_start_shell(tm)

	real := in_dir(dir.tools, "real.txt")
	planted := in_dir(dir.project, "planted.txt")
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		marked := os.exists(real) || os.exists(planted)
		if marked do break
		time.sleep(20 * time.Millisecond)
	}

	// What would run after it (a branch's name as a command) has its moment
	time.sleep(500 * time.Millisecond)
}
