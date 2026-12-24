#+build windows
package editor

import win "core:sys/windows"

import "longpath"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	LockFile :: proc(file: win.HANDLE, at, at_high, size, size_high: win.DWORD) -> win.BOOL ---
}


// Opens a file and locks what is in it, as a backup may: it can be opened, but not
// read until then
@(private)
hold_file :: proc(path: string) -> win.HANDLE {
	file := win.CreateFileW(
		longpath.wide(path),
		win.GENERIC_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
		nil,
		win.OPEN_EXISTING,
		0,
		nil,
	)
	LockFile(file, 0, 0, max(u32), 0)
	return file
}


@(private)
let_go :: proc(file: win.HANDLE) {
	win.CloseHandle(file)
}
