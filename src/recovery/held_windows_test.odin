#+build windows
package recovery

import "core:os"
import "core:testing"
import win "core:sys/windows"

import "../longpath"


@(private = "file")
held_begin :: proc(f: ^Folder) -> (dir: string) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ = os.make_directory_temp(base, "typo-held", context.temp_allocator)
	folder_init(f, dir)
	return
}


@(private = "file")
held_end :: proc(f: ^Folder, dir: string) {
	folder_destroy(f)
	_ = os.remove_all(dir)
	free_all(context.temp_allocator)
}


@(private = "file")
FACTS :: Facts {
	path = "C:/project/a.txt",
}


// After a restart the system gives a crashed typo's process id to a service,
// which a plain user may not open: its copies are of a typo that is gone still.
// 4 is always the System process
@(test)
test_process_id_of_a_service :: proc(t: ^testing.T) {
	f: Folder
	dir := held_begin(&f)
	defer held_end(&f, dir)

	name := Name{owner = {4, 0x1db_0000_0000_0000}, document = 1, generation = 1}
	text := "typed and never saved"
	testing.expect_value(t, write(path_of(dir, name), FACTS, {transmute([]u8)text}), "")
	testing.expect_value(t, len(orphans(&f)), 1)
}


// Undone to the saved text while a scanner reads the copy, then typed again: the
// new text is copied at once
@(test)
test_copy_after_a_held_one :: proc(t: ^testing.T) {
	f: Folder
	dir := held_begin(&f)
	defer held_end(&f, dir)

	document := new_document(&f)
	one, two := "one", "two"
	testing.expect_value(t, put(&f, document, FACTS, {transmute([]u8)one}), "")
	path := taken_path(&f, document)
	READ_ONLY_SHARE :: win.FILE_SHARE_READ
	held := win.CreateFileW(
		longpath.wide(path), win.GENERIC_READ, READ_ONLY_SHARE, nil, win.OPEN_EXISTING, 0, nil,
	)
	drop(&f, document)
	testing.expect_value(t, put(&f, document, FACTS, {transmute([]u8)two}), "")
	win.CloseHandle(held)
	_ = finish_held(&f)
}


// The same, the file gone by itself (quarantined) before the new copy: that one,
// under the old one's name, isn't deleted in its place
@(test)
test_new_copy_not_deleted_as_the_old :: proc(t: ^testing.T) {
	f: Folder
	dir := held_begin(&f)
	defer held_end(&f, dir)

	document := new_document(&f)
	one, two := "one", "two"
	testing.expect_value(t, put(&f, document, FACTS, {transmute([]u8)one}), "")
	path := taken_path(&f, document)
	held := win.CreateFileW(
		longpath.wide(path), win.GENERIC_READ | win.DELETE, win.FILE_SHARE_READ, nil,
		win.OPEN_EXISTING, win.FILE_FLAG_DELETE_ON_CLOSE, nil,
	)
	testing.expect(t, held != win.INVALID_HANDLE_VALUE)
	drop(&f, document)
	win.CloseHandle(held) // it deletes the file itself

	testing.expect_value(t, put(&f, document, FACTS, {transmute([]u8)two}), "")
	_ = finish_held(&f) // the writer thread's, after every job
	testing.expect(t, os.exists(taken_path(&f, document)), "the only copy was deleted")
}


// Discarded while another program reads it, and lets go of it before or as typo
// quits: it isn't offered again, nor told of
@(test)
test_discarded_while_held :: proc(t: ^testing.T) {
	SHARES := [?]win.DWORD {
		win.FILE_SHARE_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_DELETE,
	}
	for share in SHARES {
		for quits in ([]bool{false, true}) {
			f: Folder
			dir := held_begin(&f)
			defer held_end(&f, dir)

			name := Name{owner = {2147483646, 1}, document = 1, generation = 1}
			text := "discarded"
			_ = write(path_of(dir, name), FACTS, {transmute([]u8)text})
			taken, _ := claim(&f, name, 1)
			held := win.CreateFileW(
				longpath.wide(taken_path(&f, taken)), win.GENERIC_READ, share, nil,
				win.OPEN_EXISTING, 0, nil,
			)
			testing.expect(t, held != win.INVALID_HANDLE_VALUE)
			aside, _ := set_aside(&f, taken, told = true)
			testing.expect_value(t, finish_held(&f), share == win.FILE_SHARE_READ)

			win.CloseHandle(held)
			if quits {
				give_back_all(&f)
			} else {
				testing.expect(t, !finish_held(&f))
			}
			names := list(&f)
			testing.expect_value(t, len(names), 1)
			testing.expect(t, aside.told && len(names) == 1 && names[0] == aside)

			// One that is gone isn't waited for
			append(&f.asides, Renaming{name, aside})
			testing.expect(t, !finish_held(&f), "tried again for good")
		}
	}
}
