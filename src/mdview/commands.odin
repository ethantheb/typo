package mdview

import "core:fmt"
import "core:strings"

import "../buffer"
import "../markdown"
import "../textedit"

// Markdown commands, in either view: inline formatting toggled on each
// selection (or the word at each caret), links, blocks put on lines of their
// own (a table, a code block, a rule), and list, task and heading markers
// toggled on the selected lines. Each is one undo step


Command :: enum u8 {
	Bold,
	Italic,
	Strikethrough,
	Inline_Code,
	Link,
	Table,
	Code_Block,
	Rule,
	Task,
	Bullets,
	Numbers,
	Heading_Up,   // one more #: a paragraph becomes a heading 1, up to heading 6
	Heading_Down, // one # less: a heading 1 becomes a paragraph
}

// A new table: three columns, a header row and one row, the caret in the
// first header cell (TABLE_CARET bytes in)
@(private = "file")
TABLE_ROWS := [?]string{"|  |  |  |", "| --- | --- | --- |", "|  |  |  |"}
@(private = "file")
TABLE_CARET :: 2

@(private = "file")
FENCE :: "```"
@(private = "file")
HASHES :: "######"

@(private = "file")
Block :: enum u8 {
	Table,
	Code,
	Rule,
}


// Runs a Markdown command on the view's document. Returns false if it
// changed nothing
run_command :: proc(e: ^View, cmd: Command) -> bool {
	if e.md == nil do return false
	command_sync(e)

	switch cmd {
	case .Bold:            return toggle_span(e, "**")
	case .Italic:          return toggle_span(e, "*")
	case .Strikethrough:   return toggle_span(e, "~~")
	case .Inline_Code:     return toggle_span(e, "`")
	case .Link:            return insert_link(e)
	case .Table:           return insert_block(e, .Table)
	case .Code_Block:      return insert_block(e, .Code)
	case .Rule:            return insert_block(e, .Rule)
	case .Task:            return toggle_lines(e, .Task)
	case .Bullets:         return toggle_lines(e, .Bullets)
	case .Numbers:         return toggle_lines(e, .Numbers)
	case .Heading_Up:      return toggle_lines(e, .Heading_Up)
	case .Heading_Down:    return toggle_lines(e, .Heading_Down)
	}
	return false
}


// Brings the block structure up to date through the selections, for edits
// made since the last frame
@(private = "file")
command_sync :: proc(e: ^View) {
	textedit.take_changes(e)

	last := 0
	for s in e.sels do last = max(last, textedit.sel_hi(s))
	last_line := buffer.offset_to_line(&e.buf, last)
	markdown.doc_update(e.md, &e.buf, last_line + markdown.LOOKAHEAD_LINES, 0)
}


// --- Inline formatting -------------------------------------------------------------

// Toggles a span's markers ("**", "*", "~~", "`") on each selection, or the
// word at each caret: removed where they are around it or at its ends, else
// added. A caret outside a word gets an empty pair to type in. A selection
// over a table's cells toggles them in each cell (cell_pieces)
@(private = "file")
toggle_span :: proc(e: ^View, marker: string) -> bool {
	edits := make([dynamic]textedit.Text_Edit, context.temp_allocator)
	for s, i in e.sels {
		pieces := cell_pieces(e, s)
		if len(pieces) == 0 {
			add_edit(&edits, kept(s, i == e.primary))
			continue
		}

		for piece, k in pieces {
			ed := span_edit(e, piece, marker)
			ed.primary = i == e.primary && k == len(pieces) - 1
			add_edit(&edits, ed)
		}
	}

	textedit.apply_edits(e, .Other, edits[:])
	return true
}


