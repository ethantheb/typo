package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"

import "buffer"
import "diff"
import "gfx"
import "git"
import "textedit"

// The diff view on a repository of its own: its hunks, reverting one in the
// file on disk (the line breaks at the file's end too) and in an open editor
// (one undo step, left unsaved), staging and unstaging one through the Git
// worker, and editing the file from a diff of changes and of staged ones. The
// diff loader isn't started, so loads run at once; the worker is


// A diff pane on a file, loaded
@(private = "file")
open_diff :: proc(pane: ^Pane, path: string, area: git.Area) -> ^Diff_View {
	dv := new(Diff_View)
	diff_view_open(dv, path, area)
	pane^ = {id = 900, content = dv}
	append(&g.panes.open, pane)

	// Loaded, then again with the text of its editor on the right
	diff_views_frame()
	diff_views_frame()
	return dv
}


@(private = "file")
press_hunk :: proc(dv: ^Diff_View, kind: type_of(Hunk_Action{}.kind), hunk: int) {
	dv.clicked = Hunk_Action{kind, hunk}
	diff_views_frame()
}


@(test)
test_diff_view_reverts_on_disk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-disk", "a.txt", "one\ntwo\nthree\nfour")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// A changed line, and lines added at the end of a file without a last
	// line break
	write_in(dir, "a.txt", "one\nTWO\nthree\nfour\nfive\nsix")
	pane: Pane
	dv := open_diff(&pane, git_full_path("a.txt"), .Changes)
	testing.expect_value(t, dv.status, Diff_Status.Ready)
	testing.expect_value(t, len(dv.rows.hunks), 2)
	testing.expect_value(t, dv.added, 3)
	testing.expect_value(t, dv.removed, 1)

	// The first hunk back to the staged text: only it changes, and the view loads again
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "one\ntwo\nthree\nfour\nfive\nsix")
	testing.expect_value(t, len(dv.rows.hunks), 1)

	// Then the lines at the end, with the line break before them
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "one\ntwo\nthree\nfour")
	testing.expect_value(t, len(dv.rows.hunks), 0)

	// Lines gone at the end come back with their line break
	write_in(dir, "a.txt", "one\ntwo")
	reopen(dv, .Changes)
	testing.expect_value(t, len(dv.rows.hunks), 1)
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "one\ntwo\nthree\nfour")

	// A file changed since the diff read it isn't touched
	write_in(dir, "a.txt", "one\nTWO\nthree\nfour")
	reopen(dv, .Changes)
	write_in(dir, "a.txt", "changed meanwhile\n")
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "changed meanwhile\n")
	dialog_close()
}


// A view opened again on its file, read from disk again
@(private = "file")
reopen :: proc(dv: ^Diff_View, area: git.Area) {
	path := git_full_path(dv.rel)
	diff_view_open(dv, path, area)
	diff_views_frame()
	diff_views_frame()
}


@(test)
test_diff_view_reverts_in_an_editor :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-editor", "a.txt", "one\r\ntwo\r\nthree\r\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// The open editor's text is the diff's right side, unsaved edits and all
	path := git_full_path("a.txt")
	diff_pane, editor_pane: Pane
	e := open_repo_editor(&editor_pane, path, "one\r\nTWO\r\nthree\r\nfour\r\n")
	dv := open_diff(&diff_pane, path, .Changes)
	testing.expect_value(t, dv.signature.right, Diff_Source.Editor)
	testing.expect_value(t, len(dv.rows.hunks), 2)

	// Reverting edits the buffer, one undo step, left unsaved; the file isn't written
	press_hunk(dv, .Revert, 0)
	text := string(buffer.read_alloc(e.buf, 0, buffer.length(e.buf)))
	testing.expect_value(t, text, "one\r\ntwo\r\nthree\r\nfour\r\n")
	testing.expect(t, buffer.is_modified(e.buf))
	testing.expect_value(t, read_in(dir, "a.txt"), "one\r\ntwo\r\nthree\r\n")

	textedit.undo(e)
	text = string(buffer.read_alloc(e.buf, 0, buffer.length(e.buf)))
	testing.expect_value(t, text, "one\r\nTWO\r\nthree\r\nfour\r\n")

	// A revert pressed against an older version of the text does nothing
	textedit.take_changes(e)
	press_hunk(dv, .Revert, 0)
	text = string(buffer.read_alloc(e.buf, 0, buffer.length(e.buf)))
	testing.expect_value(t, text, "one\r\nTWO\r\nthree\r\nfour\r\n")
}


