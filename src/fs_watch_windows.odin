#+build windows
package editor

import "core:strings"
import win32 "core:sys/windows"
import "core:thread"
import "core:time"

import "longpath"

// The watcher's notifications on Windows: ReadDirectoryChangesW on the root,
// recursive, overlapped, so the thread waits on it, on a wake event (stop, a
// new root, a job) and on a timeout at once. Also reading files with full
// sharing, so typo never stops another program writing, renaming or deleting


// The most a network share passes at once; events that don't fit are lost and
// reported as an overflow, after which everything is looked at again
@(private = "file")
NOTIFY_BUFFER_SIZE :: 64 * 1024

@(private = "file")
NOTIFY_FILTER ::
	win32.FILE_NOTIFY_CHANGE_FILE_NAME |
	win32.FILE_NOTIFY_CHANGE_DIR_NAME |
	win32.FILE_NOTIFY_CHANGE_SIZE |
	win32.FILE_NOTIFY_CHANGE_LAST_WRITE

@(private = "file")
SHARE_ALL :: win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE

@(private = "file")
ERROR_NOTIFY_ENUM_DIR :: 1022

@(private = "file")
EMPTY_MAX :: 32 // reads in a row that only said events were lost, before giving up

@(private = "file")
JOIN_STEP_MS :: 20 // between tries at ending what the thread is blocked in

Watch_Platform :: struct {
	wake:    win32.HANDLE, // set from any thread to end a wait
	dir:     win32.HANDLE, // the root, or nil
	done:    win32.HANDLE, // set when a read of changes completes
	ov:      win32.OVERLAPPED,
	buffer:  []u32, // DWORD aligned, as the call requires
	reading: bool,  // a read is under way
	empty:   int,   // reads in a row that said nothing but that events were lost
	has_id:  bool,  // the file system tells the same folder's identity twice alike
}

// Which folder a handle or a path leads to
@(private = "file")
Folder_Id :: struct {
	volume: win32.DWORD,
	high:   win32.DWORD,
	low:    win32.DWORD,
}


platform_init :: proc(p: ^Watch_Platform) {
	p.wake = win32.CreateEventW(nil, false, false, nil)
	p.done = win32.CreateEventW(nil, true, false, nil)
	p.buffer = make([]u32, NOTIFY_BUFFER_SIZE / 4)
}


platform_destroy :: proc(p: ^Watch_Platform) {
	platform_close(p)
	win32.CloseHandle(p.wake)
	win32.CloseHandle(p.done)
	delete(p.buffer)
	p^ = {}
}


// Waits for the watcher thread, told to stop, to end. A call it is blocked in
// (a drive that went away can hold one for tens of seconds) is cancelled
platform_join :: proc(t: ^thread.Thread) {
	for win32.WaitForSingleObject(t.win32_thread, JOIN_STEP_MS) == win32.WAIT_TIMEOUT {
		platform_interrupt(t)
	}
}


// Cancels the file call the thread is blocked in, if any: it fails there
// (Busy, as what it asked isn't known). Doesn't wait
platform_interrupt :: proc(t: ^thread.Thread) {
	CancelSynchronousIo(t.win32_thread)
}


// Starts watching a folder and everything in it. False if it can't
platform_open :: proc(p: ^Watch_Platform, root: string) -> bool {
	flags := win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OVERLAPPED
	h := win32.CreateFileW(
		longpath.wide(root),
		win32.FILE_LIST_DIRECTORY,
		SHARE_ALL,
		nil,
		win32.OPEN_EXISTING,
		flags,
		nil,
	)
	if h == win32.INVALID_HANDLE_VALUE do return false

	p.dir = h
	p.empty = 0
	if !start_read(p) {
		platform_close(p)
		return false
	}

	// Whether the folder can be told from another put in its place
	there, there_ok := folder_at(root)
	watched, watched_ok := folder_of(p.dir)
	p.has_id = there_ok && watched_ok && there == watched
	return true
}


platform_close :: proc(p: ^Watch_Platform) {
	if p.dir == nil do return

	// The read must finish before its buffer and handle go
	if p.reading {
		win32.CancelIoEx(p.dir, &p.ov)
		bytes: win32.DWORD
		win32.GetOverlappedResult(p.dir, &p.ov, &bytes, true)
		p.reading = false
	}
	win32.CloseHandle(p.dir)
	p.dir = nil
}