// The parts of a selection a span or a link goes around: the selection itself,
// or one reaching a table's rows split into its part of each line, and on a
// row its part of each cell's text (none on the delimiter row), so markers
// never take in a cell's pipes. Empty when none of its text is in a cell or a
// line (temp)
@(private = "file")
cell_pieces :: proc(e: ^View, s: Selection) -> []Selection {
	pieces := make([dynamic]Selection, context.temp_allocator)
	lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
	first := buffer.offset_to_line(&e.buf, lo)
	last := buffer.offset_to_line(&e.buf, hi)
	if lo == hi || !reaches_table(e, first, last) {
		append(&pieces, s)
		return pieces[:]
	}

	for line in first ..= last {
		text, start := textedit.line_text(e, line)
		a := max(lo, start)
		b := min(hi, start + len(text))

		switch {
		case is_delimiter_row(e, line):
		case is_table_row(e, line):
			// Each cell's text it covers
			detail := markdown.line_detail(e.md, line, text)
			content := min(int(detail.content[0]), len(text))
			for c in table_cells_of(text, content, max(int)) {
				piece_lo := max(a, start + c.text_lo)
				piece_hi := min(b, start + c.text_hi)
				if piece_lo < piece_hi do append(&pieces, directed(s, piece_lo, piece_hi))
			}
		case a < b:
			append(&pieces, directed(s, a, b))
		}
	}
	return pieces[:]
}


// Whether any of lines [first, last] is a table's
@(private = "file")
reaches_table :: proc(e: ^View, first, last: int) -> bool {
	for line in first ..= last {
		if is_delimiter_row(e, line) || is_table_row(e, line) {
			return true
		}
	}
	return false
}


// Whether a line is a table's header or one of its body rows
@(private = "file")
is_table_row :: proc(e: ^View, line: int) -> bool {
	if line >= len(e.md.lines) do return false
	return e.md.lines[line].kind == .Table_Row || markdown.is_table_header(e.md, line)
}


@(private = "file")
is_delimiter_row :: proc(e: ^View, line: int) -> bool {
	return line < len(e.md.lines) && e.md.lines[line].kind == .Table_Delim
}


// [lo, hi] selected the way `s` is: its head at the end it has it
@(private = "file")
directed :: proc(s: Selection, lo, hi: int) -> Selection {
	if s.anchor > s.head do return {hi, lo, -1}
	return {lo, hi, -1}
}


// An edit that changes nothing and keeps a selection where it is
@(private = "file")
kept :: proc(s: Selection, primary: bool) -> textedit.Text_Edit {
	lo := textedit.sel_lo(s)
	sel := [2]int{s.anchor - lo, s.head - lo}
	return {lo = lo, hi = lo, selects = true, sel = sel, primary = primary}
}


// Adds a selection's edit, unless it would reach into the edit before (two
// selections in one place): that selection is left out
@(private = "file")
add_edit :: proc(edits: ^[dynamic]textedit.Text_Edit, ed: textedit.Text_Edit) {
	if len(edits) > 0 {
		prev := edits[len(edits) - 1]
		if ed.lo < prev.hi || ed.lo == prev.lo {
			if ed.primary do edits[len(edits) - 1].primary = true
			return
		}
	}
	append(edits, ed)
}


// The edit that toggles a span's markers on one selection
@(private = "file")
span_edit :: proc(e: ^View, s: Selection, marker: string) -> textedit.Text_Edit {
	n := len(marker)
	lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
	caret := lo == hi

	// A caret in a word works on the word (without the _s around it, which
	// may be its markers); a selection without the spaces at its ends
	chars := span_chars(marker)
	if caret {
		lo, hi = word_around(e, lo)
		lo, hi = strip_markers(e, lo, hi, s.head, chars)
	} else {
		lo, hi = trim_range(e, lo, hi)
	}
	text := string(buffer.read_alloc(&e.buf, lo, hi))

	// Markers around it: removed
	for i in 0 ..< len(chars) {
		c := chars[i]
		before := run_before(e, lo, c)
		after := run_after(e, hi, c)
		if span_on(marker, min(before, after)) {
			sel := place(s, caret, lo, 0, len(text))
			return {lo = lo - n, hi = hi + n, text = text, selects = true, sel = sel}
		}
	}

	// Markers at its ends (selected with it): removed
	for i in 0 ..< len(chars) {
		c := chars[i]
		first := run_length(text, c, 0, 1)
		last := run_length(text, c, len(text) - 1, -1)
		if first + last > len(text) || !span_on(marker, min(first, last)) {
			continue
		}

		inner := strings.concatenate(
			{text[:first - n], text[first:len(text) - last], text[len(text) - last + n:]},
			context.temp_allocator,
		)
		sel := place(s, false, lo, 0, len(inner))
		return {lo = lo, hi = hi, text = inner, selects = true, sel = sel}
	}

	// Else added around it
	wrapped := strings.concatenate({marker, text, marker}, context.temp_allocator)
	sel := place(s, caret, lo, n, len(text))
	return {lo = lo, hi = hi, text = wrapped, selects = true, sel = sel}
}


