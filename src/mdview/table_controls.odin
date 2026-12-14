package mdview

import "core:math"

import clay "../../vendor/clay-odin"
import "../buffer"
import "../gfx"

// A rendered table's controls, as Notion and Obsidian have them: a grip handle
// left of the row and above the column under the pointer (or the caret's),
// dragged to move its row or column, pressed for a menu (insert before or
// after, move, delete); and + bars along the bottom and the right edge that
// add a row or a column. They show while the pointer is near the table or the
// caret is in it. Positions are in logical window coordinates


@(private)
HANDLE_LONG :: 18 // a handle's length along its row or column
@(private)
HANDLE_SHORT :: 10 // ... and across it
@(private)
HANDLE_GAP :: 4 // between a handle and the table
@(private)
ADD_BAR :: 14 // a + bar's thickness
@(private)
ADD_GAP :: 4 // between a + bar and the table
@(private)
CONTROL_REACH :: 8 // past the controls, where the pointer still shows them
@(private)
DRAG_START :: 3 // how far a handle moves before it is dragged, not pressed

// A handle held down: pressed, or dragged once moved past DRAG_START
@(private)
Table_Drag :: struct {
	active:  bool,
	moved:   bool,
	header:  int,        // the table's header line
	axis:    Table_Axis,
	from:    int,        // the row or column held
	to:      int,        // the gap it goes into, 0 ..= the count
	press:   [2]f32,
	version: u64,        // the document's, when pressed
}

Table_Control :: enum u8 {
	Row_Handle,
	Column_Handle,
	Add_Row,
	Add_Column,
}

@(private)
Control :: struct {
	kind:  Table_Control,
	index: int, // a handle's row or column
	box:   gfx.Rect,
}

// The handles a table shows (-1 for none), and whether its + bars show
@(private)
Shown :: struct {
	row, col: int,
	adds:     bool,
}


// --- Geometry ----------------------------------------------------------------------

// The top of a line
@(private)
line_y :: proc(e: ^View, line: int) -> f32 {
	return e.view.y + f32(hm_y(&e.mdv.heights, line) - e.scroll_y)
}


// The table's box: from its left border to its right one, from its header's
// top to its last row's bottom
@(private)
table_box :: proc(e: ^View, t: ^Table) -> gfx.Rect {
	left := e.view.x + e.mdv.col_x + t.x + t.edges[0]
	width := t.edges[len(t.edges) - 1] - t.edges[0]
	top := line_y(e, t.first)
	return {left, top, width, line_y(e, t.last + 1) - top}
}


// The left and right of a table's column
@(private = "file")
column_span :: proc(e: ^View, t: ^Table, col: int) -> (x0, x1: f32) {
	left := e.view.x + e.mdv.col_x + t.x
	return left + t.edges[col], left + t.edges[col + 1]
}


@(private)
row_handle :: proc(e: ^View, t: ^Table, row: int) -> gfx.Rect {
	box := table_box(e, t)
	line := row_line(t, row)
	top, bottom := line_y(e, line), line_y(e, line + 1)
	h := min(f32(HANDLE_LONG), bottom - top - 4)
	x := box.x - HANDLE_GAP - HANDLE_SHORT
	return {x, math.round((top + bottom - h) / 2), HANDLE_SHORT, h}
}


@(private)
column_handle :: proc(e: ^View, t: ^Table, col: int) -> gfx.Rect {
	box := table_box(e, t)
	x0, x1 := column_span(e, t, col)
	w := min(f32(HANDLE_LONG), x1 - x0 - 4)
	y := box.y - HANDLE_GAP - HANDLE_SHORT
	return {math.round((x0 + x1 - w) / 2), y, w, HANDLE_SHORT}
}


@(private)
add_row_bar :: proc(e: ^View, t: ^Table) -> gfx.Rect {
	box := table_box(e, t)
	return {box.x, box.y + box.h + ADD_GAP, box.w + 1, ADD_BAR}
}


