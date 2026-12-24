#+build windows
package term

// A shell attached to a Windows pseudo console (ConPTY). The shell's output is
// read from `output` on the session's reader thread; input goes to `input`

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"

import "../process"


@(private = "file")
HPCON :: distinct win.HANDLE

@(private = "file")
PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE :: 0x00020016

// --- ConPTY ------------------------------------------------------------------------

// Pseudo console implementations: the newer conpty.dll and OpenConsole.exe that
// Windows Terminal ships, and the one built into Windows. The bundled files are
// compiled in (build.py puts them in build/obj/conpty) and written out on first
// use, since conpty.dll starts OpenConsole.exe from its own folder
@(private = "file")
CONPTY_DLL := #load("../../build/obj/conpty/conpty.dll")
@(private = "file")
OPENCONSOLE_EXE := #load("../../build/obj/conpty/OpenConsole.exe")
@(private = "file")
CONPTY_DLL_HASH :: #load_hash("../../build/obj/conpty/conpty.dll", "fnv64a")
@(private = "file")
OPENCONSOLE_EXE_HASH :: #load_hash("../../build/obj/conpty/OpenConsole.exe", "fnv64a")
@(private = "file")
CONPTY_HASH :: CONPTY_DLL_HASH ~ OPENCONSOLE_EXE_HASH

@(private = "file")
Conpty :: struct {
	create: proc "system" (
		size: win.COORD,
		hInput, hOutput: win.HANDLE,
		dwFlags: win.DWORD,
		phPC: ^HPCON,
	) -> win.HRESULT,
	resize: proc "system" (hPC: HPCON, size: win.COORD) -> win.HRESULT,
	close:  proc "system" (hPC: HPCON),
}

// Shells start and end on threads of their own: both under `conpty_lock`
@(private = "file")
bundled: struct {
	using api: Conpty,
	tried:     bool,
	lib:       win.HMODULE,
	users:     int, // consoles created by it, or being created
}

@(private = "file")
builtin: Conpty

@(private = "file")
conpty_lock: sync.Mutex

// For a test run, or a typo on other settings than the user's (TYPO_SETTINGS: the perf
// suite, a test instance): the bundled ConPTY is written out to a folder of the temp
// folder's, and nothing is deleted. What the user's typo uses is left alone. Set
// before the first shell starts
conpty_apart := ODIN_TEST


// The bundled ConPTY, written out and loaded on first use, for one console more
// (release_bundled_conpty); nil if unavailable
@(private = "file")
take_bundled_conpty :: proc() -> ^Conpty {
	sync.guard(&conpty_lock)
	b := &bundled
	if !b.tried {
		b.tried = true
		path := extract_conpty()
		if path != "" {
			b.lib = win.LoadLibraryW(win.utf8_to_wstring(path, context.temp_allocator))
		} else {
			b.lib = nil
		}

		if b.lib != nil {
			b.create = auto_cast win.GetProcAddress(b.lib, "ConptyCreatePseudoConsole")
			b.resize = auto_cast win.GetProcAddress(b.lib, "ConptyResizePseudoConsole")
			b.close = auto_cast win.GetProcAddress(b.lib, "ConptyClosePseudoConsole")
		}
	}

	loaded := b.create != nil && b.resize != nil && b.close != nil
	if !loaded do return nil

	b.users += 1
	return &b.api
}


@(private = "file")
release_bundled_conpty :: proc() {
	sync.guard(&conpty_lock)
	bundled.users -= 1
}


// Unloads the bundled conpty.dll unless a console uses it, and deletes the
// extracted copies, unless it runs apart. Loading it again later starts over
@(private = "file")
drop_bundled_conpty :: proc() {
	sync.guard(&conpty_lock)
	if bundled.users == 0 {
		if bundled.lib != nil do win.FreeLibrary(bundled.lib)
		bundled = {}
	}
	remove_conpty_folders()
}


@(private = "file")
close_console :: proc(p: ^Pty) {
	p.conpty.close(p.hpc)
	if p.conpty == &bundled.api do release_bundled_conpty()
}


@(private = "file")
load_builtin_conpty :: proc() -> ^Conpty {
	sync.guard(&conpty_lock)
	c := &builtin
	if c.create == nil {
		kernel := win.GetModuleHandleW(win.L("kernel32.dll"))
		c.create = auto_cast win.GetProcAddress(kernel, "CreatePseudoConsole")
		c.resize = auto_cast win.GetProcAddress(kernel, "ResizePseudoConsole")
		c.close = auto_cast win.GetProcAddress(kernel, "ClosePseudoConsole")
	}
	return c
}