// Where a selection goes in a span edit's text whose span text (text_len
// bytes, from document offset lo) starts `at` bytes in: a caret where it was in
// the text, a selection over all of it
@(private = "file")
place :: proc(s: Selection, caret: bool, lo, at, text_len: int) -> [2]int {
	if caret do return {s.head - lo + at, s.head - lo + at}
	if s.anchor > s.head do return {at + text_len, at}
	return {at, at + text_len}
}


// The characters a span's markers may be made of: emphasis takes * or _
@(private = "file")
span_chars :: proc(marker: string) -> string {
	switch marker {
	case "**", "*": return "*_"
	case "~~":      return "~"
	}
	return "`"
}


// Whether `run` marker characters on both sides of text make the span: bold
// takes two, italic one (or three, bold and italic), strikethrough two, code one
@(private = "file")
span_on :: proc(marker: string, run: int) -> bool {
	switch marker {
	case "**", "~~": return run >= 2
	case "*":        return run == 1 || run >= 3
	}
	return run >= 1
}


// How many characters c come right before `at` (at most three)
@(private = "file")
run_before :: proc(e: ^View, at: int, c: u8) -> int {
	lo := max(at - 3, 0)
	text := string(buffer.read_alloc(&e.buf, lo, at))
	return run_length(text, c, len(text) - 1, -1)
}


// How many characters c come right after `at` (at most three)
@(private = "file")
run_after :: proc(e: ^View, at: int, c: u8) -> int {
	hi := min(at + 3, buffer.length(&e.buf))
	text := string(buffer.read_alloc(&e.buf, at, hi))
	return run_length(text, c, 0, 1)
}


// How many characters c there are in a row from text[i], going by `step`
@(private = "file")
run_length :: proc(text: string, c: u8, i, step: int) -> (n: int) {
	for k := i; k >= 0 && k < len(text) && text[k] == c; k += step {
		n += 1
	}
	return
}


// The word around a caret (letters, digits, _ and any non-ASCII), or the caret
// alone outside one
@(private = "file")
word_around :: proc(e: ^View, at: int) -> (lo, hi: int) {
	// A window of a long line around the caret
	text, start := textedit.line_text_at(e, at)
	a, b := at - start, at - start

	for a > 0 && is_word_byte(text[a - 1]) {
		a -= 1
	}
	for b < len(text) && is_word_byte(text[b]) {
		b += 1
	}
	return start + a, start + b
}


@(private = "file")
is_word_byte :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		return true
	}
	return c >= 0x80
}


// A word [lo, hi] around a caret at `head` without the marker characters at
// its ends ("__word__" is "word"), not past the caret
@(private = "file")
strip_markers :: proc(e: ^View, lo, hi, head: int, chars: string) -> (int, int) {
	text := string(buffer.read_alloc(&e.buf, lo, hi))
	a, b := 0, len(text)
	for a < b && strings.index_byte(chars, text[a]) >= 0 {
		a += 1
	}
	for b > a && strings.index_byte(chars, text[b - 1]) >= 0 {
		b -= 1
	}
	if a == b do return head, head
	return min(lo + a, head), max(lo + b, head)
}


// [lo, hi] without the whitespace at its ends
@(private = "file")
trim_range :: proc(e: ^View, lo, hi: int) -> (int, int) {
	text := string(buffer.read_alloc(&e.buf, lo, hi))
	trimmed := strings.trim_space(text)
	if trimmed == "" do return lo, hi

	lead := strings.index(text, trimmed)
	return lo + lead, lo + lead + len(trimmed)
}


// --- Links -------------------------------------------------------------------------

// Makes each selection (or the word at each caret) a link: "[text]()" with the
// caret in the parentheses, or "[](url)" with it in the brackets when the
// text is an address. A caret outside a word gets "[]()". A selection over a
// table's cells makes a link in each cell (cell_pieces)
@(private = "file")
insert_link :: proc(e: ^View) -> bool {
	edits := make([dynamic]textedit.Text_Edit, context.temp_allocator)
	for s, i in e.sels {
		pieces := cell_pieces(e, s)
		if len(pieces) == 0 {
			add_edit(&edits, kept(s, i == e.primary))
			continue
		}

		for piece, k in pieces {
			ed := link_edit(e, piece)
			ed.primary = i == e.primary && k == len(pieces) - 1
			add_edit(&edits, ed)
		}
	}

	textedit.apply_edits(e, .Other, edits[:])
	return true
}


