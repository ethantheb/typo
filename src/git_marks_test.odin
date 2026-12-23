package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "textedit"

// Change marks on a repository of their own: lines changed, removed and added
// through the keys, each marked as such; a change reverted as one undo step
// (lines at the file's end with their line break), staged and unstaged through
// the Git worker, its mark saying so, and none for an untracked file. The diff
// loader isn't started, so marks load at once; the worker is


// The marks of the editor's text once its edits rest
@(private = "file")
rest :: proc(e: ^Editor) {
	git_marks_frame()
	if e.changes.edited_at != {} {
		e.changes.edited_at = time.tick_add(e.changes.edited_at, -MARKS_EDIT_DELAY)
	}
	git_marks_frame()
}


@(private = "file")
type_keys :: proc(e: ^Editor, text: string) {
	for i in 0 ..< len(text) {
		editor_text_input(e, text[i:][:1])
	}
}


// Each mark's kind and lines in the editor, as "kind lo-hi" (temp)
@(private = "file")
marks_of :: proc(e: ^Editor) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for h, i in e.changes.hunks {
		if i > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%v %d-%d", change_kind(h), h.new_lo, h.new_hi)
		switch h.parts {
		case {.Staged}:            strings.write_string(&sb, " staged")
		case {.Staged, .Unstaged}: strings.write_string(&sb, " partly")
		}
	}
	return strings.to_string(sb)
}


@(private = "file")
ref_to :: proc(e: ^Editor, hunk: int) -> Change_Ref {
	return {hunk, e.changes.generation}
}


@(test)
test_change_marks_follow_edits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "marks-edits", "a.txt", "one\ntwo\nthree\nfour\nfive\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane, other: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\ntwo\nthree\nfour\nfive\n")
	rest(e)
	testing.expect(t, e.changes.known && e.changes.signature.found, "the file is staged")
	testing.expect_value(t, marks_of(e), "")

	// A letter typed on the first line, the third line deleted, a line added
	// after the last
	type_keys(e, "X")
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_HOME)
	tv_key(e, sdl.K_DOWN, sdl.KMOD_LSHIFT)
	tv_key(e, sdl.K_BACKSPACE)
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_END)
	tv_key(e, sdl.K_RETURN)
	type_keys(e, "six")
	testing.expect_value(t, buffer.text(e.buf), "Xone\ntwo\nfour\nfive\nsix\n")

	// Nothing until the edits rest
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 0-1, Removed 2-2, Added 4-5")

	// The marks under a point beside the line numbers: on a line, and at the
	// boundary removed lines were at
	e.view = {0, 0, 400, 300}
	e.gutter_w = 40
	lh := f32(text_line_height(e))
	testing.expect_value(t, change_at(e, {38, lh / 2}), 0)
	testing.expect_value(t, change_at(e, {38, 2 * lh}), 1)
	testing.expect_value(t, change_at(e, {38, 4.5 * lh}), 2)
	testing.expect_value(t, change_at(e, {38, 1.5 * lh}), -1)
	testing.expect_value(t, change_at(e, {10, lh / 2}), -1)

	// The removed line put back as one undo step, left unsaved
	git_change_revert(e, ref_to(e, 1))
	testing.expect_value(t, buffer.text(e.buf), "Xone\ntwo\nthree\nfour\nfive\nsix\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 0-1, Added 5-6")
	textedit.undo(e)
	testing.expect_value(t, buffer.text(e.buf), "Xone\ntwo\nfour\nfive\nsix\n")

	// A revert asked for against marks of older text does nothing
	stale := ref_to(e, 0)
	type_keys(e, "Y")
	typed := buffer.text(e.buf)
	git_change_revert(e, stale)
	testing.expect_value(t, buffer.text(e.buf), typed)

	// An untracked file has none
	_ = os.write_entire_file(fmt.tprintf("%s%cnew.txt", dir, os.Path_Separator), "new\n")
	n := open_repo_editor(&other, git_full_path("new.txt"), "new\nlines\n")
	rest(n)
	testing.expect(t, n.changes.known && !n.changes.signature.found, "untracked")
	testing.expect_value(t, marks_of(n), "")
}


