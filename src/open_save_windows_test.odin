#+build windows
package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import "core:time"

import "buffer"
import "longpath"
import "savefile"

// Opening and saving real files the system can't simply look at, through the
// loader, the writer and the keys: one past MAX_PATH opens with its text and
// saves; one that can't be looked at (access denied) doesn't open as a new
// file, so Ctrl+S never writes over it

foreign import advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system", private = "file")
foreign advapi32 {
	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(
		sddl: win.LPCWSTR,
		revision: win.DWORD,
		descriptor: ^rawptr,
		size: ^win.ULONG,
	) -> win.BOOL ---
	SetFileSecurityW :: proc(name: win.LPCWSTR, info: win.DWORD, descriptor: rawptr) -> win.BOOL ---
}


// A fresh folder for a test (temp)
@(private)
scratch_dir :: proc(t: ^testing.T, name: string) -> string {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, err := os.make_directory_temp(base, name, context.temp_allocator)
	testing.expect_value(t, err, nil)
	return dir
}


@(private)
read_text :: proc(path: string) -> string {
	data, _ := os.read_entire_file(longpath.utf8(path), context.temp_allocator)
	return string(data)
}


// Sets a file's or folder's access list from SDDL, not inherited
@(private)
set_access :: proc(path, sddl: string) -> bool {
	descriptor: rawptr
	sddl_w := win.utf8_to_wstring(sddl)
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_w, 1, &descriptor, nil) {
		return false
	}
	defer win.LocalFree(descriptor)

	info := win.DWORD(win.DACL_SECURITY_INFORMATION | win.PROTECTED_DACL_SECURITY_INFORMATION)
	return bool(SetFileSecurityW(longpath.wide(path), info, descriptor))
}


// A file whose full path is over 300 characters opens with its text, and
// typing and Ctrl+S save it in place of the old text, nothing left beside it
@(test)
test_long_path_opens_and_saves :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer dialog_close()

	root := scratch_dir(t, "typo-long-path")
	defer os.remove_all(root)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, root)
	for strings.builder_len(b) < 300 {
		strings.write_string(&b, `\node_modules\some-package`)
	}
	dir := strings.to_string(b)
	path := strings.concatenate({dir, `\file.txt`}, context.temp_allocator)
	testing.expect_value(t, os.make_directory_all(longpath.utf8(dir)), nil)
	testing.expect_value(t, os.write_entire_file(longpath.utf8(path), "the real text\n"), nil)

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect_value(t, e.status, File_Status.Text)
	testing.expect(t, !e.new_file, "it opened as a new file")
	testing.expect_value(t, buffer.text(&e.buf), "the real text\n")

	// Typed at the start and saved
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("x")
	key_press(t, "Ctrl+S")
	wait_for_saves()

	testing.expect(t, !g.dialog.open, "saving asked")
	testing.expect(t, !editor_is_modified(e), "it isn't saved")
	testing.expect_value(t, read_text(path), "xthe real text\n")

	entries, err := os.read_all_directory_by_path(longpath.utf8(dir), context.temp_allocator)
	testing.expect_value(t, err, nil)
	for entry in entries {
		testing.expectf(t, !savefile.is_temporary(entry.name), "left behind: %s", entry.name)
	}
}


// Access to the file's attributes and its folder's list both denied: the
// system won't describe the file, as with a network error
@(private)
deny_looking :: proc(t: ^testing.T, dir, path: string) {
	testing.expect(t, set_access(path, "D:P(D;;0x80;;;WD)(A;;FA;;;WD)"), "no access list set")
	testing.expect(t, set_access(dir, "D:P(D;;0x1;;;WD)(A;;FA;;;WD)"), "no access list set")

	_, stamp_err := file_stamp(path)
	testing.expect_value(t, stamp_err, Read_Error.Failed)
}


@(private)
allow_looking :: proc(dir, path: string) -> bool {
	ALLOW_ALL :: "D:P(A;OICI;FA;;;WD)"
	return set_access(dir, ALLOW_ALL) && set_access(path, ALLOW_ALL)
}


