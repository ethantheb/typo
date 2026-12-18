#+build windows
package process

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"


// These tests change the process's current folder or environment: one at a
// time
@(private = "file")
cwd_lock: sync.Mutex


// A batch file runs through the system folder's cmd.exe, not one in the
// current folder (a project typo was started in)
@(test)
test_batch_file_ignores_a_planted_cmd :: proc(t: ^testing.T) {
	dir := scratch(t, "batch")
	defer os.remove_all(dir)
	cwd := folder(dir, "project")
	bin := folder(dir, "bin")
	plant(t, cwd, "cmd.exe")
	script := write(t, bin, "probe.cmd", "@echo real-batch\r\n")

	sync.guard(&cwd_lock)
	saved := searching_cwd()
	defer put_back(saved)
	output, code := run_in(cwd, {script}, "", {})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, output, "real-batch")
}


// What a batch file runs by name (npm's shims run node so) comes from PATH,
// not from the folder it runs in
@(test)
test_batch_file_ignores_programs_in_its_folder :: proc(t: ^testing.T) {
	dir := scratch(t, "shim")
	defer os.remove_all(dir)
	project := folder(dir, "project")
	bin := folder(dir, "bin")
	write(t, project, "typo_probe.bat", "@echo planted\r\n")
	write(t, bin, "typo_probe.bat", "@echo real\r\n")
	shim := write(t, bin, "shim.cmd", "@typo_probe\r\n")

	sync.guard(&cwd_lock)
	saved := searching_cwd()
	defer put_back(saved)
	path := os.get_env("PATH", context.temp_allocator)
	env := []string{fmt.tprintf("PATH=%s;%s", bin, path)}
	output, code := run_for(shim, project, {env = env})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, output, "real")

	// The user's own terminals (herdr-core) keep cmd's way
	output, code = run_for(shim, project, {env = env, search_cwd = true})
	testing.expect_value(t, output, "planted")
}


// A folder on PATH that isn't absolute would be read from the current folder:
// neither lookup uses it
@(test)
test_relative_path_folders_are_skipped :: proc(t: ^testing.T) {
	dir := scratch(t, "relative")
	defer os.remove_all(dir)
	cwd := folder(dir, "project")
	plant(t, folder(cwd, "tools"), "typo_planted.exe")

	sync.guard(&cwd_lock)
	old_cwd := os.get_working_directory(context.temp_allocator) or_else ""
	old_path := os.get_env("PATH", context.temp_allocator)
	_ = os.set_working_directory(cwd)
	_ = os.set_env("PATH", fmt.tprintf("tools;%s", old_path))
	by_name := find_executable("typo_planted", context.temp_allocator)
	by_line, _ := command_program("typo_planted --version")
	_ = os.set_env("PATH", old_path)
	_ = os.set_working_directory(old_cwd)

	testing.expect_value(t, by_name, "")
	testing.expect_value(t, by_line, "")
}


// A command line's program: quoted, an unquoted path with spaces (read as
// CreateProcessW reads it), a name found in the system folder, none found
@(test)
test_command_program :: proc(t: ^testing.T) {
	dir := scratch(t, "line")
	defer os.remove_all(dir)
	program := plant(t, folder(dir, "with space"), "prog.exe")

	quoted := fmt.tprintf(`"%s" -a "b c"`, program)
	found, rest := command_program(quoted)
	testing.expect(t, strings.equal_fold(found, program), found)
	testing.expect_value(t, rest, ` -a "b c"`)

	found, rest = command_program(fmt.tprintf("%s -a", program))
	testing.expect(t, strings.equal_fold(found, program), found)
	testing.expect_value(t, rest, " -a")

	cmd := fmt.tprintf(`%s\cmd.exe`, system_folder())
	found, rest = command_program("  cmd /c echo x")
	testing.expect(t, strings.equal_fold(found, cmd), found)
	testing.expect_value(t, rest, " /c echo x")

	found, _ = command_program("typo-no-such-program a b")
	testing.expect_value(t, found, "")

	// A name without an extension is the .exe beside an extension-less script
	// (npm's, scoop's), as CreateProcessW finds it; a path is the file itself
	shims := folder(dir, "shims")
	_ = write(t, shims, "typo_probe", "#!/bin/sh\n")
	exe := plant(t, shims, "typo_probe.exe")
	sync.guard(&cwd_lock)
	old_path := os.get_env("PATH", context.temp_allocator)
	_ = os.set_env("PATH", fmt.tprintf("%s;%s", shims, old_path))
	found, rest = command_program("typo_probe -x")
	_ = os.set_env("PATH", old_path)
	testing.expect(t, strings.equal_fold(found, exe), found)
	testing.expect_value(t, rest, " -x")

	script := fmt.tprintf(`%s\typo_probe`, shims)
	found, _ = command_program(script)
	testing.expect(t, strings.equal_fold(found, script), found)
}