// Lines removed or added at the end of a file without a last line break go
// back with the line break before them
@(test)
test_change_marks_at_the_end :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "marks-end", "a.txt", "a\nb\nc")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "a\nb\nc")
	textedit.set_single_selection(e, {5, 5, -1})
	tv_key(e, sdl.K_BACKSPACE)
	tv_key(e, sdl.K_BACKSPACE)
	testing.expect_value(t, buffer.text(e.buf), "a\nb")
	rest(e)
	testing.expect_value(t, marks_of(e), "Removed 2-2")

	git_change_revert(e, ref_to(e, 0))
	testing.expect_value(t, buffer.text(e.buf), "a\nb\nc")
	rest(e)
	testing.expect_value(t, marks_of(e), "")

	// A line added at the end
	textedit.set_single_selection(e, {5, 5, -1})
	tv_key(e, sdl.K_RETURN)
	type_keys(e, "d")
	rest(e)
	testing.expect_value(t, marks_of(e), "Added 3-4")
	git_change_revert(e, ref_to(e, 0))
	testing.expect_value(t, buffer.text(e.buf), "a\nb\nc")
}


// Staging a change puts only it in the index, and unstaging takes only it out:
// its mark stays, saying which it is, until it is committed. One changed again
// after it was staged is partly staged: it goes back to the staged version, or
// is staged whole
@(test)
test_change_marks_stage :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "marks-stage", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\nTWO\nthree\nfour\nfive\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5")

	git_change_stage(e, ref_to(e, 1))
	git_settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo\nthree\nfour\nfive")
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5 staged")
	testing.expect_value(t, change_title(e, 1), "Added lines, staged")

	// Nothing of it to revert or stage
	git_change_revert(e, ref_to(e, 1))
	testing.expect_value(t, buffer.text(e.buf), "one\nTWO\nthree\nfour\nfive\n")

	// Typed in it: partly staged, reverted to what is staged
	end := buffer.line_end(e.buf, 4)
	textedit.set_single_selection(e, {end, end, -1})
	type_keys(e, "!")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5 partly")
	git_change_revert(e, ref_to(e, 1))
	testing.expect_value(t, buffer.text(e.buf), "one\nTWO\nthree\nfour\nfive\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5 staged")

	// Typed again and staged whole
	textedit.set_single_selection(e, {end, end, -1})
	type_keys(e, "?")
	rest(e)
	git_change_stage(e, ref_to(e, 1))
	git_settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo\nthree\nfour\nfive?")

	// The other staged too, then only it unstaged
	git_marks_frame()
	git_change_stage(e, ref_to(e, 0))
	git_settle()
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "Modified 1-2 staged, Added 4-5 staged")
	git_change_unstage(e, ref_to(e, 0))
	git_settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo\nthree\nfour\nfive?")
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5 staged")

	// Committed: its mark goes
	run_git(t, dir, "commit", "-q", "-m", "second")
	git_marks_follow_status()
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "Modified 1-2")
}


// A line staged, then put back in the file: what is staged would be committed,
// so it is marked, and either version can be taken
@(test)
test_change_marks_staged_then_undone :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "marks-undone", "a.txt", "one\ntwo\nthree\n")
	if dir == "" do return
	defer os.remove_all(dir)
	write_in(dir, "a.txt", "one\nTWO\nthree\n")
	run_git(t, dir, "add", "a.txt")
	write_in(dir, "a.txt", "one\ntwo\nTHREE\n")
	open_repo(t, dir)
	defer close_repo_panes()

	// Beside another change, only the lines that differ are marked
	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\ntwo\nTHREE\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 2-3 partly")

	textedit.set_single_selection(e, {8, 13, -1})
	type_keys(e, "three")
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo\nthree\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 1-2 partly")

	git_change_unstage(e, ref_to(e, 0))
	git_settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo\nthree")
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "")
}
