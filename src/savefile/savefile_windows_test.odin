#+build windows
package savefile

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:time"

import "../longpath"

// Saving on Windows: a file past MAX_PATH saves as any other, an original
// still there that can't be replaced is written in place, a replace that
// fails half way is finished or says where the texts are, a new file never
// replaces one made meanwhile, one that can't be looked at is left alone, and
// a file of save's own another program holds is deleted later


// A fresh folder for a test (temp)
@(private = "file")
test_dir :: proc(t: ^testing.T, name: string) -> string {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, err := os.make_directory_temp(base, name, context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	return dir
}


@(private = "file")
read :: proc(path: string) -> string {
	data, _ := os.read_entire_file(longpath.utf8(path), context.temp_allocator)
	return string(data)
}


// Nothing but the files a test made is left in a folder
@(private = "file")
expect_no_temporaries :: proc(t: ^testing.T, dir: string) {
	infos, err := os.read_all_directory_by_path(longpath.utf8(dir), context.temp_allocator)
	testing.expect_value(t, err, nil)
	for info in infos {
		testing.expectf(t, !is_temporary(info.name), "left behind: %s", info.name)
	}
}


@(private = "file")
bytes :: proc(text: string) -> [][]u8 {
	parts := make([][]u8, 1, context.temp_allocator)
	parts[0] = transmute([]u8)text
	return parts
}


// A new file and an existing one past MAX_PATH get their text, the existing
// one replaced as any other
@(test)
test_save_past_max_path :: proc(t: ^testing.T) {
	root := test_dir(t, "typo-save-long")
	defer os.remove_all(root)

	// Folders to over 300 characters
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, root)
	for strings.builder_len(b) < 300 {
		strings.write_string(&b, `\a-folder-of-some-length`)
	}
	dir := strings.to_string(b)
	testing.expect_value(t, os.make_directory_all(longpath.utf8(dir)), nil)
	path := strings.concatenate({dir, `\file.txt`}, context.temp_allocator)

	testing.expect_value(t, save(path, bytes("new")), "")
	testing.expect_value(t, read(path), "new")
	testing.expect_value(t, save(path, bytes("replaced")), "")
	testing.expect_value(t, read(path), "replaced")
	expect_no_temporaries(t, dir)
}


// A file another program holds open without letting it be deleted can't be
// replaced: it is written where it is
@(test)
test_save_held_file_in_place :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-held")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\held.txt`, dir)
	_ = os.write_entire_file(path, "before, longer than after")

	// Opened without sharing its deletion, as an editor or a viewer may
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	wide := longpath.wide(path)
	h := win.CreateFileW(wide, win.GENERIC_READ, share, nil, win.OPEN_EXISTING, 0, nil)
	testing.expect(t, h != win.INVALID_HANDLE_VALUE, "it can't be held open")
	defer win.CloseHandle(h)

	testing.expect_value(t, save(path, bytes("after")), "")
	testing.expect_value(t, read(path), "after")
	expect_no_temporaries(t, dir)
}


// --- Replacing that fails ----------------------------------------------------------

// What the stand-in for ReplaceFileW does
@(private = "file", thread_local)
forced: win.DWORD

@(private = "file", thread_local)
held_tmp: win.HANDLE // the temporary file, held open so it can't be moved

@(private = "file", thread_local)
backup_seen: string // the backup name replace asked for (temp)


// Fails with `forced`, leaving both files as they were
@(private = "file")
fail_replace :: proc(target, tmp, backup: win.wstring) -> bool {
	win.SetLastError(forced)
	return false
}


// Fails half way, as ReplaceFileW's error 1177: the original moved to the
// backup name, the new text still in the temporary file
@(private = "file")
fail_half_way :: proc(target, tmp, backup: win.wstring) -> bool {
	backup_seen, _ = win.wstring_to_utf8(backup, -1, context.temp_allocator)
	win.MoveFileExW(target, backup, 0)
	win.SetLastError(1177)
	return false
}


// Fails half way, and the temporary file can't be moved either
@(private = "file")
fail_half_way_held :: proc(target, tmp, backup: win.wstring) -> bool {
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	held_tmp = win.CreateFileW(tmp, win.GENERIC_READ, share, nil, win.OPEN_EXISTING, 0, nil)
	return fail_half_way(target, tmp, backup)
}