// Writes the embedded ConPTY to conpty-<hash> in conpty_root, unless an earlier
// run already did, and returns the path of conpty.dll there ("" if it can't be
// written). Writing a new version removes the folders of older ones
@(private = "file")
extract_conpty :: proc() -> string {
	root := conpty_root()
	if root == "" do return ""

	dir := fmt.tprintf(`%s\conpty-%016x`, root, CONPTY_HASH)
	dll := fmt.tprintf(`%s\conpty.dll`, dir)
	exe := fmt.tprintf(`%s\OpenConsole.exe`, dir)
	if os.exists(dll) && os.exists(exe) {
		return dll
	}

	if os.make_directory_all(dir) != nil do return ""
	if !write_new_file(exe, OPENCONSOLE_EXE) || !write_new_file(dll, CONPTY_DLL) {
		return ""
	}

	remove_conpty_folders(keep = dir)
	return dll
}


// %LOCALAPPDATA%\typo, or apart from it typo-conpty in the temp folder; "" if there
// is none
@(private = "file")
conpty_root :: proc() -> string {
	if conpty_apart {
		temp, err := os.temp_directory(context.temp_allocator)
		return err == nil ? fmt.tprintf(`%s\typo-conpty`, temp) : ""
	}

	local := os.get_env("LOCALAPPDATA", context.temp_allocator)
	return local != "" ? fmt.tprintf(`%s\typo`, local) : ""
}


// Deletes extracted ConPTY folders other than `keep`. A folder another running
// typo is using can't be fully deleted; a later call removes the rest
@(private = "file")
remove_conpty_folders :: proc(keep := "") {
	if conpty_apart do return

	root := conpty_root()
	if root == "" do return

	infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return

	for info in infos {
		if info.type == .Directory &&
		   strings.has_prefix(info.name, "conpty-") &&
		   info.fullpath != keep {
			_ = os.remove_all(info.fullpath)
		}
	}
}


// Writes under a temporary name and renames, so another typo starting its
// terminal at the same moment never loads a partly written file
@(private = "file")
write_new_file :: proc(path: string, data: []u8) -> bool {
	tmp := fmt.tprintf("%s.%d.tmp", path, os.get_pid())
	if os.write_entire_file(tmp, data) != nil {
		_ = os.remove(tmp)
		return false
	}

	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return os.exists(path) // the other typo won
	}
	return true
}


// --- The pty -----------------------------------------------------------------------

// What a terminal answers the console, which asks for its device attributes as
// it starts and waits up to 3 s for them before it does anything else, closing
// included; and how any such answer starts
@(private)
CONSOLE_REPLY: string = "\x1b[?62;22c"
@(private)
REPLY_START :: "\x1b[?"

Pty :: struct {
	hpc:      HPCON,
	conpty:   ^Conpty,    // the implementation hpc came from
	input:    win.HANDLE, // we write keystrokes here
	output:   win.HANDLE, // the reader thread reads shell output here
	process:  win.HANDLE,
	wait:     win.HANDLE, // exit watcher registered with the thread pool
	exited:   bool,       // set (atomically) when the shell process ends
	on_exit:  Notify_Proc,
	userdata: rawptr,
}


// The shell to run when none is configured: PowerShell 7, then Windows
// PowerShell, then cmd. Looked up once, where pty_spawn looks (never the
// current folder): the settings window shows it every frame
default_shell :: proc() -> string {
	sync.once_do(&shell_once, find_default_shell)
	return shell_found
}


@(private = "file")
shell_once: sync.Once

@(private = "file")
shell_found: string


@(private = "file")
find_default_shell :: proc() {
	shell_found = "cmd.exe"
	for name in ([]string{"pwsh.exe", "powershell.exe"}) {
		if process.find_program(name, context.temp_allocator) != "" {
			shell_found = name
			return
		}
	}
}


// A command line with its program named by the full path it runs from, quoted
// as the line's first argument (temp), so whatever starts it doesn't look for
// it. A batch file stays its own path: herdr-core runs one through cmd itself,
// and pty_spawn does. The line as it is when the program isn't found
@(private)
line_resolved :: proc(line: string) -> (resolved: string, found: bool) {
	program, rest := process.command_program(line)
	if program == "" do return line, false

	return process.program_line(program, rest), true
}