// The edit making one selection a link
@(private = "file")
link_edit :: proc(e: ^View, s: Selection) -> textedit.Text_Edit {
	lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
	if lo == hi {
		lo, hi = word_around(e, lo)
	} else {
		lo, hi = trim_range(e, lo, hi)
	}
	text := string(buffer.read_alloc(&e.buf, lo, hi))

	link: string
	caret: int
	if is_address(text) {
		link = fmt.tprintf("[](%s)", text)
		caret = 1
	} else {
		link = fmt.tprintf("[%s]()", text)
		caret = len(text) + 3
	}
	if text == "" do caret = 1

	return {lo = lo, hi = hi, text = link, selects = true, sel = {caret, caret}}
}


@(private = "file")
is_address :: proc(text: string) -> bool {
	if strings.contains_any(text, " \t\n") do return false

	return strings.contains(text, "://") ||
	       strings.has_prefix(text, "www.") ||
	       strings.has_prefix(text, "mailto:")
}


// --- Blocks ------------------------------------------------------------------------

// Puts a block on lines of its own at each caret, with a blank line before and
// after it: on a blank line in place of it, else after the block the caret is
// in (a paragraph, a table, a code block). A code block over a selection takes
// the selected lines in. The caret goes in the table's first header cell,
// after a code block's opening fence (for its language) or after the rule
@(private = "file")
insert_block :: proc(e: ^View, block: Block) -> bool {
	nl := buffer.newline(&e.buf)
	edits := make([dynamic]textedit.Text_Edit, context.temp_allocator)

	for s, i in e.sels {
		ed: textedit.Text_Edit
		if block == .Code && textedit.sel_lo(s) != textedit.sel_hi(s) {
			ed = fence_lines(e, s, nl)
		} else {
			ed = block_edit(e, s, block, nl)
		}

		// Carets in one block put one there
		ed.primary = i == e.primary
		add_edit(&edits, ed)
	}

	textedit.apply_edits(e, .Other, edits[:])
	return true
}


// The edit putting a new block at a caret. In a quote or a list item, its
// lines continue the caret line's containers
@(private = "file")
block_edit :: proc(e: ^View, s: Selection, block: Block, nl: string) -> textedit.Text_Edit {
	line := buffer.offset_to_line(&e.buf, s.head)
	text, start := textedit.line_text(e, line)
	count := buffer.line_count(&e.buf)

	// In place of a blank line (not one in a code block), or after the block
	// the caret is in, continuing its containers
	lo, hi, before, after_line: int
	prefix, blank_prefix, sep_before: string
	blank := strings.trim_space(text) == ""
	if line < len(e.md.lines) && e.md.lines[line].kind != .Blank {
		blank = false
	}
	if blank {
		lo, hi = start, start + len(text)
		after_line = line + 1
		if line > 0 && !line_blank(e, line - 1) {
			sep_before = nl
		}
	} else {
		prefix, _ = container_prefix(e, line)
		blank_prefix = strings.trim_right_space(prefix)

		last := block_last_line(e, line)
		lo = buffer.line_end(&e.buf, last)
		hi = lo
		after_line = last + 1
		parts := [?]string{nl, blank_prefix, nl, prefix}
		sep_before = strings.concatenate(parts[:], context.temp_allocator)
	}
	before = len(sep_before)

	// A blank line after it, unless one follows; a rule ends with a line for
	// the caret
	has_next := after_line < count
	sep_after := ""
	if has_next && !line_blank(e, after_line) {
		sep_after = strings.concatenate({nl, blank_prefix}, context.temp_allocator)
	}
	if block == .Rule && (!has_next || sep_after != "") {
		sep_after = strings.concatenate({nl, prefix}, context.temp_allocator)
	}

	// Each line after the first in the containers too
	next_line := strings.concatenate({nl, prefix}, context.temp_allocator)
	fence := [?]string{FENCE, next_line, next_line, FENCE}
	body: string
	switch block {
	case .Table: body = strings.join(TABLE_ROWS[:], next_line, context.temp_allocator)
	case .Code:  body = strings.concatenate(fence[:], context.temp_allocator)
	case .Rule:  body = "---"
	}
	inserted := strings.concatenate({sep_before, body, sep_after}, context.temp_allocator)

	// Where the caret goes: after a rule, the start of the line after it (past
	// the newline that follows the insert when it ends without one)
	caret: int
	switch block {
	case .Table: caret = before + TABLE_CARET
	case .Code:  caret = before + len(FENCE)
	case .Rule:  caret = len(inserted) + (sep_after == "" ? len(nl) : 0)
	}
	return {lo, hi, inserted, true, {caret, caret}, false}
}