// Whether notifications are coming: a read is under way
platform_active :: proc(p: ^Watch_Platform) -> bool {
	return p.reading
}


// Whether the folder watched is still the one at `root`. The watch follows a
// folder that is renamed, and may stay silent once its drive went away, so
// this asks: one lookup of the path and one of the handle
platform_still_there :: proc(p: ^Watch_Platform, root: string) -> bool {
	watched := folder_of(p.dir) or_return
	there := folder_at(root) or_return
	return !p.has_id || there == watched
}


@(private = "file")
folder_at :: proc(path: string) -> (id: Folder_Id, ok: bool) {
	h := win32.CreateFileW(
		longpath.wide(path),
		0,
		SHARE_ALL,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if h == win32.INVALID_HANDLE_VALUE do return {}, false
	defer win32.CloseHandle(h)

	return folder_of(h)
}


@(private = "file")
folder_of :: proc(h: win32.HANDLE) -> (id: Folder_Id, ok: bool) {
	info: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(h, &info) do return {}, false
	return {info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow}, true
}


// Whether a path is a folder, without opening it. False if it can't be told
platform_is_folder :: proc(path: string) -> bool {
	attrs := win32.GetFileAttributesW(longpath.wide(path))
	if attrs == win32.INVALID_FILE_ATTRIBUTES do return false
	return attrs & win32.FILE_ATTRIBUTE_DIRECTORY != 0
}


// Ends a wait early. Safe from any thread
platform_wake :: proc(p: ^Watch_Platform) {
	win32.SetEvent(p.wake)
}


// Waits up to `timeout` for notifications, appending them to `events` (paths
// in the temp allocator; those inside ignored folders too, whatever is shown
// from there). Returns true if some were lost. A watch that failed isn't
// active after this
platform_wait :: proc(
	p: ^Watch_Platform,
	root: string,
	timeout: time.Duration,
	inside: ^Watch_Inside,
	events: ^[dynamic]Watch_Event,
) -> (
	overflow: bool,
) {
	handles := [2]win32.HANDLE{p.wake, p.done}
	count: win32.DWORD = p.reading ? 2 : 1
	ms := win32.DWORD(clamp(time.duration_milliseconds(timeout) + 1, 0, 3_600_000))

	woke := win32.WaitForMultipleObjects(count, &handles[0], false, ms)
	if woke != win32.WAIT_OBJECT_0 + 1 do return false

	// A read finished
	p.reading = false
	bytes: win32.DWORD
	if !win32.GetOverlappedResult(p.dir, &p.ov, &bytes, false) {
		// The folder or its drive went away: read again, it could fail the same
		// way at once, forever
		if win32.GetLastError() != ERROR_NOTIFY_ENUM_DIR do return false
		overflow = true // too many changes to list
	} else if bytes == 0 {
		// The buffer overflowed. Over and over, it is a drive that answers with
		// nothing: the watch ends, to be opened again later
		p.empty += 1
		if p.empty > EMPTY_MAX do return true
		overflow = true
	} else {
		p.empty = 0
		data := ([^]u8)(raw_data(p.buffer))[:bytes]
		parse_notifications(data, root, events)
	}

	start_read(p)
	return overflow
}


@(private = "file")
start_read :: proc(p: ^Watch_Platform) -> bool {
	p.ov = {}
	p.ov.hEvent = p.done
	win32.ResetEvent(p.done)

	p.reading = bool(
		win32.ReadDirectoryChangesW(
			p.dir,
			raw_data(p.buffer),
			win32.DWORD(len(p.buffer) * 4),
			true,
			NOTIFY_FILTER,
			nil,
			&p.ov,
			nil,
		),
	)
	return p.reading
}


// FILE_NOTIFY_INFORMATION records: relative paths in UTF-16 with an action each
@(private = "file")
parse_notifications :: proc(data: []u8, root: string, events: ^[dynamic]Watch_Event) {
	sep := is_separator(root[len(root) - 1]) ? "" : `\`

	offset := 0
	for offset + size_of(win32.FILE_NOTIFY_INFORMATION) <= len(data) {
		info := (^win32.FILE_NOTIFY_INFORMATION)(&data[offset])
		name := ([^]u16)(&info.FileName[0])[:info.FileNameLength / 2]
		rel, _ := win32.utf16_to_utf8(name, context.temp_allocator)

		action: Watch_Action
		switch info.Action {
		case win32.FILE_ACTION_ADDED:            action = .Added
		case win32.FILE_ACTION_REMOVED:          action = .Removed
		case win32.FILE_ACTION_RENAMED_OLD_NAME: action = .Renamed_From
		case win32.FILE_ACTION_RENAMED_NEW_NAME: action = .Renamed_To
		case:                                    action = .Modified
		}
		path := strings.concatenate({root, sep, rel}, context.temp_allocator)
		append(events, Watch_Event{path, action})

		if info.NextEntryOffset == 0 do break
		offset += int(info.NextEntryOffset)
	}
}


// --- Reading files -----------------------------------------------------------------

// A file's size and last write time, without opening it. Missing only when
// the file, or a folder on its way, isn't there; any other failure (a network
// error, access denied, a drive that isn't there) says nothing about whether
// it is
file_stamp :: proc(path: string) -> (stamp: File_Stamp, err: Read_Error) {
	info: win32.WIN32_FILE_ATTRIBUTE_DATA
	wpath := longpath.wide(path)
	if wpath == nil do return {}, .Failed
	if !win32.GetFileAttributesExW(wpath, win32.GetFileExInfoStandard, &info) {
		return {}, open_error(win32.GetLastError(), wpath)
	}

	size := i64(info.nFileSizeHigh) << 32 | i64(info.nFileSizeLow)
	write := info.ftLastWriteTime
	mtime := i64(write.dwHighDateTime) << 32 | i64(write.dwLowDateTime)
	return {size, mtime}, .None
}


// Reads a file, whole or its first `most` bytes, letting other programs read,
// write, rename and delete it meanwhile. Busy when another program holds it locked
read_file_shared :: proc(
	path: string,
	allocator := context.allocator,
	most := max(int),
) -> (
	[]u8,
	Read_Error,
) {
	wpath := longpath.wide(path)
	h := win32.CreateFileW(
		wpath,
		win32.GENERIC_READ,
		SHARE_ALL,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_SEQUENTIAL_SCAN,
		nil,
	)
	if h == win32.INVALID_HANDLE_VALUE {
		return nil, open_error(win32.GetLastError(), wpath)
	}
	defer win32.CloseHandle(h)

	size: win32.LARGE_INTEGER
	if !win32.GetFileSizeEx(h, &size) do return nil, .Failed

	// It may shrink while read; what is there is read
	data, alloc_err := make([]u8, min(int(size), most), allocator)
	if alloc_err != nil do return nil, .Failed

	n := 0
	for n < len(data) {
		chunk := win32.DWORD(min(len(data) - n, 1 << 30))
		got: win32.DWORD
		if !win32.ReadFile(h, &data[n], chunk, &got, nil) {
			delete(data, allocator)
			return nil, open_error(win32.GetLastError(), wpath)
		}
		if got == 0 do break
		n += int(got)
	}
	return data[:n], .None
}


// What a failure to open or look at a file says. A folder on the way not
// found means it isn't there only if its drive is (an unplugged or unmounted
// one, or a synced drive while its program restarts, gives the same error)
@(private = "file")
open_error :: proc(err: win32.DWORD, wpath: win32.wstring) -> Read_Error {
	switch err {
	case win32.ERROR_FILE_NOT_FOUND:
		return .Missing
	case win32.ERROR_PATH_NOT_FOUND:
		return volume_there(wpath) ? .Missing : .Failed
	case win32.ERROR_SHARING_VIOLATION, win32.ERROR_LOCK_VIOLATION:
		return .Busy
	case win32.ERROR_OPERATION_ABORTED: // platform_interrupt
		return .Busy
	}
	return .Failed
}


foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	CancelSynchronousIo :: proc(thread: win32.HANDLE) -> win32.BOOL ---
	GetVolumePathNameW :: proc(
		name: win32.LPCWSTR,
		root: win32.LPWSTR,
		size: win32.DWORD,
	) -> win32.BOOL ---
}


// Whether the root of the volume a path is on is there
@(private = "file")
volume_there :: proc(wpath: win32.wstring) -> bool {
	// The root is a start of the path, with a separator at most added
	n := len(wpath) + 2
	root := make([]u16, n, context.temp_allocator)
	if !GetVolumePathNameW(wpath, raw_data(root), win32.DWORD(n)) do return false

	root_w := win32.wstring(raw_data(root))
	return win32.GetFileAttributesW(root_w) != win32.INVALID_FILE_ATTRIBUTES
}
