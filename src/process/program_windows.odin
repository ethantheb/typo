#+build windows
package process

// Programs started by their full path, never found in the current folder.
// CreateProcessW given only a command line looks for a program named without
// a path in the current folder of the process starting it, before the system
// folder and PATH, and cmd.exe looks in its own current folder first: a
// project could hand them its own cmd.exe, pwsh.exe or node.exe

import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"


// In a child's environment, cmd.exe and CreateProcessW don't look in the
// current folder for a program named without a path
// (NeedCurrentDirectoryForExePath: the variable's presence counts, not its
// value). Programs found by name then come from PATH only
NO_CWD_PROGRAMS :: "NoDefaultCurrentDirectoryInExePath=1"


// The system folder (System32), "" if it isn't known (temp)
system_folder :: proc() -> string {
	buf: [win.MAX_PATH]u16
	n := int(win.GetSystemDirectoryW(&buf[0], len(buf)))
	if n == 0 || n >= len(buf) {
		return ""
	}

	dir, _ := win.utf16_to_utf8(buf[:n], context.temp_allocator)
	return dir
}


// The full path of the program a command line naming `name` runs, found where
// CreateProcessW looks except the current folder: the folder of the running
// program, the system folder, the Windows folder, then PATH's folders. "" if
// there is none
find_program :: proc(name: string, allocator := context.allocator) -> string {
	if name == "" do return ""

	// A path, absolute or relative (to the current folder, which typo makes the
	// system folder): the file, else with ".exe"
	if strings.contains_any(name, `/\`) {
		found := program_file(name)
		if found == "" do return ""

		full, err := os.get_absolute_path(found, allocator)
		return err == nil ? full : ""
	}

	// Each folder in turn. A name without an extension is only looked for with
	// ".exe", as CreateProcessW looks: an extension-less script beside it (npm's
	// and scoop's shims) isn't a program
	file := name
	if filepath.ext(name) == "" {
		file = strings.concatenate({name, ".exe"}, context.temp_allocator)
	}
	for dir in program_folders() {
		candidate, _ := filepath.join({dir, file}, context.temp_allocator)
		if is_file(candidate) do return strings.clone(candidate, allocator)
	}
	return ""
}


// The program a command line starts, found with find_program, and what
// follows it on the line (temp). A quoted program ends at its closing quote.
// An unquoted path ends at a space, each longer reading tried in turn while
// none is found, as CreateProcessW reads "C:\Program Files\x\y.exe -a"; an
// unquoted name ends at the first space. "" if the program isn't found
command_program :: proc(line: string) -> (program, rest: string) {
	line := strings.trim_left(line, " \t")

	if strings.has_prefix(line, `"`) {
		end := strings.index_byte(line[1:], '"')
		if end < 0 do return find_program(line[1:], context.temp_allocator), ""
		return find_program(line[1:][:end], context.temp_allocator), line[end + 2:]
	}

	for i in 0 ..= len(line) {
		at_end := i == len(line)
		at_space := at_end || line[i] == ' ' || line[i] == '\t'
		if !at_space do continue

		program = find_program(line[:i], context.temp_allocator)
		if program != "" do return program, line[i:]

		// Past the first space only a path can go on
		is_path := strings.contains_any(line[:i], `/\`)
		if at_end || !is_path {
			break
		}
	}
	return "", ""
}


// A command line running `program` (a full path), quoted if it must be, with
// `args` after it (the rest of a line, from its first space) (temp)
program_line :: proc(program, args: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	quote_arg(&sb, program)
	strings.write_string(&sb, args)
	return strings.to_string(sb)
}


// What CreateProcessW is given to start `program` (a full path) with `args`
// (the command line after the program, from its first space) (temp): the
// program, or for a batch file the system folder's cmd.exe, and a command line
// naming it by its full path too, so nothing reading the line looks for it.
// "" for the application if the system folder isn't known
launch :: proc(program, args: string) -> (application, command_line: string) {
	line := program_line(program, args)

	ext := strings.to_lower(filepath.ext(program), context.temp_allocator)
	is_batch := ext == ".cmd" || ext == ".bat"
	if !is_batch do return program, line

	// cmd's /s takes everything between the first and last quote as the command
	system := system_folder()
	if system == "" do return "", line
	cmd := strings.concatenate({system, `\cmd.exe`}, context.temp_allocator)
	wrapped := strings.builder_make(context.temp_allocator)
	quote_arg(&wrapped, cmd)
	strings.write_string(&wrapped, ` /d /s /c "`)
	strings.write_string(&wrapped, line)
	strings.write_byte(&wrapped, '"')
	return cmd, strings.to_string(wrapped)
}


// `env` with NO_CWD_PROGRAMS, unless it sets the variable itself (temp)
with_no_cwd_programs :: proc(env: []string) -> []string {
	name := "nodefaultcurrentdirectoryinexepath="
	for entry in env {
		if strings.has_prefix(strings.to_lower(entry, context.temp_allocator), name) do return env
	}

	out := make([dynamic]string, 0, len(env) + 1, context.temp_allocator)
	append(&out, ..env)
	append(&out, NO_CWD_PROGRAMS)
	return out[:]
}


// `path` if it is a file, else with ".exe" when it has no extension (temp)
@(private = "file")
program_file :: proc(path: string) -> string {
	if is_file(path) do return path
	if filepath.ext(path) != "" do return ""

	with_exe := strings.concatenate({path, ".exe"}, context.temp_allocator)
	return is_file(with_exe) ? with_exe : ""
}


// Whether `path` is there and isn't a folder. An app execution alias (the
// Store's pwsh.exe in WindowsApps) is a reparse point os.is_file doesn't take
// for a file, but CreateProcessW starts it by its path
@(private = "file")
is_file :: proc(path: string) -> bool {
	attributes := win.GetFileAttributesW(win.utf8_to_wstring(path, context.temp_allocator))
	if attributes == win.INVALID_FILE_ATTRIBUTES do return false

	return attributes & win.FILE_ATTRIBUTE_DIRECTORY == 0
}


// Where find_program looks, in order (temp). PATH's folders that aren't
// absolute are left out: they would be read from the current folder
@(private = "file")
program_folders :: proc() -> []string {
	dirs := make([dynamic]string, context.temp_allocator)

	if exe, err := os.get_executable_path(context.temp_allocator); err == nil {
		append(&dirs, filepath.dir(exe))
	}
	if system := system_folder(); system != "" {
		append(&dirs, system)
	}
	buf: [win.MAX_PATH]u16
	if n := win.GetWindowsDirectoryW(&buf[0], len(buf)); n > 0 && int(n) < len(buf) {
		windows, _ := win.utf16_to_utf8(buf[:n], context.temp_allocator)
		append(&dirs, windows)
	}

	path := os.get_env("PATH", context.temp_allocator)
	for entry in strings.split_iterator(&path, ";") {
		dir := strings.trim(entry, `"`)
		if filepath.is_abs(dir) do append(&dirs, dir)
	}
	return dirs[:]
}
