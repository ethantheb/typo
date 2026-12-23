package textedit

import "base:intrinsics"
import "core:unicode/utf8"

import "../buffer"

// Columns of many places on a line, counted as visual_col counts them. A
// cursor counts on from one place to the next instead of each from the line's
// start, and a line drawn scrolled sideways works out only the columns it
// draws (Line_Cols), so marking many places on a long line costs the columns
// in view, not the line's length for each place. A long line's columns are
// marked every COL_MARK_STRIDE bytes (Col_Marks), as far along it as was
// asked, so a count starts near where it is asked; an editor keeps its long
// lines' marks for the text as it is (Col_Table), and keys at many carets on
// a long line read it once


// Bytes between a long line's marks
COL_MARK_STRIDE :: 4 << 10
// Lines at least this long are marked, and kept in a Col_Table
COL_LONG_LINE :: COL_MARK_STRIDE
// Long lines whose text a Col_Table keeps for keys: a caret's line and the
// one it moves to
COL_KEY_TEXTS :: 2

// A character's start on a line and its column
Col_Mark :: struct {
	at, col: int,
}

// A long line's marks: its start, then the first character start at or past
// each COL_MARK_STRIDE bytes from the mark before, made as far as asked
Col_Marks :: struct {
	marks: [dynamic]Col_Mark,
	whole: bool, // made to the line's end
}


// A count of columns along a line: the column at byte `at`, counted from
// `from`, where it starts over for a byte before it, or from the line's mark
// before a byte further on
Col_Cursor :: struct {
	text:     string,
	from:     int, // a character's start ...
	from_col: int, // ... and its column
	at:       int, // a character's start, at or after `from`
	col:      int,
	marks:    ^Col_Marks, // the line's marks if it is long, else nil
}


// The column at byte `i` (not before the cursor's `from`), counted on from the
// cursor's place, or over from `from` or a mark. A byte inside a character is
// a column on for each byte of the character before it, as visual_col counts
// a cut character
cursor_col :: proc(c: ^Col_Cursor, i: int) -> int {
	end := min(i, len(c.text))
	if end < c.at {
		c.at, c.col = c.from, c.from_col
	}
	if end - c.at > COL_MARK_STRIDE {
		cursor_jump(c, mark_at_byte(c.marks, c.text, end))
	}

	for c.at < end {
		plain := plain_bytes(c.text, c.at, end)
		c.at += plain
		c.col += plain
		if c.at >= end do break

		next, size := col_after(c.text, c.at, c.col)
		if c.at + size > end do break

		c.at += size
		c.col = next
	}
	return c.col + (end - c.at)
}


// The byte nearest column `col`, as byte_at_col finds it, counted on from the
// cursor's place, or over from `from` or a mark. Keep a cursor for this or for
// cursor_col, not both
cursor_byte :: proc(c: ^Col_Cursor, col: int) -> int {
	if col < c.col {
		c.at, c.col = c.from, c.from_col
	}
	cursor_jump(c, mark_at_col(c.marks, c.text, col))

	for c.at < len(c.text) {
		plain := plain_bytes(c.text, c.at, plain_limit(c.text, c.at, col - c.col))
		c.at += plain
		c.col += plain
		if c.at >= len(c.text) do break

		next, size := col_after(c.text, c.at, c.col)
		if col < next {
			// Inside a wide character (a tab): the nearer edge
			return col - c.col <= next - col ? c.at : c.at + size
		}

		c.at += size
		c.col = next
	}
	return len(c.text)
}


// Moves a cursor on to mark m if m is past it
@(private = "file")
cursor_jump :: proc(c: ^Col_Cursor, m: Col_Mark) {
	if m.at > c.at {
		c.at, c.col = m.at, m.col
	}
}