// The edit putting the lines of a selection in a code block
@(private = "file")
fence_lines :: proc(e: ^View, s: Selection, nl: string) -> textedit.Text_Edit {
	lo_line := buffer.offset_to_line(&e.buf, textedit.sel_lo(s))
	hi_line := last_selected_line(e, s)
	count := buffer.line_count(&e.buf)

	lo := buffer.line_start(&e.buf, lo_line)
	hi := buffer.line_end(&e.buf, hi_line)
	lines := string(buffer.read_alloc(&e.buf, lo, hi))

	// The fences in the first line's quote (lines in a list item keep their
	// markers, so the fences go outside it)
	prefix, raw := container_prefix(e, lo_line)
	if prefix != raw do prefix = ""
	blank_prefix := strings.trim_right_space(prefix)

	before, after: string
	if lo_line > 0 && !line_blank(e, lo_line - 1) {
		before = strings.concatenate({blank_prefix, nl}, context.temp_allocator)
	}
	if hi_line + 1 < count && !line_blank(e, hi_line + 1) {
		after = strings.concatenate({nl, blank_prefix}, context.temp_allocator)
	}
	parts := [?]string{before, prefix, FENCE, nl, lines, nl, prefix, FENCE, after}
	text := strings.concatenate(parts[:], context.temp_allocator)

	caret := len(before) + len(prefix) + len(FENCE)
	return {lo, hi, text, true, {caret, caret}, false}
}


// The prefix of lines continuing a line's containers: its quote markers, and
// spaces for its list markers ("> - " gives ">   "); and the line's own
@(private = "file")
container_prefix :: proc(e: ^View, line: int) -> (prefix, raw: string) {
	if line >= len(e.md.lines) do return "", ""

	text, _ := textedit.line_text(e, line)
	content := int(markdown.line_detail(e.md, line, text).content[0])
	raw = text[:clamp(content, 0, len(text))]

	cont := transmute([]u8)strings.clone(raw, context.temp_allocator)
	for &c in cont {
		if c != '>' && c != '\t' {
			c = ' '
		}
	}
	return string(cont), raw
}


// The last line of the block (paragraph, table, code block...) a line is in
@(private = "file")
block_last_line :: proc(e: ^View, line: int) -> int {
	n := min(len(e.md.lines), buffer.line_count(&e.buf))
	last := line
	for last + 1 < n {
		next := e.md.lines[last + 1]
		if next.kind == .Blank || next.first == 0 {
			break
		}
		last += 1
	}
	return last
}


@(private = "file")
line_blank :: proc(e: ^View, line: int) -> bool {
	text, _ := textedit.line_text(e, line)
	return strings.trim_space(text) == ""
}


// The last line a selection covers: a selection ending at a line's start
// doesn't take that line
@(private = "file")
last_selected_line :: proc(e: ^View, s: Selection) -> int {
	lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
	line := buffer.offset_to_line(&e.buf, hi)
	if hi > lo && hi == buffer.line_start(&e.buf, line) && line > 0 {
		line -= 1
	}
	return line
}


// --- Lines -------------------------------------------------------------------------

// A line's markers: its indentation and quote markers, a list item's marker
// and task box, a heading's #s (each a byte range; empty when it has none)
@(private = "file")
Line_Marks :: struct {
	text:     string,
	indent:   int,    // where the text starts after indentation and quote markers
	bullet:   [2]int, // "- ", "* " or "+ "
	number:   [2]int, // "1. " or "1) "
	digits:   string,
	task:     [2]int, // "[ ] " or "[x] "
	checked:  bool,
	heading:  [2]int, // "## "
	level:    int,
}


