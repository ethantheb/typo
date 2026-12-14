package mdview

import "core:strings"

import "../buffer"
import "../markdown"
import "../textedit"

// Changing a rendered table's rows and columns: inserting, deleting and moving
// them, as one edit of the Markdown source each (one undo step). A row keeps
// its text; a column's cells move with its alignment in the delimiter row.
// The caret goes to the row or column changed, in the cell it was in


Table_Axis :: enum u8 {
	Row,
	Column,
}

Table_Op :: enum u8 {
	Insert_Before, // a row above, a column left
	Insert_After,  // a row below, a column right
	Move_Before,   // up, left
	Move_After,    // down, right
	Delete,
}

// A row (0 is the header) or column of a table, as its handle's menu was
// opened on it: the table's header line, how many rows or columns it had, and
// the document version it was read in
Table_Ref :: struct {
	header:  int,
	axis:    Table_Axis,
	index:   int,
	count:   int,
	version: u64,
}

// What a new empty cell is written as, and a new delimiter cell
@(private = "file")
EMPTY_CELL :: "  "
@(private = "file")
DELIM_CELL :: "---"


// Whether an operation applies to the row or column a menu was opened on
table_op_applies :: proc(ref: Table_Ref, op: Table_Op) -> bool {
	switch op {
	case .Insert_Before, .Insert_After: return true
	case .Move_Before:                  return ref.index > 0
	case .Move_After:                   return ref.index + 1 < ref.count
	case .Delete:                       return ref.count > 1
	}
	return false
}


// Applies an operation from a handle's menu. Returns false, changing nothing,
// if the document changed since the menu opened or it doesn't apply
table_edit :: proc(e: ^View, ref: Table_Ref, op: Table_Op) -> bool {
	if e.md == nil || e.buf.version != ref.version || !table_op_applies(ref, op) {
		return false
	}

	t := table_for_edit(e, ref.header) or_return
	n := table_count(t, ref.axis)
	i := ref.index
	if i < 0 || i >= n || n != ref.count {
		return false
	}

	switch op {
	case .Insert_Before: table_insert(e, t, ref.axis, i)
	case .Insert_After:  table_insert(e, t, ref.axis, i + 1)
	case .Move_Before:   table_move(e, t, ref.axis, i, i - 1)
	case .Move_After:    table_move(e, t, ref.axis, i, i + 1)
	case .Delete:        table_delete(e, t, ref.axis, i)
	}
	return true
}


// Insert line below or above (dir) with the caret in a rendered table, where a
// line break would split a row and a blank line end the table: an empty row
// below or above the caret's instead (above the header, a line is safe: false
// leaves it to the caller). Several selections with one in a table change
// nothing. Returns false, doing nothing, with no selection in a table
table_insert_line :: proc(e: ^View, dir: int) -> bool {
	if e.md == nil do return false
	md_sync(e)
	begin_caches(e)

	// The table of each selection's line
	tables := make([]^Table, len(e.sels), context.temp_allocator)
	in_table := false
	for s, i in e.sels {
		line := buffer.offset_to_line(&e.buf, s.head)
		if line < len(e.md.lines) do tables[i] = table_at(e, line)
		if tables[i] != nil do in_table = true
	}
	if !in_table do return false
	if len(e.sels) > 1 do return true

	t, ok := table_for_edit(e, tables[0].first)
	if !ok do return true
	row, _ := caret_cell(e, t)
	if dir < 0 && row == 0 {
		return false
	}

	table_insert(e, t, .Row, dir > 0 ? row + 1 : row)
	return true
}


// The table whose header is on line `header`, parsed as the text is now
@(private)
table_for_edit :: proc(e: ^View, header: int) -> (t: ^Table, ok: bool) {
	md_sync(e)
	if header < 0 || header >= len(e.md.lines) {
		return
	}

	begin_caches(e)
	t = table_at(e, header)
	return t, t != nil && t.first == header
}


// A table's rows (its header included) or columns
@(private)
table_count :: proc(t: ^Table, axis: Table_Axis) -> int {
	return axis == .Row ? t.last - t.first : len(t.aligns)
}


// The line of a table's row (0 is the header)
@(private)
row_line :: proc(t: ^Table, row: int) -> int {
	return row == 0 ? t.first : t.first + 1 + row
}


// Inserts an empty row or column at index `at` (0 ..= the count)
@(private)
table_insert :: proc(e: ^View, t: ^Table, axis: Table_Axis, at: int) {
	n := table_count(t, axis)
	order := make([dynamic]int, context.temp_allocator)
	for k in 0 ..< at do append(&order, k)
	append(&order, -1)
	for k in at ..< n do append(&order, k)

	rewrite_table(e, t, axis, order[:], at)
}


// Deletes a row or column; the header's row below takes its place
@(private)
table_delete :: proc(e: ^View, t: ^Table, axis: Table_Axis, index: int) {
	n := table_count(t, axis)
	order := make([dynamic]int, context.temp_allocator)
	for k in 0 ..< n {
		if k != index do append(&order, k)
	}

	rewrite_table(e, t, axis, order[:], min(index, n - 2))
}


