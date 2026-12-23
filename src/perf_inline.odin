package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "buffer"
import "git"
import "textedit"

// Perf phases on the Git phases' repository (perf_git.odin), after its change
// marks: every change of the large file expanded inline at once, easing open
// with the text in view held still, the caret passing a change's removed
// lines by, the file scrolled with them all open, then all collapsed; a
// diff pane's right side edited beside an editor pane on the same file, each
// showing the other's edits, and the find and go to line bars over it; and a
// change removing a huge number of lines expanded and scrolled through


@(private = "file")
WAIT_LIMIT :: 15 * time.Second

@(private = "file")
inline_perf: struct {
	pane:  ^Pane,
	since: time.Tick,
	top:   int, // the line at the view's top while the changes open
	moved: bool, // it moved meanwhile
}


@(private = "file")
waiting :: proc(done: bool) -> bool {
	return !done && time.tick_since(inline_perf.since) < WAIT_LIMIT
}


// Every gap open to its full height, one for each change with removed lines
@(private = "file")
all_open :: proc(e: ^Editor) -> bool {
	want := 0
	for h in e.changes.hunks {
		if h.old_hi > h.old_lo do want += 1
	}

	for gap in e.gaps.list {
		if gap.rows != gap.target || gap.target <= 0 {
			return false
		}
	}
	return len(e.gaps.list) == want && want > 0
}


