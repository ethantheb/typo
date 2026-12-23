package editor

import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"

// Renaming an open file to a name another has, outside the tree, which can't
// say so: neither file nor editor ever takes the other's place


@(private = "file")
read_file :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}


// Both open: refused at once, as the refusal would move both to the old name
@(test)
test_rename_onto_an_open_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("rename-open")
	defer os.remove_all(root)
	io_init()
	defer io_destroy()
	defer dialog_destroy()
	defer panes_destroy()

	a := write_in(root, "a.txt", "a's")
	b := write_in(root, "b.txt", "b's")
	open_loaded(a)
	other := open_loaded(b).content.(^Editor)

	testing.expect_value(t, rename_path(a, "b.txt"), "b.txt already exists.")
	wait_for_saves()
	file_load_frame()
	testing.expect_value(t, other.path, b)
}


// Runs as the writer is held back, with a project of its own: what is done
// before typo knows what came of a rename
@(private = "file")
held_project :: proc(name: string) -> (root: string) {
	root = temp_project(name)
	io_init()
	io_hold_writes(true)
	return
}


@(private = "file")
held_end :: proc(root: string) {
	panes_destroy()
	dialog_destroy()
	io_destroy()
	_ = os.remove_all(root)
}


// The writer goes on, and what it did is taken in
@(private = "file")
let_writer_go :: proc() {
	io_hold_writes(false)
	wait_for_saves()
	file_load_frame()
}


@(private = "file")
type_and_save :: proc(e: ^Editor, text: string, over := Save_Over.Replace) {
	editor_text_input(e, text)
	editor_save(e, over = over)
}


// The other only on disk, which the writer finds: a save asked for before typo
// knows goes to the file's own name, and one made as it goes through follows it
@(test)
test_save_while_renaming :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	for over in ([]Save_Over{.Ask, .Replace}) {
		root := held_project("rename-refused")
		defer held_end(root)
		a := write_in(root, "a.txt", "a's")
		b := write_in(root, "b.txt", "b's")
		e := open_loaded(a).content.(^Editor)

		testing.expect_value(t, rename_path(a, "b.txt"), "")
		type_and_save(e, "x", over)
		let_writer_go()
		testing.expect_value(t, read_file(b), "b's")
		testing.expect_value(t, read_file(a), "xa's")
		testing.expect(t, e.path == a && !editor_is_modified(e), e.path)

		io_hold_writes(true)
		testing.expect_value(t, rename_path(a, "c.txt"), "")
		type_and_save(e, "y", over)
		let_writer_go()
		c := in_dir(root, "c.txt")
		testing.expect_value(t, read_file(c), "xya's")
		testing.expect(t, e.path == c && !editor_is_modified(e), e.path)
		testing.expect(t, !os.exists(a), "the old name came back")
		testing.expect_value(t, read_file(b), "b's")
		testing.expect(t, !g.dialog.open || g.dialog.title == "Couldn't rename", g.dialog.message)
	}
}


// The file whose name a refused rename wanted, opened and saved before typo
// knows: saved as itself, however it is saved, the renamed one left alone
@(test)
test_save_of_the_file_in_the_way :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	for over in ([]Save_Over{.Ask, .Replace}) {
		root := held_project("rename-other")
		defer held_end(root)
		a := write_in(root, "a.txt", "a's only text")
		b := write_in(root, "b.txt", "b's")

		testing.expect_value(t, rename_path(a, "b.txt"), "")
		e := open_loaded(b).content.(^Editor)
		type_and_save(e, "x", over)
		let_writer_go()
		testing.expect_value(t, read_file(a), "a's only text")
		testing.expect_value(t, read_file(b), "xb's")
		testing.expect(t, e.path == b && !editor_is_modified(e), e.path)
	}
}


// Neither name of a rename on its way, nor what is in or around them, can be
// renamed until it lands: that would move whatever has the name then
@(test)
test_renamed_again_waits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := held_project("rename-again")
	defer held_end(root)
	WAITS :: "It is still being renamed."
	a := write_in(root, "a.txt", "a's")
	b := write_in(root, "b.txt", "b's only text")
	other := write_in(root, "other.txt", "other's")
	e := open_loaded(a).content.(^Editor)

	testing.expect_value(t, rename_path(a, "b.txt"), "")
	testing.expect_value(t, rename_path(a, "c.txt"), WAITS)
	testing.expect_value(t, rename_path(b, "c.txt"), WAITS)
	testing.expect_value(t, rename_path(other, "a.txt"), WAITS)
	testing.expect_value(t, rename_path(root, "elsewhere"), WAITS)
	testing.expect_value(t, rename_path(other, "another.txt"), "")
	let_writer_go()
	testing.expect_value(t, read_file(b), "b's only text")
	testing.expect_value(t, read_file(in_dir(root, "another.txt")), "other's")
	testing.expect_value(t, e.path, a)

	// Landed, it can be
	testing.expect_value(t, rename_path(a, "c.txt"), "")
	let_writer_go()
	testing.expect_value(t, e.path, in_dir(root, "c.txt"))
	testing.expect_value(t, read_file(e.path), "a's")
}