// Moves a row or column from index `from` to index `to`
@(private)
table_move :: proc(e: ^View, t: ^Table, axis: Table_Axis, from, to: int) {
	if from == to do return

	n := table_count(t, axis)
	order := make([dynamic]int, context.temp_allocator)
	for k in 0 ..< n {
		if k != from do append(&order, k)
	}
	inject_at(&order, to, from)

	rewrite_table(e, t, axis, order[:], to)
}


// --- Rewriting ---------------------------------------------------------------------

// A line of the table as written: what is before its content (containers),
// and its content; a row's cells as written between its pipes
@(private = "file")
Source_Line :: struct {
	prefix:  string,
	content: string,
	cells:   []string,
}


// Rewrites the table with its rows or columns in a new order: `order` gives
// for each new place the old index, or -1 for a new empty one. The caret goes
// to the new place `target`, in the cell (or row) it was in, else the first
@(private = "file")
rewrite_table :: proc(e: ^View, t: ^Table, axis: Table_Axis, order: []int, target: int) {
	src := read_lines(e, t)
	caret_row, caret_col := caret_cell(e, t)

	// The lines, header and delimiter row first
	lines: []string
	cols := len(t.aligns)
	if axis == .Row {
		lines = reorder_rows(src, order)
	} else {
		lines = reorder_columns(src, order)
		cols = len(order)
	}

	// The cell the caret goes to
	row, col := target, caret_col
	if axis == .Column do row, col = caret_row, target
	row = clamp(row, 0, len(lines) - 2)
	col = clamp(col, 0, cols - 1)
	place := row == 0 ? 0 : row + 1

	// Its offset in the new text
	nl := buffer.newline(&e.buf)
	at := 0
	for line in lines[:place] do at += len(line) + len(nl)
	prefix_len := len(place_prefix(src, place))
	cells := table_cells_of(lines[place], min(prefix_len, len(lines[place])), cols)
	if len(cells) > 0 {
		at += cell_caret(cells[min(col, len(cells) - 1)])
	}

	// One edit over the table's lines
	lo := buffer.line_start(&e.buf, t.first)
	hi := buffer.line_end(&e.buf, t.last)
	text := strings.join(lines, nl, context.temp_allocator)
	edit := textedit.Text_Edit{lo, hi, text, true, {at, at}, true}
	textedit.apply_edits(e, .Other, {edit})

	e.mdv.caretless = false
	e.reveal = true
}


// Where a caret goes in a cell: the end of its text, or in an empty cell after
// the space past its pipe, so what is typed has a space on both sides
@(private)
cell_caret :: proc(c: Table_Cell) -> int {
	if c.text_lo == c.text_hi do return min(c.lo, c.text_hi)
	return c.text_hi
}


// The table's lines as written
@(private = "file")
read_lines :: proc(e: ^View, t: ^Table) -> []Source_Line {
	lines := make([]Source_Line, t.last - t.first + 1, context.temp_allocator)
	for &l, k in lines {
		line := t.first + k
		text, _ := textedit.line_text(e, line)
		content := min(int(markdown.line_detail(e.md, line, text).content[0]), len(text))
		l.prefix = text[:content]
		l.content = text[content:]

		ranges := markdown.row_cells(text, content)
		l.cells = make([]string, len(ranges), context.temp_allocator)
		for r, c in ranges do l.cells[c] = text[r[0]:r[1]]
	}
	return lines
}


// The row (0 is the header) and column of the table the primary caret is in;
// 0, 0 if it isn't in it
@(private)
caret_cell :: proc(e: ^View, t: ^Table) -> (row, col: int) {
	head := e.sels[e.primary].head
	line := buffer.offset_to_line(&e.buf, head)
	if line < t.first || line > t.last {
		return 0, 0
	}

	if line > t.first + 1 do row = line - t.first - 1
	if cells, start, ok := md_row_cells(e, line); ok {
		col = cell_index(cells, head - start)
	}
	return
}


// The lines with the rows in a new order. A row keeps its text; each place
// keeps the containers' prefix of the line that was there (the header's own,
// then the delimiter row's for places past the old last row). A body row that
// becomes the header takes as many cells as the delimiter row, as a header
// must to make the table (header_row)
@(private = "file")
reorder_rows :: proc(src: []Source_Line, order: []int) -> []string {
	delim := src[1]
	cols := len(delim.cells)
	lines := make([]string, len(order) + 1, context.temp_allocator)

	for old, place in order {
		// The row's line, past the delimiter row
		line := place == 0 ? 0 : place + 1
		prefix := place_prefix(src, line)
		if old < 0 {
			lines[line] = strings.concatenate({prefix, empty_row(cols)}, context.temp_allocator)
			continue
		}

		row := src[old == 0 ? 0 : old + 1]
		row.prefix = prefix
		if place == 0 && old != 0 {
			lines[0], delim = header_row(row, delim)
			continue
		}
		lines[line] = strings.concatenate({prefix, row.content}, context.temp_allocator)
	}

	lines[1] = strings.concatenate({delim.prefix, delim.content}, context.temp_allocator)
	return lines
}


