#+build windows
package process

// A process with its stdin, stdout and stderr on pipes. Started without a
// console window (typo is a GUI app, so a console program would get a window
// of its own), inheriting only its three pipe ends, inside a job object so it
// and anything it starts end with typo or with process_kill

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"


Process :: struct {
	handle: win.HANDLE,
	job:    win.HANDLE,
	stdin:  win.HANDLE, // our end: we write requests here
	stdout: win.HANDLE, // our end: the reader thread reads responses here
	stderr: win.HANDLE, // our end: the log thread reads here
}

@(private = "file")
PROC_THREAD_ATTRIBUTE_HANDLE_LIST :: 0x00020002

@(private = "file")
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE :: 0x00002000

@(private = "file")
CREATE_BREAKAWAY_FROM_JOB :: 0x01000000

@(private = "file")
JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS :: 9

// Startup info with a list of attributes, for EXTENDED_STARTUPINFO_PRESENT
STARTUPINFOEXW :: struct {
	StartupInfo:     win.STARTUPINFOW,
	lpAttributeList: rawptr,
}

@(private = "file")
JOBOBJECT_BASIC_LIMIT_INFORMATION :: struct {
	PerProcessUserTimeLimit: win.LARGE_INTEGER,
	PerJobUserTimeLimit:     win.LARGE_INTEGER,
	LimitFlags:              win.DWORD,
	MinimumWorkingSetSize:   win.SIZE_T,
	MaximumWorkingSetSize:   win.SIZE_T,
	ActiveProcessLimit:      win.DWORD,
	Affinity:                win.ULONG_PTR,
	PriorityClass:           win.DWORD,
	SchedulingClass:         win.DWORD,
}

@(private = "file")
IO_COUNTERS :: struct {
	ReadOperationCount:  u64,
	WriteOperationCount: u64,
	OtherOperationCount: u64,
	ReadTransferCount:   u64,
	WriteTransferCount:  u64,
	OtherTransferCount:  u64,
}

@(private = "file")
JOBOBJECT_EXTENDED_LIMIT_INFORMATION :: struct {
	BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
	IoInfo:                IO_COUNTERS,
	ProcessMemoryLimit:    win.SIZE_T,
	JobMemoryLimit:        win.SIZE_T,
	PeakProcessMemoryUsed: win.SIZE_T,
	PeakJobMemoryUsed:     win.SIZE_T,
}

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	InitializeProcThreadAttributeList :: proc(
		lpAttributeList: rawptr,
		dwAttributeCount: win.DWORD,
		dwFlags: win.DWORD,
		lpSize: ^win.SIZE_T,
	) -> win.BOOL ---
	UpdateProcThreadAttribute :: proc(
		lpAttributeList: rawptr,
		dwFlags: win.DWORD,
		Attribute: win.DWORD_PTR,
		lpValue: rawptr,
		cbSize: win.SIZE_T,
		lpPreviousValue: rawptr,
		lpReturnSize: ^win.SIZE_T,
	) -> win.BOOL ---
	CreateJobObjectW :: proc(lpJobAttributes: rawptr, lpName: win.LPCWSTR) -> win.HANDLE ---
	SetInformationJobObject :: proc(
		hJob: win.HANDLE,
		JobObjectInformationClass: i32,
		lpJobObjectInformation: rawptr,
		cbJobObjectInformationLength: win.DWORD,
	) -> win.BOOL ---
	AssignProcessToJobObject :: proc(hJob, hProcess: win.HANDLE) -> win.BOOL ---
	TerminateJobObject :: proc(hJob: win.HANDLE, uExitCode: win.UINT) -> win.BOOL ---
}

@(default_calling_convention = "system")
foreign kernel32 {
	DeleteProcThreadAttributeList :: proc(lpAttributeList: rawptr) ---
}


