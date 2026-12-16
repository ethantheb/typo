package mdview

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../buffer"
import "../gfx"
import "../markdown"
import "../textedit"

// Changing a rendered table's rows and columns: its handles' menus, dragging
// a handle and its + bars. Texts mark the caret with "‸". Each change is one
// undo step and leaves the parse as a full parse gives it


@(private = "file")
Table_Case :: struct {
	axis:         Table_Axis,
	index:        int,
	op:           Table_Op,
	before, want: string,
}

@(private = "file")
TABLE :: "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 | 4 |"


@(test)
test_md_table_rows :: proc(t: ^testing.T) {
	cases := [?]Table_Case {
		// Inserted rows are empty; the caret goes there, in the cell it was in
		{
			.Row, 1, .Insert_After,
			"| a | b |\n|---|:-:|\n| 1 | 2‸ |\n| 3 | 4 |",
			"| a | b |\n|---|:-:|\n| 1 | 2 |\n|  | ‸ |\n| 3 | 4 |",
		},
		{
			.Row, 1, .Insert_Before,
			"| a | b |\n|---|:-:|\n| 1‸ | 2 |\n| 3 | 4 |",
			"| a | b |\n|---|:-:|\n| ‸ |  |\n| 1 | 2 |\n| 3 | 4 |",
		},

		// Above the header: the new row is the header, the old one a row
		{
			.Row, 0, .Insert_Before,
			"| a‸ | b |\n|---|:-:|\n| 1 | 2 |",
			"| ‸ |  |\n|---|:-:|\n| a | b |\n| 1 | 2 |",
		},

		// Deleting; the header's row below takes its place
		{
			.Row, 2, .Delete,
			"| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 | 4‸ |",
			"| a | b |\n|---|:-:|\n| 1 | 2‸ |",
		},
		{.Row, 0, .Delete, "| a‸ | b |\n|---|:-:|\n| 1 | 2 |", "| 1‸ | 2 |\n|---|:-:|"},

		// Moving, the header too
		{
			.Row, 1, .Move_After,
			"| a | b |\n|---|:-:|\n| 1‸ | 2 |\n| 3 | 4 |",
			"| a | b |\n|---|:-:|\n| 3 | 4 |\n| 1‸ | 2 |",
		},
		{
			.Row, 1, .Move_Before,
			"| a | b |\n|---|:-:|\n| 1‸ | 2 |\n| 3 | 4 |",
			"| 1‸ | 2 |\n|---|:-:|\n| a | b |\n| 3 | 4 |",
		},

		// A row that becomes the header has the delimiter row's cells, as a
		// header must: empty ones added, or for more cells more columns
		{
			.Row, 1, .Move_Before,
			"| a | b | c |\n|---|---|---|\n| 1‸ | 2 |\n| x | y | z |",
			"| 1‸ | 2 |  |\n|---|---|---|\n| a | b | c |\n| x | y | z |",
		},
		{
			.Row, 0, .Delete,
			"| a‸ | b | c |\n|---|---|---|\n| 1 | 2 |\n| x | y | z |",
			"| 1‸ | 2 |  |\n|---|---|---|\n| x | y | z |",
		},
		{
			.Row, 1, .Move_Before,
			"| a | b |\n| --- | --- |\n| 1‸ | 2 | 3 |",
			"| 1‸ | 2 | 3 |\n| --- | --- | --- |\n| a | b |",
		},
		{.Row, 1, .Move_Before, "a | b\n--|--\n1‸\n", "| 1‸ |  |\n--|--\na | b\n"},

		// In a quote, its lines keep their markers
		{
			.Row, 1, .Insert_After,
			"> | a |\n> |---|\n> | 1‸ |",
			"> | a |\n> |---|\n> | 1 |\n> | ‸ |",
		},
		{.Row, 1, .Move_Before, "> | a |\n> |---|\n> | 1‸ |", "> | 1‸ |\n> |---|\n> | a |"},

		// Windows line endings
		{.Row, 1, .Delete, "| a |\r\n|---|\r\n| 1‸ |\r\n| 2 |", "| a |\r\n|---|\r\n| 2‸ |"},
	}
	expect_table_cases(t, cases[:])
}