// The + bar at the right edge, below the expand button when the table has one
@(private)
add_column_bar :: proc(e: ^View, t: ^Table) -> gfx.Rect {
	box := table_box(e, t)
	top := box.y
	if button, _, ok := table_button(e, t.first); ok {
		top = line_y(e, t.first) + button.y + button.h + ADD_GAP
	}
	return {box.x + box.w + 1 + ADD_GAP, top, ADD_BAR, box.y + box.h - top}
}


// Where the pointer shows a table's controls: the table and its controls
@(private = "file")
table_zone :: proc(e: ^View, t: ^Table) -> gfx.Rect {
	box := table_box(e, t)
	before := f32(HANDLE_GAP + HANDLE_SHORT + CONTROL_REACH)
	after := f32(ADD_GAP + ADD_BAR + CONTROL_REACH)
	return {box.x - before, box.y - before, box.w + before + after, box.h + before + after}
}


// Where a handle takes the pointer: a little larger than drawn
@(private = "file")
grab_area :: proc(r: gfx.Rect) -> gfx.Rect {
	return {r.x - 3, r.y - 3, r.w + 6, r.h + 6}
}


// The table whose controls a point in the view is near. Controls are drawn
// clipped to the view, so outside it (another pane, a pane's header) a point
// is near none
@(private)
table_near :: proc(e: ^View, p: [2]f32) -> (t: ^Table, ok: bool) {
	if e.md == nil || e.mdv.heights.lines == 0 {
		return
	}
	if !gfx.rect_contains(e.view, p) do return

	begin_caches(e)
	reach := f32(HANDLE_GAP + HANDLE_SHORT + CONTROL_REACH)
	for dy in ([3]f32{0, reach, -reach}) {
		line, _ := line_at_y(e, p.y + dy) or_continue
		if line >= len(e.md.lines) do continue

		kind := e.md.lines[line].kind
		if kind == .Blank || kind == .Fence_Body {
			continue
		}

		t = table_at(e, line)
		if t != nil && gfx.rect_contains(table_zone(e, t), p) {
			return t, true
		}
	}
	return nil, false
}


// The row and column of a table nearest to a point
@(private = "file")
cell_near :: proc(e: ^View, t: ^Table, p: [2]f32) -> (row, col: int) {
	rows := table_count(t, .Row)
	for row < rows - 1 && p.y >= line_y(e, row_line(t, row) + 1) {
		row += 1
	}

	cols := table_count(t, .Column)
	for col < cols - 1 {
		_, x1 := column_span(e, t, col)
		if p.x < x1 do break
		col += 1
	}
	return
}


// What a table shows: the handles of the row and column the pointer is on or
// beside (else the caret's), and the + bars while either is near; while a
// handle is held, only it
@(private)
table_shown :: proc(e: ^View, t: ^Table) -> Shown {
	s := Shown{-1, -1, false}

	d := &e.mdv.table_drag
	if d.active && d.header == t.first {
		if d.axis == .Row do s.row = d.from
		if d.axis == .Column do s.col = d.from
		return s
	}

	// The caret's cell
	head := e.sels[e.primary].head
	if !e.mdv.caretless && caret_in_table(e, t, head) {
		s.row, s.col = caret_cell(e, t)
		s.adds = true
	}

	// The pointer's, while it is in the view. Above a table that a line of
	// text runs into, the pointer is on that text, under the column handles:
	// they show only for the caret's column
	p := env.input().mouse_pos
	near := gfx.rect_contains(e.view, p) && gfx.rect_contains(table_zone(e, t), p)
	box := table_box(e, t)
	free_above := room_above(e, t)
	if !near || (p.y < box.y && !free_above) {
		return s
	}

	s.adds = true
	row, col := cell_near(e, t, p)
	inside_x := p.x >= box.x && p.x < box.x + box.w
	inside_y := p.y >= box.y && p.y < box.y + box.h
	switch {
	case p.x < box.x && inside_y: s.row = row
	case p.y < box.y && inside_x: s.col = col
	case inside_x && inside_y:
		s.row = row
		if free_above do s.col = col
	}
	return s
}


