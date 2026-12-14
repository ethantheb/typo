package editor

import "core:fmt"
import "core:os"
import "core:strings"

import clay "../vendor/clay-odin"
import "buffer"
import "mdview"
import "textedit"

// A rendered table from the Insert table command, with the real fonts: typing
// in it keeps the caret where the text goes and the columns as they are until
// the text needs more room; a row's handle shows under the pointer, a press on
// it opens its menu, whose items change the table, a drag moves the row, and
// the + bar at the right adds a column. The table's corners are rounded


// The table's header line in tables.md ("Notes", a blank line, the table)
@(private = "file")
HEADER :: 2

// Typed into the new table: its first cell, then the next
@(private = "file")
TYPED :: "Name\tValue"
@(private = "file")
TYPING_END :: 3 + len(TYPED) // the frame after the last key


@(private = "file")
Table_Check :: struct {
	caret_x: f32,   // where the caret was before the last key
	edges:   []f32, // the columns before typing (owned)
	mouse:   [2]f32,
	before:  string, // owned; the file open before, reopened at the end
	in_step: bool,  // every character typed so far starts where the caret was
}

@(private = "file")
tc: Table_Check


phase_tables :: proc(p: ^Perf, frame: int) -> bool {
	e := focused_editor()

	switch frame {
	case 0:
		// A new table after a line of text, the caret in its first header cell
		tc = {mouse = g.mouse_pos, in_step = true}
		if e != nil do tc.before = strings.clone(e.path)
		path := path_in_dir(p, "tables.md")
		_ = os.write_entire_file(path, transmute([]u8)string("Notes\n"))
		close_files()
		open_loaded(path)

		e = focused_editor()
		textedit.show_caret(e, true)
		textedit.set_single_selection(e, {5, 5, -1})
		editor_run_command(e, .Markdown_Table)

	case 1:
		check(p, "the table opens rendered", md_rendered(e) && table_line(e))

	case 2:
		// Its columns once fitted to the pane
		tc.edges = clone_edges(e)

	case 3 ..= TYPING_END:
		// A key a frame: the character typed the frame before starts where
		// the caret was then
		typed := TYPED
		k := frame - 3
		if k > 0 && typed[k - 1] != '\t' {
			start := mdview.caret_at(&e.md_view, e.sels[0].head - 1).x
			if abs(start - tc.caret_x) > 0.5 {
				at := "    %q drawn at %.2f, the caret was at %.2f"
				fmt.printfln(at, rune(typed[k - 1]), start, tc.caret_x)
				tc.in_step = false
			}
		}
		tc.caret_x = caret_x(e)

		if k == len(typed) do break
		if typed[k] == '\t' {
			editor_handle_key(e, {key = '\t'})
		} else {
			editor_text_input(e, typed[k:][:1])
		}

	case TYPING_END + 1:
		check(p, "typed text starts where the caret was", tc.in_step)
		same := slice_equal(tc.edges, mdview.table_edges(&e.md_view, HEADER))
		if !same {
			fmt.printfln("    %v, then %v", tc.edges, mdview.table_edges(&e.md_view, HEADER))
		}
		check(p, "columns keep their width while text fits", same)

		// A cell's text past its column's share widens it
		for c in "a much longer value than the column fits" {
			editor_text_input(e, fmt.tprint(c))
		}

	case TYPING_END + 2:
		edges := mdview.table_edges(&e.md_view, HEADER)
		both := len(edges) == 4 && len(tc.edges) == 4
		wider := both && edges[2] - edges[1] > tc.edges[2] - tc.edges[1]
		check(p, "a cell's long text widens its column", wider)

		// The pointer on the body row's handle shows it
		hover_control(e, .Row_Handle, 1)
		box, _ := mdview.table_control_rect(&e.md_view, HEADER, .Row_Handle, 1)
		want_frame(p, box)

	case TYPING_END + 3:
		check(p, "a row's handle shows under the pointer", varied(p.read_back))

		// The table's top left corner and the pixels left of it
		box, _ := mdview.table_rect(&e.md_view, HEADER)
		want_frame(p, {box.x - 3, box.y, 4, 1})

	case TYPING_END + 4:
		// Rounded: its corner pixel is the background left of it
		px := p.read_back
		rounded := len(px) >= 2 && close_colors(px[0], px[len(px) - 1])
		check(p, "the table's corners are rounded", rounded)

		// A press on the handle and letting go: its menu
		hover_control(e, .Row_Handle, 1)
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1

	case TYPING_END + 5:
		g.mouse_down = false

	case TYPING_END + 6:
		opened := g.menu.open && g.menu.title == "Row"
		check(p, "a press on a row's handle opens its menu", opened)
		press_menu_item("Insert row below")

	case TYPING_END + 7:
		g.mouse_down = false

	case TYPING_END + 9:
		row, _ := textedit.line_text(e, HEADER + 3)
		check(p, "the menu's item inserts a row", row_count(e) == 3 && is_empty_row(row))

		// The header's handle dragged below the last row
		hover_control(e, .Row_Handle, 0)
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1

	case TYPING_END + 10:
		box, _ := mdview.table_control_rect(&e.md_view, HEADER, .Add_Row)
		g.mouse_pos.y = box.y - 3

	case TYPING_END + 11:
		g.mouse_down = false

	case TYPING_END + 12:
		header, _ := textedit.line_text(e, HEADER)
		last, _ := textedit.line_text(e, HEADER + 3)
		moved := is_empty_row(header) && strings.contains(last, "Name")
		check(p, "dragging the header's handle moves it last", moved)
		check(p, "a drag opens no menu", !g.menu.open)

		// The + bar at the right adds a column
		hover_control(e, .Add_Column)
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1

	case TYPING_END + 13:
		g.mouse_down = false
		delim, _ := textedit.line_text(e, HEADER + 1)
		check(p, "the + bar adds a column", strings.count(delim, "|") == 5)

		// One undo step takes it back
		textedit.undo(e)
		delim, _ = textedit.line_text(e, HEADER + 1)
		check(p, "undo takes the column back", strings.count(delim, "|") == 4)

		// The table's file gone, and the file open before back
		g.mouse_pos = tc.mouse
		close_files()
		_ = os.remove(path_in_dir(p, "tables.md"))
		if tc.before != "" do open_loaded(tc.before)

		delete(tc.before)
		delete(tc.edges)
		tc = {}
		return true
	}
	return false
}