@(test)
test_md_table_columns :: proc(t: ^testing.T) {
	cases := [?]Table_Case {
		// A new column has a delimiter cell written as the others are
		{
			.Column, 0, .Insert_Before,
			"| a | b |\n|---|:-:|\n| 1‸ | 2 |",
			"|  | a | b |\n|---|---|:-:|\n| ‸ | 1 | 2 |",
		},
		{.Column, 0, .Insert_After, "| a |\n| :-- |\n| 1‸ |", "| a |  |\n| :-- | --- |\n| 1 | ‸ |"},

		// A column's alignment goes and moves with it
		{.Column, 1, .Delete, "| a | b |\n|---|:-:|\n| 1 | 2‸ |", "| a |\n|---|\n| 1‸ |"},
		{
			.Column, 0, .Move_After,
			"| a | b |\n|---|:-:|\n| 1‸ | 2 |\n| 3 | 4 |",
			"| b | a |\n|:-:|---|\n| 2 | 1‸ |\n| 4 | 3 |",
		},

		// A row short of cells gets empty ones; cells past the columns stay.
		// The caret goes with the column moved
		{
			.Column, 1, .Move_Before,
			"| a | b |\n|---|---|\n| 1‸ |\n| 3 | 4 | x |",
			"| b | a |\n|---|---|\n| ‸ | 1 |\n| 4 | 3 | x |",
		},

		// A table written without outer pipes gets them
		{
			.Column, 0, .Insert_Before,
			"a | b\n--|--\n1‸ | 2",
			"|  | a | b |\n| --- | -- | -- |\n| ‸ | 1 | 2 |",
		},

		// Escaped pipes and code stay in their cells
		{
			.Column, 0, .Move_After,
			"| `x\\|y` | b |\n|---|---|\n| 1‸ | 2 |",
			"| b | `x\\|y` |\n|---|---|\n| 2 | 1‸ |",
		},
	}
	expect_table_cases(t, cases[:])
}


// What doesn't apply changes nothing: the only row or column isn't deleted,
// the first isn't moved before, and a menu read on other text does nothing
@(test)
test_md_table_ops_refused :: proc(t: ^testing.T) {
	e := table_view("| a‸ |\n|---|")
	defer destroy_view(e)

	ref := Table_Ref{0, .Row, 0, 1, e.buf.version}
	testing.expect(t, !table_op_applies(ref, .Delete))
	testing.expect(t, !table_op_applies(ref, .Move_Before))
	testing.expect(t, !table_op_applies(ref, .Move_After))
	testing.expect(t, !table_edit(e, ref, .Delete))
	ref.axis = .Column
	testing.expect(t, !table_edit(e, ref, .Delete))

	// Read before an edit
	ref = {0, .Row, 0, 1, e.buf.version}
	textedit.insert(e, "x", .Typing)
	testing.expect(t, !table_edit(e, ref, .Insert_After))
	testing.expect_value(t, buffer.text(&e.buf), "| ax |\n|---|")

	// A view without its document (a file that isn't Markdown since)
	ref = {0, .Row, 0, 1, e.buf.version}
	doc := e.md
	e.md = nil
	testing.expect(t, !table_edit(e, ref, .Insert_After))
	e.md = doc
	testing.expect_value(t, buffer.text(&e.buf), "| ax |\n|---|")
}