@(test)
test_diff_view_stages_a_hunk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-stage", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	write_in(dir, "a.txt", "one\nTWO\nthree\nfour\nfive\n")
	pane: Pane
	dv := open_diff(&pane, git_full_path("a.txt"), .Changes)
	testing.expect_value(t, len(dv.rows.hunks), 2)

	// Staging the second hunk puts only it in the index
	press_hunk(dv, .Stage, 1)
	git_settle()
	staged := run_git(t, dir, "show", ":a.txt")
	testing.expect_value(t, staged, "one\ntwo\nthree\nfour\nfive")

	// The diff of staged changes unstages it again (the other hunk shows there
	// as not staged)
	staged_pane: Pane
	sv := open_diff(&staged_pane, git_full_path("a.txt"), .Staged)
	testing.expect_value(t, len(sv.rows.hunks), 2)
	testing.expect(t, hunk_not_staged(sv, 0) && !hunk_not_staged(sv, 1), "which is staged")
	press_hunk(sv, .Unstage, 0)
	press_hunk(sv, .Unstage, 1)
	git_settle()
	staged = run_git(t, dir, "show", ":a.txt")
	testing.expect_value(t, staged, "one\ntwo\nthree\nfour")
}


// A hunk mark is where the thumb is when its lines are in view: the middle of
// the view on the thumb's middle, for a thumb as long as the share shown and
// for one at its least length
@(test)
test_hunk_marks_follow_the_thumb :: proc(t: ^testing.T) {
	area := gfx.Rect{0, 40, 300, 600}
	line_h: f32 = 20

	for rows in ([]int{60, 20_000}) {
		max_scroll := f32(rows - 1) * line_h // the last row scrolls to the top
		for part in ([]f32{0, 0.2, 0.5, 0.9, 1}) {
			scroll := part * max_scroll
			track, thumb, ok := scrollbar_geometry(area, .Vertical, f64(scroll), f64(max_scroll))
			testing.expect(t, ok)

			middle := track_place(track, thumb, max_scroll, scroll + area.h / 2)
			testing.expectf(
				t,
				abs(middle - (thumb.y + thumb.h / 2)) < 0.5,
				"%d rows, %v down: the view's middle at %v, the thumb's at %v",
				rows,
				part,
				middle,
				thumb.y + thumb.h / 2,
			)
		}
	}
}


// The hunk gutter scrolls as far as the sides are drawn: whole pixels, not
// the scroll's fraction
@(test)
test_diff_gutter_whole_pixels :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := gfx.scale
	defer gfx.scale = saved

	for scale in ([]f32{1, 1.5}) {
		gfx.scale = scale
		dv: Diff_View
		dv.areas[.Right] = {0, 40, 300, 400}
		dv.scroll_y = 10.3

		offset := gutter_offset(&dv, 0)
		pixels := offset * scale
		testing.expectf(t, pixels == f32(int(pixels)), "at %v, %v px", scale, pixels)
		testing.expect(t, abs(offset - 10.3) < 1 / scale)
	}
}


