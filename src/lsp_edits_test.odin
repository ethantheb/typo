package editor

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"
import "gfx"
import "langs"
import "localpath"
import "lsp"
import sdl "../vendor/sdl3"

// What a language server's edit may change without the user agreeing: nothing
// that isn't open, and nothing outside the project


// An edit of a library's file, outside the project: asked about by its path,
// Enter declining; the file changes only once Change files is chosen
@(test)
test_edit_outside_the_project_asks :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root, library := temp_project("edits"), temp_project("edits-library")
	defer os.remove_all(root)
	defer os.remove_all(library)
	inside := write_in(root, "a.txt", "one")
	outside := write_in(library, "lib.txt", "one")

	g.workspace.root = root
	set_string(&g.project.real_root, resolved_path(root))
	defer {
		g.workspace.root = ""
		delete(g.project.real_root)
		g.project.real_root = ""
		dialog_close()
		lsp_edits_destroy()
	}

	// Enter, on the button that has the focus: declined
	stopped := lsp.Client{state = .Stopped}
	c := langs.Client{client = &stopped}
	lsp_apply_workspace_edit(&c, edit_of(inside, outside), "", "The rename")
	testing.expect(t, dialog_asks(Applying_Edit))
	testing.expect_value(t, g.dialog.title, "Change files outside the project?")
	real := resolved_path(outside)
	testing.expectf(t, strings.contains(g.dialog.message, real), "%s", g.dialog.message)
	testing.expectf(t, strings.contains(g.dialog.message, "\na.txt"), "%s", g.dialog.message)
	answer_edit(sdl.K_RETURN)
	testing.expect(t, !g.lsp.edits.active)
	testing.expect_value(t, read_in(library, "lib.txt"), "one")
	testing.expect_value(t, read_in(root, "a.txt"), "one")

	// Chosen: both are changed
	lsp_apply_workspace_edit(&c, edit_of(inside, outside), "", "The rename")
	answer_edit(sdl.K_LEFT, sdl.K_RETURN)
	testing.expect_value(t, read_in(library, "lib.txt"), "two")
	testing.expect_value(t, read_in(root, "a.txt"), "two")

	// Only in the project: Enter agrees
	_ = write_in(root, "a.txt", "one")
	lsp_apply_workspace_edit(&c, edit_of(inside), "", "The rename")
	testing.expect_value(t, g.dialog.title, "Change files that aren't open?")
	answer_edit(sdl.K_RETURN)
	testing.expect_value(t, read_in(root, "a.txt"), "two")
}


