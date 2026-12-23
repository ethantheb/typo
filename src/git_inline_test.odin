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

// Inline diffs on a repository of their own, through the keys: changes
// expanded and collapsed with their chords, their removed lines in gaps the
// text view lays out around (never text: the caret passes them by), the gaps
// opening without moving what is in view, and following edits at their edges


// The marks of the editor's text once its edits rest
@(private = "file")
rest :: proc(e: ^Editor) {
	git_marks_frame()
	if e.changes.edited_at != {} {
		e.changes.edited_at = time.tick_add(e.changes.edited_at, -MARKS_EDIT_DELAY)
	}
	git_marks_frame()
}


// Frames of the text view until its gaps hold still (at most a few seconds'
// worth)
@(private = "file")
settle :: proc(e: ^Editor) -> (frames: int) {
	e.kind.frame_begin(e)
	for e.gaps.moving && frames < 300 {
		e.kind.frame_begin(e)
		frames += 1
	}
	return
}


// The gaps as "line:rows" (temp)
@(private = "file")
gaps_of :: proc(e: ^Editor) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for gap in e.gaps.list {
		append(&parts, fmt_gap(gap))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}


@(private = "file")
fmt_gap :: proc(gap: Text_Gap) -> string {
	return fmt.tprintf("%d:%v", gap.line, gap.rows)
}


@(private = "file")
chord :: proc(scancode: sdl.Scancode, mod: sdl.Keymod = sdl.KMOD_LCTRL) -> bool {
	return press_chord_now(scancode, mod)
}


@(test)
test_inline_diff_through_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_dt, saved_smooth, saved_focus := g.dt, g.settings.smooth_scroll, g.panes.focused
	saved_bindings := g.settings.bindings
	defer {
		g.dt, g.settings.smooth_scroll, g.panes.focused = saved_dt, saved_smooth, saved_focus
		g.settings.bindings = saved_bindings
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	g.dt = 1.0 / 60
	g.settings.smooth_scroll = true

	text := "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n"
	dir := temp_repo(t, "inline-keys", "a.txt", text)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), text)
	editor_attach(e)
	g.panes.focused = &pane
	e.view = {0, 0, 400, 300}
	e.char_w = 8
	rest(e)

	// "two" changed, "four" deleted
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_END)
	tv_type(e, "!")
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_DOWN)
	tv_key(e, sdl.K_HOME)
	tv_key(e, sdl.K_DOWN, sdl.KMOD_LSHIFT)
	tv_key(e, sdl.K_BACKSPACE)
	rest(e)
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo!\nthree\nfive\nsix\nseven\neight\n")
	testing.expect_value(t, len(e.changes.hunks), 2)
	settle(e)
	testing.expect_value(t, gaps_of(e), "")

	// Ctrl+Shift+' expands every change: each one's removed lines open above
	// it, easing, and end at their whole height
	lh := f64(text_line_height(e))
	testing.expect(t, chord(.APOSTROPHE, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT), "nothing expanded")
	e.kind.frame_begin(e)
	testing.expect(t, e.gaps.moving, "the gaps open at once")
	frames := settle(e)
	testing.expect(t, frames > 3, "the gaps opened in a frame")
	testing.expect_value(t, gaps_of(e), "1:1, 3:1")
	testing.expect_value(t, text_line_top(e, 1), 2 * lh)
	testing.expect_value(t, text_line_top(e, 3), 5 * lh)

	// The caret on "three" goes down to "five", passing the removed line by,
	// and is drawn below it
	at_three := buffer.line_start(e.buf, 2)
	textedit.set_single_selection(e, {at_three, at_three, -1})
	tv_key(e, sdl.K_DOWN)
	testing.expect_value(t, buffer.offset_to_line(e.buf, e.sels[0].head), 3)
	r, _ := e.kind.char_rect(e, e.sels[0].head)
	testing.expect_value(t, f64(r.y), 5 * lh)

	// A press in a gap puts the caret on the line below it
	offset := e.kind.offset_at(e, {100, f32(4.5 * lh)})
	testing.expect_value(t, buffer.offset_to_line(e.buf, offset), 3)

	// Enter at the start of "five" keeps the removed line above it; Backspace
	// there joins the lines and takes the gap along; undo puts it back
	tv_key(e, sdl.K_HOME)
	tv_key(e, sdl.K_RETURN)
	testing.expect_value(t, gaps_of(e), "1:1, 4:1")
	tv_key(e, sdl.K_BACKSPACE)
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo!\nthree\nfive\nsix\nseven\neight\n")
	tv_key(e, sdl.K_BACKSPACE)
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo!\nthreefive\nsix\nseven\neight\n")
	testing.expect_value(t, gaps_of(e), "1:1, 2:1")
	textedit.undo(e)
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo!\nthree\n\nfive\nsix\nseven\neight\n")
	testing.expect_value(t, gaps_of(e), "1:1, 4:1")
	textedit.undo(e)
	testing.expect_value(t, buffer.text(e.buf), "one\ntwo!\nthree\nfive\nsix\nseven\neight\n")
	testing.expect_value(t, gaps_of(e), "1:1, 3:1")

	// Typing on a changed line keeps it expanded once new marks land
	at_two := buffer.line_end(e.buf, 1)
	textedit.set_single_selection(e, {at_two, at_two, -1})
	tv_type(e, "?")
	rest(e)
	settle(e)
	testing.expect_value(t, gaps_of(e), "1:1, 3:1")

	// Ctrl+' on the changed line collapses it alone: it closes, easing
	testing.expect(t, chord(.APOSTROPHE), "no change at the caret")
	e.kind.frame_begin(e)
	testing.expect(t, e.gaps.moving, "the gap closes at once")
	settle(e)
	testing.expect_value(t, gaps_of(e), "3:1")
	testing.expect(t, !e.inline.all, "all still expanded")

	// And expands it again
	testing.expect(t, chord(.APOSTROPHE), "no change at the caret")
	settle(e)
	testing.expect_value(t, gaps_of(e), "1:1, 3:1")

	// Ctrl+Shift+' collapses them all
	testing.expect(t, chord(.APOSTROPHE, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT), "no changes")
	settle(e)
	testing.expect_value(t, gaps_of(e), "")
}


