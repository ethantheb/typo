package editor

import "core:os"
import "core:sync"
import "core:testing"

import "buffer"
import "gfx"
import "git"
import "textedit"

// The diff view on a repository of its own: its hunks, reverting one in the
// file on disk (the line breaks at the file's end too) and in an open editor
// (one undo step, left unsaved), and staging one through the Git worker. The
// diff loader isn't started, so loads run at once; the worker is


// A diff pane on a file, loaded
@(private = "file")
open_diff :: proc(pane: ^Pane, path: string, area: git.Area) -> ^Diff_View {
	dv := new(Diff_View)
	diff_view_open(dv, path, area)
	pane^ = {id = 900, content = dv}
	append(&g.panes.open, pane)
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
	dv.stale = true
	diff_views_frame()
	testing.expect_value(t, len(dv.rows.hunks), 1)
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "one\ntwo\nthree\nfour")

	// A file changed since the diff read it isn't touched
	write_in(dir, "a.txt", "one\nTWO\nthree\nfour")
	dv.stale = true
	diff_views_frame()
	write_in(dir, "a.txt", "changed meanwhile\n")
	press_hunk(dv, .Revert, 0)
	testing.expect_value(t, read_in(dir, "a.txt"), "changed meanwhile\n")
	dialog_close()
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
	text := string(buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf)))
	testing.expect_value(t, text, "one\r\ntwo\r\nthree\r\nfour\r\n")
	testing.expect(t, buffer.is_modified(&e.buf))
	testing.expect_value(t, read_in(dir, "a.txt"), "one\r\ntwo\r\nthree\r\n")

	textedit.undo(e)
	text = string(buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf)))
	testing.expect_value(t, text, "one\r\nTWO\r\nthree\r\nfour\r\n")

	// A revert pressed against an older version of the text does nothing
	textedit.take_changes(e)
	press_hunk(dv, .Revert, 0)
	text = string(buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf)))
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

	// The diff of staged changes unstages it again
	staged_pane: Pane
	sv := open_diff(&staged_pane, git_full_path("a.txt"), .Staged)
	testing.expect_value(t, len(sv.rows.hunks), 1)
	press_hunk(sv, .Unstage, 0)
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