// Whether the column handles above a table have room: no line of text runs
// into its header (it is the document's first line, or one is blank above it)
@(private = "file")
room_above :: proc(e: ^View, t: ^Table) -> bool {
	if t.first == 0 || t.first > len(e.md.lines) {
		return true
	}
	return e.md.lines[t.first - 1].kind == .Blank
}


// Whether an offset is on one of a table's lines
@(private = "file")
caret_in_table :: proc(e: ^View, t: ^Table, offset: int) -> bool {
	line := buffer.offset_to_line(&e.buf, offset)
	return line >= t.first && line <= t.last
}


// The control of a table under a point, of those it shows
@(private)
table_control_at :: proc(e: ^View, p: [2]f32) -> (t: ^Table, c: Control, ok: bool) {
	t = table_near(e, p) or_return
	s := table_shown(e, t)

	if s.row >= 0 {
		box := row_handle(e, t, s.row)
		if gfx.rect_contains(grab_area(box), p) do return t, {.Row_Handle, s.row, box}, true
	}
	if s.col >= 0 {
		box := column_handle(e, t, s.col)
		if gfx.rect_contains(grab_area(box), p) do return t, {.Column_Handle, s.col, box}, true
	}
	if !s.adds do return

	if box := add_row_bar(e, t); gfx.rect_contains(box, p) {
		return t, {.Add_Row, -1, box}, true
	}
	if box := add_column_bar(e, t); gfx.rect_contains(box, p) {
		return t, {.Add_Column, -1, box}, true
	}
	return
}


// Where a control of the table on line `line` is (a handle of row or column
// `index`, or a + bar), whether or not it shows; for tests and the perf suite
table_control_rect :: proc(
	e: ^View,
	line: int,
	control: Table_Control,
	index := 0,
) -> (
	r: gfx.Rect,
	ok: bool,
) {
	begin_caches(e)
	t := table_at(e, line)
	if t == nil do return

	switch control {
	case .Row_Handle:    r = row_handle(e, t, index)
	case .Column_Handle: r = column_handle(e, t, index)
	case .Add_Row:       r = add_row_bar(e, t)
	case .Add_Column:    r = add_column_bar(e, t)
	}
	return r, true
}


// The box of the table on line `line`, from its left border to its right one
table_rect :: proc(e: ^View, line: int) -> (r: gfx.Rect, ok: bool) {
	begin_caches(e)
	t := table_at(e, line)
	if t == nil do return
	return table_box(e, t), true
}


// The column edges of the table on line `line`, from the text column's left
// (temp); nil if it isn't in one
table_edges :: proc(e: ^View, line: int) -> []f32 {
	begin_caches(e)
	t := table_at(e, line)
	if t == nil do return nil

	edges := make([]f32, len(t.edges), context.temp_allocator)
	for x, k in t.edges do edges[k] = t.x + x
	return edges
}


// The gap a dragged row or column goes into: the one nearest to the pointer
@(private = "file")
drop_gap :: proc(e: ^View, t: ^Table, axis: Table_Axis, p: [2]f32) -> int {
	best, best_d := 0, max(f32)
	for k in 0 ..= table_count(t, axis) {
		pos := gap_at(e, t, axis, k)
		d := abs((axis == .Row ? p.y : p.x) - pos)
		if d < best_d {
			best, best_d = k, d
		}
	}
	return best
}


// The y of a gap between rows, or the x of one between columns
@(private = "file")
gap_at :: proc(e: ^View, t: ^Table, axis: Table_Axis, k: int) -> f32 {
	if axis == .Column {
		return e.view.x + e.mdv.col_x + t.x + t.edges[k]
	}
	if k >= table_count(t, .Row) do return line_y(e, t.last + 1)
	return line_y(e, row_line(t, k))
}


// --- The mouse ---------------------------------------------------------------------