// A file the system won't describe (here access is denied; a network error is
// the same) is an error, not a new file: once it can be reached, typing and
// Ctrl+S in its pane don't write over it
@(test)
test_unreadable_file_isnt_new :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer dialog_close()

	dir := scratch_dir(t, "typo-denied")
	defer os.remove_all(dir)
	path := strings.concatenate({dir, `\file.txt`}, context.temp_allocator)
	_ = os.write_entire_file(path, "the real text\n")

	deny_looking(t, dir, path)
	denied := true
	defer if denied do allow_looking(dir, path)

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect_value(t, e.status, File_Status.Error)

	// Reachable again: keys in its pane change nothing
	testing.expect(t, allow_looking(dir, path), "access not given back")
	denied = false
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("x")
	key_press(t, "Ctrl+S")
	wait_for_saves()

	testing.expect_value(t, read_text(path), "the real text\n")
}


// An open file the watcher can't look at for a while isn't reported gone
// (which would count it unsaved, "(deleted)")
@(test)
test_unreadable_file_isnt_missing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	dir := scratch_dir(t, "typo-watch-denied")
	defer os.remove_all(dir)
	path := strings.concatenate({dir, `\file.txt`}, context.temp_allocator)
	_ = os.write_entire_file(path, "text\n")
	stamp, _ := file_stamp(path)

	// Polled, as a file outside the workspace is
	watch_init()
	defer watch_destroy()
	deny_looking(t, dir, path)
	defer allow_looking(dir, path)
	hash := file_hash(transmute([]u8)string("text\n"))
	generation := watch_file_open(path, hash, stamp, true)
	defer unwatch_file(path)

	// Past a poll and the wait before a missing file is reported
	missing := false
	deadline := time.tick_add(time.tick_now(), WATCH_POLL + 2 * WATCH_MISSING)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		time.sleep(10 * time.Millisecond)
		for r in watch_take() {
			gone, is_missing := r.(File_Missing)
			if is_missing && gone.generation == generation {
				missing = true
			}
			watch_result_destroy(r)
		}
	}
	testing.expect(t, !missing, "it was reported missing")
}


// A file opened as new that is there by the time Ctrl+S is pressed, but can't
// be looked at then: saving asks first, as it may be another program's
@(test)
test_unseen_file_asks_before_saving :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer dialog_close()

	dir := scratch_dir(t, "typo-new-unseen")
	defer os.remove_all(dir)
	path := strings.concatenate({dir, `\file.txt`}, context.temp_allocator)

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect(t, e.status == .Text && e.new_file, "it didn't open as a new file")

	// Another program's, which the system won't describe
	_ = os.write_entire_file(path, "theirs\n")
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("mine")
	deny_looking(t, dir, path)
	key_press(t, "Ctrl+S")
	wait_for_saves()
	allow_looking(dir, path)

	_, asking := g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking, "Ctrl+S didn't ask")
	testing.expect_value(t, read_text(path), "theirs\n")
}


foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	GetLogicalDrives :: proc() -> win.DWORD ---
}


// A path on a drive that isn't there (unplugged, unmounted, a synced drive
// whose program restarts) can't be told from a missing folder by its error,
// so it isn't a new file: saving would write over the real one once the drive
// is back
@(test)
test_missing_drive_isnt_new :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()

	// A letter no drive has
	drives := GetLogicalDrives()
	letter := -1
	for l := 25; l >= 3; l -= 1 {
		if drives & (1 << uint(l)) == 0 {
			letter = l
			break
		}
	}
	if letter < 0 do return

	path := fmt.tprintf(`%c:\typo-no-drive\file.txt`, rune('A' + letter))
	_, stamp_err := file_stamp(path)
	testing.expect_value(t, stamp_err, Read_Error.Failed)

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect_value(t, e.status, File_Status.Error)
}