// The last mark of line `text` at or before byte i, the line's start without
// marks: the marks made that far first
@(private = "file")
mark_at_byte :: proc(m: ^Col_Marks, text: string, i: int) -> Col_Mark {
	if m == nil do return {}
	for !m.whole && (len(m.marks) == 0 || last_mark(m).at + COL_MARK_STRIDE <= i) {
		mark_next(m, text)
	}

	lo, hi := 0, len(m.marks)
	for lo < hi {
		mid := (lo + hi) / 2
		if m.marks[mid].at <= i {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo > 0 ? m.marks[lo - 1] : {}
}


// The last mark of line `text` at or before column `col`, the line's start
// without marks: the marks made past it first
@(private = "file")
mark_at_col :: proc(m: ^Col_Marks, text: string, col: int) -> Col_Mark {
	if m == nil do return {}
	for !m.whole && (len(m.marks) == 0 || last_mark(m).col <= col) {
		mark_next(m, text)
	}

	lo, hi := 0, len(m.marks)
	for lo < hi {
		mid := (lo + hi) / 2
		if m.marks[mid].col <= col {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo > 0 ? m.marks[lo - 1] : {}
}


@(private = "file")
last_mark :: proc(m: ^Col_Marks) -> Col_Mark {
	return m.marks[len(m.marks) - 1]
}


// The next mark of line `text`: its start first, then the first character
// start at or past COL_MARK_STRIDE bytes from the last mark, or none at the
// line's end
@(private = "file")
mark_next :: proc(m: ^Col_Marks, text: string) {
	if len(m.marks) == 0 {
		append(&m.marks, Col_Mark{})
		return
	}

	last := last_mark(m)
	at, col := last.at, last.col
	stop := min(at + COL_MARK_STRIDE, len(text))
	for at < stop {
		plain := plain_bytes(text, at, stop)
		at += plain
		col += plain
		if at >= stop do break

		next, size := col_after(text, at, col)
		at += size
		col = next
	}

	if at >= len(text) {
		m.whole = true
		return
	}
	append(&m.marks, Col_Mark{at, col})
}


// How many bytes from `at`, short of `limit`, take a column each (ASCII but
// tabs), counted 8 at a time: a long line's plain stretches go by quickly
@(private = "file")
plain_bytes :: proc(text: string, at, limit: int) -> int {
	HIGH :: 0x8080808080808080
	ONES :: 0x0101010101010101
	TABS :: 0x0909090909090909

	n := 0
	for at + n + 8 <= limit {
		w := intrinsics.unaligned_load((^u64)(raw_data(text[at + n:])))

		// A tab byte is zero after the xor; the expression finds a zero byte
		t := w ~ TABS
		tab := (t - ONES) & ~t & HIGH
		if (w & HIGH) | tab != 0 do break
		n += 8
	}
	return n
}


// Where plain bytes from `at` may be skipped to while each takes one of
// `cols` columns still to go (none when it is negative), within the text
@(private = "file")
plain_limit :: proc(text: string, at, cols: int) -> int {
	return at + clamp(cols, 0, len(text) - at)
}


// The column after the character at byte `at` of `text`, which starts at
// column `col`, and the character's size (an invalid byte is a character)
@(private = "file")
col_after :: proc(text: string, at, col: int) -> (next, size: int) {
	b := text[at]
	if b < utf8.RUNE_SELF {
		return next_col(col, rune(b)), 1
	}

	// Every character but a tab takes a column, whichever it is
	return col + 1, char_size(text, at)
}


// The bytes the character at `at` takes, as utf8.decode_rune gives them (one
// for an invalid byte), without decoding it where its lead byte takes any
// continuation bytes: most of what isn't ASCII
@(private)
char_size :: proc(text: string, at: int) -> int {
	rest := len(text) - at
	switch text[at] {
	case 0xC2 ..= 0xDF:
		if rest >= 2 && continues(text[at + 1]) {
			return 2
		}
	case 0xE1 ..= 0xEC, 0xEE, 0xEF:
		if rest >= 3 && continues(text[at + 1]) && continues(text[at + 2]) {
			return 3
		}
	}

	_, size := utf8.decode_rune_in_string(text[at:])
	return size
}


// Whether a byte continues a character
@(private = "file")
continues :: #force_inline proc(b: u8) -> bool {
	return b & 0xC0 == 0x80
}


// --- A line drawn ------------------------------------------------------------------

// A line's columns as it is drawn scrolled sideways: exact in a window of the
// columns drawn, [first, last), a byte before the window put at the window's
// first column and one after it at its last, where it is out of sight either
// way. The window is found when first asked for, from the line's mark before
// it; places asked for in order cost one pass over it, one out of order a
// pass from its start
Line_Cols :: struct {
	text:        string,
	first, last: int, // the columns drawn; first may be negative
	marks:       ^Col_Marks, // the line's marks if it is long, else nil
	found:       bool, // the window is found
	lo, hi:      int, // the window: the characters of columns [first, last)
	window:      Col_Cursor, // over the window, from lo
	before:      Col_Cursor, // from the line's start, for bytes before the window
}


line_cols :: proc(text: string, first, last: int, marks: ^Col_Marks = nil) -> Line_Cols {
	return {text = text, first = first, last = last, marks = marks}
}


// The window's bytes: from the start of the character at column `first` to
// that of the first character at or past column `last` (or the line's end)
line_cols_window :: proc(lc: ^Line_Cols) -> (lo, hi: int) {
	find_window(lc)
	return lc.lo, lc.hi
}


// The window's first character and its column: every character before it
// ends at or before column `first`
line_cols_start :: proc(lc: ^Line_Cols) -> (at, col: int) {
	find_window(lc)
	return lc.window.from, lc.window.from_col
}


// The column at byte `i` within the window, the window's first one for a byte
// before it and its last one for a byte after it
line_cols_at :: proc(lc: ^Line_Cols, i: int) -> int {
	find_window(lc)
	return cursor_col(&lc.window, clamp(i, lc.lo, lc.hi))
}


// The column at byte `i`, before the window too: counted from the line's mark
// before it, on from the last byte asked for before the window
line_cols_exact :: proc(lc: ^Line_Cols, i: int) -> int {
	find_window(lc)
	if i >= lc.lo do return cursor_col(&lc.window, i)
	return cursor_col(&lc.before, max(i, 0))
}


@(private = "file")
find_window :: proc(lc: ^Line_Cols) {
	if lc.found do return
	lc.found = true

	// The character holding column `first`, or the line's end, from the mark
	// before it: the characters before a mark end at or before its column
	text := lc.text
	m := mark_at_col(lc.marks, text, lc.first)
	at, col := m.at, m.col
	for at < len(text) {
		plain := plain_bytes(text, at, plain_limit(text, at, lc.first - col))
		at += plain
		col += plain
		if at >= len(text) do break

		next, size := col_after(text, at, col)
		if next > lc.first do break

		at += size
		col = next
	}
	lc.lo = at
	lc.window = {text = text, from = at, from_col = col, at = at, col = col}
	lc.before = {text = text, marks = lc.marks}

	// The first character at or past column `last`
	for at < len(text) && col < lc.last {
		plain := plain_bytes(text, at, plain_limit(text, at, lc.last - col))
		at += plain
		col += plain
		if at >= len(text) || col >= lc.last {
			break
		}

		next, size := col_after(text, at, col)
		at += size
		col = next
	}
	lc.hi = at
}


// --- An editor's long lines --------------------------------------------------------

// The marks of an editor's long lines, for its text as it is (the buffer's
// version): a line is marked once for each version of the text, as far along
// it as asked, instead of walked from its start every frame and key. Lines
// stay put until the text changes (marks handed out stay good while it
// doesn't). Kept by the text view's editor and dropped with it
Col_Table :: struct {
	version:    u64,
	lines:      map[int]^Long_Line, // by the line's start
	read:       [COL_KEY_TEXTS]^Long_Line, // the lines whose text keys read last
	next:       int, // the slot of `read` the next line read takes
	asked:      [COL_KEY_TEXTS]^Long_Line, // the lines keys asked for last
	next_asked: int,
}

// A long line in a Col_Table: its marks, its indentation once asked, and its
// text with the keys' cursors over it while it is one of the last read
Long_Line :: struct {
	line:    int, // its number, once keys asked for it
	start:   int,
	length:  int, // its text's, capped as line_text caps it
	marks:   Col_Marks,
	indent:  int, // indent_len of its text, -1 until asked
	text:    [dynamic]u8,
	by_byte: Col_Cursor, // columns of places (cursor_col)
	by_col:  Col_Cursor, // places at columns (cursor_byte)
}


// The marks of line `text`, which starts at `start` in the text at `version`:
// kept in the table, made as they are asked for. Nil for a line shorter than
// COL_LONG_LINE
col_table_marks :: proc(t: ^Col_Table, version: u64, start: int, text: string) -> ^Col_Marks {
	if len(text) < COL_LONG_LINE do return nil
	return &table_line(t, version, start, len(text)).marks
}


// The visual column of `offset` on line `line` of a view, as visual_col
// counts it on the line's line_text
col_table_col :: proc(t: ^Col_Table, v: ^View, line, offset: int) -> int {
	ll := key_line(t, v, line)
	if ll == nil {
		text, start := line_text(v, line)
		return visual_col(text, offset - start)
	}

	key_text(t, v, ll)
	return cursor_col(&ll.by_byte, clamp(offset - ll.start, 0, ll.length))
}


// The offset nearest visual column `col` on line `line` of a view, as
// byte_at_col finds it on the line's line_text
col_table_offset :: proc(t: ^Col_Table, v: ^View, line, col: int) -> int {
	ll := key_line(t, v, line)
	if ll == nil {
		text, start := line_text(v, line)
		return start + byte_at_col(text, col)
	}

	key_text(t, v, ll)
	return ll.start + cursor_byte(&ll.by_col, col)
}


// The length of line `line`'s indentation, as indent_len finds it on the
// line's line_text
col_table_indent :: proc(t: ^Col_Table, v: ^View, line: int) -> int {
	ll := key_line(t, v, line)
	if ll == nil {
		text, _ := line_text(v, line)
		return indent_len(text)
	}

	if ll.indent < 0 do ll.indent = read_indent(v, ll.start, ll.length)
	return ll.indent
}


// Forgets every line (the text was replaced)
col_table_clear :: proc(t: ^Col_Table) {
	for _, ll in t.lines {
		delete(ll.marks.marks)
		delete(ll.text)
		free(ll)
	}
	clear(&t.lines)
	t.read = {}
	t.next = 0
	t.asked = {}
	t.next_asked = 0
}


col_table_destroy :: proc(t: ^Col_Table) {
	col_table_clear(t)
	delete(t.lines)
	t^ = {}
}


// The table's line at `start`, `length` bytes long in the text at `version`:
// kept, or new and not yet marked. The table starts over for another version
@(private = "file")
table_line :: proc(t: ^Col_Table, version: u64, start, length: int) -> ^Long_Line {
	if t.version != version {
		col_table_clear(t)
		t.version = version
	}

	ll := t.lines[start]
	if ll != nil && ll.length == length {
		return ll
	}

	// New, or read to another length: started over
	if ll == nil {
		ll = new(Long_Line)
		t.lines[start] = ll
	}
	clear(&ll.marks.marks)
	clear(&ll.text)
	ll.marks.whole = false
	ll.start, ll.length, ll.indent = start, length, -1
	ll.by_byte, ll.by_col = {}, {}
	return ll
}


// Line `line` of a view in the table, nil for a short one, which is read as
// it is asked
@(private = "file")
key_line :: proc(t: ^Col_Table, v: ^View, line: int) -> ^Long_Line {
	// One of the last asked for, the text as it was: carets on a line ask
	// for it and the line they move to in turn
	if t.version == v.buf.version {
		for ll in t.asked {
			if ll != nil && ll.line == line {
				return ll
			}
		}
	}

	start := buffer.line_start(v.buf, line)
	end := min(buffer.line_end(v.buf, line), start + MAX_LINE_SCAN)
	if end - start < COL_LONG_LINE do return nil

	ll := table_line(t, v.buf.version, start, end - start)
	ll.line = line
	t.asked[t.next_asked] = ll
	t.next_asked = (t.next_asked + 1) % COL_KEY_TEXTS
	return ll
}


// A line's text read for the keys' cursors, once while it is one of the last
// COL_KEY_TEXTS lines read; the line read before those lets go of its text
@(private = "file")
key_text :: proc(t: ^Col_Table, v: ^View, ll: ^Long_Line) {
	if len(ll.text) == ll.length do return

	// The slot of the line read longest ago
	old := t.read[t.next]
	if old != nil && old != ll {
		delete(old.text)
		old.text = nil
		old.by_byte, old.by_col = {}, {}
	}
	t.read[t.next] = ll
	t.next = (t.next + 1) % COL_KEY_TEXTS

	resize(&ll.text, ll.length)
	buffer.read(v.buf, ll.start, ll.start + ll.length, ll.text[:])
	ll.by_byte = {text = string(ll.text[:]), marks = &ll.marks}
	ll.by_col = ll.by_byte
}


// indent_len of the `length` bytes from `start`, read a piece at a time
@(private = "file")
read_indent :: proc(v: ^View, start, length: int) -> int {
	piece: [256]u8
	n := 0
	for n < length {
		part := piece[:min(len(piece), length - n)]
		buffer.read(v.buf, start + n, start + n + len(part), part)
		blank := indent_len(string(part))
		n += blank
		if blank < len(part) do break
	}
	return n
}