// Starts `command` (program and arguments) in `cwd`. The program is looked up
// on PATH and started by its full path; a .cmd or .bat (how npm installs
// servers) runs through the system folder's cmd.exe. Unless
// `options.search_cwd`, what it starts by name never comes from its folder
// (NO_CWD_PROGRAMS): npm's .cmd shims run node by name, which cmd.exe would
// look for in the project first. Returns a reason on failure
process_spawn :: proc(
	p: ^Process,
	command: []string,
	cwd: string,
	options: Spawn_Options = {},
) -> (
	ok: bool,
	reason: string,
) {
	p^ = {}
	if len(command) == 0 do return false, "no command"

	exe := find_executable(command[0], context.temp_allocator)
	if exe == "" {
		return false, fmt.tprintf("%s not found on PATH", command[0])
	}
	application, line := launch(exe, arguments(command[1:]))
	if application == "" do return false, "the system folder isn't known"

	// The pipes: the child's ends are inheritable, ours are not. A discarded
	// stderr goes to NUL
	child_in, child_out, child_err: win.HANDLE
	if !make_pipe(&child_in, &p.stdin, child_reads = true) {
		return false, "could not create pipes"
	}
	if !make_pipe(&p.stdout, &child_out, child_reads = false) {
		close_handles(child_in, p.stdin)
		return false, "could not create pipes"
	}
	err_ok: bool
	if options.discard_stderr {
		child_err, err_ok = open_null()
	} else {
		err_ok = make_pipe(&p.stderr, &child_err, child_reads = false)
	}
	if !err_ok {
		close_handles(child_in, p.stdin, p.stdout, child_out)
		return false, "could not create pipes"
	}
	defer close_handles(child_in, child_out, child_err)

	// Only the three pipe ends are inherited
	handles := [3]win.HANDLE{child_in, child_out, child_err}
	si, attrs_ok := startup_info_with(
		PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
		&handles[0],
		size_of(handles),
	)
	if !attrs_ok {
		close_handles(p.stdin, p.stdout, p.stderr)
		return false, "could not set up the process attributes"
	}
	defer startup_info_free(&si)

	si.StartupInfo.dwFlags = win.STARTF_USESTDHANDLES
	si.StartupInfo.hStdInput = child_in
	si.StartupInfo.hStdOutput = child_out
	si.StartupInfo.hStdError = child_err

	// The process: suspended until it is in its job, or a detached one out of
	// typo's job when that allows it
	app := win.utf8_to_wstring(application, context.temp_allocator)
	cmd := win.utf8_to_wstring(line, context.temp_allocator)
	dir := cwd != "" ? win.utf8_to_wstring(cwd, context.temp_allocator) : nil
	flags := win.DWORD(win.EXTENDED_STARTUPINFO_PRESENT | win.CREATE_NO_WINDOW)
	if !options.detached do flags |= win.CREATE_SUSPENDED
	vars := options.env
	if !options.search_cwd do vars = with_no_cwd_programs(vars)
	env: rawptr
	if len(vars) > 0 {
		env = raw_data(environment_block(vars))
		flags |= win.CREATE_UNICODE_ENVIRONMENT
	}
	tries := []win.DWORD{flags}
	if options.detached {
		tries = []win.DWORD{flags | CREATE_BREAKAWAY_FROM_JOB, flags}
	}
	pi: win.PROCESS_INFORMATION
	started := false
	for try in tries {
		started = bool(
			win.CreateProcessW(app, cmd, nil, nil, true, try, env, dir, &si.StartupInfo, &pi),
		)
		if started do break
	}
	if !started {
		close_handles(p.stdin, p.stdout, p.stderr)
		return false, fmt.tprintf("could not start %s: %s", exe, start_error(win.GetLastError()))
	}

	if options.detached {
		win.CloseHandle(pi.hThread)
		p.handle = pi.hProcess
		return true, ""
	}

	// Its job: closing the job's last handle (typo exiting) ends everything in it
	p.job = CreateJobObjectW(nil, nil)
	if p.job != nil {
		info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION
		info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
		_ = SetInformationJobObject(
			p.job,
			JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
			&info,
			size_of(info),
		)
		_ = AssignProcessToJobObject(p.job, pi.hProcess)
	}

	win.ResumeThread(pi.hThread)
	win.CloseHandle(pi.hThread)
	p.handle = pi.hProcess
	return true, ""
}


// Why CreateProcessW failed, in words for the common errors (temp)
@(private = "file")
start_error :: proc(code: win.DWORD) -> string {
	ERROR_BAD_EXE_FORMAT :: 193

	switch code {
	case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
		return "the file isn't there"
	case win.ERROR_ACCESS_DENIED:
		return "access denied"
	case ERROR_BAD_EXE_FORMAT:
		return "not a program Windows can run"
	}
	return fmt.tprintf("error %d", code)
}


// The inherited environment with `extra` in it, as CreateProcessW takes it:
// UTF-16 "NAME=value" entries, each ended by a NUL, then one more NUL (temp)
environment_block :: proc(extra: []string) -> []u16 {
	inherited, _ := os.environ(context.temp_allocator)
	entries := merged_env(inherited, extra)

	sb := strings.builder_make(context.temp_allocator)
	for entry in entries {
		strings.write_string(&sb, entry)
		strings.write_byte(&sb, 0)
	}
	strings.write_byte(&sb, 0)

	return win.utf8_to_utf16(strings.to_string(sb), context.temp_allocator)
}


