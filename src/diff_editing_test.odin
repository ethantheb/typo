package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "buffer"
import "textedit"

// A diff's right side as an editor of its file: what happens to its unsaved
// edits when the pane leaves the layout, reverting a hunk, scrolling to its last
// rows, a rename of its file and a file too large to open without asking


// A diff pane of its own allocation (pane_close frees it), loaded and editing
@(private = "file")
open_diff_pane :: proc(id: u32, path: string) -> (^Pane, ^Diff_View) {
	dv := new(Diff_View)
	diff_view_open(dv, path, .Changes)
	p := new(Pane)
	p.id = id
	p.content = dv
	append(&g.panes.open, p)

	// Loaded, then again with the text of its editor on the right
	diff_views_frame()
	diff_views_frame()
	return p, dv
}


// Frees the panes left open, which pane_move and pane_for_file allocate
@(private = "file")
free_panes :: proc() {
	for p in g.panes.open {
		#partial switch c in p.content {
		case ^Diff_View:
			diff_view_close(c)
			free(c)
		case ^Editor:
			editor_destroy(c)
			free(c)
		}
		delete(p.name)
		free(p)
	}
	clear(&g.panes.open)
}


// A file dropped on the middle of a diff pane takes its place: the diff's
// unsaved edits, which only it shows, stay open in an editor of the file
@(test)
test_diff_swapped_out_keeps_its_edits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-swap", "a.txt", "one\ntwo\nthree\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	write_in(dir, "a.txt", "one\nTWO\nthree\n")
	write_in(dir, "b.txt", "other\n")
	path := git_full_path("a.txt")
	p, dv := open_diff_pane(900, path)
	testing.expect(t, diff_editing(dv))
	if !diff_editing(dv) do return
	pane_move(p, {kind = .Fill})

	textedit.set_single_selection(dv.editor, {0, 0, -1})
	editor_text_input(dv.editor, "UNSAVED ")
	testing.expect(t, pane_loses_changes(p))

	// What drag_mouse does with a file of the tree let go in the diff's middle
	q := pane_for_file(git_full_path("b.txt"))
	pane_move(q, {kind = .Swap, target = p})

	d := document_with_path(path)
	testing.expect(t, d != nil, "the unsaved document was closed without asking")
	if d != nil {
		testing.expect_value(t, buffer.text(&d.text), "UNSAVED one\nTWO\nthree\n")
		testing.expect(t, pane_with_file(path) != nil, "no editor keeps the edits")
	}
	testing.expect_value(t, read_in(dir, "a.txt"), "one\nTWO\nthree\n")
	pane_move(q, {kind = .Shelf})
}


// A hunk reverted in a diff nothing else shows changes that hunk only, as a
// revert on disk does, whatever the save settings trim or add
@(test)
test_diff_revert_saves_only_its_hunk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.trim_whitespace
	saved_final := g.settings.final_newline
	defer g.settings.trim_whitespace, g.settings.final_newline = saved, saved_final
	g.settings.trim_whitespace = true
	g.settings.final_newline = true

	dir := temp_repo(t, "diff-trim", "a.txt", "one  \ntwo\nthree\t\nfour")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	write_in(dir, "a.txt", "one  \nTWO\nthree\t\nfour")
	_, dv := open_diff_pane(900, git_full_path("a.txt"))
	testing.expect_value(t, len(dv.rows.hunks), 1)
	dv.clicked = Hunk_Action{.Revert, 0}
	diff_views_frame()
	wait_for_saves()
	testing.expect_value(t, read_in(dir, "a.txt"), "one  \ntwo\nthree\t\nfour")

	// Changed again in the editor, saved, and on disk by another program: the
	// revert's save asks first, and saves as exactly
	textedit.set_single_selection(dv.editor, {6, 9, -1})
	editor_text_input(dv.editor, "TWO")
	editor_save(dv.editor, exact = true)
	wait_for_saves()
	write_in(dir, "a.txt", "one  \nTWO\nthree\t\nfour\nfive")
	dv.stale = true
	diff_views_frame()
	diff_views_frame()
	testing.expect_value(t, len(dv.rows.hunks), 1)
	dv.clicked = Hunk_Action{.Revert, 0}
	diff_views_frame()
	_, asking := g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking, "the save didn't ask")
	key_press(t, "Left")
	key_press(t, "Return")
	dialog_frame()
	wait_for_saves()
	testing.expect_value(t, read_in(dir, "a.txt"), "one  \ntwo\nthree\t\nfour")
}