// A diff of changes edits its file on the right, through the keys: the
// editor there is a view of the file's document, so an editor pane on it
// shows every edit and its edits show there; undo and save work from the diff
// pane, and the diff follows once edits rest, its filler rows keeping both
// sides' lines level
@(test)
test_diff_view_edits_its_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_focus, saved_bindings := g.panes.focused, g.settings.bindings
	defer g.panes.focused, g.settings.bindings = saved_focus, saved_bindings
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	dir := temp_repo(t, "diff-edit", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// "two" changed and "three" removed: a filler row below "TWO"
	write_in(dir, "a.txt", "one\nTWO\nfour\n")
	path := git_full_path("a.txt")
	diff_pane: Pane
	dv := open_diff(&diff_pane, path, .Changes)
	testing.expect(t, diff_editing(dv), "the right side isn't an editor")
	if !diff_editing(dv) do return
	d := dv.editor
	testing.expect_value(t, dv.signature.right, Diff_Source.Editor)
	expect_level(t, dv)

	// An editor pane on the file shares its document; its caret on "four"
	editor := new(Editor)
	editor_open(editor, path)
	editor_pane := Pane{id = 901, content = editor}
	append(&g.panes.open, &editor_pane)
	testing.expect(t, editor.doc == d.doc, "a second document")
	four := buffer.line_start(editor.buf, 2)
	textedit.set_single_selection(editor, {four, four, -1})

	// Typed in the diff pane: a letter, Enter and Backspace at the line's end
	g.panes.focused = &diff_pane
	testing.expect(t, focused_editor() == d, "the keys don't reach the diff's editor")
	tv_key(focused_editor(), sdl.K_END)
	editor_text_input(focused_editor(), "!")
	tv_key(focused_editor(), sdl.K_RETURN)
	tv_key(focused_editor(), sdl.K_BACKSPACE)
	testing.expect_value(t, buffer.text(editor.buf), "one!\nTWO\nfour\n")
	testing.expect_value(t, editor.sels[0].head, four + 1)

	// Both panes modified, one file unsaved
	testing.expect_value(t, session_end_reason(), "a.txt has unsaved changes.")

	// Backspace at the start of the line below the filler joins it with
	// "TWO"; once edits rest the diff and its filler follow
	at := buffer.line_start(d.buf, 2)
	textedit.set_single_selection(d, {at, at, -1})
	tv_key(focused_editor(), sdl.K_BACKSPACE)
	testing.expect_value(t, buffer.text(d.buf), "one!\nTWOfour\n")
	rest_diff(dv)
	testing.expect_value(t, len(dv.rows.hunks), 1)
	expect_level(t, dv)

	// Undo from the diff pane, then an edit in the editor pane shows there
	testing.expect(t, run_command(.Undo), "no undo")
	testing.expect_value(t, buffer.text(d.buf), "one!\nTWO\nfour\n")
	end := buffer.line_end(editor.buf, 1)
	textedit.set_single_selection(editor, {end, end, -1})
	editor_text_input(editor, "?")
	testing.expect_value(t, buffer.text(d.buf), "one!\nTWO?\nfour\n")
	rest_diff(dv)
	testing.expect_value(t, len(dv.rows.hunks), 1)
	expect_level(t, dv)

	// Saved from the diff pane
	testing.expect(t, run_command(.Save), "no save")
	testing.expect_value(t, read_in(dir, "a.txt"), "one!\nTWO?\nfour\n")
	testing.expect(t, !editor_is_modified(editor), "still modified")
}


// Each hunk's lines on the right and what of it is staged, as "lo-hi parts"
@(private = "file")
hunks_of :: proc(dv: ^Diff_View) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for h, k in dv.rows.hunks {
		if k > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%d-%d", h.new_lo, h.new_hi)
		if k < len(dv.changes) do fmt.sbprintf(&sb, " %v", hunk_actions(dv, k))
	}
	return strings.to_string(sb)
}


// A diff of staged changes edits the file too: what is typed there is a change
// not staged, which it can stage, and unstaging a hunk leaves the file and the
// other hunks alone, though lines added above moved it
@(test)
test_staged_diff_edits_its_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-staged", "a.txt", "one\ntwo\nthree\nfour\nfive\n")
	if dir == "" do return
	defer os.remove_all(dir)
	write_in(dir, "a.txt", "one\nTWO\nthree\nfour\nFIVE\n")
	run_git(t, dir, "add", "a.txt")
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	dv := open_diff(&pane, git_full_path("a.txt"), .Staged)
	testing.expect(t, diff_editing(dv), "the right side isn't an editor")
	if !diff_editing(dv) do return
	UNSTAGE :: "bit_set[Hunk_Action_Kind]{Unstage}"
	STAGE :: "bit_set[Hunk_Action_Kind]{Stage}"
	testing.expect_value(t, hunks_of(dv), "1-2 " + UNSTAGE + ", 4-5 " + UNSTAGE)
	testing.expect_value(t, dv.added, 2)

	// Two lines typed at the top: a hunk of their own, not counted as staged
	e := dv.editor
	textedit.set_single_selection(e, {0, 0, -1})
	editor_text_input(e, "zero")
	tv_key(e, sdl.K_RETURN)
	editor_text_input(e, "half")
	tv_key(e, sdl.K_RETURN)
	rest_diff(dv)
	text := "zero\nhalf\none\nTWO\nthree\nfour\nFIVE\n"
	testing.expect_value(t, buffer.text(e.buf), text)
	three := "0-2 " + STAGE + ", 3-4 " + UNSTAGE + ", 6-7 " + UNSTAGE
	testing.expect_value(t, hunks_of(dv), three)
	testing.expect_value(t, dv.added, 2)
	testing.expect(t, hunk_not_staged(dv, 0) && !hunk_not_staged(dv, 1), "which is staged")
	expect_level(t, dv)

	// The last hunk unstaged: only it, and the file stays
	press_hunk(dv, .Unstage, 2)
	git_settle()
	staged := run_git(t, dir, "show", ":a.txt")
	testing.expect_value(t, staged, "one\nTWO\nthree\nfour\nfive")
	testing.expect_value(t, buffer.text(e.buf), text)
	diff_views_frame()
	three = "0-2 " + STAGE + ", 3-4 " + UNSTAGE + ", 6-7 " + STAGE
	testing.expect_value(t, hunks_of(dv), three)

	// What was typed, staged. The arrow isn't there to press
	press_hunk(dv, .Stage, 0)
	press_hunk(dv, .Revert, 0)
	git_settle()
	staged = run_git(t, dir, "show", ":a.txt")
	testing.expect_value(t, staged, "zero\nhalf\none\nTWO\nthree\nfour\nfive")
	testing.expect_value(t, buffer.text(e.buf), text)
}