// Pressing a table's controls: a + bar adds a row or column; a handle pressed
// and let go opens its menu, dragged moves its row or column to the gap it is
// let go over. Returns true while it owns the mouse
@(private)
table_mouse :: proc(e: ^View) -> bool {
	d := &e.mdv.table_drag
	input := env.input()

	// A press on a control
	if !d.active {
		if !input.mouse_pressed do return false
		t, c := table_control_at(e, input.mouse_pos) or_return

		switch c.kind {
		case .Add_Row, .Add_Column:
			axis: Table_Axis = c.kind == .Add_Row ? .Row : .Column
			if t, ok := table_for_edit(e, t.first); ok {
				table_insert(e, t, axis, table_count(t, axis))
			}
		case .Row_Handle, .Column_Handle:
			axis: Table_Axis = c.kind == .Row_Handle ? .Row : .Column
			d^ = {
				active  = true,
				header  = t.first,
				axis    = axis,
				from    = c.index,
				to      = c.index,
				press   = input.mouse_pos,
				version = e.buf.version,
			}
		}
		return true
	}

	// The table it is in, as it was pressed
	begin_caches(e)
	t := table_at(e, d.header)
	if t == nil || t.first != d.header || e.buf.version != d.version {
		d^ = {}
		return false
	}

	// Held: dragged once it moves far enough
	p := input.mouse_pos
	if input.mouse_down {
		if abs(p.x - d.press.x) + abs(p.y - d.press.y) >= DRAG_START {
			d.moved = true
		}
		if d.moved do d.to = drop_gap(e, t, d.axis, p)
		return true
	}

	// Let go: a press opens the menu, a drag moves it
	drag := d^
	d^ = {}
	if !drag.moved {
		open_handle_menu(e, t, drag.axis, drag.from)
		return true
	}

	to := drag.to > drag.from ? drag.to - 1 : drag.to
	if t, ok := table_for_edit(e, drag.header); ok && to != drag.from {
		table_move(e, t, drag.axis, drag.from, to)
	}
	return true
}


// Asks the app for a handle's menu, under the handle
@(private = "file")
open_handle_menu :: proc(e: ^View, t: ^Table, axis: Table_Axis, index: int) {
	if env.table_menu == nil do return

	box := axis == .Row ? row_handle(e, t, index) : column_handle(e, t, index)
	ref := Table_Ref{t.first, axis, index, table_count(t, axis), e.buf.version}
	env.table_menu(e.tv, ref, {box.x, box.y + box.h + 2})
}


// Whether a point is over a table's control, or one is held
@(private)
table_pointer :: proc(e: ^View, p: [2]f32) -> bool {
	if e.mdv.table_drag.active do return true
	_, _, on := table_control_at(e, p)
	return on
}


// --- Drawing -----------------------------------------------------------------------

// Behind the text: the row or column of a handle dragged, tinted
@(private)
draw_table_drag_tint :: proc(e: ^View, scale: f32) {
	d := &e.mdv.table_drag
	if !d.active || !d.moved {
		return
	}

	t := table_at(e, d.header)
	if t == nil || t.first != d.header {
		return
	}

	box := table_box(e, t)
	tint := box
	if d.axis == .Row {
		row := row_line(t, d.from)
		tint.y = line_y(e, row)
		tint.h = line_y(e, row + 1) - tint.y
	} else {
		x0, x1 := column_span(e, t, d.from)
		tint.x, tint.w = x0, x1 - x0
	}

	b := pixels(tint, scale)
	gfx.fill_rect(b.x, b.y, b.width, b.height, gfx.theme.selection)
}


