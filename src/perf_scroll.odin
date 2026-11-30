package editor

import "core:math"

import "gfx"
import "term"

// Perf phases: a touchpad's scrolling, fractions of a notch many times a second
// (the system's momentum included). An editor follows it exactly, spread over a
// few frames; a terminal scrolls as many rows as the fractions add up to, not a
// notch's worth per frame


@(private = "file")
TOUCHPAD_STROKE :: 0.25 // notches in each frame's input
@(private = "file")
TOUCHPAD_FRAMES :: 12   // frames of input


// An editor scrolls exactly as far as the touchpad went, and not all at once
phase_touchpad_editor :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	@(static) start: f64
	@(static) spread: bool
	@(static) mark: int
	e := focused_editor()
	if e == nil {
		check(p, "an editor is open for the touchpad", false)
		return true
	}

	switch {
	case frame == 0:
		mouse = g.mouse_pos
		g.mouse_pos = {e.view.x + e.view.w / 2, e.view.y + e.view.h / 2}
		e.target_y = 0
		e.scroll_y = 0
		e.glide = {}
		spread = false
		mark = 0

	case frame == 1:
		start = e.scroll_y

	case frame <= TOUCHPAD_FRAMES + 1:
		// The first frame's input went partly in that frame, the rest after
		if frame == 3 {
			step := f64(TOUCHPAD_STROKE * WHEEL_LINES) * e.kind.scroll_step(e)
			moved := e.scroll_y - start
			spread = moved > 0 && moved < step
		}
		touchpad_input()

	case e.glide != {} && frame < TOUCHPAD_FRAMES + 2000:
		// Until it has all gone (frames are short here: about a millisecond)

	case mark == 0:
		total := f64(TOUCHPAD_STROKE * TOUCHPAD_FRAMES * WHEEL_LINES) * e.kind.scroll_step(e)
		went := e.scroll_y - start
		check(p, "a touchpad scrolls an editor exactly as far", abs(went - total) < 1)
		check(p, "spread over frames", spread)
		check(p, "and its target with it", e.target_y == e.scroll_y)

		// A notch with the settings changed: no easing, 5 lines
		g.settings.smooth_scroll = false
		g.settings.scroll_lines = 5
		g.wheel = {0, -1}
		g.wheel_precise = false
		start = e.scroll_y
		mark = frame

	case:
		went := e.scroll_y - start
		lines_5 := abs(went - 5 * e.kind.scroll_step(e)) < 0.5
		check(p, "with smooth scrolling off, a notch goes at once, its lines", lines_5)

		g.settings.smooth_scroll = g.settings.user.smooth_scroll
		g.settings.scroll_lines = g.settings.user.scroll_lines
		g.mouse_pos = mouse
		return true
	}
	return false
}


