package editor

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strings"

import clay "../vendor/clay-odin"

// Perf phase: the sidebar's width and side (sidebar_size.odin). The edge
// between the sidebar and the panes shows a resize arrow and is typo's, not
// the window's background; dragging it widens the sidebar in the same frame,
// the panes following without easing, between its least and what leaves the
// panes their room; a long name in the tree is cut rather than widening it.
// The search field keeps its width at the window's side, filling a narrow
// sidebar. Letting go keeps the width in state.json and a double press puts the default
// back. On the right the panes start at the window's left, the folder's name
// sits left of the caption buttons, the search panel fills its column there,
// dragging left widens it with the panel open (a press on the edge doesn't
// close it), and hiding it closes the panel and lets the panes cover it


@(private = "file")
Size_Step :: enum {
	Hover,       // the pointer on the edge
	Press,       // the arrow shows; the edge is pressed
	Drag,        // held; dragged wider
	Wider,       // followed in the same frame; dragged past the least
	Least,       // held at the least; dragged past the most
	Most,        // held at the most; dragged to a width and let go
	Let_Go,      // kept; state.json written
	Double,      // a double press on the edge
	Right,       // put on the right
	Right_Panel, // the search panel opened there
	Right_Drag,  // the edge pressed on the right, dragged left
	Right_Wider, // wider; let go, then hidden
	Right_Hidden,
	Done,
}

@(private = "file")
ss: struct {
	step:       Size_Step,
	mark:       int,    // the frame the step began
	mouse:      [2]f32, // the pointer before the phase
	width:      f32,    // the sidebar's width before the phase
	side:       string, // owned; the side before the phase
	long_file:  string, // owned; a file whose name is wider than the sidebar
	own_pane:   ^Pane,  // opened by the phase, with nothing else shown
	edge_at:    [2]f32, // where the edge was pressed
	field_w:    f32,    // the search field's width at the default width
	read_tries: int,
}

@(private = "file")
LONG_NAME :: "a_file_whose_name_is_much_too_long_for_any_sidebar_width_at_all.txt"

@(private = "file")
DRAG_TO :: 300 // the width the drag is let go at


