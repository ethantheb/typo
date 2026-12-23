package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "ipc"
import "markdown"
import "mdview"
import "textedit"

// State that outlives what it was about: a scroll past the text's end, places
// kept in a text that changed, what follows a text no view shows, and panes
// kept by a drag or the focus after they closed or left the layout


// `count` lines "line N"
@(private = "file")
numbered_lines :: proc(count: int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= count do fmt.sbprintf(&sb, "line %d\n", i)
	return strings.to_string(sb)
}


// An editor on `text` in the text view, or as rendered Markdown, the caret at
// its start
@(private = "file")
stale_editor :: proc(text: string, rendered := false, loc := #caller_location) -> ^Editor {
	expect_app_state_held(loc)
	g.settings.font_size = 15
	g.settings.line_height = 1.35

	e := new(Editor)
	editor_attach(e)
	editor_init_text(e, transmute([]u8)strings.clone(text))
	append(&e.sels, Selection{0, 0, -1})
	e.view = {0, 0, 400, 300}

	if rendered {
		g.settings.markdown_font_size = 16
		g.settings.markdown_line_height = 1.5
		g.settings.markdown_max_width = 0
		md_env_init()
		e.md = new(markdown.Doc)
		markdown.doc_open(e.md, e.buf)
		markdown.doc_update(e.md, e.buf, max(int), time.Hour)
		mdview.attach(&e.md_view, e, e.md, &TEXT_KIND, .Rendered)
		e.md_view.mdv.caretless = false
	}
	return e
}


@(private = "file")
stale_editor_free :: proc(e: ^Editor) {
	editor_destroy(e)
	free(e)
}


// The text cut to its first `keep` bytes, as a reload does it: without
// scrolling to the caret
@(private = "file")
cut_to :: proc(e: ^Editor, keep: int) {
	edit := textedit.Text_Edit{lo = keep, hi = buffer.length(e.buf)}
	textedit.apply_edits(e, .Other, {edit}, reveal = false)
}


@(private = "file")
expect_scroll_inside :: proc(t: ^testing.T, e: ^Editor, loc := #caller_location) {
	end := max_scroll_y(e)
	testing.expectf(t, e.scroll_y <= end, "scrolled to %v of %v", e.scroll_y, end, loc = loc)
	testing.expectf(t, e.target_y <= end, "scrolls to %v of %v", e.target_y, end, loc = loc)
}


// --- Scroll ------------------------------------------------------------------------

// The scroll keeps within the text while the mouse doesn't reach the view
// (settings, a dialog or the finder open): rows that get shorter, a file that
// does
@(test)
test_scroll_inside_a_covered_view :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	for rendered in ([2]bool{false, true}) {
		e := stale_editor(numbered_lines(2000), rendered)
		defer stale_editor_free(e)
		editor_update(e, interactive = false)
		textedit.scroll_to(e, max_scroll_y(e))

		// Shorter rows, as a smaller font size makes them: the zoom set without
		// its anchor, as the font size is every test's
		if !rendered {
			e.zoom = -3
			testing.expect(t, e.scroll_y > max_scroll_y(e), "the rows aren't shorter")
			editor_update(e, interactive = false)
			expect_scroll_inside(t, e)
			first, _ := text_lines_in_view(e)
			testing.expect(t, text_line_top(e, first) >= e.scroll_y - 1, "no line is in view")
		}

		cut_to(e, len("line 1\nline 2\n"))
		editor_update(e, interactive = false)
		expect_scroll_inside(t, e)
	}
}


// --- Places in the text ------------------------------------------------------------