// A body row written as the header, with the delimiter row it needs: a row
// short of cells gets empty ones; for a longer one the delimiter row gets more
// columns (as those of a body row past the columns are hidden), so no text goes
@(private = "file")
header_row :: proc(row, delim: Source_Line) -> (line: string, new_delim: Source_Line) {
	cols := len(delim.cells)
	new_delim = delim
	switch {
	case len(row.cells) < cols:
		line = write_row(row, cells_to(row.cells, cols, EMPTY_CELL))

	case len(row.cells) > cols:
		line = strings.concatenate({row.prefix, row.content}, context.temp_allocator)
		cells := cells_to(delim.cells, len(row.cells), new_delimiter_cell(delim))
		written := write_row(delim, cells)
		new_delim.content = written[len(delim.prefix):]

	case:
		line = strings.concatenate({row.prefix, row.content}, context.temp_allocator)
	}
	return
}


// Cells followed by `empty` ones, `count` in all (temp)
@(private = "file")
cells_to :: proc(cells: []string, count: int, empty: string) -> []string {
	out := make([dynamic]string, 0, max(count, len(cells)), context.temp_allocator)
	append(&out, ..cells)
	for len(out) < count {
		append(&out, empty)
	}
	return out[:]
}


// A new delimiter cell, written as the row's first is (padded in a row that
// gets its pipes now)
@(private = "file")
new_delimiter_cell :: proc(delim: Source_Line) -> string {
	lead, _ := row_pipes(delim)
	padded := !lead || (len(delim.cells) > 0 && strings.has_prefix(delim.cells[0], " "))
	return padded ? " " + DELIM_CELL + " " : DELIM_CELL
}


// The containers' prefix of the table's line at `line` once rewritten: the one
// that line had, or the delimiter row's past the old last row
@(private = "file")
place_prefix :: proc(src: []Source_Line, line: int) -> string {
	return line < len(src) ? src[line].prefix : src[1].prefix
}


// A new row of empty cells
@(private = "file")
empty_row :: proc(cols: int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '|')
	for _ in 0 ..< max(cols, 1) {
		strings.write_string(&sb, EMPTY_CELL)
		strings.write_byte(&sb, '|')
	}
	return strings.to_string(sb)
}


// The lines with the columns in a new order: each row's cells as written,
// moved with their pipes (a row short of cells gets empty ones), the
// delimiter row's with their alignments
@(private = "file")
reorder_columns :: proc(src: []Source_Line, order: []int) -> []string {
	delim := src[1]
	new_delim := new_delimiter_cell(delim)

	cols := len(delim.cells)
	lines := make([]string, len(src), context.temp_allocator)
	for l, k in src {
		empty := k == 1 ? new_delim : EMPTY_CELL
		cells := make([dynamic]string, context.temp_allocator)
		for old in order {
			append(&cells, old >= 0 && old < len(l.cells) ? l.cells[old] : empty)
		}

		// Cells past the table's columns stay after them
		for c in cols ..< len(l.cells) do append(&cells, l.cells[c])

		lines[k] = write_row(l, cells[:])
	}
	return lines
}


// Whether a row has a pipe before its first cell and after its last
@(private = "file")
row_pipes :: proc(l: Source_Line) -> (lead, trail: bool) {
	trimmed := strings.trim_space(l.content)
	lead = strings.has_prefix(trimmed, "|")
	trail = strings.has_suffix(trimmed, "|") && !strings.has_suffix(trimmed, "\\|")
	return
}


// A row's line with these cells, between pipes: its own at the ends where it
// has them, else new ones. A row without them gets a space between each pipe
// and the text
@(private = "file")
write_row :: proc(l: Source_Line, cells: []string) -> string {
	content := l.content
	lead, trail := row_pipes(l)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, l.prefix)

	// What is before the first pipe (spaces), and the pipe
	if lead {
		strings.write_string(&sb, content[:strings.index_byte(content, '|') + 1])
	} else {
		strings.write_byte(&sb, '|')
	}

	for cell, c in cells {
		if c > 0 do strings.write_byte(&sb, '|')

		cell := cell
		if !lead || !trail {
			if !strings.has_prefix(cell, " ") {
				cell = strings.concatenate({" ", cell}, context.temp_allocator)
			}
			if !strings.has_suffix(cell, " ") {
				cell = strings.concatenate({cell, " "}, context.temp_allocator)
			}
		}
		strings.write_string(&sb, cell)
	}

	// The closing pipe and what follows it
	if trail {
		strings.write_string(&sb, content[strings.last_index_byte(content, '|'):])
	} else {
		strings.write_byte(&sb, '|')
	}
	return strings.to_string(sb)
}
