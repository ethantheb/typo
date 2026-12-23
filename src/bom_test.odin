package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "bom"
import "buffer"
import "git"
import "lsp"

// A file's UTF-8 byte order mark: never in its editor's text, so typing at the
// start goes after it, and written back by whatever writes the file: a save, a
// hunk reverted on disk, one staged or unstaged


@(private = "file")
MARK :: "\ufeff"


@(test)
test_mark_stripped :: proc(t: ^testing.T) {
	cases := []struct{ data, text: string, marked: bool }{
		{"", "", false},
		{"\xef\xbb", "\xef\xbb", false},
		{MARK, "", true},
		{MARK + "text", "text", true},
		{MARK + MARK, MARK, true},
		{"text" + MARK, "text" + MARK, false},
	}
	for c in cases {
		data := transmute([]u8)strings.clone(c.data, context.temp_allocator)
		text, marked := bom.strip(data)
		testing.expect_value(t, string(text), c.text)
		testing.expect_value(t, marked, c.marked)
	}
}


@(test)
test_mark_kept_out_of_the_text :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()

	dir := temp_project("bom-typing")
	defer os.remove_all(dir)
	path := write_in(dir, "a.txt", MARK + "one\n")

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect_value(t, buffer.text(e.buf), "one\n")

	// Typed at the very start, then saved
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_press(t, "Ctrl+Home")
	key_type("zero ")
	key_press(t, "Ctrl+S")
	wait_for_saves()
	testing.expect_value(t, read_in(dir, "a.txt"), MARK + "zero one\n")
	testing.expect(t, !editor_is_modified(e), "it stays modified")

	// What it recorded is the whole file's hash, as the watcher takes it
	testing.expect_value(t, e.disk.hash, file_hash(transmute([]u8)read_in(dir, "a.txt")))

	// Made empty, the mark is all that is left
	key_press(t, "Ctrl+A")
	key_press(t, "Delete")
	key_press(t, "Ctrl+S")
	wait_for_saves()
	testing.expect_value(t, read_in(dir, "a.txt"), MARK)
}


// Another program changes the text, then takes the mark out: each is taken in,
// and a save writes what the file has now
@(test)
test_mark_follows_the_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	watch_init()
	defer watch_destroy()

	dir := temp_project("bom-reload")
	defer os.remove_all(dir)
	path := write_in(dir, "a.txt", MARK + "one\n")

	e := new(Editor)
	pane := Pane{content = e}
	append(&g.panes.open, &pane)
	defer {
		close_test_panes()
		delete(g.panes.open)
		g.panes = {}
	}
	editor_open(e, path)
	editor_wait_loaded(e)

	write_in(dir, "a.txt", MARK + "two\n")
	for _ in 0 ..< 3000 {
		file_sync_frame()
		if buffer.text(e.buf) == "two\n" do break
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, buffer.text(e.buf), "two\n")
	testing.expect(t, e.bom, "the mark was lost")

	write_in(dir, "a.txt", "two\n")
	for _ in 0 ..< 3000 {
		file_sync_frame()
		if !e.bom do break
		time.sleep(time.Millisecond)
	}
	testing.expect(t, !e.bom, "the mark taken out wasn't seen")
	testing.expect(t, editor_save(e))
	wait_for_saves()
	testing.expect_value(t, read_in(dir, "a.txt"), "two\n")
}