// A replace that fails while the original is still there, whatever the error
// (a network error, a file system that can't replace, another program holding
// it), writes it in place, and nothing else is left
@(test)
test_failed_replace_writes_in_place :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-fails")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\file.txt`, dir)
	test_replace_file = fail_replace
	defer test_replace_file = nil

	codes := []win.DWORD {
		win.ERROR_PATH_NOT_FOUND,
		53, // ERROR_BAD_NETPATH
		64, // ERROR_NETNAME_DELETED
		win.ERROR_INVALID_PARAMETER,
		win.ERROR_SHARING_VIOLATION,
		win.ERROR_ACCESS_DENIED,
		1175, // ERROR_UNABLE_TO_REMOVE_REPLACED
		1176, // ERROR_UNABLE_TO_MOVE_REPLACEMENT
	}
	for code in codes {
		_ = os.write_entire_file(path, "the original, longer than the text")
		forced = code

		problem := save(path, bytes("the new text"))
		testing.expectf(t, problem == "", "error %d: %s", code, problem)
		testing.expectf(t, read(path) == "the new text", "error %d: wrote %q", code, read(path))
		expect_no_temporaries(t, dir)
	}
}


// A replace that moved the original aside and failed (1177): the new text is
// put at the name, and the original's copy goes
@(test)
test_half_done_replace_finishes :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-half")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\file.txt`, dir)
	_ = os.write_entire_file(path, "the original")
	test_replace_file = fail_half_way
	defer test_replace_file = nil

	testing.expect_value(t, save(path, bytes("the new text")), "")
	testing.expect_value(t, read(path), "the new text")
	expect_no_temporaries(t, dir)
}


// One that can't be finished says where the original and the new text are,
// and both are there
@(test)
test_half_done_replace_says_where :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-stuck")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\file.txt`, dir)
	_ = os.write_entire_file(path, "the original")
	test_replace_file = fail_half_way_held
	defer test_replace_file = nil

	problem := save(path, bytes("the new text"))
	win.CloseHandle(held_tmp)

	testing.expect(t, backup_seen != "", "no backup name")
	testing.expectf(t, strings.contains(problem, backup_seen), "no original in %q", problem)
	testing.expect_value(t, read(backup_seen), "the original")

	// The new text is in the file the problem names last
	marker := "; the new text is in "
	at := strings.last_index(problem, marker)
	testing.expectf(t, at >= 0, "no new text in %q", problem)
	if at >= 0 {
		testing.expect_value(t, read(problem[at + len(marker):]), "the new text")
	}
}


// A new file never replaces one another program made meanwhile
@(test)
test_new_file_leaves_one_made_meanwhile :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-race")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\new.txt`, dir)
	test_before_replace = proc(target: string) {
		_ = os.write_entire_file(target, "another program's")
	}
	defer test_before_replace = nil

	testing.expect(t, save(path, bytes("typo's")) != "", "no problem")
	testing.expect_value(t, read(path), "another program's")
	expect_no_temporaries(t, dir)
}


// A read-only file is left as it is, and the problem says why
@(test)
test_read_only_says_so :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-ro")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\ro.txt`, dir)
	_ = os.write_entire_file(path, "the original")

	wide := longpath.wide(path)
	win.SetFileAttributesW(wide, win.FILE_ATTRIBUTE_READONLY)
	defer win.SetFileAttributesW(longpath.wide(path), win.FILE_ATTRIBUTE_NORMAL)

	testing.expect_value(t, save(path, bytes("the new text")), "it is read-only")
	testing.expect_value(t, read(path), "the original")
	expect_no_temporaries(t, dir)
}


// --- Files of save's own that can't be deleted at once -----------------------------

@(private = "file", thread_local)
held_backup: win.HANDLE // the original moved aside, held open by "another program"


// Replaces as the system does, then another program (a sync client, an
// antivirus) opens the original moved aside without letting it be deleted
@(private = "file")
replace_and_hold :: proc(target, tmp, backup: win.wstring) -> bool {
	backup_seen, _ = win.wstring_to_utf8(backup, -1, context.temp_allocator)
	if !ReplaceFileW(target, tmp, backup, 0, nil, nil) do return false

	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	held_backup = win.CreateFileW(backup, win.GENERIC_READ, share, nil, win.OPEN_EXISTING, 0, nil)
	return true
}


