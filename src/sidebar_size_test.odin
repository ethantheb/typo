package editor

import "core:strings"
import "core:sync"
import "core:testing"

// The sidebar's width and side: the width kept within its least and what
// leaves the panes room, the panes' area beside it on either side, and its
// edge in the gap between them


@(test)
test_sidebar_width_limits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := save_sidebar_state()
	defer restore_sidebar_state(saved)

	g.window_w, g.window_h = 1200, 800

	// Not dragged yet: the default
	g.sidebar_size.width = 0
	testing.expect_value(t, sidebar_width(), SIDEBAR_WIDTH)

	// Dragged: as dragged, but never under the least
	g.sidebar_size.width = 300
	testing.expect_value(t, sidebar_width(), 300)
	g.sidebar_size.width = 20
	testing.expect_value(t, sidebar_width(), SIDEBAR_MIN_WIDTH)

	// Never so wide the panes lose their room, in a narrower window too, where
	// the least still holds
	g.sidebar_size.width = 5000
	testing.expect_value(t, sidebar_width(), 1200 - 3 * PANE_GAP - SIDEBAR_PANES_ROOM)
	g.window_w = 400
	testing.expect_value(t, sidebar_width(), SIDEBAR_MIN_WIDTH)

	// The width as dragged stays for a wider window
	g.window_w = 1200
	testing.expect_value(t, g.sidebar_size.width, 5000)
}


// The panes' area starts a gap past the sidebar on its side and reaches the
// window's other edge less a gap; hidden, the panes cover it. The edge spans
// the gap, reaching a little into both
@(test)
test_sidebar_sides :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := save_sidebar_state()
	defer restore_sidebar_state(saved)

	g.window_w, g.window_h = 1200, 800
	g.sidebar_size.width = 300
	g.sidebar_visible = true

	for side in SETTINGS[.Sidebar_Side].choices {
		set_string(&g.settings.sidebar_side, side)
		right := side == "right"
		testing.expect_value(t, sidebar_on_right(), right)

		// Beside the sidebar
		work := work_rect()
		beside: f32 = PANE_GAP + 300 + PANE_GAP
		testing.expect_value(t, work.w, 1200 - beside - PANE_GAP)
		testing.expect_value(t, work.x, right ? f32(PANE_GAP) : beside)

		// The edge covers the gap between the sidebar and the panes
		edge, has_edge := sidebar_edge_rect()
		gap_lo := right ? work.x + work.w : work.x - PANE_GAP
		gap_hi := gap_lo + PANE_GAP
		testing.expect(t, has_edge)
		testing.expect(t, edge.x < gap_lo && edge.x + edge.w > gap_hi)
		testing.expect(t, edge.x + edge.w - gap_hi <= 4 && gap_lo - edge.x <= 4)
		testing.expect_value(t, edge.y, work.y)
		testing.expect_value(t, edge.h, work.h)

		// Hidden: the panes take the whole width, and there is no edge
		g.sidebar_visible = false
		hidden := work_rect()
		_, edge_hidden := sidebar_edge_rect()
		testing.expect_value(t, hidden.x, PANE_GAP)
		testing.expect_value(t, hidden.w, 1200 - 2 * PANE_GAP)
		testing.expect(t, !edge_hidden)
		g.sidebar_visible = true
	}
}


@(private = "file")
Saved_Sidebar :: struct {
	window:  [2]i32,
	size:    Sidebar_Size,
	visible: bool,
	side:    string,
}


@(private = "file")
save_sidebar_state :: proc() -> Saved_Sidebar {
	return {
		window  = {g.window_w, g.window_h},
		size    = g.sidebar_size,
		visible = g.sidebar_visible,
		side    = strings.clone(g.settings.sidebar_side),
	}
}


@(private = "file")
restore_sidebar_state :: proc(s: Saved_Sidebar) {
	g.window_w, g.window_h = s.window.x, s.window.y
	g.sidebar_size = s.size
	g.sidebar_visible = s.visible

	set_string(&g.settings.sidebar_side, s.side)
	delete(s.side)
}
