package editor

import "core:math"

import clay "../vendor/clay-odin"
import "gfx"

// The sidebar's width and side. The edge between the sidebar and the panes (the
// gap beside them, reaching a little into both) drags its width live, the panes
// following the pointer without easing; a double press puts the default back.
// The width stays between SIDEBAR_MIN_WIDTH and what leaves the panes
// SIDEBAR_PANES_ROOM, or their least widths side by side, and is the user's,
// kept in state.json. The sidebar_side setting puts the sidebar left or right
// of the panes


SIDEBAR_WIDTH      :: 240 // its content, beside a PANE_GAP margin, until dragged
SIDEBAR_MIN_WIDTH  :: 160
SIDEBAR_PANES_ROOM :: 320 // the panes keep at least this much beside the widest sidebar

// How far the edge reaches past the gap: into the sidebar, whose rows are inset
// further, and into the panes as far as a divider does
@(private = "file")
EDGE_INTO_SIDEBAR :: 4
@(private = "file")
EDGE_INTO_PANES :: 2

Sidebar_Size :: struct {
	width:    f32,  // its content as last dragged (state.json); 0 for SIDEBAR_WIDTH
	dragging: bool, // the edge is held
	grab:     f32,  // the pointer's distance from the sidebar's edge when pressed
	from:     f32,  // the width when pressed
}


// Whether the sidebar is right of the panes (the sidebar_side setting)
sidebar_on_right :: proc() -> bool {
	return g.settings.sidebar_side == "right"
}


// The sidebar's content width beside its PANE_GAP margin: as dragged, within
// what the window leaves room for
sidebar_width :: proc() -> f32 {
	w := g.sidebar_size.width
	if w <= 0 do w = SIDEBAR_WIDTH
	return clamp_sidebar_width(w)
}


// A width between the least and what leaves the panes their room: at least
// SIDEBAR_PANES_ROOM, and what the panes in view need side by side
@(private = "file")
clamp_sidebar_width :: proc(w: f32) -> f32 {
	room := max(SIDEBAR_PANES_ROOM, panes_min_width())
	most := f32(g.window_w) - 3 * PANE_GAP - room
	return clamp(w, SIDEBAR_MIN_WIDTH, max(most, SIDEBAR_MIN_WIDTH))
}


// The x of the sidebar content's side that faces the panes
@(private = "file")
sidebar_inner_x :: proc() -> f32 {
	if sidebar_on_right() {
		return f32(g.window_w) - PANE_GAP - sidebar_width()
	}
	return PANE_GAP + sidebar_width()
}


// The edge that drags the sidebar's width: the gap between it and the panes,
// as tall as the panes' area, reaching a little into both. None while hidden
sidebar_edge_rect :: proc() -> (r: gfx.Rect, ok: bool) {
	if !g.sidebar_visible do return

	work := work_rect()
	x := work.x - PANE_GAP - EDGE_INTO_SIDEBAR
	if sidebar_on_right() do x = work.x + work.w - EDGE_INTO_PANES

	reach: f32 = PANE_GAP + EDGE_INTO_SIDEBAR + EDGE_INTO_PANES
	return {x, work.y, reach, work.h}, true
}


// Whether the point is on the sidebar's edge, which the panes don't cover (as
// last laid out: they ease back from over a sidebar just shown)
sidebar_edge_at :: proc(p: [2]f32) -> bool {
	r := sidebar_edge_rect() or_return
	if !gfx.rect_contains(r, p) do return false

	gap_x := sidebar_on_right() ? r.x + EDGE_INTO_PANES : r.x + EDGE_INTO_SIDEBAR
	gap_x += PANE_GAP / 2

	area, laid_out := element_rect(clay.ID("WorkArea"))
	covered := laid_out && gap_x > area.x && gap_x < area.x + area.w
	return !covered
}


// Whether the pointer is on the edge, or holds it (the mouse cursor)
sidebar_edge_hot :: proc() -> bool {
	ps := &g.panes
	if g.sidebar_size.dragging do return true
	if ps.drag.pane != nil || ps.divider.tile != nil {
		return false
	}
	return ui_interactive() && sidebar_edge_at(g.mouse_pos)
}


// Before the panes' drags: a press on the edge takes it, or with a double press
// puts the default width back. While held, the width follows the pointer;
// letting go keeps it (state.json)
sidebar_edge_frame :: proc(interactive: bool) {
	s := &g.sidebar_size
	ps := &g.panes
	free := ps.drag.pane == nil && ps.divider.tile == nil

	// A press takes it
	if g.mouse_pressed && interactive && free && sidebar_edge_at(g.mouse_pos) {
		if g.mouse_clicks == 2 {
			s.width = 0
			state_save_sidebar()
		} else {
			s.dragging = true
			s.grab = g.mouse_pos.x - sidebar_inner_x()
			s.from = sidebar_width()
		}
	}
	if !s.dragging do return

	// The width follows the pointer, to where it was let go
	if g.sidebar_visible {
		at := g.mouse_pos.x - s.grab
		w := sidebar_on_right() ? f32(g.window_w) - PANE_GAP - at : at - PANE_GAP
		s.width = math.round(clamp_sidebar_width(w))
	}

	// Letting go
	if !g.mouse_down || !g.sidebar_visible {
		s.dragging = false
		if sidebar_width() != s.from do state_save_sidebar()
	}
}