// A table's handles and + bars, and while a handle is dragged, a line where
// its row or column would go
@(private)
draw_table_controls :: proc(e: ^View, t: ^Table, scale: f32) {
	s := table_shown(e, t)
	d := &e.mdv.table_drag
	held := d.active && d.header == t.first
	mouse := env.input().mouse_pos

	if held && d.moved {
		draw_drop(e, t, d^, scale)
	}

	if s.row >= 0 {
		box := row_handle(e, t, s.row)
		hovered := gfx.rect_contains(grab_area(box), mouse)
		draw_handle(box, true, hovered, held, scale)
	}
	if s.col >= 0 {
		box := column_handle(e, t, s.col)
		hovered := gfx.rect_contains(grab_area(box), mouse)
		draw_handle(box, false, hovered, held, scale)
	}

	if s.adds {
		draw_add_bar(add_row_bar(e, t), mouse, scale)
		draw_add_bar(add_column_bar(e, t), mouse, scale)
	}
}


// A logical rectangle in pixels
@(private = "file")
pixels :: proc(r: gfx.Rect, scale: f32) -> clay.BoundingBox {
	x := math.round(r.x * scale)
	y := math.round(r.y * scale)
	return {x, y, math.round((r.x + r.w) * scale) - x, math.round((r.y + r.h) * scale) - y}
}


// A grip: a pill with two rows of three dots (across a column's top) or two
// columns of them (beside a row); the accent while held
@(private = "file")
draw_handle :: proc(box: gfx.Rect, vertical, hovered, held: bool, scale: f32) {
	b := pixels(box, scale)
	radius := min(b.width, b.height) / 2
	corners := clay.CornerRadiusAll(radius)
	thick := max(math.round(scale), 1)

	fill := gfx.theme.md_code_bg
	border := gfx.theme.md_rule
	dots := gfx.theme.text_faint
	switch {
	case held:
		fill, border, dots = gfx.theme.accent, gfx.theme.accent, gfx.theme.on_accent
	case hovered:
		fill, dots = gfx.theme.hover, gfx.theme.text
	}
	gfx.fill_rounded_rect(b, corners, fill)
	gfx.draw_border(b, corners, {1, 1, 1, 1, 0}, border, thick)

	// The dots, centred
	dot := max(math.round(2 * scale), 2)
	cols, rows := vertical ? 2 : 3, vertical ? 3 : 2
	w := f32(cols) * dot + f32(cols - 1) * dot
	h := f32(rows) * dot + f32(rows - 1) * dot
	x0 := b.x + math.round((b.width - w) / 2)
	y0 := b.y + math.round((b.height - h) / 2)
	for r in 0 ..< rows {
		for c in 0 ..< cols {
			dot_box := clay.BoundingBox{x0 + f32(c) * 2 * dot, y0 + f32(r) * 2 * dot, dot, dot}
			gfx.fill_rounded_rect(dot_box, clay.CornerRadiusAll(dot / 2), dots)
		}
	}
}


// A + bar, brighter under the pointer
@(private = "file")
draw_add_bar :: proc(box: gfx.Rect, mouse: [2]f32, scale: f32) {
	if box.w <= 0 || box.h <= 0 {
		return
	}

	hovered := gfx.rect_contains(box, mouse)
	b := pixels(box, scale)
	fill := hovered ? gfx.theme.hover : gfx.theme.md_code_bg
	gfx.fill_rounded_rect(b, clay.CornerRadiusAll(4 * scale), fill)

	color := hovered ? gfx.theme.text : gfx.theme.text_faint
	gfx.draw_icon({kind = .Plus, color = color, size = 12}, b)
}


// An accent line at the gap a dragged row or column goes into
@(private = "file")
draw_drop :: proc(e: ^View, t: ^Table, d: Table_Drag, scale: f32) {
	box := table_box(e, t)
	line: gfx.Rect
	if d.axis == .Row {
		y := gap_at(e, t, .Row, d.to)
		line = {box.x - 2, y - 1, box.w + 5, 2}
	} else {
		x := gap_at(e, t, .Column, d.to)
		line = {x - 1, box.y - 2, 2, box.h + 5}
	}

	b := pixels(line, scale)
	gfx.fill_rounded_rect(b, clay.CornerRadiusAll(min(b.width, b.height) / 2), gfx.theme.accent)
}