// Inline diffs in the large file: all expanded with Ctrl+Shift+', easing open
// while the line at the top stays there; Down passing a change's removed
// lines; Page Down through the file with them open; all collapsed again
phase_inline_diffs :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	ip := &inline_perf

	if frame == 0 {
		step = 0
		ip.pane = open_loaded(git_full_path("big.odin"))
		pane_focus(ip.pane)
		ip.since = time.tick_now()
		return false
	}

	e, is_editor := ip.pane.content.(^Editor)
	if !is_editor {
		check(p, "the large file opens", false)
		return true
	}

	switch step {
	case 0: // its marks, then the view a third of the way down
		if waiting(e.changes.known && len(e.changes.hunks) > 0) {
			return false
		}
		check(p, "the large file has its marks", len(e.changes.hunks) > 100)

		ip.top = buffer.line_count(e.buf) / 3
		lh := f64(text_line_height(e))
		e.scroll_y = f64(ip.top) * lh
		e.target_y = e.scroll_y
		at := buffer.line_start(e.buf, ip.top + 2)
		textedit.set_single_selection(e, {at, at, -1})
		p.mark_frame = frame
		step = 1

	case 1: // all expanded with the keys
		if frame < p.mark_frame + 2 do return false

		perf_press_chord(.APOSTROPHE, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
		check(p, "Ctrl+Shift+' expands every change", e.inline.all)
		ip.since = time.tick_now()
		ip.moved = false
		step = 2

	case 2: // easing open, the top line held still, to their whole height
		top := text_line_top(e, ip.top) - e.scroll_y
		if abs(top) > 0.5 do ip.moved = true
		if waiting(!e.gaps.moving) do return false

		check(p, "every change opens to its whole height", all_open(e))
		check(p, "the line at the top stays while they open", !ip.moved)
		result(p, "every change of the large file open after", ms_since(ip.since), "ms", 1500)

		// The caret above a changed line
		k := first_change_at(&e.changes, ip.top + 10)
		h := e.changes.hunks[k]
		at := buffer.line_start(e.buf, h.new_lo - 1)
		textedit.set_single_selection(e, {at, at, -1})
		e.scroll_y = text_line_top(e, h.new_lo - 3)
		e.target_y = e.scroll_y
		perf_press(sdl.K_DOWN)

		line := buffer.offset_to_line(e.buf, e.sels[0].head)
		r, _ := e.kind.char_rect(e, e.sels[0].head)
		below := f32(text_line_top(e, h.new_lo) - e.scroll_y) + e.view.y
		check(p, "Down passes the removed lines by", line == h.new_lo && r.y == below)
		p.mark_frame = frame
		step = 3

	case 3: // Page Down through the file with every change open
		if frame < p.mark_frame + 150 {
			perf_press(sdl.K_PAGEDOWN)
			return false
		}

		line, _ := text_line_at(e, e.scroll_y)
		check(p, "Page Down scrolls with the changes open", line > ip.top + 1000)

		perf_press_chord(.APOSTROPHE, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
		ip.since = time.tick_now()
		step = 4

	case 4: // all collapsed again
		if waiting(!e.gaps.moving) do return false

		check(p, "Ctrl+Shift+' collapses them all", len(e.gaps.list) == 0)
		pane_close(ip.pane, ask = false)
		ip.pane = nil
		return true
	}
	return false
}


// A window that leaves an editor and a diff beside it less than the find bar's
// full width each
@(private = "file")
BARS_NARROW_WINDOW :: 960


// Whether a bar opened at frame `since` is laid out and the panes are still
@(private = "file")
bar_settled :: proc(frame, since: int) -> bool {
	return frame >= since + 3 && !g.animating
}


// Whether a bar over a diff leaves the pane's header and toolbar clear, and is
// on the pane whole
@(private = "file")
bar_clear :: proc(pane: ^Pane, name: string) -> bool {
	bar, shown := element_rect(clay.ID(name))
	open, laid_out := element_rect(clay.ID("DiffOpen", pane.id))
	if !shown || !laid_out {
		return false
	}

	r := pane.rect
	below := bar.y >= r.y + PANE_HEADER_HEIGHT + DIFF_TOOLBAR && bar.y >= open.y + open.h
	return below && bar.x >= r.x && bar.x + bar.w <= r.x + r.w
}


// A diff pane's right side edited beside an editor pane on the large file:
// typed into, the editor shows it; typed into the editor, the diff shows it;
// both undone, neither left modified. Then the find and go to line bars over
// it, in a wide pane and a narrow one
phase_diff_editing :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) since: int // the frame a bar's step began
	@(static) diff_pane: ^Pane
	@(static) window: [2]i32
	ip := &inline_perf

	if frame == 0 {
		step = 0
		ip.pane = open_loaded(git_full_path("big.odin"))
		git_open_diff("big.odin", .Changes, focus = true, beside = ip.pane)
		diff_pane, _ = perf_diff_view()
		ip.since = time.tick_now()
		return false
	}

	e, is_editor := ip.pane.content.(^Editor)
	_, dv := perf_diff_view()
	if !is_editor || dv == nil {
		check(p, "the large file and its diff open", false)
		return true
	}

	switch step {
	case 0: // the diff's right side an editor of the file
		ready := diff_editing(dv) && dv.signature.right == .Editor && !g.animating
		if waiting(ready) do return false

		check(p, "the diff's right side edits the file", ready)
		if !ready do return true
		check(p, "it shares the editor's document", dv.editor.doc == e.doc)

		// Typed at the top of the diff's side
		pane_focus(diff_pane)
		textedit.set_single_selection(dv.editor, {0, 0, -1})
		perf_type("diff")
		typed := strings.has_prefix(line_of(e, 0), "diff")
		check(p, "typed in the diff, the editor shows it", typed)

		// And typed in the editor
		pane_focus(ip.pane)
		textedit.set_single_selection(e, {0, 0, -1})
		perf_type("editor ")
		first := line_of(dv.editor, 0)
		check(p, "typed in the editor, the diff shows it", strings.has_prefix(first, "editor diff"))
		ip.since = time.tick_now()
		step = 1

	case 1: // the diff follows once edits rest
		followed := dv.signature.right_version == e.buf.version && dv.serial == 0
		if waiting(followed) do return false

		check(p, "the diff follows the edits", followed && dv.rows.hunks[0].new_lo == 0)
		result(p, "the diff after the edits, the rest included", ms_since(ip.since), "ms", 3000)

		// Undone from the diff pane, the editor's edit too
		pane_focus(diff_pane)
		run_command(.Undo)
		run_command(.Undo)
		check(p, "undone from the diff pane", !editor_is_modified(e))
		window = {g.window_w, g.window_h}
		run_command(.Find)
		step, since = 2, frame

	case 2: // the find bar over the text, not the diff's toolbar
		if !bar_settled(frame, since) do return false

		check(p, "the find bar is below the diff's toolbar", bar_clear(diff_pane, "FindBar"))
		run_command(.Go_To_Line)
		step, since = 3, frame

	case 3: // and the go to line bar
		if !bar_settled(frame, since) do return false

		check(p, "the go to line bar is too", bar_clear(diff_pane, "GotoBar"))
		goto_line_close()
		resize_for_check({BARS_NARROW_WINDOW, window.y})
		step, since = 4, frame

	case 4: // both in a pane narrower than the find bar's full width
		if !resized_for_check(p, frame - since) do return false
		if !bar_settled(frame, since + 3) do return false

		check(p, "the diff pane is narrow", diff_pane.rect.w < FIND_FULL_WIDTH)
		check(p, "the find bar fits a narrow diff", bar_clear(diff_pane, "FindBar"))
		run_command(.Go_To_Line)
		step, since = 5, frame

	case 5:
		if !bar_settled(frame, since) do return false

		check(p, "the go to line bar fits a narrow diff", bar_clear(diff_pane, "GotoBar"))
		goto_line_close()
		find_close()
		resize_for_check(window)
		step, since = 6, frame

	case 6:
		if !resized_for_check(p, frame - since) do return false

		pane_close(diff_pane, ask = false)
		pane_close(ip.pane, ask = false)
		ip.pane, diff_pane = nil, nil
		return true
	}
	return false
}


