#+build windows
package editor

import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"

import "longpath"

// Renaming, creating and deleting from the tree with files the system can't
// simply look at: a file whose attributes can't be read (access denied here,
// a network error the same) is never replaced by a rename or emptied by a new
// file, and deleting a folder for good gets everything in it, past MAX_PATH
// too, without following a link out of it


// Renaming a file onto the name of one the system won't describe: refused,
// and both keep their text
@(test)
test_rename_over_unseen_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer dialog_close()

	dir := scratch_dir(t, "typo-rename-unseen")
	defer os.remove_all(dir)
	a := strings.concatenate({dir, `\a.txt`}, context.temp_allocator)
	b := strings.concatenate({dir, `\b.txt`}, context.temp_allocator)
	_ = os.write_entire_file(a, "a's text")
	_ = os.write_entire_file(b, "b's text")

	deny_looking(t, dir, b)
	problem := rename_path(a, "b.txt")
	allow_looking(dir, b)

	testing.expect_value(t, problem, "")
	testing.expect_value(t, read_text(b), "b's text")
	testing.expect_value(t, read_text(a), "a's text")
	_, noticed := g.dialog.purpose.(Notice)
	testing.expect(t, g.dialog.open && noticed, "no notice")
	testing.expectf(
		t,
		strings.contains(g.dialog.message, "already exists"),
		"the notice says %q",
		g.dialog.message,
	)
}


// A new file named as one the system won't describe: refused, and that file
// isn't emptied
@(test)
test_create_never_empties_unseen_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	dir := scratch_dir(t, "typo-create-unseen")
	defer os.remove_all(dir)
	path := strings.concatenate({dir, `\b.txt`}, context.temp_allocator)
	_ = os.write_entire_file(path, "b's text")

	deny_looking(t, dir, path)
	_, problem := create_path(dir, "b.txt", folder = false)
	allow_looking(dir, path)

	testing.expect_value(t, problem, "b.txt already exists.")
	testing.expect_value(t, read_text(path), "b's text")
}


// A folder deleted for good: files, read-only ones, a read-only folder, a
// file past MAX_PATH, and a link (a junction) to a folder outside, which is
// removed as a link, what it leads to kept
@(test)
test_remove_tree_takes_everything :: proc(t: ^testing.T) {
	root := scratch_dir(t, "typo-remove-tree")
	defer os.remove_all(root)
	dir := strings.concatenate({root, `\gone`}, context.temp_allocator)
	outside := strings.concatenate({root, `\outside`}, context.temp_allocator)
	kept := strings.concatenate({outside, `\kept.txt`}, context.temp_allocator)
	testing.expect_value(t, os.make_directory_all(outside), nil)
	_ = os.write_entire_file(kept, "kept")

	// Files, folders and read-only ones
	files := []string{`\a.txt`, `\sub\b.txt`, `\sub\deeper\c.txt`, `\ro-folder\d.txt`}
	for name in files {
		path := strings.concatenate({dir, name}, context.temp_allocator)
		_ = os.make_directory_all(os.dir(path))
		_ = os.write_entire_file(path, "text")
	}
	read_only(strings.concatenate({dir, `\a.txt`}, context.temp_allocator))
	read_only(strings.concatenate({dir, `\ro-folder`}, context.temp_allocator))

	// A file past MAX_PATH
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, dir)
	for strings.builder_len(b) < 300 {
		strings.write_string(&b, `\node_modules\some-package`)
	}
	long_dir := strings.to_string(b)
	testing.expect_value(t, os.make_directory_all(longpath.utf8(long_dir)), nil)
	long_file := strings.concatenate({long_dir, `\index.js`}, context.temp_allocator)
	_ = os.write_entire_file(longpath.utf8(long_file), "text")

	// A junction out of it
	link := strings.concatenate({dir, `\link`}, context.temp_allocator)
	desc := os.Process_Desc {
		command = {"cmd.exe", "/c", "mklink", "/J", link, outside},
	}
	state, _, _, err := os.process_exec(desc, context.temp_allocator)
	testing.expectf(t, err == nil && state.exit_code == 0, "no junction: %v", err)

	// A folder past MAX_PATH on its own, with what it holds
	deep := os.dir(long_dir)
	testing.expect(t, remove_tree(deep), "something is left of the long folder")
	testing.expect(t, !os.exists(longpath.utf8(deep)), "the long folder is still there")

	testing.expect(t, remove_tree(dir), "something is left")
	testing.expect(t, !os.exists(dir), "the folder is still there")
	testing.expect_value(t, read_text(kept), "kept")

	// Not there anymore is done too
	testing.expect(t, remove_tree(dir), "a missing folder isn't removed")
}


@(private = "file")
read_only :: proc(path: string) {
	win.SetFileAttributesW(longpath.wide(path), win.FILE_ATTRIBUTE_READONLY)
}
