#+build windows
package editor

import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"


// The path the system has for an existing file or folder, links followed
// (temp). Its handle asks for no access to the file, so it never holds up a
// program renaming, replacing or deleting it meanwhile
system_path :: proc(path: string) -> (real: string, exists: bool) {
	h := open_unheld(path)
	if h == win.INVALID_HANDLE_VALUE do return "", false
	defer win.CloseHandle(h)

	// The length, then the path (`\\?\C:\...`, or `\\?\UNC\server\...`)
	n := win.GetFinalPathNameByHandleW(h, nil, 0, win.VOLUME_NAME_DOS)
	if n == 0 do return "", false
	buf := make([]u16, n + 1, context.temp_allocator)
	got := win.GetFinalPathNameByHandleW(h, cstring16(raw_data(buf)), n + 1, win.VOLUME_NAME_DOS)
	if got == 0 || got > n {
		return "", false
	}

	text, err := win.utf16_to_utf8(buf[:got], context.temp_allocator)
	if err != nil do return "", false
	return without_long_prefix(text), true
}


// A handle to a file or folder for asking about it, opened with no access to
// its data and sharing everything, so nothing waits on it
@(private)
open_unheld :: proc(path: string) -> win.HANDLE {
	// A path near MAX_PATH or past it opens in its long form
	native := path
	long := len(path) >= win.MAX_PATH - 12
	if long && filepath.is_abs(path) && !strings.has_prefix(path, `\\`) {
		cleaned, _ := filepath.clean(path, context.temp_allocator)
		native = strings.concatenate({`\\?\`, cleaned}, context.temp_allocator)
	}

	wide := win.utf8_to_wstring(native, context.temp_allocator)
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE
	flags := win.FILE_FLAG_BACKUP_SEMANTICS // folders open too
	return win.CreateFileW(wide, 0, share, nil, win.OPEN_EXISTING, flags, nil)
}


// A path without the `\\?\` the system puts before final paths (temp)
@(private = "file")
without_long_prefix :: proc(path: string) -> string {
	UNC :: `\\?\UNC\`
	if strings.has_prefix(path, UNC) {
		return strings.concatenate({`\\`, path[len(UNC):]}, context.temp_allocator)
	}
	return strings.trim_prefix(path, `\\?\`)
}