@(private = "file")
Line_Toggle :: enum u8 {
	Task,
	Bullets,
	Numbers,
	Heading_Up,
	Heading_Down,
}


// Toggles list, task or heading markers on the lines the selections cover
// (blank lines among them are left as they are; a caret alone on a blank line
// gets the marker to type after). Lines in code, tables and front matter keep
// theirs
@(private = "file")
toggle_lines :: proc(e: ^View, toggle: Line_Toggle) -> bool {
	headings := toggle == .Heading_Up || toggle == .Heading_Down
	lines := selected_lines(e, headings)
	if len(lines) == 0 do return false

	marks := make([]Line_Marks, len(lines), context.temp_allocator)
	for line, i in lines do marks[i] = line_marks(e, line)

	// Whether every line has the marker already, to take it off them all
	all_bullets := true
	all_numbers := true
	all_tasks := true
	any_open := false
	for m in marks {
		all_bullets &&= m.bullet != {}
		all_numbers &&= m.number != {}
		all_tasks &&= m.task != {}
		if m.task != {} && !m.checked {
			any_open = true
		}
	}

	edits := make([dynamic]Line_Edit, context.temp_allocator)
	number := first_number(e, lines[0])
	for line, i in lines {
		m := marks[i]
		start := buffer.line_start(&e.buf, line)

		switch toggle {
		case .Task:
			task_edit(&edits, start, m, all_tasks, any_open)
		case .Bullets:
			bullet_edit(&edits, start, m, all_bullets)
		case .Numbers:
			number_edit(&edits, start, m, all_numbers, number)
			number += 1
		case .Heading_Up, .Heading_Down:
			up := toggle == .Heading_Up
			// A setext heading over several lines stays as it is
			if level, ok := setext_level(e, line); ok {
				setext_edit(&edits, e, line, m, level, up)
			} else if !setext_text(e, line) {
				heading_edit(&edits, start, m, up)
			}
		}
	}
	if len(edits) == 0 do return false

	apply_marker_edits(e, edits[:])
	return true
}


// Applies marker edits (sorted, not overlapping) as one undo step. A caret at
// a marker ends up after it, ready to type; a selection starting at one takes
// it in
@(private = "file")
apply_marker_edits :: proc(e: ^View, edits: []Line_Edit) {
	changes := make([]textedit.Text_Edit, len(edits), context.temp_allocator)
	for ed, i in edits {
		changes[i] = {lo = ed.pos, hi = ed.pos + ed.remove, text = ed.insert}
	}

	moved := make([]Selection, len(e.sels), context.temp_allocator)
	for s, i in e.sels {
		if s.anchor == s.head {
			at := marker_moved(s.head, edits, false)
			moved[i] = {at, at, -1}
			continue
		}

		// The selection's start stays before a marker there
		forward := s.anchor < s.head
		lo := marker_moved(textedit.sel_lo(s), edits, true)
		hi := marker_moved(textedit.sel_hi(s), edits, false)
		moved[i] = forward ? {lo, hi, -1} : {hi, lo, -1}
	}
	textedit.apply_edits(e, .Other, changes, moved = moved)
}


// Where offset x is after marker edits. At an edit's start it goes after what
// the edit puts there, or before it with `stay`; inside a replaced range, to
// the end of what replaced it
@(private = "file")
marker_moved :: proc(x: int, edits: []Line_Edit, stay: bool) -> int {
	d := 0
	for ed in edits {
		switch {
		case x < ed.pos, x == ed.pos && stay:
			return x + d
		case x >= ed.pos + ed.remove && ed.remove > 0, x > ed.pos + ed.remove:
			d += len(ed.insert) - ed.remove
		case:
			return ed.pos + d + len(ed.insert)
		}
	}
	return x + d
}


// The lines the selections cover that markers may go on, in order. Blank lines
// count only for a single caret on one. A setext heading's text line is one
// for heading levels (its underline standing for it) and none for list markers
@(private = "file")
selected_lines :: proc(e: ^View, headings: bool) -> []int {
	lines := make([dynamic]int, context.temp_allocator)
	for s in e.sels {
		first := buffer.offset_to_line(&e.buf, textedit.sel_lo(s))
		last := last_selected_line(e, s)
		for l in first ..= last {
			line := l
			if headings && is_underline(e, line) {
				line -= 1
			}

			taken := len(lines) > 0 && lines[len(lines) - 1] >= line
			if taken || !takes_markers(e, line) {
				continue
			}
			if !headings && setext_text(e, line) {
				continue
			}
			append(&lines, line)
		}
	}

	if len(lines) == 1 && len(e.sels) == 1 {
		return lines[:]
	}

	// Blank lines among others are skipped
	kept := make([dynamic]int, 0, len(lines), context.temp_allocator)
	for line in lines {
		if !line_blank(e, line) do append(&kept, line)
	}
	return kept[:]
}