// An app execution alias (a reparse point in WindowsApps, as the Store's
// pwsh.exe) is a program CreateProcessW is given by its path. Not started:
// one may open a window. Skipped where WindowsApps holds none
@(test)
test_app_execution_alias_is_a_program :: proc(t: ^testing.T) {
	local := os.get_env("LOCALAPPDATA", context.temp_allocator)
	apps := fmt.tprintf(`%s\Microsoft\WindowsApps`, local)
	alias := first_alias(apps)
	if alias == "" {
		log.infof("no app execution alias in %s: skipped", apps)
		return
	}

	found := find_program(alias, context.temp_allocator)
	testing.expect(t, strings.equal_fold(found, alias), found)

	application, _ := launch(alias, "")
	testing.expect_value(t, application, alias)
}


// --- Helpers -----------------------------------------------------------------------

// Takes NoDefaultCurrentDirectoryInExePath out of this process's environment,
// where the shell running the tests may have put it: with it, neither
// CreateProcessW nor cmd.exe looks in the current folder, fix or not. Its
// value, for put_back (temp)
@(private = "file")
searching_cwd :: proc() -> string {
	value := os.get_env(NO_CWD_NAME, context.temp_allocator)
	_ = os.unset_env(NO_CWD_NAME)
	return value
}


@(private = "file")
put_back :: proc(value: string) {
	if value != "" do _ = os.set_env(NO_CWD_NAME, value)
}


@(private = "file")
NO_CWD_NAME :: "NoDefaultCurrentDirectoryInExePath"


// The first .exe in `dir` that is a reparse point, an app execution alias in
// WindowsApps; "" if there is none (temp)
@(private = "file")
first_alias :: proc(dir: string) -> string {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return ""

	for entry in entries {
		if !strings.has_suffix(strings.to_lower(entry.name, context.temp_allocator), ".exe") {
			continue
		}

		wide := win.utf8_to_wstring(entry.fullpath, context.temp_allocator)
		attributes := win.GetFileAttributesW(wide)
		if attributes == win.INVALID_FILE_ATTRIBUTES do continue

		is_alias := attributes & win.FILE_ATTRIBUTE_REPARSE_POINT != 0
		is_folder := attributes & win.FILE_ATTRIBUTE_DIRECTORY != 0
		if is_alias && !is_folder {
			return entry.fullpath
		}
	}
	return ""
}


// A new empty folder for one test (temp)
@(private = "file")
scratch :: proc(t: ^testing.T, name: string) -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir := fmt.tprintf(`%s\typo-planted-%s-%d`, tmp, name, os.get_pid())
	_ = os.remove_all(dir)
	err := os.make_directory_all(dir)
	testing.expect(t, err == nil, "can't make the scratch folder")
	return dir
}


// `parent\name`, made (temp)
@(private = "file")
folder :: proc(parent, name: string) -> string {
	dir := fmt.tprintf(`%s\%s`, parent, name)
	_ = os.make_directory_all(dir)
	return dir
}


// A program that isn't the one asked for (a copy of hostname.exe) planted as
// `dir\name`; its path (temp)
@(private = "file")
plant :: proc(t: ^testing.T, dir, name: string) -> string {
	path := fmt.tprintf(`%s\%s`, dir, name)
	source := fmt.tprintf(`%s\hostname.exe`, system_folder())
	err := os.copy_file(path, source)
	testing.expect(t, err == nil, "can't plant a program")
	return path
}


// Writes a file; its path (temp)
@(private = "file")
write :: proc(t: ^testing.T, dir, name, text: string) -> string {
	path := fmt.tprintf(`%s\%s`, dir, name)
	err := os.write_entire_file(path, transmute([]u8)text)
	testing.expect(t, err == nil, "can't write a file")
	return path
}


// Runs `program` in `cwd` to its end: its stdout (trimmed, temp) and exit code
@(private = "file")
run_for :: proc(program, cwd: string, options: Spawn_Options) -> (string, int) {
	return run_in("", {program}, cwd, options)
}


// Runs `command` to its end with typo's current folder `current` ("" for as
// it is), put back once the process started
@(private = "file")
run_in :: proc(
	current: string,
	command: []string,
	cwd: string,
	options: Spawn_Options,
) -> (
	string,
	int,
) {
	p: Process
	ok: bool
	reason: string
	if current != "" {
		old := os.get_working_directory(context.temp_allocator) or_else ""
		_ = os.set_working_directory(current)
		ok, reason = process_spawn(&p, command, cwd, options)
		_ = os.set_working_directory(old)
	} else {
		ok, reason = process_spawn(&p, command, cwd, options)
	}
	if !ok do return reason, -1
	defer process_close(&p)

	process_close_input(&p)
	out := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n := process_read(&p, .Stdout, buf[:])
		if n <= 0 do break
		strings.write_bytes(&out, buf[:n])
	}
	process_wait(&p, -1)
	return strings.trim_space(strings.to_string(out)), process_exit_code(&p)
}