// Lines removed at the end of a file: every row of the diff can be scrolled to
@(test)
test_diff_scrolls_to_lines_removed_at_the_end :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 500 do fmt.sbprintf(&sb, "line %d\n", i)
	fmt.sbprint(&sb, "last")

	dir := temp_repo(t, "diff-end", "a.txt", strings.to_string(sb))
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	write_in(dir, "a.txt", "line 0\nline 1\nline 2")
	_, dv := open_diff_pane(900, git_full_path("a.txt"))
	testing.expect(t, diff_editing(dv))
	if !diff_editing(dv) do return
	e := dv.editor
	testing.expect_value(t, dv.rows.count, 501)

	e.view = {0, 0, 400, 300}
	lh := f64(text_line_height(e))
	reached := e.kind.max_scroll(e) + f64(e.view.h)
	want := f64(dv.rows.count) * lh
	testing.expectf(t, reached >= want, "scrolls to %v of %v pixels", reached, want)
}


// The diff of a file renamed in typo follows it: its title, its loads and its
// editor are of one file, and a revert changes that file only
@(test)
test_diff_follows_its_file_renamed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-rename", "a.txt", "one\ntwo\nthree\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	write_in(dir, "a.txt", "one\nTWO\nthree\n")
	path := strings.clone(git_full_path("a.txt"), context.temp_allocator)
	_, dv := open_diff_pane(900, path)
	testing.expect(t, diff_editing(dv))

	problem := rename_path(path, "b.txt")
	testing.expect_value(t, problem, "")
	wait_for_saves()
	diff_views_frame()
	diff_views_frame()
	testing.expectf(
		t,
		same_path(dv.path, dv.editor.path),
		"the diff is of %s, its editor of %s",
		dv.path,
		dv.editor.path,
	)

	testing.expect_value(t, diff_view_title(dv), "b.txt (changes)")

	// git checkout brings the old file back: no hunk's revert writes it. b.txt
	// isn't in the index, so its lines are new and nothing reverts them
	write_in(dir, "a.txt", "one\nTWO\nthree\n")
	dv.stale = true
	diff_views_frame()
	diff_views_frame()
	testing.expect(t, diff_editing(dv) && len(dv.rows.hunks) > 0, "b.txt has no change")
	if diff_editing(dv) && len(dv.rows.hunks) > 0 {
		dv.clicked = Hunk_Action{.Revert, 0}
		diff_views_frame()
		wait_for_saves()
		testing.expect_value(t, buffer.text(dv.editor.buf), "one\nTWO\nthree\n")
		testing.expect_value(t, read_in(dir, "a.txt"), "one\nTWO\nthree\n")
		testing.expect_value(t, read_in(dir, "b.txt"), "one\nTWO\nthree\n")
	}
}


// A diff of a file over the ask_above_mb setting doesn't open it (which would
// ask first): it stays read-only until an editor pane has opened the file
@(test)
test_diff_of_a_large_file_stays_read_only :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.ask_above_mb
	defer g.settings.ask_above_mb = saved
	g.settings.ask_above_mb = 1

	text := strings.repeat("a line of text\n", 100_000, context.temp_allocator)
	dir := temp_repo(t, "diff-large", "a.txt", text)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	// Read-only, nothing asked
	write_in(dir, "a.txt", strings.concatenate({"new\n", text}, context.temp_allocator))
	_, dv := open_diff_pane(900, git_full_path("a.txt"))
	testing.expect_value(t, dv.status, Diff_Status.Ready)
	testing.expect(t, !g.dialog.open, "opening the diff asked")
	testing.expect(t, dv.editor == nil, "the diff opened the file")
	diff_views_frame()
	testing.expect_value(t, len(g.panes.open), 1)
	testing.expect(t, !diff_editing(dv), "an editor of the file opened")

	// Opened in an editor pane (Open on the question): then the diff edits it
	e := new(Editor)
	editor_open(e, git_full_path("a.txt"))
	if e.load.ask == .Waiting do large_file_answer(e.load.id, open = true)
	editor_wait_loaded(e)
	p := new(Pane)
	p.id = 901
	p.content = e
	append(&g.panes.open, p)
	diff_views_frame()
	diff_views_frame()
	testing.expect(t, diff_editing(dv), "the diff doesn't edit the file once open")
	testing.expect(t, dv.editor != nil && dv.editor.doc == e.doc, "not the editor's document")
}


// Deleting the file closes its diff, whose editor would write it back on a save;
// and a diff's editor of a Markdown file is always its text: Toggle Markdown view
// does nothing there
@(test)
test_diff_closes_with_its_file_deleted :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-delete", "a.md", "# one\n\ntwo\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	defer free_panes()

	write_in(dir, "a.md", "# one\n\nTWO\n")
	path := strings.clone(git_full_path("a.md"), context.temp_allocator)
	_, dv := open_diff_pane(900, path)
	testing.expect(t, diff_editing(dv), "the diff doesn't edit the file")
	if !diff_editing(dv) do return

	toggled := editor_run_command(dv.editor, .Toggle_Markdown_View)
	testing.expect(t, !toggled, "Toggle Markdown view ran in a diff")
	testing.expect(t, dv.editor.kind == &TEXT_KIND, "the diff's editor isn't its text")

	_ = os.remove(path)
	path_deleted(path)
	testing.expect_value(t, len(g.panes.open), 0)
}