// Whether a line's text is Markdown (not code, a table or front matter)
@(private = "file")
takes_markers :: proc(e: ^View, line: int) -> bool {
	if line >= len(e.md.lines) do return true

	#partial switch e.md.lines[line].kind {
	case .Fence_Open, .Fence_Body, .Fence_Close, .Indented_Code, .Html, .Table_Delim,
	     .Table_Row, .Front_Matter_Fence, .Front_Matter_Body, .Math_Fence, .Math_Body,
	     .Thematic_Break, .Setext_Underline, .Link_Ref_Def, .Footnote_Def:
		return false
	}
	return !markdown.is_table_header(e.md, line)
}


@(private = "file")
is_underline :: proc(e: ^View, line: int) -> bool {
	return line > 0 && line < len(e.md.lines) && e.md.lines[line].kind == .Setext_Underline
}


// Whether a line is the text of a setext heading (of one or more lines)
@(private = "file")
setext_text :: proc(e: ^View, line: int) -> bool {
	if line >= len(e.md.lines) do return false

	last := line
	for last + 1 < len(e.md.lines) {
		next := e.md.lines[last + 1]
		if next.kind != .Paragraph || next.first == 0 {
			break
		}
		last += 1
	}
	return is_underline(e, last + 1)
}


// A setext heading's level, when `line` is its only text line: 1 under "===",
// 2 under "---"
@(private = "file")
setext_level :: proc(e: ^View, line: int) -> (level: int, ok: bool) {
	// Its first line, right above the underline
	if line >= len(e.md.lines) || e.md.lines[line].first != 0 {
		return 0, false
	}
	if !is_underline(e, line + 1) do return 0, false

	text, _ := textedit.line_text(e, line + 1)
	under := strings.trim_space(text)
	return strings.has_prefix(under, "=") ? 1 : 2, true
}


// A setext heading one level up or down, written as an ATX heading (its
// underline removed), or a paragraph below level 1
@(private = "file")
setext_edit :: proc(
	edits: ^[dynamic]Line_Edit,
	e: ^View,
	line: int,
	m: Line_Marks,
	level: int,
	up: bool,
) {
	start := buffer.line_start(&e.buf, line)
	new_level := up ? min(level + 1, 6) : level - 1

	if new_level > 0 {
		hashes := HASHES
		marker := fmt.tprintf("%s ", hashes[:new_level])
		at := max(m.indent, m.bullet[1], m.number[1], m.task[1])
		append(edits, Line_Edit{start + at, 0, marker})
	}

	// The underline, with the line break before it
	text_end := buffer.line_end(&e.buf, line)
	under_end := buffer.line_end(&e.buf, line + 1)
	append(edits, Line_Edit{text_end, under_end - text_end, ""})
}


// Reads a line's markers
@(private = "file")
line_marks :: proc(e: ^View, line: int) -> (m: Line_Marks) {
	text, _ := textedit.line_text(e, line)
	m.text = text
	i := 0

	// Indentation and quote markers
	for i < len(text) {
		switch text[i] {
		case ' ', '\t', '>':
			i += 1
			continue
		}
		break
	}
	m.indent = i

	// A list item's marker
	if i < len(text) && strings.index_byte("-*+", text[i]) >= 0 && spaced(text, i + 1) {
		m.bullet = {i, marker_end(text, i + 1)}
		i = m.bullet[1]
	} else {
		d := i
		for d < len(text) && d - i < 9 && text[d] >= '0' && text[d] <= '9' {
			d += 1
		}
		ordered := d > i && d < len(text) && (text[d] == '.' || text[d] == ')')
		if ordered && spaced(text, d + 1) {
			m.number = {i, marker_end(text, d + 1)}
			m.digits = text[i:d]
			i = m.number[1]
		}
	}

	// A task box after it
	if m.bullet != {} || m.number != {} {
		box := text[i:min(i + 3, len(text))]
		if (box == "[ ]" || box == "[x]" || box == "[X]") && spaced(text, i + 3) {
			m.task = {i, marker_end(text, i + 3)}
			m.checked = box != "[ ]"
			i = m.task[1]
		}
	}

	// A heading's #s
	h := i
	for h < len(text) && text[h] == '#' && h - i < 7 {
		h += 1
	}
	if h > i && h - i <= 6 && spaced(text, h) {
		m.heading = {i, marker_end(text, h)}
		m.level = h - i
	}
	return
}