// A mouse selection goes on from where it began when the text changes under it,
// through its own view (a reload) or another
@(test)
test_drag_follows_the_text :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := stale_editor("one\ntwo\nthree\nfour\n")
	defer stale_editor_free(e)
	other := new(Editor)
	editor_attach(other)
	append(&other.sels, Selection{0, 0, -1})
	view_join(other, e.doc)
	defer stale_editor_free(other)

	// Pressed at the start of "four"
	at := len("one\ntwo\nthree\n")
	textedit.set_single_selection(e, {at, at, -1})
	e.dragging = true
	e.drag_origin = e.sels[0]
	e.drag_corner = {3, 0}

	// A line gone above it
	textedit.apply_edits(other, .Other, {{lo = 0, hi = 4}})
	testing.expect_value(t, e.drag_origin.anchor, at - 4)
	testing.expect_value(t, e.drag_corner, [2]int{2, 0})

	// The rest of the text gone: the drag goes on, and typing after it
	cut_to(e, len("two"))
	testing.expect_value(t, e.drag_corner, [2]int{0, 0})
	editor_drag(e, {0, 0})
	testing.expect_value(t, e.sels[0], Selection{3, 0, -1})
	e.dragging = false
	tv_type(e, "x")
	testing.expect_value(t, buffer.text(e.buf), "x")
}


// Esc in Go to line puts the caret back where its text went, when the file
// changed while the bar was open
@(test)
test_goto_line_put_back_after_a_reload :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.panes.focused
	e := stale_editor(numbered_lines(50))
	defer stale_editor_free(e)
	pane := Pane{content = e}
	g.panes.focused = &pane
	defer {
		goto_line_destroy()
		g.goto_line = {}
		g.panes.focused = saved
	}

	end := buffer.length(e.buf)
	textedit.set_single_selection(e, {end, end, -1})
	testing.expect(t, run_command(.Go_To_Line))
	cut_to(e, len("line 1"))

	event := key_event(sdl.K_ESCAPE)
	goto_line_handle_event(&event)
	testing.expect_value(t, e.sels[0], Selection{6, 6, -1})
	tv_type(e, "!")
	testing.expect_value(t, buffer.text(e.buf), "line 1!")
}


// --- What follows the text ---------------------------------------------------------

@(private = "file")
expect_lines_follow :: proc(t: ^testing.T, e: ^Editor, loc := #caller_location) {
	testing.expect_value(t, len(e.md.lines), buffer.line_count(e.buf), loc = loc)
	testing.expect_value(t, e.md_view.mdv.heights.lines, buffer.line_count(e.buf), loc = loc)
}


// Edits reach the Markdown structure as they are made, in an editor that has no
// frame (hidden, or several keys before the next one): the closing fence typing
// adds too, then Down onto it, and a rename right after an edit
@(test)
test_edits_without_a_frame :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := stale_editor("text\n", rendered = true)
	defer stale_editor_free(e)
	editor_update(e, interactive = false)
	end := buffer.length(e.buf)
	textedit.set_single_selection(e, {end, end, -1})

	for _ in 0 ..< 3 do tv_type(e, "`")
	testing.expect_value(t, buffer.text(e.buf), "text\n```\n```")
	expect_lines_follow(t, e)
	tv_key(e, sdl.K_DOWN)
	testing.expect_value(t, buffer.offset_to_line(e.buf, e.sels[0].head), 2)

	// Renamed to a text file and back, an edit joining the last lines before each
	for name in ([2]string{"notes.txt", "notes.md"}) {
		at := buffer.line_start(e.buf, buffer.line_count(e.buf) - 1)
		textedit.set_single_selection(e, {at, at, -1})
		tv_key(e, sdl.K_BACKSPACE)
		document_set_path(e.doc, name)
		editor_path_changed(e)
		testing.expect_value(t, e.md != nil, is_markdown_path(name))
		tv_type(e, "\n")
	}
	testing.expect_value(t, len(e.md.lines), buffer.line_count(e.buf))
}


// A diff a maximized pane covers doesn't keep frames coming for a scroll it
// can't go on with, nor does an edit whose marks no repository can give
@(test)
test_hidden_views_let_the_loop_sleep :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.panes.open
	g.panes.open = {}
	defer {
		delete(g.panes.open)
		g.panes.open = saved
	}

	dv := Diff_View{status = .Ready, target_y = 100}
	dv.areas[.Right].w = 100
	pane := Pane{content = &dv, visible = true}
	append(&g.panes.open, &pane)
	testing.expect(t, diff_views_busy(), "a scroll in view goes on")
	pane.visible = false
	testing.expect(t, !diff_views_busy(), "a covered diff keeps frames coming")
	dv.status = .Loading
	testing.expect(t, !diff_views_busy(), "a diff without a repository keeps frames coming")

	e := stale_editor("text\n")
	defer stale_editor_free(e)
	e.changes.edited_at = time.tick_now()
	pane.content = e
	testing.expect(t, git_marks_busy())
	git_marks_frame()
	testing.expect(t, !git_marks_busy(), "an edit outside a repository keeps frames coming")
}