// A file open by a link's path, which the server names by where the link
// leads: edited in its editor without asking, the file on disk as it was, and
// refused while the editor has unsaved changes
@(test)
test_edit_of_a_file_open_by_a_link :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		sync.guard(&app_state_lock)
		root := temp_project("edits-linked")
		defer os.remove_all(root)
		real, link := in_dir(root, "real"), in_dir(root, "link")
		path := write_in(real, "a.txt", "one")
		_ = os.make_directory(link)
		nt := strings.concatenate({`\??\`, real}, context.temp_allocator)
		testing.expect(t, localpath.make_junction(link, nt))
		defer os.remove(link)

		open_project(root)
		defer {
			lsp_edits_destroy()
			dialog_close()
			close_test_project()
		}
		e := open_loaded(in_dir(link, "a.txt")).content.(^Editor)

		stopped := lsp.Client{state = .Stopped}
		c := langs.Client{client = &stopped}
		lsp_apply_workspace_edit(&c, edit_of(path), "", "The rename")
		testing.expect(t, !g.dialog.open)
		testing.expect_value(t, buffer.text(e.buf), "two")
		testing.expect(t, editor_is_modified(e))
		testing.expect_value(t, read_in(real, "a.txt"), "one")

		// The editor's text isn't what the server read now
		lsp_apply_workspace_edit(&c, edit_of(path), "", "The rename")
		testing.expect(t, !dialog_asks(Applying_Edit))
		message := g.dialog.message
		testing.expectf(t, strings.contains(message, "unsaved changes"), "%q", message)
		testing.expect_value(t, read_in(real, "a.txt"), "one")
	}
}


// A file is in the project by where it really is, so a link in the project
// leading out of it doesn't pass for one of its files, and a project opened
// through a link keeps its own
@(test)
test_file_in_project :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	S :: "\\" when ODIN_OS == .Windows else "/"
	ROOT :: "C:" + S + "link" when ODIN_OS == .Windows else "/link"
	REAL :: "C:" + S + "work" when ODIN_OS == .Windows else "/work"

	g.workspace.root = ROOT
	g.project.real_root = REAL
	defer {
		g.workspace.root = ""
		g.project.real_root = ""
	}
	testing.expect(t, file_in_project(ROOT + S + "a.txt", REAL + S + "a.txt"))
	testing.expect(t, file_in_project(REAL + S + "a.txt", REAL + S + "a.txt"))
	STORE :: REAL + "-store"
	testing.expect(t, !file_in_project(ROOT + S + "dep" + S + "a.txt", STORE + S + "a.txt"))

	// As written, while where they are isn't known
	testing.expect(t, file_in_project(ROOT + S + "a.txt", ""))
	testing.expect(t, !file_in_project(ROOT + "-other" + S + "a.txt", ""))

	// With no project nothing is in it
	g.workspace.root = ""
	testing.expect(t, !file_in_project(ROOT + S + "a.txt", ""))

	// A drive's root, whose path ends in its separator
	DRIVE :: "D:" + S when ODIN_OS == .Windows else "/"
	g.workspace.root = DRIVE
	for real_root in ([]string{DRIVE, ""}) {
		g.project.real_root = real_root
		for name in ([]string{"a.txt", "src" + S + "a.txt"}) {
			path := strings.concatenate({DRIVE, name}, context.temp_allocator)
			testing.expectf(t, file_in_project(path, path), "%s in %q", path, real_root)
			testing.expect(t, path_within(path, DRIVE), path)
		}
	}
	when ODIN_OS == .Windows {
		testing.expect(t, !file_in_project(`E:\a.txt`, `E:\a.txt`))
		testing.expect(t, !path_within(`E:\a.txt`, DRIVE))
	}
	testing.expect(t, !path_within(ROOT + "-other", ROOT))
}


// The dialog names the first files of each kind and counts the rest, and a
// server's label can't push them away
@(test)
test_edit_question_is_bounded :: proc(t: ^testing.T) {
	names := make([]string, 500, context.temp_allocator)
	for &name, i in names do name = fmt.tprintf("file%d.txt", i)

	room := Message_Room{380, 40}
	text := edit_question("The rename", {names, names[:ASKED_FILES_SHOWN + 1]}, room)
	for name in names[:ASKED_FILES_SHOWN] {
		testing.expectf(t, strings.count(text, name) == 2, "%s isn't named twice", name)
	}
	testing.expect(t, strings.contains(text, "changes 500 files outside the project"))
	more := fmt.tprintf("and %d more", 500 - ASKED_FILES_SHOWN)
	testing.expect(t, strings.contains(text, more), text)
	testing.expect(t, strings.count(text, "\n") < 30)

	// A list one longer than fits names the last file instead of counting it
	testing.expect_value(t, strings.count(text, "more"), 1)

	// Long paths are a line each, both ends shown, fewer in a low window
	deep := strings.repeat("folder/", 100, context.temp_allocator)
	for &name, i in names do name = fmt.tprintf("C:/%sfile%d.txt", deep, i)
	for lines in ([]int{40, 13, 0}) {
		text = edit_question("The rename", {names, names}, {380, lines})
		testing.expect_value(t, strings.count(text, "/file0.txt\n"), 2)
		testing.expect(t, strings.count(text, "\nC:/folder") >= 2, text)
		testing.expectf(t, strings.count(text, "\n") < max(lines, 12), "%d: %s", lines, text)
		for line in strings.split_lines(text, context.temp_allocator) {
			wide := gfx.text_width(&gfx.text_system, .Body, FONT_SIZE_SMALL, line) > 380
			testing.expect(t, !wide || !strings.contains(line, "C:/"), line)
		}
	}
	testing.expect_value(t, fitted_middle("añb→cdefgh", 5 * 6, 12), "añ…gh")

	// A path keeps its file's name whole where it fits
	path :: `folder\another\name.txt`
	testing.expect_value(t, fitted_path(path, 23 * 6, 12), path)
	testing.expect_value(t, fitted_path(path, 14 * 6, 12), `fold…\name.txt`)
	testing.expect_value(t, fitted_path(path, 8 * 6, 12), "name.txt")
	testing.expect_value(t, fitted_path(path, 5 * 6, 12), "na…xt")
	testing.expect_value(t, fitted_path("folder/añb", 6 * 6, 12), "f…/añb")

	label := edit_label(strings.repeat("line\n", 100, context.temp_allocator))
	testing.expect(t, len(label) < 100 && !strings.contains(label, "\n"), label)
	free_all(context.temp_allocator)
}


// An edit making each file "two", as the client's thread reads it
@(private = "file")
edit_of :: proc(paths: ..string) -> lsp.Workspace_Edit {
	files := make([]lsp.File_Edit, len(paths))
	for path, i in paths {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		edits := slice.clone([]lsp.Edit{{0, len(data), strings.clone("two")}})
		files[i] = {
			path  = strings.clone(path),
			real  = strings.clone(resolved_path(path)),
			edits = edits,
			size  = len(data),
			hash  = hash.fnv64a(data),
		}
	}
	return {files}
}


// Keys pressed on the dialog, then frames until its edit is done
@(private = "file")
answer_edit :: proc(keys: ..sdl.Keycode) {
	for key in keys {
		event := key_event(key)
		dialog_handle_event(&event)
	}
	dialog_frame()

	start := time.tick_now()
	for g.lsp.edits.active && time.tick_since(start) < 5 * time.Second {
		lsp_edits_frame()
		time.sleep(time.Millisecond)
	}
}