// A folder's files follow it, and so does one opened by another case of its
// name; the file in a folder whose rename is refused stays where it is
@(test)
test_save_while_a_folder_is_renamed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := held_project("rename-folder")
	defer held_end(root)
	dir := in_dir(root, "dir")
	_ = os.make_directory(dir)
	_ = os.make_directory(in_dir(root, "taken"))
	a := write_in(dir, "a.txt", "a's")
	in_taken := write_in(in_dir(root, "taken"), "a.txt", "taken's")
	e := open_loaded(a).content.(^Editor)

	testing.expect_value(t, rename_path(dir, "taken"), "")
	type_and_save(e, "x")
	let_writer_go()
	testing.expect_value(t, read_file(a), "xa's")
	testing.expect_value(t, read_file(in_taken), "taken's")
	testing.expect_value(t, e.path, a)

	io_hold_writes(true)
	named := ODIN_OS == .Windows ? in_dir(root, "DIR") : dir
	testing.expect_value(t, rename_path(named, "moved"), "")
	type_and_save(e, "y")
	let_writer_go()
	moved := in_dir(in_dir(root, "moved"), "a.txt")
	testing.expect_value(t, read_file(moved), "xya's")
	testing.expect_value(t, e.path, moved)
	testing.expect(t, !os.exists(dir), "the old folder came back")
}


// Only the case of a name changes: the file keeps its new one, saved meanwhile
@(test)
test_save_while_a_case_is_renamed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := held_project("rename-case")
	defer held_end(root)
	a := write_in(root, "a.txt", "a's")
	e := open_loaded(a).content.(^Editor)

	testing.expect_value(t, rename_path(a, "A.txt"), "")
	testing.expect_value(t, rename_path(a, "b.txt"), "It is still being renamed.")
	type_and_save(e, "x")
	let_writer_go()

	infos, _ := os.read_all_directory_by_path(root, context.temp_allocator)
	testing.expect_value(t, len(infos), 1)
	if len(infos) == 1 do testing.expect_value(t, infos[0].name, "A.txt")
	testing.expect_value(t, e.path, in_dir(root, "A.txt"))
	testing.expect_value(t, read_file(e.path), "xa's")
	testing.expect(t, !editor_is_modified(e))
}


// A file being renamed has both names until that lands: opened by its new one it
// is the document that is open, not a second one of the file
@(test)
test_opened_by_its_new_name :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := held_project("rename-opened")
	defer held_end(root)
	a := write_in(root, "a.txt", "a's")
	e := open_loaded(a).content.(^Editor)

	testing.expect_value(t, rename_path(a, "b.txt"), "")
	other := open_loaded(in_dir(root, "b.txt")).content.(^Editor)
	testing.expect(t, other.doc == e.doc, "two documents of one file")
	let_writer_go()
	testing.expect_value(t, len(all_documents()), 1)
	testing.expect_value(t, e.path, in_dir(root, "b.txt"))
}


// A save written before the watcher knew the file's new name: another program's
// change after it still arrives
@(test)
test_watched_after_saving_while_renamed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := held_project("rename-watched")
	defer held_end(root)
	watch_init()
	defer watch_destroy()
	a := write_in(root, "a.txt", "a's")
	e := open_loaded(a).content.(^Editor)

	testing.expect_value(t, rename_path(a, "b.txt"), "")
	type_and_save(e, "x")
	io_hold_writes(false)
	for io_writing() do time.sleep(time.Millisecond)
	wait_for_saves()
	file_load_frame()
	testing.expect(t, !editor_is_modified(e))

	write_in(root, "b.txt", "another program's")
	expect_text_arrives(t, e, "another program's")
}


@(private = "file")
expect_text_arrives :: proc(
	t: ^testing.T,
	e: ^Editor,
	text: string,
	loc := #caller_location,
) {
	for _ in 0 ..< 3000 {
		file_load_frame()
		file_sync_frame()
		if buffer.text(e.buf) == text do break
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, buffer.text(e.buf), text, loc = loc)
}


// A file changed by another program just before typo renames it: its editor
// follows, as the watcher looks at it under its new name
@(test)
test_changed_as_it_is_renamed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("rename-changed")
	defer os.remove_all(root)
	io_init()
	defer io_destroy()
	watch_init()
	defer watch_destroy()
	defer dialog_destroy()
	defer panes_destroy()

	a := write_in(root, "a.txt", "before")
	e := open_loaded(a).content.(^Editor)
	write_in(root, "a.txt", "another program's")
	testing.expect_value(t, rename_path(a, "c.txt"), "")
	wait_for_saves()

	expect_text_arrives(t, e, "another program's")
	testing.expect_value(t, e.path, in_dir(root, "c.txt"))
}