// Startup info whose attribute list (temp) holds one attribute: `value`, of
// `size` bytes. Once the process has started (or failed to), the caller frees it
// with startup_info_free
startup_info_with :: proc(
	attribute: win.DWORD_PTR,
	value: rawptr,
	size: int,
) -> (
	si: STARTUPINFOEXW,
	ok: bool,
) {
	list_size: win.SIZE_T
	InitializeProcThreadAttributeList(nil, 1, 0, &list_size)
	si.StartupInfo.cb = size_of(STARTUPINFOEXW)
	si.lpAttributeList = raw_data(make([]u8, list_size, context.temp_allocator))
	if !InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &list_size) {
		return {}, false
	}

	updated := UpdateProcThreadAttribute(
		si.lpAttributeList,
		0,
		attribute,
		value,
		win.SIZE_T(size),
		nil,
		nil,
	)
	if !updated {
		DeleteProcThreadAttributeList(si.lpAttributeList)
		return {}, false
	}
	return si, true
}


// Deletes the attribute list startup_info_with set up; nothing if it failed
startup_info_free :: proc(si: ^STARTUPINFOEXW) {
	if si.lpAttributeList == nil do return

	DeleteProcThreadAttributeList(si.lpAttributeList)
	si.lpAttributeList = nil
}


// An inheritable handle to NUL, for output that goes nowhere
@(private = "file")
open_null :: proc() -> (handle: win.HANDLE, ok: bool) {
	sa := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	handle = win.CreateFileW(win.L("NUL"), win.GENERIC_WRITE, 0, &sa, win.OPEN_EXISTING, 0, nil)
	if handle == win.INVALID_HANDLE_VALUE do return nil, false
	return handle, true
}


// Creates a pipe whose child end is inheritable
@(private = "file")
make_pipe :: proc(read, write: ^win.HANDLE, child_reads: bool) -> bool {
	sa := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	if !win.CreatePipe(read, write, &sa, 0) do return false

	ours := child_reads ? write^ : read^
	win.SetHandleInformation(ours, win.HANDLE_FLAG_INHERIT, 0)
	return true
}


@(private = "file")
close_handles :: proc(handles: ..win.HANDLE) {
	for h in handles {
		if h != nil do win.CloseHandle(h)
	}
}


// The arguments as they follow the program on a command line, each after a
// space (temp)
@(private = "file")
arguments :: proc(args: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for arg in args {
		strings.write_byte(&sb, ' ')
		quote_arg(&sb, arg)
	}
	return strings.to_string(sb)
}


// Quotes an argument the way the C runtime's parser reads it back
@(private)
quote_arg :: proc(sb: ^strings.Builder, arg: string) {
	needs_quotes := arg == "" || strings.contains_any(arg, " \t\"")
	if !needs_quotes {
		strings.write_string(sb, arg)
		return
	}

	strings.write_byte(sb, '"')
	backslashes := 0
	for i in 0 ..< len(arg) {
		c := arg[i]
		switch c {
		case '\\':
			backslashes += 1
		case '"':
			// Backslashes before a quote are doubled, and the quote escaped
			for _ in 0 ..< backslashes * 2 + 1 do strings.write_byte(sb, '\\')
			backslashes = 0
		case:
			for _ in 0 ..< backslashes do strings.write_byte(sb, '\\')
			backslashes = 0
		}
		if c != '\\' do strings.write_byte(sb, c)
	}

	// Backslashes before the closing quote are doubled
	for _ in 0 ..< backslashes * 2 do strings.write_byte(sb, '\\')
	strings.write_byte(sb, '"')
}


// Blocks until the process writes to `from` (stdout or stderr). Returns 0 once
// the pipe is closed (the process ended)
process_read :: proc(p: ^Process, from: Stream, buf: []u8) -> int {
	h := from == .Stdout ? p.stdout : p.stderr
	n: win.DWORD
	if !win.ReadFile(h, raw_data(buf), win.DWORD(len(buf)), &n, nil) do return 0
	return int(n)
}


// Writes all of `data` to the process's stdin; false if the pipe is closed
process_write :: proc(p: ^Process, data: []u8) -> bool {
	data := data
	for len(data) > 0 {
		n: win.DWORD
		if !win.WriteFile(p.stdin, raw_data(data), win.DWORD(len(data)), &n, nil) {
			return false
		}
		data = data[n:]
	}
	return true
}


// Closes our end of stdin, which tells most servers to exit
process_close_input :: proc(p: ^Process) {
	if p.stdin == nil do return

	win.CloseHandle(p.stdin)
	p.stdin = nil
}