// Whether a marker ending at i is followed by a space or the line's end
@(private = "file")
spaced :: proc(text: string, i: int) -> bool {
	return i >= len(text) || text[i] == ' ' || text[i] == '\t'
}


// Past one space or tab after a marker ending at i
@(private = "file")
marker_end :: proc(text: string, i: int) -> int {
	return i < len(text) ? i + 1 : i
}


// The number a new numbered item on `line` takes: one more than an item just
// above it, else 1
@(private = "file")
first_number :: proc(e: ^View, line: int) -> int {
	if line == 0 do return 1

	above := line_marks(e, line - 1)
	if above.number == {} do return 1

	n := 0
	for c in above.digits do n = n * 10 + int(c - '0')
	return n + 1
}


// Unchecked tasks are checked (all of them, if any is), checked ones
// unchecked; other lines become unchecked tasks
@(private = "file")
task_edit :: proc(edits: ^[dynamic]Line_Edit, start: int, m: Line_Marks, all, any_open: bool) {
	if all {
		box := any_open ? "[x]" : "[ ]"
		append(edits, Line_Edit{start + m.task[0], 3, box})
		return
	}
	if m.task != {} do return

	at := m.indent
	box := "- [ ] "
	if m.bullet != {} || m.number != {} {
		at = max(m.bullet[1], m.number[1])
		box = "[ ] "
	}
	append(edits, Line_Edit{start + at, 0, box})
}


// Every line a bullet item, or none
@(private = "file")
bullet_edit :: proc(edits: ^[dynamic]Line_Edit, start: int, m: Line_Marks, all: bool) {
	if all {
		hi := max(m.bullet[1], m.task[1])
		append(edits, Line_Edit{start + m.bullet[0], hi - m.bullet[0], ""})
		return
	}
	if m.bullet != {} do return

	if m.number != {} {
		append(edits, Line_Edit{start + m.number[0], m.number[1] - m.number[0], "- "})
		return
	}
	append(edits, Line_Edit{start + m.indent, 0, "- "})
}


// Every line a numbered item, in order from `number`, or none
@(private = "file")
number_edit :: proc(
	edits: ^[dynamic]Line_Edit,
	start: int,
	m: Line_Marks,
	all: bool,
	number: int,
) {
	if all {
		hi := max(m.number[1], m.task[1])
		append(edits, Line_Edit{start + m.number[0], hi - m.number[0], ""})
		return
	}

	marker := fmt.tprintf("%d. ", number)
	switch {
	case m.number != {}:
		old := m.text[m.number[0]:m.number[1]]
		if old != marker {
			append(edits, Line_Edit{start + m.number[0], len(old), marker})
		}
	case m.bullet != {}:
		append(edits, Line_Edit{start + m.bullet[0], m.bullet[1] - m.bullet[0], marker})
	case:
		append(edits, Line_Edit{start + m.indent, 0, marker})
	}
}


// One heading level up (a paragraph to heading 1, at most heading 6) or down
// (heading 1 to a paragraph), as Markdown All in One does
@(private = "file")
heading_edit :: proc(edits: ^[dynamic]Line_Edit, start: int, m: Line_Marks, up: bool) {
	level := up ? min(m.level + 1, 6) : max(m.level - 1, 0)
	if level == m.level do return

	marker := ""
	hashes := HASHES
	if level > 0 do marker = fmt.tprintf("%s ", hashes[:level])
	if m.heading != {} {
		append(edits, Line_Edit{start + m.heading[0], m.heading[1] - m.heading[0], marker})
		return
	}
	at := max(m.indent, m.bullet[1], m.number[1], m.task[1])
	append(edits, Line_Edit{start + at, 0, marker})
}

