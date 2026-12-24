#+build windows
package savefile

import "core:time"
import win "core:sys/windows"

import "../longpath"


// How long a file another program has open is waited for (a virus scanner reading
// one just written)
@(private = "file")
TAKE_WAIT :: 500 * time.Millisecond

// The system's FILE_RENAME_INFO, its name following
@(private = "file")
Rename_Info :: struct {
	replace: win.DWORD,
	root:    win.HANDLE,
	length:  win.DWORD, // the name's, in bytes
	name:    [1]u16,
}


// Moves `from` to `to`, unless something has that name, for one of the programs
// that try at once: false for the others. Two MoveFileExW calls on a file can both
// succeed, one after the other, as each opened it by the name it had: here it is
// opened for this program alone, then renamed by that handle
take :: proc(from, to: string) -> bool {
	from_w := longpath.wide(from)
	to_w := longpath.wide(to)
	if from_w == nil || to_w == nil {
		return false
	}

	file: win.HANDLE
	start := time.tick_now()
	for {
		file = win.CreateFileW(
			from_w,
			win.DELETE | win.SYNCHRONIZE,
			0,
			nil,
			win.OPEN_EXISTING,
			win.FILE_FLAG_OPEN_REPARSE_POINT,
			nil,
		)
		if file != win.INVALID_HANDLE_VALUE do break

		held := win.GetLastError() == win.ERROR_SHARING_VIOLATION
		if !held || time.tick_since(start) > TAKE_WAIT {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
	defer win.CloseHandle(file)

	// The new name follows the struct's fields
	text := ([^]u16)(to_w)
	units := 0
	for text[units] != 0 do units += 1
	size := offset_of(Rename_Info, name) + uintptr(units + 1) * size_of(u16)

	block := make([]u64, int(size) / 8 + 1, context.temp_allocator)
	info := (^Rename_Info)(raw_data(block))
	info.length = win.DWORD(units * size_of(u16))
	copy(([^]u16)(&info.name)[:units], text[:units])
	return bool(win.SetFileInformationByHandle(file, .FileRenameInfo, info, win.DWORD(size)))
}