@(private)
phase_sidebar_size :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		size_begin(p)
		next(.Hover, frame)
		return false
	}

	// Steps that drag look at the frame right after the pointer moved
	dragging := ss.step == .Wider || ss.step == .Least || ss.step == .Most
	dragging = dragging || ss.step == .Right_Wider
	if frame < ss.mark + (dragging ? 1 : 2) || (g.animating && !dragging) {
		return false
	}

	sidebar, _ := element_rect(clay.ID("Sidebar"))
	work := work_rect()
	w := f32(g.window_w)
	s := &g.sidebar_size

	switch ss.step {
	case .Hover:
		check(p, "the sidebar starts at its default width", sidebar_width() == SIDEBAR_WIDTH)

		// The search field leaves room toward the panes
		field, _ := element_rect(clay.ID("SidebarSearch"))
		ss.field_w = field.w
		outer, inner := field_insets()
		check(p, "the search field is narrower than the sidebar", inner > outer)

		ss.edge_at = {work.x - PANE_GAP / 2, work.y + work.h / 2}
		g.mouse_pos = ss.edge_at
		next(.Press, frame)

	case .Press:
		check(p, "the edge shows a resize arrow", current_cursor == .EW_RESIZE)
		if window_frame.on {
			size := [2]f32{w, f32(g.window_h)}
			typos := window_frame_hit(ss.edge_at, size, false) == .Client
			check(p, "the edge is typo's, not the window's background", typos)
		}
		press_at(ss.edge_at, 1)
		next(.Drag, frame)

	case .Drag:
		g.mouse_pressed = false
		check(p, "a press on the edge takes it", s.dragging)
		g.mouse_pos.x += 80
		next(.Wider, frame)

	case .Wider:
		wider := sidebar.w == PANE_GAP + SIDEBAR_WIDTH + 80
		check(p, "dragging widens the sidebar in the same frame", wider)
		check(p, "the panes follow it without easing", panes_edge(.Left) == work.x)
		check(p, "while held the arrow stays", current_cursor == .EW_RESIZE)
		check(p, "the tree's rows fit the sidebar", tree_fits())

		g.mouse_pos.x = 10
		next(.Least, frame)

	case .Least:
		least := sidebar.w == PANE_GAP + SIDEBAR_MIN_WIDTH
		check(p, "it stops at its least width", least)
		check(p, "a long name is cut there too", tree_fits())
		name, _ := element_rect(clay.ID("FolderName"))
		check(p, "the folder's name fits it", name.x + name.w <= sidebar.x + sidebar.w)
		outer, inner := field_insets()
		check(p, "the search field fills it", outer == inner && outer > 0)

		g.mouse_pos.x = w - 10
		next(.Most, frame)

	case .Most:
		most := sidebar.w == w - 2 * PANE_GAP - SIDEBAR_PANES_ROOM
		check(p, "it stops at its widest", most)
		check(p, "which leaves the panes their room", work.w >= SIDEBAR_PANES_ROOM)
		field, _ := element_rect(clay.ID("SidebarSearch"))
		outer, inner := field_insets()
		kept := field.w == ss.field_w && inner > outer
		check(p, "the search field stays as wide, at the window's side", kept)

		g.mouse_pos.x = PANE_GAP + DRAG_TO + ss.edge_at.x - (PANE_GAP + SIDEBAR_WIDTH)
		g.mouse_down = false
		next(.Let_Go, frame)

	case .Let_Go:
		// The config thread writes state.json
		written := state_written()
		if !written && ss.read_tries < 60 {
			ss.read_tries += 1
			return false
		}
		check(p, "letting go keeps the width", !s.dragging && s.width == DRAG_TO)
		check(p, "state.json keeps it", written)

		// A double press on the edge where it is now
		press_at({work.x - PANE_GAP / 2, ss.edge_at.y}, 2)
		next(.Double, frame)

	case .Double:
		g.mouse_down = false
		check(p, "a double press puts the default back", sidebar_width() == SIDEBAR_WIDTH)

		set_string(&g.settings.sidebar_side, "right")
		next(.Right, frame)

	case .Right:
		at_right := sidebar.x + sidebar.w == w
		check(p, "on the right it is at the window's right edge", at_right)
		check(p, "the panes start at the window's left", panes_edge(.Left) == PANE_GAP)
		check(p, "and end a gap left of it", panes_edge(.Right) + PANE_GAP == sidebar.x)
		check(p, "its rows still react", sidebar_row_reacts())

		field, _ := element_rect(clay.ID("SidebarSearch"))
		outer, inner := field_insets()
		at_edge := field.w == ss.field_w && inner > outer
		check(p, "its search field is at the window's side", at_edge)

		if window_frame.on {
			name, _ := element_rect(clay.ID("FolderName"))
			minimize := window_frame.buttons[.Minimize]
			placed := name.x >= sidebar.x && name.x + name.w <= minimize.x
			check(p, "the folder's name is over it, left of the buttons", placed)
		}

		sidebar_search_open()
		next(.Right_Panel, frame)

	case .Right_Panel:
		if sidebar_search_busy() do return false

		panel, _ := element_rect(clay.ID("SidebarSearchPanel"))
		column := panel.x == sidebar.x && panel.x + panel.w + PANE_GAP == w
		check(p, "its search panel fills its column", column)
		check(p, "a gap right of the panes", panes_edge(.Right) + PANE_GAP == panel.x)

		// The edge, the panel left open
		ss.edge_at = {work.x + work.w + PANE_GAP / 2, work.y + work.h / 2}
		press_at(ss.edge_at, 1)
		next(.Right_Drag, frame)

	case .Right_Drag:
		g.mouse_pressed = false
		check(p, "on the right its edge is pressed beside the panes", s.dragging)
		check(p, "which leaves the search panel open", g.sidebar_search.open)
		g.mouse_pos.x -= 60
		next(.Right_Wider, frame)

	case .Right_Wider:
		wider := sidebar.w == PANE_GAP + SIDEBAR_WIDTH + 60
		check(p, "dragging left widens it", wider && sidebar.x + sidebar.w == w)
		check(p, "and the panes follow", panes_edge(.Right) + PANE_GAP == sidebar.x)

		panel, _ := element_rect(clay.ID("SidebarSearchPanel"))
		followed := panel.x == sidebar.x && panel.w == sidebar_width()
		check(p, "and the search panel, in the same frame", followed)

		g.mouse_down = false
		g.sidebar_visible = false
		next(.Right_Hidden, frame)

	case .Right_Hidden:
		covered := panes_edge(.Right) == w - PANE_GAP && sidebar.x + sidebar.w == w
		check(p, "hidden, the panes cover it from the left", covered)
		check(p, "and its edge is gone", !sidebar_edge_at(ss.edge_at))
		check(p, "hiding it closes the search panel", !g.sidebar_search.open)
		sidebar_search_close()

		g.sidebar_visible = true
		next(.Done, frame)

	case .Done:
		size_end()
		return true
	}
	return false
}