// --- Panes -------------------------------------------------------------------------

@(private = "file")
stale_panes_end :: proc(saved: Panes) {
	for len(g.panes.open) > 0 do pane_close(g.panes.open[0], ask = false)
	delete(g.panes.open)
	delete(g.panes.leaving)
	g.panes = saved
}


// A pane of its own allocation on a text, as pane_close frees it
@(private = "file")
stale_pane :: proc(id: u32) -> ^Pane {
	p := new(Pane)
	p^ = {id = id, content = stale_editor("text\n")}
	append(&g.panes.open, p)
	return p
}


// A drag let go over a pane that closed or left the layout since the last frame
// changes nothing
@(test)
test_drop_on_a_pane_that_went :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	for closes in ([2]bool{true, false}) {
		saved := g.panes
		g.panes = {}
		defer stale_panes_end(saved)

		a, b := stale_pane(1), stale_pane(2)
		pane_move(a, {kind = .Fill})
		pane_move(b, {kind = .Split, target = a, side = .Right})

		g.panes.drag.pane = a
		g.panes.drag.active = true
		g.panes.drag.drop = {kind = .Swap, target = b}
		if closes {
			pane_close(b, ask = false)
			testing.expect(t, g.panes.drag.drop.target == nil, "the drop keeps a closed pane")
		} else {
			pane_hide(b)
		}

		drag_mouse(interactive = true)
		testing.expect(t, g.panes.drag.pane == nil, "the drag goes on")
		testing.expect_value(t, len(g.panes.open), closes ? 1 : 2)
		testing.expect(t, pane_shown(a) && g.panes.root.pane == a)
	}
}


// `typo ctl do --pane` on a pane out of view leaves the keys where they were,
// and a pane closed out of view keeps neither them nor the work area
@(test)
test_do_on_a_pane_out_of_view :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.panes
	g.panes = {}
	defer stale_panes_end(saved)
	hidden := stale_pane(1)

	// Nothing focused, then a shown pane maximized
	do_on_hidden(t, "maximize_pane")
	testing.expect(t, g.panes.focused == nil, "a pane out of view has the keys")
	testing.expect(t, g.panes.maximized == nil, "a pane out of view is maximized")

	shown, beside := stale_pane(2), stale_pane(3)
	pane_move(shown, {kind = .Fill})
	pane_move(beside, {kind = .Split, target = shown, side = .Right})
	pane_focus(shown)
	pane_toggle_maximized()
	do_on_hidden(t, "maximize_pane")
	testing.expect(t, g.panes.focused == shown && g.panes.maximized == shown)

	// However it came to have them
	g.panes.focused, g.panes.maximized = hidden, hidden
	pane_close(hidden, ask = false)
	testing.expect(t, g.panes.maximized == nil, "maximizes a closed pane")
	testing.expect(t, g.panes.focused == shown || g.panes.focused == beside)
}


// `do <command>` on pane p1, as a control request
@(private = "file")
do_on_hidden :: proc(t: ^testing.T, command: string) {
	job := new(Control_Job)
	job.args = {cmd = "do", pane = "p1", command = command}
	job.slot = ipc.slot_new()
	slot := job.slot
	defer ipc.slot_release(slot)

	panes_apply(job)
	testing.expect_value(t, ipc.slot_reply(slot).status, ipc.Control_Status.Ok)
}


// A new terminal isn't put beside a focused one that is out of view, which
// would leave it out of view too
@(test)
test_terminal_beside_a_shown_one :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.panes
	g.panes = {}
	defer g.panes = saved

	terminals: [2]Terminal
	shelved := Pane{id = 1, content = &terminals[0]}
	added := Pane{id = 2, content = &terminals[1]}
	shown := Pane{id = 3}
	root := Tile{pane = &shown}
	g.panes.root = &root
	g.panes.focused = &shelved

	testing.expect(t, place_for(&added).target == nil, "beside a terminal out of view")
}