// A staged diff without its file shows the staged version: the deletion is
// staged, or the file was deleted since, or renamed, its unsaved edits going on
// in an editor of the file
@(test)
test_staged_diff_without_its_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "diff-gone", "a.txt", "one\ntwo\n")
	if dir == "" do return
	defer os.remove_all(dir)
	write_in(dir, "b.txt", "b\n")
	write_in(dir, "gone.txt", "gone\n")
	run_git(t, dir, "add", "-A")
	run_git(t, dir, "commit", "-q", "-m", "second")
	write_in(dir, "a.txt", "one\nTWO\n")
	write_in(dir, "b.txt", "B\n")
	run_git(t, dir, "add", "-A")
	run_git(t, dir, "rm", "-q", "--cached", "gone.txt")
	open_repo(t, dir)
	defer close_repo_panes()

	// The deletion staged, the file still there (untracked now)
	gone_pane: Pane
	gone := open_diff(&gone_pane, git_full_path("gone.txt"), .Staged)
	testing.expect_value(t, gone.signature.right, Diff_Source.Index)
	testing.expect(t, gone.editor == nil && !gone.right.exists, "its deletion isn't shown")
	testing.expect_value(t, gone.removed, 1)

	// Deleted in typo: what is staged, and it can be unstaged
	a_pane: Pane
	a := open_diff(&a_pane, git_full_path("a.txt"), .Staged)
	testing.expect(t, diff_editing(a), "a.txt can't be edited")
	_ = os.remove(git_full_path("a.txt"))
	path_deleted(git_full_path("a.txt"))
	diff_views_frame()
	testing.expect_value(t, a.signature.right, Diff_Source.Index)
	testing.expect(t, a.editor == nil, "it still edits the file")
	testing.expect_value(t, len(a.rows.hunks), 1)
	loads := a.loads
	for _ in 0 ..< 3 do diff_views_frame()
	testing.expect_value(t, a.loads, loads)
	press_hunk(a, .Unstage, 0)
	git_settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo")

	// Renamed with unsaved edits
	b_pane: Pane
	b := open_diff(&b_pane, git_full_path("b.txt"), .Staged)
	testing.expect(t, diff_editing(b), "b.txt can't be edited")
	if !diff_editing(b) do return
	textedit.set_single_selection(b.editor, {0, 0, -1})
	editor_text_input(b.editor, "unsaved ")
	testing.expect_value(t, rename_path(git_full_path("b.txt"), "c.txt"), "")
	wait_for_saves()
	diff_views_frame()
	diff_views_frame()
	testing.expect(t, b.editor == nil, "it still edits the file")
	testing.expect_value(t, b.signature.right, Diff_Source.Index)
	d := document_with_path(git_full_path("c.txt"))
	testing.expect(t, d != nil, "the unsaved edits are gone")
	if d == nil do return
	testing.expect_value(t, buffer.text(&d.text), "unsaved B\n")

	// The pane that keeps them is pane_for_file's own
	kept := pane_with_file(git_full_path("c.txt"))
	if kept != nil do pane_close(kept, ask = false)
}


// The diff's next load, its editor's edits resting
@(private = "file")
rest_diff :: proc(dv: ^Diff_View) {
	diff_views_frame()
	if dv.edited_at != {} {
		dv.edited_at = time.tick_add(dv.edited_at, -DIFF_EDIT_DELAY)
	}
	diff_views_frame()
}


// Each of the editor's lines is level with its row of the diff
@(private = "file")
expect_level :: proc(t: ^testing.T, dv: ^Diff_View, loc := #caller_location) {
	e := dv.editor
	lh := f64(text_line_height(e))
	for line in 0 ..< buffer.line_count(e.buf) {
		row := diff.row_of_line(&dv.rows, line, new_side = true)
		top := text_line_top(e, line)
		if top != f64(row) * lh {
			want := f64(row) * lh
			testing.expectf(t, false, "line %d at %v, its row at %v", line, top, want, loc = loc)
			return
		}
	}
}