// Starts `command` (a full command line) in `cwd` with a cols x rows console,
// with typo's environment plus `env` ("NAME=value" each). `on_exit` runs on a
// thread-pool thread when the process ends. With `bundled_conpty` it tries
// the bundled ConPTY first; without, it uses the built-in one and deletes any
// extracted copies. The program is started by its full path, found where
// CreateProcessW looks but never in the current folder
// (process.command_program); the shell's own lookups are the user's. Takes a
// while: on a shell's thread (local.odin), as is pty_close
pty_spawn :: proc(
	p: ^Pty,
	command, cwd: string,
	cols, rows: u16,
	on_exit: Notify_Proc,
	userdata: rawptr,
	bundled_conpty: bool,
	env: []string,
) -> bool {
	p^ = {on_exit = on_exit, userdata = userdata}

	// The program, by its full path
	program, rest := process.command_program(command)
	if program == "" do return false
	application, line := process.launch(program, rest)
	if application == "" do return false

	// The pseudo console reads from in_read and writes to out_write; we keep
	// the other ends
	in_read, out_write: win.HANDLE
	if !win.CreatePipe(&in_read, &p.input, nil, 0) do return false
	if !win.CreatePipe(&p.output, &out_write, nil, 0) {
		win.CloseHandle(in_read)
		win.CloseHandle(p.input)
		return false
	}

	// The pseudo console, from the bundled ConPTY or the built-in one
	size := win.COORD{i16(cols), i16(rows)}
	hr := win.HRESULT(-1)
	if !bundled_conpty {
		drop_bundled_conpty()
	} else if p.conpty = take_bundled_conpty(); p.conpty != nil {
		hr = p.conpty.create(size, in_read, out_write, 0, &p.hpc)
		if hr < 0 do release_bundled_conpty()
	}

	// Also when the bundled host can't start, e.g. blocked by security software
	if hr < 0 {
		p.conpty = load_builtin_conpty()
		hr = p.conpty.create(size, in_read, out_write, 0, &p.hpc)
	}

	// The console holds its own references to these now
	win.CloseHandle(in_read)
	win.CloseHandle(out_write)
	if hr < 0 {
		win.CloseHandle(p.input)
		win.CloseHandle(p.output)
		return false
	}

	// The startup info, with the pseudo console attached
	si, ok := process.startup_info_with(
		PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
		rawptr(p.hpc),
		size_of(HPCON),
	)
	defer process.startup_info_free(&si)

	// Without this a console-subsystem parent (debug builds) can leak its own
	// std handles to the child, bypassing the pseudo console
	si.StartupInfo.dwFlags = win.STARTF_USESTDHANDLES

	// The shell, with typo's variables, COLORTERM (24-bit color works) and
	// `env`, which replace typo's of the same name. Only the shell gets these,
	// not typo's other child processes
	pi: win.PROCESS_INFORMATION
	if ok {
		app := win.utf8_to_wstring(application, context.temp_allocator)
		cmd := win.utf8_to_wstring(line, context.temp_allocator)
		dir := cwd != "" ? win.utf8_to_wstring(cwd, context.temp_allocator) : nil
		vars := make([dynamic]string, context.temp_allocator)
		append(&vars, "COLORTERM=truecolor")
		append(&vars, ..env)
		block := process.environment_block(vars[:])
		created := win.CreateProcessW(
			app,
			cmd,
			nil,
			nil,
			false,
			win.EXTENDED_STARTUPINFO_PRESENT | win.CREATE_UNICODE_ENVIRONMENT,
			raw_data(block),
			dir,
			&si.StartupInfo,
			&pi,
		)
		ok = bool(created)
	}
	if !ok {
		close_console(p)
		win.CloseHandle(p.input)
		win.CloseHandle(p.output)
		return false
	}

	// Watch for it to exit
	win.CloseHandle(pi.hThread)
	p.process = pi.hProcess
	win.RegisterWaitForSingleObject(
		&p.wait,
		p.process,
		pty_exit_callback,
		p,
		win.INFINITE,
		win.WT_EXECUTEONLYONCE,
	)
	return true
}


@(private = "file")
pty_exit_callback :: proc "system" (param: rawptr, timed_out: win.BOOLEAN) {
	p := (^Pty)(param)
	sync.atomic_store(&p.exited, true)
	p.on_exit(p.userdata)
}


pty_exited :: proc(p: ^Pty) -> bool {
	return sync.atomic_load(&p.exited)
}


// The shell's process id, 0 once it exited
pty_pid :: proc(p: ^Pty) -> int {
	if p.process == nil || pty_exited(p) {
		return 0
	}
	return int(win.GetProcessId(p.process))
}


// Blocks until the shell writes something. Returns 0 once the console is closed
pty_read :: proc(p: ^Pty, buf: []u8) -> int {
	n: win.DWORD
	if !win.ReadFile(p.output, raw_data(buf), win.DWORD(len(buf)), &n, nil) do return 0
	return int(n)
}


pty_write :: proc "contextless" (p: ^Pty, data: []u8) {
	data := data
	for len(data) > 0 {
		n: win.DWORD
		if !win.WriteFile(p.input, raw_data(data), win.DWORD(len(data)), &n, nil) do return
		data = data[n:]
	}
}


pty_resize :: proc(p: ^Pty, cols, rows: u16) {
	p.conpty.resize(p.hpc, {i16(cols), i16(rows)})
}


// Closing the console ends the shell (if still running) and makes pty_read
// return 0, so the reader thread can be joined afterwards
pty_close :: proc(p: ^Pty) {
	if p.wait != nil do win.UnregisterWaitEx(p.wait, win.INVALID_HANDLE_VALUE)
	close_console(p)
	if !pty_exited(p) do win.TerminateProcess(p.process, 1)
	win.CloseHandle(p.process)
}


// Called after the writer thread has finished: a write in progress fails once
// the console is closed, and its handle must not be reused before it returns
pty_close_input :: proc(p: ^Pty) {
	win.CloseHandle(p.input)
}


// Called after the reader thread has finished
pty_close_output :: proc(p: ^Pty) {
	win.CloseHandle(p.output)
}