// A press on a handle and letting go asks for its menu; dragging it moves its
// row or column to the gap it is let go over; the + bars add a row at the
// bottom and a column at the right. Handles show beside the pointer's row and
// above its column, or the caret's
@(test)
test_md_table_handles :: proc(t: ^testing.T) {
	sync.mutex_lock(&mouse_lock)
	defer sync.mutex_unlock(&mouse_lock)
	defer test_input = {}

	e := table_view(TABLE + "\n\nafter‸")
	defer destroy_view(e)
	layout_visible(e)

	// Nothing shows with the pointer and the caret away
	t_ := table_at(e, 0)
	test_input = {mouse_pos = {e.view.x + 2, e.view.y + e.view.h - 2}}
	testing.expect_value(t, table_shown(e, t_), Shown{-1, -1, false})

	// The caret's cell shows its row's and column's handles
	cell := strings.index(buffer.text(&e.buf), "4")
	textedit.set_single_selection(e, {cell, cell, -1})
	testing.expect_value(t, table_shown(e, t_), Shown{2, 1, true})

	// A press on the first row's handle and letting go: its menu, nothing moves
	textedit.set_single_selection(e, {len(TABLE) + 2, len(TABLE) + 2, -1})
	test_table_menu = nil
	handle, _ := table_control_rect(e, 0, .Row_Handle, 1)
	click(e, center(handle))
	ref, asked := test_table_menu.?
	testing.expect(t, asked, "no menu")
	testing.expect_value(t, ref, Table_Ref{0, .Row, 1, 3, e.buf.version})
	testing.expect_value(t, buffer.text(&e.buf), TABLE + "\n\nafter")

	// Its item, then one undo step back
	testing.expect(t, table_edit(e, ref, .Insert_After))
	want := "| a | b |\n|---|:-:|\n| 1 | 2 |\n|  |  |\n| 3 | 4 |\n\nafter"
	testing.expect_value(t, buffer.text(&e.buf), want)
	textedit.undo(e)
	testing.expect_value(t, buffer.text(&e.buf), TABLE + "\n\nafter")

	// The first column's handle dragged past the last column
	handle, _ = table_control_rect(e, 0, .Column_Handle, 0)
	right, _ := table_control_rect(e, 0, .Add_Column)
	test_table_menu = nil
	drag(e, center(handle), {right.x - 2, handle.y})
	testing.expect(t, test_table_menu == nil, "a drag asked for a menu")
	moved := "| b | a |\n|:-:|---|\n| 2 | 1 |\n| 4 | 3 |\n\nafter"
	testing.expect_value(t, buffer.text(&e.buf), moved)
	textedit.undo(e)

	// The last row's handle dragged above the header
	handle, _ = table_control_rect(e, 0, .Row_Handle, 2)
	box, _ := table_rect(e, 0)
	drag(e, center(handle), {handle.x, box.y + 2})
	header := "| 3 | 4 |\n|---|:-:|\n| a | b |\n| 1 | 2 |\n\nafter"
	testing.expect_value(t, buffer.text(&e.buf), header)
	textedit.undo(e)

	// The + bars, the caret going to the new row or column
	bar, _ := table_control_rect(e, 0, .Add_Row)
	click(e, center(bar))
	with_row := "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 | 4 |\n| ‸ |  |\n\nafter"
	testing.expect_value(t, marked_text(e), with_row)
	textedit.undo(e)

	bar, _ = table_control_rect(e, 0, .Add_Column)
	click(e, center(bar))
	with_col := "| a | b |  |\n|---|:-:|---|\n| 1 | 2 |  |\n| 3 | 4 |  |\n\nafter"
	testing.expect_value(t, buffer.text(&e.buf), with_col)
	textedit.undo(e)
	testing.expect_value(t, buffer.text(&e.buf), TABLE + "\n\nafter")

	// Away from the controls, the press is the text's
	in_cell := [2]f32{box.x + 20, box.y + box.h / 2}
	test_input = {mouse_pos = in_cell, mouse_down = true, mouse_pressed = true}
	testing.expect(t, !e.kind.capture(e.tv), "a press in a cell was taken")
	test_input = {}
	testing.expect(t, !e.kind.capture(e.tv))
}


// Over a line of text that runs into a table, the pointer is the text's: the
// column handles above the table neither show nor take a press there, unless
// the caret is in the table
@(test)
test_md_table_handles_under_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&mouse_lock)
	defer sync.mutex_unlock(&mouse_lock)
	defer test_input = {}

	e := table_view("Notes\n" + TABLE + "\n\nafter‸")
	defer destroy_view(e)
	layout_visible(e)
	t_ := table_at(e, 1)

	// The pointer on the first column's handle, over "Notes"
	handle, _ := table_control_rect(e, 1, .Column_Handle, 0)
	test_input = {mouse_pos = center(handle)}
	testing.expect_value(t, table_shown(e, t_), Shown{-1, -1, false})
	test_table_menu = nil
	click(e, center(handle))
	testing.expect(t, test_table_menu == nil, "a press on the text above asked for a menu")

	// In the table: its row's handle, not its column's over the text
	box, _ := table_rect(e, 1)
	test_input = {mouse_pos = {box.x + 4, box.y + 4}}
	testing.expect_value(t, table_shown(e, t_), Shown{0, -1, true})

	// With the caret in the table, its column's handle shows and opens its menu
	cell := strings.index(buffer.text(&e.buf), "2")
	textedit.set_single_selection(e, {cell, cell, -1})
	handle, _ = table_control_rect(e, 1, .Column_Handle, 1)
	click(e, center(handle))
	ref, asked := test_table_menu.?
	testing.expect(t, asked, "no menu")
	testing.expect_value(t, ref.axis, Table_Axis.Column)
	testing.expect_value(t, ref.index, 1)
}