// A change opening above the view's top moves the scroll with it, so what is
// in view doesn't move; one below leaves it as it was
@(test)
test_inline_diff_keeps_the_view :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_dt, saved_smooth := g.dt, g.settings.smooth_scroll
	defer g.dt, g.settings.smooth_scroll = saved_dt, saved_smooth
	g.dt = 1.0 / 60
	g.settings.smooth_scroll = true

	lines := make([dynamic]u8, context.temp_allocator)
	for i in 0 ..< 200 {
		append(&lines, ..transmute([]u8)fmt.tprintf("line %d\n", i))
	}
	text := string(lines[:])
	dir := temp_repo(t, "inline-view", "a.txt", text)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), text)
	editor_attach(e)
	e.view = {0, 0, 400, 300}
	e.char_w = 8
	rest(e)

	// Lines 10 to 14 deleted, line 150 changed
	from := buffer.line_start(e.buf, 10)
	to := buffer.line_start(e.buf, 15)
	textedit.set_single_selection(e, {from, to, -1})
	tv_key(e, sdl.K_BACKSPACE)
	at := buffer.line_end(e.buf, 145)
	textedit.set_single_selection(e, {at, at, -1})
	tv_type(e, "!")
	rest(e)
	testing.expect_value(t, len(e.changes.hunks), 2)

	// Line 100 at the top, the caret on it
	lh := f64(text_line_height(e))
	textedit.scroll_to(e, 100 * lh)
	at = buffer.line_start(e.buf, 100)
	textedit.set_single_selection(e, {at, at, -1})
	settle(e)

	inline_toggle_all(e)
	e.kind.frame_begin(e)
	for frame := 0; e.gaps.moving && frame < 300; frame += 1 {
		top := text_line_top(e, 100) - e.scroll_y
		testing.expectf(t, abs(top) < 1e-6, "line 100 moved to %v", top)
		if abs(top) >= 1e-6 do break
		e.kind.frame_begin(e)
	}
	testing.expect_value(t, gaps_of(e), "10:5, 145:1")
	testing.expect(t, abs(text_line_top(e, 100) - e.scroll_y) < 1e-6, "line 100 moved")
	testing.expect_value(t, e.target_y, e.scroll_y)
}