// A terminal's history scrolls smoothly: a touchpad's part rows go as a shift
// of the grid, with the row below it showing, and add up to the rows it went;
// wheel notches ease, and at the bottom the view rests on whole rows
phase_touchpad_terminal :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	@(static) start: u64
	@(static) spread, below, eased: bool
	@(static) mark: int
	t := focused_terminal()
	if t == nil {
		check(p, "a terminal is open for the touchpad", false)
		return true
	}

	switch {
	case frame == 0:
		mouse = g.mouse_pos
		g.mouse_pos = {t.view.x + t.view.w / 2, t.view.y + t.view.h / 2}
		term.terminal_scroll_viewport(t.session.vt, {tag = .Bottom})
		t.wheel_rest = 0
		t.scroll_to = 0
		spread, below, eased = false, false, false
		mark = 0

	case frame == 1:
		start = scrollbar_offset(t)

	case frame <= TOUCHPAD_FRAMES + 1:
		// After the first frame's input, the grid is shifted part of a row
		if frame == 3 {
			spread = t.scroll_frac > 0 && t.scroll_to != 0
		}
		if frame == 5 do below = len(t.rows) == t.grid_rows + 1
		g.wheel = {0, TOUCHPAD_STROKE}
		g.wheel_precise = true

	case mark == 0 && t.scroll_to != 0 && frame < TOUCHPAD_FRAMES + 2000:
		// Until it has all gone (frames are short here: about a millisecond)

	case mark == 0:
		rows := int(math.round(TOUCHPAD_STROKE * TOUCHPAD_FRAMES * WHEEL_LINES))
		went := int(start) - int(scrollbar_offset(t))
		check(p, "a touchpad scrolls a terminal as many rows as it went", went == rows)
		check(p, "part rows shift the grid as it goes", spread)
		check(p, "with the row below it showing", below)
		check(p, "and it ends on a whole row", abs(t.scroll_frac) < 0.01)

		// Back down with the wheel, further than the bottom
		mark = frame
		g.wheel = {0, -4}
		g.wheel_precise = false

	case frame == mark + 1:
		_, at_bottom := term.session_view_offset(&t.session)
		eased = !at_bottom && t.scroll_to > 0

	case t.scroll_to != 0 && frame < mark + 2000:

	case:
		_, at_bottom := term.session_view_offset(&t.session)
		check(p, "wheel notches ease through the history", eased)
		check(p, "and stop at the bottom on whole rows", at_bottom && t.scroll_frac == 0)
		check(p, "without the row below", len(t.rows) == t.grid_rows)

		g.mouse_pos = mouse
		return true
	}
	return false
}


// A terminal's scroll bar: hidden at the bottom with the pointer away, shown
// on hover; a press on its track's top takes the view up there and dragging to
// its bottom brings it back, without selecting text. Needs the history the
// touchpad phase scrolled through
phase_terminal_scrollbar :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	@(static) track: gfx.Rect
	t := focused_terminal()
	if t == nil {
		check(p, "a terminal is open for its scroll bar", false)
		return true
	}

	switch frame {
	case 0:
		// The pointer away, the view at the bottom
		mouse = g.mouse_pos
		g.mouse_pos = {t.area.x - 40, t.area.y + t.area.h / 2}
		term.terminal_scroll_viewport(t.session.vt, {tag = .Bottom})
		t.scroll_to = 0

	case 2:
		total, _, shown := term.session_rows(&t.session)
		check(p, "the terminal has history to scroll", total > shown + 10)
		_, _, shown_away := terminal_scrollbar(t)
		check(p, "the scroll bar hides at the bottom with the pointer away", !shown_away)
		g.mouse_pos = {t.view.x + t.view.w / 2, t.view.y + t.view.h / 2}

	case 4:
		bar, _, hovered := terminal_scrollbar(t)
		check(p, "and shows with the pointer over the terminal", hovered)
		if !hovered do return finish_scrollbar(mouse)

		// A press at the track's top
		track = bar
		g.mouse_pos = {track.x + track.w / 2, track.y + 1}
		g.mouse_pressed, g.mouse_down = true, true

	case 6:
		_, offset, _ := term.session_rows(&t.session)
		check(p, "a press on its track's top takes the view there", offset == 0)
		check(p, "and selects nothing", !t.selecting)

		// Dragged to the bottom
		g.mouse_pos = {track.x + track.w / 2, track.y + track.h + 20}

	case 8:
		_, at_bottom := term.session_view_offset(&t.session)
		check(p, "dragging it to the bottom brings the view back", at_bottom)
		g.mouse_down = false

	case 10:
		check(p, "releasing ends the drag", t.bar_drag == nil && !t.selecting)
		return finish_scrollbar(mouse)
	}
	return false
}


@(private = "file")
finish_scrollbar :: proc(mouse: [2]f32) -> bool {
	g.mouse_pos = mouse
	g.mouse_down = false
	return true
}


// One frame of a touchpad's scrolling, toward the end of the file
@(private = "file")
touchpad_input :: proc() {
	g.wheel = {0, -TOUCHPAD_STROKE}
	g.wheel_precise = true
}


@(private = "file")
scrollbar_offset :: proc(t: ^Terminal) -> u64 {
	bar: term.Terminal_Scrollbar
	term.terminal_get(t.session.vt, .Scrollbar, &bar)
	return bar.offset
}