// A diff with a version over DIFF_LARGE_BYTES: the pane says so, and its button
// loads it, frames going on meanwhile
phase_diff_too_large :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) path: string
	ip := &inline_perf

	if frame == 0 {
		step = 0
		line := "a line of a file too large to compare unasked\n"
		text := strings.repeat(line, DIFF_LARGE_BYTES / len(line) + 1, context.temp_allocator)
		path = strings.clone(git_full_path("too-large.txt"))
		_ = os.write_entire_file(path, transmute([]u8)text)
		git_open_diff("too-large.txt", .Untracked, focus = true)
		ip.since = time.tick_now()
		return false
	}

	pane, dv := perf_diff_view()
	if dv == nil {
		check(p, "the diff opens", false)
		delete(path)
		return true
	}

	button := clay.ID("DiffLoadLarge", pane.id)
	switch step {
	case 0:
		_, shown := element_rect(button)
		settled := shown && !g.animating
		if waiting(settled) do return false

		check(p, "the pane says the file is too large", dv.status == .Too_Large && shown)
		click_element(button)
		ip.since = time.tick_now()
		step = 1

	case 1:
		if waiting(dv.status == .Ready) do return false

		check(p, "its button loads the diff", dv.status == .Ready && dv.added > 0)
		result(p, "loading it", ms_since(ip.since), "ms", 3000)

		pane_close(pane, ask = false)
		_ = os.remove(path)
		delete(path)
		return true
	}
	return false
}


// The lines the huge change removes
@(private = "file")
HUGE_REMOVED :: 60_000


@(private = "file")
huge_git :: proc(args: ..string) {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "git")
	append(&all, ..args)
	_, _ = git.run(all[:], g.git.info.workdir, nil, context.temp_allocator)
}


// Whether the status lists the huge change's file
@(private = "file")
huge_listed :: proc() -> bool {
	for area in git.Area {
		_, listed := git.find_entry(&g.git.status, area, "huge.txt")
		if listed do return true
	}
	return false
}


// A file staged with HUGE_REMOVED lines more than it has: expanded with
// Ctrl+', scrolled through its removed lines frame after frame (each frame
// draws only the rows in view), collapsed; then staged no more
phase_inline_huge_change :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	ip := &inline_perf

	if frame == 0 {
		step = 0

		// Staged with the lines, then without them
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "first\n")
		for i in 0 ..< HUGE_REMOVED {
			fmt.sbprintf(&b, "removed line %d of the huge change\n", i)
		}
		strings.write_string(&b, "last\n")
		path := git_full_path("huge.txt")
		_ = os.write_entire_file(path, transmute([]u8)strings.to_string(b))
		huge_git("add", "huge.txt")
		_ = os.write_entire_file(path, "first\nlast\n")

		ip.pane = open_loaded(path)
		pane_focus(ip.pane)
		ip.since = time.tick_now()
		return false
	}

	e: ^Editor
	if ip.pane != nil do e, _ = ip.pane.content.(^Editor)
	if e == nil && step < 4 {
		check(p, "the file opens", false)
		return true
	}

	switch step {
	case 0: // its marks: the one change
		removed := len(e.changes.hunks) == 1 && e.changes.hunks[0].old_hi > HUGE_REMOVED
		known := e.changes.known && removed
		if waiting(known) do return false

		check(p, "the file's change removes the lines", removed)
		if !removed do return true
		textedit.set_single_selection(e, {0, 0, -1})
		perf_press_chord(.APOSTROPHE, sdl.KMOD_LCTRL)
		check(p, "Ctrl+' expands the change", len(e.inline.open) == 1)
		ip.since = time.tick_now()
		step = 1

	case 1: // open to its whole height
		if waiting(!e.gaps.moving) do return false

		check(p, "the change opens to its whole height", all_open(e))
		result(p, "the huge change open after", ms_since(ip.since), "ms", 1500)
		p.mark_frame = frame
		step = 2

	case 2: // a view's height a frame down through the removed lines
		if frame < p.mark_frame + 120 {
			e.scroll_y += f64(e.view.h)
			e.target_y = e.scroll_y
			return false
		}

		line, in_gap := text_line_at(e, e.scroll_y)
		check(p, "the view scrolls through the removed lines", line == 1 && in_gap)

		perf_press_chord(.APOSTROPHE, sdl.KMOD_LCTRL)
		ip.since = time.tick_now()
		step = 3

	case 3: // collapsed, then the file staged no more
		if waiting(!e.gaps.moving) do return false

		check(p, "Ctrl+' collapses it", len(e.gaps.list) == 0)
		pane_close(ip.pane, ask = false)
		ip.pane = nil
		huge_git("rm", "-q", "-f", "--cached", "huge.txt")
		_ = os.remove(git_full_path("huge.txt"))
		git_workspace_changed()
		ip.since = time.tick_now()
		step = 4

	case 4: // the status without it
		if waiting(!huge_listed()) do return false

		check(p, "the status no longer lists the file", !huge_listed())
		return true
	}
	return false
}