// The original moved aside is deleted once the program holding it lets go: on
// a later try, or as the process ends. One held to the end stays, and nothing
// else save didn't make is touched. (One test, as the leftovers are the
// process's)
@(test)
test_held_backup_goes_later :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-left")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\file.txt`, dir)
	_ = os.write_entire_file(path, "the original")
	test_replace_file = replace_and_hold
	defer test_replace_file = nil

	// Files that only look like save's or the system's own
	lookalikes := []string {
		fmt.tprintf(`%s.1-2-3.typo.tmp`, path),
		fmt.tprintf(`%s~RF1ab49b.TMP`, path),
	}
	for other in lookalikes do _ = os.write_entire_file(other, "the user's")

	// Saved all the same, the original left while it is held
	testing.expect_value(t, save(path, bytes("the new text")), "")
	testing.expect_value(t, read(path), "the new text")
	testing.expect_value(t, len(leftovers_delete(all = true)), 0)
	testing.expect_value(t, read(backup_seen), "the original")

	// Let go of: not before its turn comes, then deleted and named
	win.CloseHandle(held_backup)
	testing.expect_value(t, len(leftovers_delete()), 0)
	deleted := leftovers_delete(all = true)
	testing.expect_value(t, len(deleted), 1)
	if len(deleted) == 1 do testing.expect_value(t, deleted[0], backup_seen)
	testing.expect(t, !os.exists(backup_seen), "the original is still there")

	// Held to the end: it stays, after the wait and no longer
	testing.expect_value(t, save(path, bytes("again")), "")
	testing.expect_value(t, leftovers_finish(120 * time.Millisecond), 1)
	testing.expect(t, os.exists(backup_seen), "the held one is gone")
	win.CloseHandle(held_backup)
	testing.expect_value(t, len(leftovers_delete(all = true)), 0)

	for other in lookalikes do testing.expect_value(t, read(other), "the user's")
}


// --- An original that can't be looked at -------------------------------------------

foreign import advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system", private = "file")
foreign advapi32 {
	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(
		sddl: win.LPCWSTR,
		revision: win.DWORD,
		descriptor: ^rawptr,
		size: ^win.ULONG,
	) -> win.BOOL ---
	SetFileSecurityW :: proc(
		name: win.LPCWSTR,
		info: win.DWORD,
		descriptor: rawptr,
	) -> win.BOOL ---
}


// Gives a file or folder an access list (SDDL)
@(private)
set_access :: proc(path, sddl: string) -> bool {
	descriptor: rawptr
	sddl_w := win.utf8_to_wstring(sddl, context.temp_allocator)
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_w, 1, &descriptor, nil) {
		return false
	}
	defer win.LocalFree(descriptor)

	info := win.DWORD(win.DACL_SECURITY_INFORMATION | win.PROTECTED_DACL_SECURITY_INFORMATION)
	return bool(SetFileSecurityW(longpath.wide(path), info, descriptor))
}


// An original whose attributes can't be read (as with a network error) isn't
// taken for gone: nothing is moved over it, and it keeps its text
@(test)
test_unseen_original_left_alone :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-unseen")
	defer os.remove_all(dir)
	path := fmt.tprintf(`%s\file.txt`, dir)
	_ = os.write_entire_file(path, "the original")
	test_replace_file = fail_replace
	forced = 53 // ERROR_BAD_NETPATH
	defer test_replace_file = nil

	// Its attributes and the folder's list denied, everything else allowed
	testing.expect(t, set_access(path, "D:P(D;;0x80;;;WD)(A;;FA;;;WD)"))
	testing.expect(t, set_access(dir, "D:P(D;;0x1;;;WD)(A;OICI;FA;;;WD)"))
	problem := save(path, bytes("the new text"))
	set_access(dir, "D:P(A;OICI;FA;;;WD)")
	set_access(path, "D:P(A;;FA;;;WD)")

	testing.expect(t, problem != "", "no problem")
	testing.expect_value(t, read(path), "the original")
	expect_no_temporaries(t, dir)
}
