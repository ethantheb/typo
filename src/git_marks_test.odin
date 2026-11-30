package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "git"
import "process"
import "textedit"

// Change marks on a repository of their own: lines changed, removed and added
// through the keys, each marked as such; a change reverted as one undo step
// (lines at the file's end with their line break), staged through the Git
// worker, and none for an untracked file. The diff loader isn't started, so
// marks load at once; the worker is


// A temp repository with `name` committed holding `text`, or "" without git
@(private = "file")
temp_repo :: proc(t: ^testing.T, tag, name, text: string) -> string {
	if process.find_executable("git", context.temp_allocator) == "" do return ""

	tmp := os.temp_directory(context.temp_allocator) or_else "."
	dir := fmt.tprintf("%s%ctypo-marks-%s-%d", tmp, os.Path_Separator, tag, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)

	run_git(t, dir, "init", "-q", "-b", "main")
	run_git(t, dir, "config", "user.name", "Typo Test")
	run_git(t, dir, "config", "user.email", "test@example.com")
	run_git(t, dir, "config", "core.autocrlf", "false")
	_ = os.write_entire_file(fmt.tprintf("%s%c%s", dir, os.Path_Separator, name), text)
	run_git(t, dir, "add", name)
	run_git(t, dir, "commit", "-q", "-m", "first")
	return dir
}


@(private = "file")
run_git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "git")
	append(&all, ..args)

	code, output := git.run(all[:], dir, nil, context.temp_allocator)
	testing.expectf(t, code == 0, "git %v: %s", args, output, loc = loc)
	return output
}


// Starts the Git worker on a folder and waits for its status
@(private = "file")
open_repo :: proc(t: ^testing.T, dir: string) {
	git_init()
	git_open_folder(dir)
	for i := 0; i < 1000 && !(git_available() && g.git.loaded); i += 1 {
		git_frame()
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, git_available(), "the repository opens")
}


// Waits for the worker to finish what it was asked, taking its events
@(private = "file")
settle :: proc() {
	for i := 0; i < 1000; i += 1 {
		git_frame()
		if !git_busy() do break
		time.sleep(5 * time.Millisecond)
	}
	git_frame()
}


// An editor pane on a file with its text, as if opened
@(private = "file")
open_editor :: proc(pane: ^Pane, path, text: string) -> ^Editor {
	e := new(Editor)
	buffer.buffer_init(&e.buf, transmute([]u8)strings.clone(text))
	e.status = .Text
	e.kind = &TEXT_KIND
	e.path = strings.clone(path)
	append(&e.sels, Selection{0, 0, -1})

	pane^ = {id = 910, content = e}
	append(&g.panes.open, pane)
	return e
}


@(private = "file")
close_all :: proc() {
	for p in g.panes.open {
		if e, is_editor := p.content.(^Editor); is_editor {
			editor_destroy(e)
			free(e)
		}
	}
	clear(&g.panes.open)
	delete(g.panes.open)
	g.panes = {}
	git_destroy()
}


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
press :: proc(e: ^Editor, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	editor_handle_key(e, {key = key, mod = mod})
}


@(private = "file")
type_keys :: proc(e: ^Editor, text: string) {
	for i in 0 ..< len(text) {
		editor_text_input(e, text[i:][:1])
	}
}


@(private = "file")
text_of :: proc(e: ^Editor) -> string {
	return string(buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf)))
}


// Each mark's kind and lines in the editor, as "kind lo-hi" (temp)
@(private = "file")
marks_of :: proc(e: ^Editor) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for h, i in e.changes.hunks {
		if i > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%v %d-%d", change_kind(h), h.new_lo, h.new_hi)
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
	dir := temp_repo(t, "edits", "a.txt", "one\ntwo\nthree\nfour\nfive\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_all()

	pane, other: Pane
	e := open_editor(&pane, git_full_path("a.txt"), "one\ntwo\nthree\nfour\nfive\n")
	rest(e)
	testing.expect(t, e.changes.known && e.changes.signature.found, "the file is staged")
	testing.expect_value(t, marks_of(e), "")

	// A letter typed on the first line, the third line deleted, a line added
	// after the last
	type_keys(e, "X")
	press(e, sdl.K_DOWN)
	press(e, sdl.K_DOWN)
	press(e, sdl.K_HOME)
	press(e, sdl.K_DOWN, sdl.KMOD_LSHIFT)
	press(e, sdl.K_BACKSPACE)
	press(e, sdl.K_DOWN)
	press(e, sdl.K_END)
	press(e, sdl.K_RETURN)
	type_keys(e, "six")
	testing.expect_value(t, text_of(e), "Xone\ntwo\nfour\nfive\nsix\n")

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
	testing.expect_value(t, text_of(e), "Xone\ntwo\nthree\nfour\nfive\nsix\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 0-1, Added 5-6")
	textedit.undo(e)
	testing.expect_value(t, text_of(e), "Xone\ntwo\nfour\nfive\nsix\n")

	// A revert asked for against marks of older text does nothing
	stale := ref_to(e, 0)
	type_keys(e, "Y")
	typed := strings.clone(text_of(e), context.temp_allocator)
	git_change_revert(e, stale)
	testing.expect_value(t, text_of(e), typed)

	// An untracked file has none
	_ = os.write_entire_file(fmt.tprintf("%s%cnew.txt", dir, os.Path_Separator), "new\n")
	n := open_editor(&other, git_full_path("new.txt"), "new\nlines\n")
	rest(n)
	testing.expect(t, n.changes.known && !n.changes.signature.found, "untracked")
	testing.expect_value(t, marks_of(n), "")
}


// Lines removed or added at the end of a file without a last line break go
// back with the line break before them
@(test)
test_change_marks_at_the_end :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "end", "a.txt", "a\nb\nc")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_all()

	pane: Pane
	e := open_editor(&pane, git_full_path("a.txt"), "a\nb\nc")
	textedit.set_single_selection(e, {5, 5, -1})
	press(e, sdl.K_BACKSPACE)
	press(e, sdl.K_BACKSPACE)
	testing.expect_value(t, text_of(e), "a\nb")
	rest(e)
	testing.expect_value(t, marks_of(e), "Removed 2-2")

	git_change_revert(e, ref_to(e, 0))
	testing.expect_value(t, text_of(e), "a\nb\nc")
	rest(e)
	testing.expect_value(t, marks_of(e), "")

	// A line added at the end
	textedit.set_single_selection(e, {5, 5, -1})
	press(e, sdl.K_RETURN)
	type_keys(e, "d")
	rest(e)
	testing.expect_value(t, marks_of(e), "Added 3-4")
	git_change_revert(e, ref_to(e, 0))
	testing.expect_value(t, text_of(e), "a\nb\nc")
}


// Staging a change puts only it in the index; the new status takes its mark
// away
@(test)
test_change_marks_stage :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "stage", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_all()

	pane: Pane
	e := open_editor(&pane, git_full_path("a.txt"), "one\nTWO\nthree\nfour\nfive\n")
	rest(e)
	testing.expect_value(t, marks_of(e), "Modified 1-2, Added 4-5")

	git_change_stage(e, ref_to(e, 1))
	settle()
	testing.expect_value(t, run_git(t, dir, "show", ":a.txt"), "one\ntwo\nthree\nfour\nfive")
	git_marks_frame()
	testing.expect_value(t, marks_of(e), "Modified 1-2")
}
