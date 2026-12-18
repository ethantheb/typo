#+build windows
package editor

import "core:strings"
import win32 "core:sys/windows"

import "longpath"

// Deleting a file or folder for good: a folder's files and folders first, a
// link to a folder (a junction, a symbolic link) removed as a link, never
// followed, and read-only files too. Paths go through longpath. core:os's
// remove_all can't be used: it hands SHFileOperationW a list that doesn't end
// in two NULs, which the shell reads on past, and the shell can't take paths
// past MAX_PATH


// Deletes `path` and, for a folder, everything in it, going on past what it
// can't delete. False if anything is left
remove_tree :: proc(path: string) -> bool {
	trimmed := strings.trim_right(path, `/\`)
	data: win32.WIN32_FIND_DATAW
	h := win32.FindFirstFileW(longpath.wide(trimmed), &data)
	if h == win32.INVALID_HANDLE_VALUE {
		code := win32.GetLastError()
		return code == win32.ERROR_FILE_NOT_FOUND || code == win32.ERROR_PATH_NOT_FOUND
	}
	win32.FindClose(h)

	return remove_entry(trimmed, data.dwFileAttributes, data.dwReserved0)
}


@(private = "file")
Entry :: struct {
	path:  string, // owned
	attrs: win32.DWORD,
	tag:   win32.DWORD, // the reparse point's, if any
}


// Deletes a file, a link, or a folder with what it holds
@(private = "file")
remove_entry :: proc(path: string, attrs, tag: win32.DWORD) -> bool {
	folder := attrs & win32.FILE_ATTRIBUTE_DIRECTORY != 0

	// A link names another place (a name surrogate); other reparse points
	// (cloud files) are the files and folders themselves
	reparse := attrs & win32.FILE_ATTRIBUTE_REPARSE_POINT != 0
	link := reparse && tag & NAME_SURROGATE != 0

	ok := true
	if folder && !link {
		ok = remove_children(path)
	}

	wide := longpath.wide(path)
	if attrs & win32.FILE_ATTRIBUTE_READONLY != 0 {
		win32.SetFileAttributesW(wide, attrs & ~win32.DWORD(win32.FILE_ATTRIBUTE_READONLY))
	}
	removed := folder ? win32.RemoveDirectoryW(wide) : win32.DeleteFileW(wide)
	return ok && bool(removed)
}


// The bit of a reparse tag that makes it a link (IsReparseTagNameSurrogate)
@(private = "file")
NAME_SURROGATE :: 0x20000000


// Deletes what a folder holds, listed first, as the folder changes while they go
@(private = "file")
remove_children :: proc(dir: string) -> bool {
	entries := make([dynamic]Entry)
	defer {
		for e in entries do delete(e.path)
		delete(entries)
	}

	pattern := strings.concatenate({dir, `\*`}, context.temp_allocator)
	data: win32.WIN32_FIND_DATAW
	h := win32.FindFirstFileW(longpath.wide(pattern), &data)
	if h == win32.INVALID_HANDLE_VALUE do return false

	for {
		name, _ := win32.wstring_to_utf8(cstring16(&data.cFileName[0]), -1, context.temp_allocator)
		if name != "." && name != ".." && name != "" {
			entry := Entry {
				path  = strings.concatenate({dir, `\`, name}),
				attrs = data.dwFileAttributes,
				tag   = data.dwReserved0,
			}
			append(&entries, entry)
		}
		if !win32.FindNextFileW(h, &data) do break
	}
	win32.FindClose(h)

	ok := true
	for e in entries {
		if !remove_entry(e.path, e.attrs, e.tag) do ok = false
	}
	return ok
}