// Waits up to `ms` milliseconds for the process to end; true if it has
process_wait :: proc(p: ^Process, ms: int) -> bool {
	if p.handle == nil do return true
	return win.WaitForSingleObject(p.handle, win.DWORD(ms)) == win.WAIT_OBJECT_0
}


// Ends the process and anything it started
process_kill :: proc(p: ^Process) {
	if p.job != nil {
		TerminateJobObject(p.job, 1)
	} else if p.handle != nil {
		win.TerminateProcess(p.handle, 1)
	}
}


// Its process id, 0 if it isn't running
process_pid :: proc(p: ^Process) -> int {
	if p.handle == nil do return 0
	return int(win.GetProcessId(p.handle))
}


process_exit_code :: proc(p: ^Process) -> int {
	if p.handle == nil do return -1

	code: win.DWORD
	if !win.GetExitCodeProcess(p.handle, &code) do return -1
	return int(code)
}


// Closes the handles; the process must have ended and the threads reading its
// output finished
process_close :: proc(p: ^Process) {
	process_close_input(p)
	close_handles(p.stdout, p.stderr, p.handle, p.job)
	p^ = {}
}


// Whether a process `pid` (not one started here) runs, and when it started
// (FILETIME ticks; 0 if it can't be told), which tells it from a later one
// given the same id. A service's or another user's, which can't be opened, is
// found in the system's list
process_running :: proc(pid: int) -> (started: u64, running: bool) {
	STILL_ACTIVE :: 259

	if pid <= 0 do return 0, false
	handle := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, win.DWORD(pid))
	if handle == nil {
		if win.GetLastError() == win.ERROR_INVALID_PARAMETER {
			return 0, false
		}
		return process_listed(pid)
	}
	defer win.CloseHandle(handle)

	// One that ended stays known while another program holds a handle to it
	code: win.DWORD
	if win.GetExitCodeProcess(handle, &code) && code != STILL_ACTIVE {
		return 0, false
	}

	created, exited, kernel, user: win.FILETIME
	if !win.GetProcessTimes(handle, &created, &exited, &kernel, &user) {
		return process_listed(pid)
	}
	return u64(created.dwHighDateTime) << 32 | u64(created.dwLowDateTime), true
}


foreign import ntdll "system:ntdll.lib"

@(private = "file", default_calling_convention = "system")
foreign ntdll {
	NtQuerySystemInformation :: proc(
		class: i32,
		information: rawptr,
		length: win.ULONG,
		needed: ^win.ULONG,
	) -> win.NTSTATUS ---
}

// SYSTEM_PROCESS_INFORMATION up to what is read of it, as winternl.h and the
// system's own tools have it
@(private = "file")
Listed_Process :: struct {
	next:       u32, // bytes to the next one, 0 for the last
	threads:    u32,
	_:          [3]u64,
	created:    u64, // FILETIME ticks
	_:          [2]u64,
	name:       win.UNICODE_STRING,
	priority:   i32,
	process_id: uintptr,
}


// process_running from the system's list of processes, which needs no right to
// open them. One that can't be listed is taken to run
@(private)
process_listed :: proc(pid: int) -> (started: u64, running: bool) {
	PROCESS_INFORMATION :: 5
	LENGTH_MISMATCH :: 0xC0000004
	ROOM :: 64 * 1024 // for those started since the length was asked

	list: []u64
	defer delete(list, runtime.heap_allocator())
	for _ in 0 ..< 8 {
		needed: win.ULONG
		length := win.ULONG(len(list) * size_of(u64))
		status := NtQuerySystemInformation(
			PROCESS_INFORMATION,
			raw_data(list),
			length,
			&needed,
		)
		if u32(status) == LENGTH_MISMATCH {
			delete(list, runtime.heap_allocator())
			list = make([]u64, (int(needed) + ROOM) / size_of(u64), runtime.heap_allocator())
			continue
		}
		if status != 0 do return 0, true

		at := uintptr(raw_data(list))
		for {
			p := (^Listed_Process)(at)

			// One that ended stays listed while a handle to it is open
			if p.process_id == uintptr(pid) do return p.created, p.threads > 0
			if p.next == 0 do return 0, false
			at += uintptr(p.next)
		}
	}
	return 0, true
}


// Waits up to `ms` milliseconds for any process `pid` (not one started here)
// to end; true if it has or there is none
wait_for_exit :: proc(pid: int, ms: int) -> bool {
	handle := win.OpenProcess(win.SYNCHRONIZE, false, win.DWORD(pid))
	if handle == nil do return true
	defer win.CloseHandle(handle)

	return win.WaitForSingleObject(handle, win.DWORD(ms)) == win.WAIT_OBJECT_0
}