// The controls take only presses in the view: drawn clipped to it, a control
// past its edge (over another pane or a pane's header) isn't there to press
@(test)
test_md_table_controls_in_view_only :: proc(t: ^testing.T) {
	sync.mutex_lock(&mouse_lock)
	defer sync.mutex_unlock(&mouse_lock)
	defer test_input = {}

	e := table_view(TABLE + "\n\nafter‸")
	defer destroy_view(e)
	layout_visible(e)

	// The view ends halfway down the table
	box, _ := table_rect(e, 0)
	e.view.h = box.y + box.h / 2 - e.view.y

	// The + bar below it, and the right one's part past the view's bottom
	bar, _ := table_control_rect(e, 0, .Add_Row)
	click(e, center(bar))
	testing.expect_value(t, buffer.text(&e.buf), TABLE + "\n\nafter")

	right, _ := table_control_rect(e, 0, .Add_Column)
	below := [2]f32{right.x + right.w / 2, box.y + box.h - 2}
	click(e, below)
	testing.expect_value(t, buffer.text(&e.buf), TABLE + "\n\nafter")
	test_input = {mouse_pos = below}
	testing.expect_value(t, table_shown(e, table_at(e, 0)), Shown{-1, -1, false})

	// Its part in the view still adds a column
	click(e, {right.x + right.w / 2, box.y + 4})
	with_col := "| a | b |  |\n|---|:-:|---|\n| 1 | 2 |  |\n| 3 | 4 |  |\n\nafter"
	testing.expect_value(t, buffer.text(&e.buf), with_col)
}


// --- Helpers -----------------------------------------------------------------------

@(private = "file")
expect_table_cases :: proc(t: ^testing.T, cases: []Table_Case, loc := #caller_location) {
	for c in cases {
		e := table_view(c.before)
		defer destroy_view(e)

		// The table's header line, and its rows or columns
		header := 0
		for header < len(e.md.lines) && table_at(e, header) == nil {
			header += 1
		}
		tb := table_at(e, header)
		if tb == nil {
			testing.expectf(t, false, "no table in %q", c.before, loc = loc)
			continue
		}

		count := table_count(tb, c.axis)
		ref := Table_Ref{tb.first, c.axis, c.index, count, e.buf.version}
		ok := table_edit(e, ref, c.op)
		got := marked_text(e)
		testing.expectf(
			t,
			ok && got == c.want,
			"%v %v %d on %q: got %q, want %q",
			c.op,
			c.axis,
			c.index,
			c.before,
			got,
			c.want,
			loc = loc,
		)
		expect_full_parse(t, e, loc)

		// Still a table, rendered
		first := table_at(e, header)
		testing.expectf(t, first != nil, "%q isn't a table", got, loc = loc)

		// One undo step back
		textedit.undo(e)
		original, _ := strings.replace_all(c.before, "‸", "", context.temp_allocator)
		undone := buffer.text(&e.buf)
		testing.expectf(t, undone == original, "undo gave %q", undone, loc = loc)
	}
}


// A rendered view of `text` with the caret at "‸"
@(private = "file")
table_view :: proc(text: string) -> ^View {
	k := strings.index(text, "‸")
	plain, _ := strings.replace_all(text, "‸", "", context.temp_allocator)
	e := make_view(plain)
	if k >= 0 do textedit.set_single_selection(e, {k, k, -1})
	return e
}


// The text with "‸" at the primary caret
@(private = "file")
marked_text :: proc(e: ^View) -> string {
	s := buffer.text(&e.buf)
	h := e.sels[e.primary].head
	return strings.concatenate({s[:h], "‸", s[h:]}, context.temp_allocator)
}


// The incremental parse matches a full parse
@(private = "file")
expect_full_parse :: proc(t: ^testing.T, e: ^View, loc := #caller_location) {
	textedit.take_changes(e)
	markdown.doc_update(e.md, &e.buf, max(int), time.Hour)

	full: markdown.Doc
	defer markdown.doc_destroy(&full)
	markdown.doc_open(&full, &e.buf)
	markdown.doc_update(&full, &e.buf, max(int), time.Hour)
	for l, k in full.lines {
		a := e.md.lines[k]
		same := a.kind == l.kind && a.aux == l.aux && a.flags == l.flags
		message := "line %d parsed as %v, a full parse gives %v"
		testing.expectf(t, same, message, k, a.kind, l.kind, loc = loc)
	}
}


@(private = "file")
center :: proc(r: gfx.Rect) -> [2]f32 {
	return {r.x + r.w / 2, r.y + r.h / 2}
}


// A press at a point and letting go, as the editor passes them to the view
@(private = "file")
click :: proc(e: ^View, at: [2]f32) {
	drag(e, at, at)
}


// A press at `from`, moved to `to` and let go there
@(private = "file")
drag :: proc(e: ^View, from, to: [2]f32) {
	test_input = {mouse_pos = from, mouse_down = true, mouse_pressed = true}
	e.kind.capture(e.tv)
	test_input = {mouse_pos = to, mouse_down = true}
	e.kind.capture(e.tv)
	test_input = {mouse_pos = to}
	e.kind.capture(e.tv)
	textedit.take_changes(e)
	markdown.doc_update(e.md, &e.buf, max(int), time.Hour)
}