// A press on a change's mark expands it, and another collapses it, on its lines
// or on the removed ones shown above them
@(test)
test_inline_diff_through_the_mark :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.smooth_scroll
	defer g.settings.smooth_scroll = saved
	g.settings.smooth_scroll = false

	dir := temp_repo(t, "inline-mark", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// "TWO" staged: its change opens as one that isn't staged does
	write_in(dir, "a.txt", "one\nTWO\nthree\nfour\n")
	run_git(t, dir, "add", "a.txt")
	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\nTWO\nthree\nFOUR\n")
	e.view = {0, 0, 400, 300}
	e.gutter_w = 40
	e.char_w = 8
	rest(e)
	testing.expect_value(t, len(e.changes.hunks), 2)

	lh := f32(text_line_height(e))
	press := e.kind.press
	testing.expect(t, press(e, {38, 1.5 * lh}, {}, 1), "the press goes to the text")
	settle(e)
	testing.expect_value(t, gaps_of(e), "1:1")
	testing.expect(t, !g.menu.open, "the press opened a menu")

	testing.expect(t, press(e, {38, 4.5 * lh}, {}, 1), "the press goes to the text")
	settle(e)
	testing.expect_value(t, gaps_of(e), "1:1, 3:1")

	// On the removed line, then on the changed one
	press(e, {38, 1.5 * lh}, {}, 1)
	settle(e)
	testing.expect_value(t, gaps_of(e), "3:1")
	press(e, {38, 4.5 * lh}, {}, 1)
	settle(e)
	testing.expect_value(t, gaps_of(e), "")

	// Beside no change, it goes to the text
	testing.expect(t, !press(e, {38, 0.5 * lh}, {}, 1), "a press beside no change")
}


// Lines removed at the end of a file without a last line break: Show or hide
// change at the file's end expands them
@(test)
test_inline_diff_of_lines_removed_at_the_end :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved, saved_focus := g.settings.smooth_scroll, g.panes.focused
	saved_bindings := g.settings.bindings
	defer {
		g.settings.smooth_scroll, g.panes.focused = saved, saved_focus
		g.settings.bindings = saved_bindings
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	g.settings.smooth_scroll = false

	dir := temp_repo(t, "inline-end", "a.txt", "one\ntwo\nthree\nfour")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\ntwo")
	editor_attach(e)
	g.panes.focused = &pane
	e.view = {0, 0, 400, 300}
	e.char_w = 8
	rest(e)
	testing.expect_value(t, len(e.changes.hunks), 1)

	// Ctrl+' with the caret at the end of the file
	at := buffer.length(e.buf)
	textedit.set_single_selection(e, {at, at, -1})
	testing.expect(t, chord(.APOSTROPHE), "no Show or hide change")
	settle(e)
	testing.expect_value(t, gaps_of(e), "2:2")
	if len(e.changes.hunks) == 1 {
		testing.expect(t, inline_is_open(e, e.changes.hunks[0]), "not expanded")
	}
}


// Marks found for the text as it was a moment ago land after an Enter above
// an expanded change (the loader was at work while the user typed): the change
// stays expanded, and stays so once the marks of the text as it is land
@(test)
test_inline_diff_stays_open_through_late_marks :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.smooth_scroll
	defer g.settings.smooth_scroll = saved
	g.settings.smooth_scroll = false

	dir := temp_repo(t, "inline-late", "a.txt", "one\ntwo\nthree\nfour\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\ntwo\nTHREE\nfour\n")
	editor_attach(e)
	e.view = {0, 0, 400, 300}
	e.char_w = 8
	rest(e)
	inline_toggle(e, 0)
	settle(e)
	testing.expect_value(t, gaps_of(e), "2:1")

	// Enter at the top while marks of the text before it come in
	textedit.set_single_selection(e, {0, 0, -1})
	tv_key(e, sdl.K_RETURN)
	e.changes.generation += 1
	settle(e)
	testing.expect_value(t, gaps_of(e), "3:1")

	// Then the marks of the text as it is
	rest(e)
	settle(e)
	testing.expect_value(t, len(e.changes.hunks), 2)
	testing.expect_value(t, gaps_of(e), "3:1")

	// Collapsed on its line while the marks are behind (their line for it is
	// the one above): once they are of the text
	textedit.set_single_selection(e, {0, 0, -1})
	tv_key(e, sdl.K_RETURN)
	line_4 := buffer.line_start(e.buf, 4)
	textedit.set_single_selection(e, {line_4, line_4, -1})
	testing.expect(t, inline_toggle_at_caret(e), "no change to collapse")
	settle(e)
	testing.expect_value(t, gaps_of(e), "4:1")
	rest(e)
	settle(e)
	testing.expect_value(t, gaps_of(e), "")
}
