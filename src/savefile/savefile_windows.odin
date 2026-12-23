package savefile

import "core:fmt"
import "core:strings"
import win "core:sys/windows"

import "../longpath"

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
	GetDriveTypeW :: proc(lpRootPathName: win.LPCWSTR) -> win.UINT ---
}

@(private = "file")
DRIVE_REMOTE :: 4

@(private = "file")
REPLACEFILE_IGNORE_MERGE_ERRORS :: 0x2

@(private = "file")
REPLACEFILE_IGNORE_ACL_ERRORS :: 0x4

// For tests: called in place of ReplaceFileW
@(private, thread_local)
test_replace_file: proc(target, tmp, backup: win.wstring) -> bool

// Where a file is, as far as the system tells
@(private = "file")
Place :: enum {
	There,
	Gone,    // not found
	Unknown, // it can't be looked at (a network error, access denied)
}


// Puts `tmp` in place of `target`. ReplaceFileW keeps the original's
// attributes, ACLs, streams and creation time. It moves the original to
// `backup`, a name of save's own, deleted once the new text is in place (later if
// another program holds it), so a replace that fails half way leaves it where
// the problem can say. Without a backup name ReplaceFileW picks one itself, and
// leaves the original under it when it can't delete it
@(private)
replace :: proc(
	tmp, target, backup: string,
	exists: bool,
	record: string,
) -> (
	Replace_Outcome,
	string,
) {
	tmp_w := longpath.wide(tmp)
	target_w := longpath.wide(target)
	if !exists do return put_new(tmp_w, target_w)

	backup_w := longpath.wide(backup)
	if replace_file(target_w, tmp_w, backup_w) {
		if test_stop == .Replaced do return .Lost, ""
		discard(backup, record)
		return .Replaced, ""
	}
	problem := fmt.tprintf("it can't be replaced (error %d)", win.GetLastError())

	switch look(target_w) {
	case .There:
		// As it was (held open by another program, denied, a file system that
		// can't replace): written where it is
		return .Held, problem

	case .Unknown:
		// Left alone, unless the replace moved it aside, or may have
		switch look(backup_w) {
		case .There:
			return .Lost, fmt.tprintf("%s; the original is in %s", problem, backup)
		case .Unknown:
			return .Lost, fmt.tprintf("%s; the original may be in %s", problem, backup)
		case .Gone:
		}
		return .Failed, problem

	case .Gone:
	}
	if test_stop == .Moved_Aside do return .Lost, ""

	// Gone: deleted meanwhile, or moved to the backup name by a replace that
	// failed half way (error 1177). The new text goes there unless something
	// else did meanwhile
	outcome, put_problem := put_new(tmp_w, target_w)
	moved_aside := look(backup_w) == .There
	if outcome == .Replaced {
		if moved_aside do discard(backup, record)
		return .Replaced, ""
	}
	if moved_aside {
		return .Lost, fmt.tprintf("%s; the original is in %s", put_problem, backup)
	}
	return .Lost, put_problem
}


// Puts `tmp` at `target`, where nothing is: a file that came meanwhile stays
@(private = "file")
put_new :: proc(tmp_w, target_w: win.wstring) -> (Replace_Outcome, string) {
	if win.MoveFileExW(tmp_w, target_w, 0) do return .Replaced, ""

	code := win.GetLastError()
	if code == win.ERROR_ALREADY_EXISTS || code == win.ERROR_FILE_EXISTS {
		return .Failed, "another program made it meanwhile"
	}
	return .Failed, fmt.tprintf("it can't be put in place (error %d)", code)
}


// Finishes a replace that moved the original aside and stopped: the original
// gets its name back, unless something has it by now, and is replaced again. Not
// `done` if that can't be. However it ends, or is cut short, each text is under
// one of the record's names
@(private)
finish_replace :: proc(r: Record, record: string) -> (done: bool) {
	length, hash := hash_file(r.backup) or_return
	if err, _ := move(r.backup, r.target); err != .None {
		return false
	}

	target_w := longpath.wide(r.target)
	if !replace_file(target_w, longpath.wide(r.tmp), longpath.wide(r.backup)) {
		return false
	}

	// Another program may have written the file in between: its text stays
	moved_length, moved_hash := hash_file(r.backup) or_return
	if moved_length != length || moved_hash != hash {
		return false
	}
	discard(r.backup, record)
	return true
}


// Whether a file is on another computer, by its path alone (looking at it can
// wait on the network)
@(private)
is_remote :: proc(path: string) -> bool {
	if strings.has_prefix(path, `\\`) || strings.has_prefix(path, "//") {
		return true
	}
	if len(path) < 2 || path[1] != ':' {
		return false
	}
	root := fmt.tprintf(`%c:\`, path[0])
	return GetDriveTypeW(win.utf8_to_wstring(root)) == DRIVE_REMOTE
}


@(private = "file")
replace_file :: proc(target_w, tmp_w, backup_w: win.wstring) -> bool {
	if test_replace_file != nil {
		return test_replace_file(target_w, tmp_w, backup_w)
	}

	flags := win.DWORD(REPLACEFILE_IGNORE_MERGE_ERRORS | REPLACEFILE_IGNORE_ACL_ERRORS)
	return bool(ReplaceFileW(target_w, tmp_w, backup_w, flags, nil, nil))
}


// Deletes a file. True once it is gone, or on its way: the system finishes the
// delete when the last program that has it open closes it
@(private)
delete_file :: proc(path: string) -> (gone: bool) {
	if win.DeleteFileW(longpath.wide(path)) do return true
	return win.GetLastError() == win.ERROR_FILE_NOT_FOUND
}


@(private = "file")
look :: proc(path_w: win.wstring) -> Place {
	if win.GetFileAttributesW(path_w) != win.INVALID_FILE_ATTRIBUTES {
		return .There
	}

	switch win.GetLastError() {
	case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
		return .Gone
	}
	return .Unknown
}


// Whether the file is marked read-only
@(private)
read_only :: proc(path: string) -> bool {
	attrs := win.GetFileAttributesW(longpath.wide(path))
	if attrs == win.INVALID_FILE_ATTRIBUTES do return false
	return attrs & win.FILE_ATTRIBUTE_READONLY != 0
}


// How many names the file has (hard links); 1 if it can't be told
@(private)
link_count :: proc(path: string) -> int {
	handle := win.CreateFileW(
		longpath.wide(path),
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