@(private = "file")
table_line :: proc(e: ^Editor) -> bool {
	text, _ := textedit.line_text(e, HEADER)
	return strings.has_prefix(text, "|")
}


@(private = "file")
caret_x :: proc(e: ^Editor) -> f32 {
	return mdview.caret_at(&e.md_view, e.sels[0].head).x
}


@(private = "file")
clone_edges :: proc(e: ^Editor) -> []f32 {
	edges := mdview.table_edges(&e.md_view, HEADER)
	out := make([]f32, len(edges))
	copy(out, edges)
	return out
}


@(private = "file")
slice_equal :: proc(a, b: []f32) -> bool {
	if len(a) != len(b) do return false
	for x, k in a {
		if x != b[k] do return false
	}
	return true
}


// The pointer at the middle of a control of the table
@(private = "file")
hover_control :: proc(e: ^Editor, control: mdview.Table_Control, index := 0) {
	box, _ := mdview.table_control_rect(&e.md_view, HEADER, control, index)
	g.mouse_pos = {box.x + box.w / 2, box.y + box.h / 2}
}


// A press on the open menu's item with this label
@(private = "file")
press_menu_item :: proc(name: string) {
	for item, i in g.menu.items[:g.menu.count] {
		if item.label != name do continue

		r, ok := element_rect(clay.ID("MenuItem", u32(i)))
		if !ok do return
		g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1
	}
}


// The table's rows, its header included
@(private = "file")
row_count :: proc(e: ^Editor) -> int {
	n := 1
	for line in HEADER + 2 ..< buffer.line_count(&e.buf) {
		text, _ := textedit.line_text(e, line)
		if !strings.has_prefix(text, "|") do break
		n += 1
	}
	return n
}


@(private = "file")
is_empty_row :: proc(text: string) -> bool {
	return strings.has_prefix(text, "|") && strings.trim(text, "| ") == ""
}


// Whether pixels read back aren't all one color: something is drawn there
@(private = "file")
varied :: proc(pixels: [][4]u8) -> bool {
	if len(pixels) == 0 do return false
	for px in pixels {
		if !close_colors(px, pixels[0]) do return true
	}
	return false
}


@(private = "file")
close_colors :: proc(a, b: [4]u8) -> bool {
	d := 0
	for k in 0 ..< 3 do d += abs(int(a[k]) - int(b[k]))
	return d <= 12
}
