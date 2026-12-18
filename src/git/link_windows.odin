package git

import win "core:sys/windows"


// Whether a path is a link: a symbolic link or a junction (reparse points of
// other kinds, a cloud drive's placeholders, aren't). Odin's lstat calls a
// junction a folder
@(private)
is_link :: proc(path: string) -> bool {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	data: win.WIN32_FIND_DATAW
	found := win.FindFirstFileW(wide, &data)
	if found == win.INVALID_HANDLE_VALUE do return false
	win.FindClose(found)

	if data.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT == 0 do return false
	tag := data.dwReserved0
	return tag == win.IO_REPARSE_TAG_SYMLINK || tag == win.IO_REPARSE_TAG_MOUNT_POINT
}