// The sidebar on the left at its default width, a file with a long name in the
// tree, and a pane shown
@(private = "file")
size_begin :: proc(p: ^Perf) {
	ss = {
		mouse = g.mouse_pos,
		width = g.sidebar_size.width,
		side  = strings.clone(g.settings.sidebar_side),
	}
	g.sidebar_visible = true
	g.sidebar_size.width = 0
	set_string(&g.settings.sidebar_side, "left")

	ss.long_file = strings.clone(path_in_dir(p, LONG_NAME))
	_ = os.write_entire_file(ss.long_file, transmute([]u8)string("long\n"))
	workspace_refresh(&g.workspace)
	finder_invalidate()

	if g.panes.root == nil {
		ss.own_pane = open_loaded(ss.long_file)
	}
}


// Back as it was
@(private = "file")
size_end :: proc() {
	if ss.own_pane != nil do pane_close(ss.own_pane, ask = false)

	g.sidebar_size = {width = ss.width}
	set_string(&g.settings.sidebar_side, ss.side)
	g.mouse_pos = ss.mouse

	_ = os.remove(ss.long_file)
	workspace_refresh(&g.workspace)
	finder_invalidate()

	delete(ss.side)
	delete(ss.long_file)
	ss = {}
}


@(private = "file")
next :: proc(step: Size_Step, frame: int) {
	ss.step = step
	ss.mark = frame
}


@(private = "file")
press_at :: proc(at: [2]f32, clicks: int) {
	g.mouse_pos = at
	g.mouse_pressed, g.mouse_down, g.mouse_clicks = true, true, clicks
}


// The panes' left or right edge, as last laid out
@(private = "file")
panes_edge :: proc(side: Side) -> f32 {
	edge := side == .Left ? f32(g.window_w) : 0
	for pane in g.panes.open {
		if !pane.visible do continue

		r, ok := element_rect(pane_id(pane))
		if !ok do continue
		edge = side == .Left ? min(edge, r.x) : max(edge, r.x + r.w)
	}
	return edge
}


// Whether the tree's rows are no wider than the tree: a name too long is cut,
// not laid out past its edge
@(private = "file")
tree_fits :: proc() -> bool {
	_, long_row := element_rect(tree_row_id(ss.long_file))
	tree := clay.GetScrollContainerData(clay.ID("SidebarFiles"))
	if !long_row || !tree.found {
		return false
	}
	return tree.contentDimensions.width <= tree.scrollContainerDimensions.width
}


// How far the search field is from the tree's side at the window's edge
// (`outer`) and from its side by the panes (`inner`), as last laid out
@(private = "file")
field_insets :: proc() -> (outer, inner: f32) {
	field, _ := element_rect(clay.ID("SidebarSearch"))
	tree, _ := element_rect(clay.ID("SidebarFiles"))

	left := field.x - tree.x
	right := tree.x + tree.w - (field.x + field.w)
	if sidebar_on_right() do return right, left
	return left, right
}


// Whether the long file's tree row is under the pointer when the pointer is
// on it
@(private = "file")
sidebar_row_reacts :: proc() -> bool {
	row, laid_out := element_rect(tree_row_id(ss.long_file))
	if !laid_out do return false

	saved := g.mouse_pos
	defer g.mouse_pos = saved
	g.mouse_pos = {row.x + row.w / 2, row.y + row.h / 2}

	index, on_row := tree_row_under_pointer()
	return on_row && same_path(g.workspace.nodes[index].path, ss.long_file)
}


// Whether state.json beside the settings has the width let go at
@(private = "file")
state_written :: proc() -> bool {
	context.allocator = context.temp_allocator

	dir := filepath.dir(g.settings.path)
	path := filepath.join({dir, "state.json"}) or_else ""
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return false

	saved: App_State
	if json.unmarshal(data, &saved) != nil {
		return false
	}
	return saved.sidebar_width == DRAG_TO
}