// The first line's hunk of a file whose three versions differ in the mark: each
// side keeps its own
@(test)
test_mark_and_hunks :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	for marks in ([][2]string{{MARK, MARK}, {MARK, ""}, {"", MARK}}) {
		staged_mark, disk_mark := marks[0], marks[1]
		dir := temp_repo(t, "bom-hunks", "a.txt", joined(staged_mark, "one\ntwo\nthree\n"))
		if dir == "" do return
		defer os.remove_all(dir)

		changed := joined(disk_mark, "ONE\ntwo\nthree\n")
		write_in(dir, "a.txt", changed)
		open_repo(t, dir)
		defer close_repo_panes()

		// Staged from the diff, then unstaged
		press_first_hunk(t, .Changes, .Stage)
		testing.expect_value(t, staged_text(t, dir), joined(staged_mark, "ONE\ntwo\nthree\n"))
		press_first_hunk(t, .Staged, .Unstage)
		testing.expect_value(t, staged_text(t, dir), joined(staged_mark, "one\ntwo\nthree\n"))

		// Staged from the change mark
		pane: Pane
		path := git_full_path("a.txt")
		e := open_repo_editor(&pane, path, "ONE\ntwo\nthree\n")
		git_marks_frame()
		testing.expect_value(t, len(e.changes.hunks), 1)
		if len(e.changes.hunks) == 1 {
			git_change_stage(e, {0, e.changes.generation})
			git_settle()
			testing.expect_value(t, staged_text(t, dir), joined(staged_mark, "ONE\ntwo\nthree\n"))
		}
		close_test_panes()
		run_git(t, dir, "reset", "-q")
		git_workspace_changed()
		git_settle()

		// Reverted in the file
		press_first_hunk(t, .Changes, .Revert)
		testing.expect_value(t, read_in(dir, "a.txt"), joined(disk_mark, "one\ntwo\nthree\n"))
	}
}


// A diff of the mark alone says so, having no line to show
@(test)
test_mark_alone_changed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "bom-alone", "a.txt", "one\n")
	if dir == "" do return
	defer os.remove_all(dir)
	write_in(dir, "a.txt", MARK + "one\n")
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	dv := open_first_diff(t, &pane, .Changes)
	testing.expect_value(t, len(dv.rows.hunks), 0)
	testing.expect_value(t, no_changes_text(dv), "Only the byte order mark changed")
}


// A server's place in a file it read itself counts the mark on the first line
@(test)
test_mark_in_a_servers_place :: proc(t: ^testing.T) {
	testing.expect_value(t, lsp.after_mark({0, 5}, .UTF16), lsp.Position{0, 4})
	testing.expect_value(t, lsp.after_mark({0, 5}, .UTF8), lsp.Position{0, 2})
	testing.expect_value(t, lsp.after_mark({0, 0}, .UTF8), lsp.Position{0, 0})
	testing.expect_value(t, lsp.after_mark({1, 5}, .UTF8), lsp.Position{1, 5})
}


// A loaded diff pane on the repository's a.txt
@(private = "file")
open_first_diff :: proc(t: ^testing.T, pane: ^Pane, area: git.Area) -> ^Diff_View {
	dv := new(Diff_View)
	diff_view_open(dv, git_full_path("a.txt"), area)
	pane^ = {id = 900, content = dv}
	append(&g.panes.open, pane)
	diff_views_frame()
	diff_views_frame()
	testing.expect_value(t, dv.status, Diff_Status.Ready)
	return dv
}


// Presses a button of a.txt's one hunk in its diff
@(private = "file")
press_first_hunk :: proc(t: ^testing.T, area: git.Area, kind: type_of(Hunk_Action{}.kind)) {
	defer close_test_panes()
	pane: Pane
	dv := open_first_diff(t, &pane, area)
	testing.expect_value(t, len(dv.rows.hunks), 1)
	if len(dv.rows.hunks) != 1 do return

	dv.clicked = Hunk_Action{kind, 0}
	diff_views_frame()
	git_settle()
}


// a.txt as git has it staged, all its bytes (temp)
@(private = "file")
staged_text :: proc(t: ^testing.T, dir: string) -> string {
	return joined(run_git(t, dir, "show", ":a.txt"), "\n") // run trims it
}


// Two texts in one (temp)
@(private = "file")
joined :: proc(a, b: string) -> string {
	return strings.concatenate({a, b}, context.temp_allocator)
}
