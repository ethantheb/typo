package savefile

import "core:fmt"
import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	ReplaceFileW :: proc(
		lpReplacedFileName: win.LPCWSTR,
		lpReplacementFileName: win.LPCWSTR,
		lpBackupFileName: win.LPCWSTR,
		dwReplaceFlags: win.DWORD,
		lpExclude: rawptr,
		lpReserved: rawptr,
	) -> win.BOOL ---
}

@(private = "file")
REPLACEFILE_IGNORE_MERGE_ERRORS :: 0x2

@(private = "file")
REPLACEFILE_IGNORE_ACL_ERRORS :: 0x4


// Puts `tmp` in place of `target`. ReplaceFileW keeps the original's
// attributes, ACLs, streams and creation time
@(private)
replace :: proc(tmp, target: string, exists: bool) -> string {
	tmp_w := win.utf8_to_wstring(tmp, context.temp_allocator)
	target_w := win.utf8_to_wstring(target, context.temp_allocator)

	if exists {
		flags := win.DWORD(REPLACEFILE_IGNORE_MERGE_ERRORS | REPLACEFILE_IGNORE_ACL_ERRORS)
		if ReplaceFileW(target_w, tmp_w, nil, flags, nil, nil) do return ""

		// Still there: nothing changed. Gone (deleted meanwhile, or moved
		// aside by a replace that failed half way, errors 1176 and 1177): a
		// plain move puts the new text there
		code := win.GetLastError()
		if win.GetFileAttributesW(target_w) != win.INVALID_FILE_ATTRIBUTES {
			return fmt.tprintf("it can't be replaced (error %d)", code)
		}
	}

	if !win.MoveFileExW(tmp_w, target_w, win.MOVEFILE_REPLACE_EXISTING) {
		return fmt.tprintf("it can't be put in place (error %d)", win.GetLastError())
	}
	return ""
}


// How many names the file has (hard links); 1 if it can't be told
@(private)
link_count :: proc(path: string) -> int {
	path_w := win.utf8_to_wstring(path, context.temp_allocator)
	handle := win.CreateFileW(
		path_w,
		0,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE do return 1
	defer win.CloseHandle(handle)

	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(handle, &info) do return 1
	return max(int(info.nNumberOfLinks), 1)
}
