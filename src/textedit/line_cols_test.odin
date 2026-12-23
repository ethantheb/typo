package textedit

import "core:slice"
import "core:testing"
import "core:unicode/utf8"

import "../buffer"
import "../syntax"

// Lines with tabs at every column of a stop, characters of two, three and
// four bytes (each a column, as next_col counts them), a combining mark,
// invalid bytes and characters cut off at the end
@(private = "file")
TRICKY_LINES := [?]string {
	"",
	"plain ascii",
	"\tab\tc",
	"a\tb\t\tc  d\t",
	"é\t漢字\t🙂x",
	"e\u0301\t\u0301",
	"a\xffb\xe2\x82c\x80\t",
	"tail \xe2\x82",
	"emoji cut \xf0\x9f\x99",
}


// Plain stretches long enough to be counted 8 bytes at a time, a tab or a
// character of two bytes at each place in 8 (temp)
@(private = "file")
plain_stretches :: proc() -> string {
	sb: [dynamic]u8
	sb.allocator = context.temp_allocator
	for k in 0 ..< 16 {
		for _ in 0 ..< 8 + k do append(&sb, 'p')
		append(&sb, k % 2 == 0 ? "\t" : "é")
	}
	return string(sb[:])
}


// A character's size is the decoder's for every lead and second byte, with
// what can follow them, whole and cut off
@(test)
test_char_size_as_decoded :: proc(t: ^testing.T) {
	ends := [?]u8{0x00, 0x7F, 0x80, 0xBF, 0xC0}
	wrong := 0
	for lead in 0 ..< 256 {
		for second in 0 ..< 256 {
			for third in ends {
				for fourth in ends {
					bytes := [4]u8{u8(lead), u8(second), third, fourth}
					for n in 1 ..= 4 {
						text := string(bytes[:n])
						_, size := utf8.decode_rune_in_string(text)
						if char_size(text, 0) != size do wrong += 1
					}
				}
			}
		}
	}
	testing.expect_value(t, wrong, 0)
}


// A cursor's column is visual_col's, asked in order, backwards and out of order
@(test)
test_cursor_counts_as_visual_col :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lines := make([dynamic]string, context.temp_allocator)
	append(&lines, ..TRICKY_LINES[:])
	append(&lines, plain_stretches())

	for text in lines {
		n := len(text)

		up := Col_Cursor{text = text}
		for i in 0 ..= n {
			expect_col(t, text, i, cursor_col(&up, i), visual_col(text, i))
		}

		down := Col_Cursor{text = text}
		for i := n; i >= 0; i -= 1 {
			expect_col(t, text, i, cursor_col(&down, i), visual_col(text, i))
		}

		mixed := Col_Cursor{text = text}
		for k in 0 ..= n {
			i := k * 7 % (n + 1)
			expect_col(t, text, i, cursor_col(&mixed, i), visual_col(text, i))
		}
	}
}


// A window of a line's columns: exact inside it, a byte before it at its
// first column and one after it at its last; exact everywhere when asked
@(test)
test_line_cols_window :: proc(t: ^testing.T) {
	// A long line of tabs, wide and multi-byte characters
	sb: [dynamic]u8
	defer delete(sb)
	for k in 0 ..< 40 {
		piece := k % 3 == 0 ? "x\té漢🙂ab\t" : "a,b\t,\"漢字\""
		append(&sb, piece)
		if k % 10 == 0 do append(&sb, plain_stretches())
	}
	text := string(sb[:])
	cols := visual_col(text, len(text))

	// visual_col at every byte, worked out once
	want := make([]int, len(text) + 1, context.temp_allocator)
	for &c, i in want do c = visual_col(text, i)

	windows := make([dynamic][2]int, context.temp_allocator)
	defer free_all(context.temp_allocator)
	append(
		&windows,
		[2]int{-8, 12},          // the line's start, scrolled left of it
		[2]int{3, 9},            // starting inside a tab
		[2]int{101, 103},        // a narrow one
		[2]int{cols - 10, cols + 20}, // past the line's end
		[2]int{cols + 5, cols + 50},  // wholly past it
	)
	for first := 0; first < cols; first += 29 {
		append(&windows, [2]int{first, first + 23})
	}

	for w in windows {
		lc := line_cols(text, w[0], w[1])
		lo, hi := line_cols_window(&lc)
		check_window(t, text, w, lo, hi)

		// Places before, inside and after it, in order and out of it; the
		// first wrong one of each told
		for i in 0 ..= len(text) {
			if !expect_col(t, text, i, line_cols_at(&lc, i), want[clamp(i, lo, hi)]) do break
		}
		for k in 0 ..= len(text) {
			i := k * 13 % (len(text) + 1)
			if !expect_col(t, text, i, line_cols_at(&lc, i), want[clamp(i, lo, hi)]) do break
		}

		// Exact, before it too
		for i in 0 ..= len(text) {
			if !expect_col(t, text, i, line_cols_exact(&lc, i), want[i]) do break
		}
	}
}


// The window's edges on a short line: a tab and characters of three bytes
@(test)
test_line_cols_edges :: proc(t: ^testing.T) {
	// The tab at byte 2 covers columns 2 and 3
	tabs := line_cols("ab\tcd", 3, 4)
	lo, hi := line_cols_window(&tabs)
	testing.expect_value(t, lo, 2)
	testing.expect_value(t, hi, 3)
	testing.expect_value(t, line_cols_at(&tabs, 0), 2) // before: the window's start
	testing.expect_value(t, line_cols_at(&tabs, 3), 4)
	testing.expect_value(t, line_cols_at(&tabs, 5), 4) // after: its end
	testing.expect_value(t, line_cols_exact(&tabs, 1), 1)
	testing.expect_value(t, line_cols_exact(&tabs, 5), 6)

	// Three bytes a column; a byte inside a character counts as visual_col does
	wide := line_cols("漢字漢字", 1, 3)
	lo, hi = line_cols_window(&wide)
	testing.expect_value(t, lo, 3)
	testing.expect_value(t, hi, 9)
	testing.expect_value(t, line_cols_at(&wide, 4), visual_col("漢字漢字", 4))
	testing.expect_value(t, line_cols_at(&wide, 12), 3)

	// The whole line when it fits
	short := line_cols("\tshort", -2, 80)
	lo, hi = line_cols_window(&short)
	testing.expect_value(t, lo, 0)
	testing.expect_value(t, hi, len("\tshort"))
}


// The runs in view walked from a window's start are those walked from the
// line's start: tabs, characters of several bytes and ones the font lacks
@(test)
test_runs_from_the_window :: proc(t: ^testing.T) {
	text := "ab\t漢字 x\t🙂 \tcd é\tlong tail of text, \t\t more"
	hl := make([]syntax.Highlight, len(text), context.temp_allocator)
	for &h, i in hl do h = syntax.Highlight(i / 5 % 3)
	defer free_all(context.temp_allocator)

	for first in 0 ..< visual_col(text, len(text)) + 2 {
		for spaced in ([]bool{false, true}) {
			want := visible_runs(text, hl, nil, first, 9, spaced, ascii_only)

			// Windows starting at the first column shown and before it
			for reach in ([]int{0, 1, 3, 7}) {
				lc := line_cols(text, first - reach, first + 20)
				from, from_col := line_cols_start(&lc)
				got := visible_runs(text, hl, nil, first, 9, spaced, ascii_only, from, from_col)
				same := len(got) == len(want)
				for run, i in got {
					if !same do break
					same = run == want[i]
				}
				testing.expectf(t, same, "from %d, %d before: %v, want %v", first, reach, got, want)
			}
		}
	}
}


@(private = "file")
ascii_only :: proc(r: rune) -> bool {
	return r < 128
}


// A long line's marks: made only as far as asked, each a character's start at
// its column, a stride apart. Cursors counting from them give visual_col's
// columns and byte_at_col's bytes, asked in order, backwards and far apart
@(test)
test_marks_count_as_visual_col :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for text in long_lines() {
		cols, bytes := columns_of(text)
		check_columns_of(t, text, cols, bytes)
		n := len(text)

		// A window at the line's start makes the first two marks
		marks: Col_Marks
		defer delete(marks.marks)
		lc := line_cols(text, 0, 80, &marks)
		line_cols_window(&lc)
		testing.expect_value(t, len(marks.marks), 2)

		// The line's end makes them to there
		c := Col_Cursor{text = text, marks = &marks}
		testing.expect_value(t, cursor_col(&c, n), cols[n])
		count := len(marks.marks)
		testing.expect(t, count > 2 && marks.marks[0] == {})
		testing.expect(t, marks.marks[count - 1].at + COL_MARK_STRIDE > n)
		for m, k in marks.marks {
			testing.expect(t, char_start(text, m.at) && m.col == cols[m.at])
			if k == 0 do continue

			gap := m.at - marks.marks[k - 1].at
			testing.expect(t, gap >= COL_MARK_STRIDE && gap < COL_MARK_STRIDE + 4)
		}

		// Columns of places
		for step in ([]int{1, -1, 7919, 4099}) {
			from_start: Col_Marks
			defer delete(from_start.marks)
			c := Col_Cursor{text = text, marks = &from_start}
			for k in 0 ..= places(step, n) {
				i := place_in(k, step, n)
				if !expect_col(t, text, i, cursor_col(&c, i), cols[i]) do break
			}
		}

		// Places at columns, with marks and without
		last := cols[n]
		for step in ([]int{1, -1, 7919, 4099}) {
			for with_marks in ([]bool{true, false}) {
				// Without marks, a place before the cursor's is counted from the
				// line's start: a few of those
				from_start: Col_Marks
				defer delete(from_start.marks)
				c := Col_Cursor{text = text, marks = with_marks ? &from_start : nil}
				count := places(step, last + 4)
				if !with_marks && step != 1 {
					count = min(count, 300)
				}
				for k in 0 ..= count {
					col := place_in(k, step, last + 4) - 2
					want := bytes[clamp(col, 0, last)]
					got := cursor_byte(&c, col)
					if got != want {
						testing.expectf(t, false, "column %d: byte %d, want %d", col, got, want)
						break
					}
				}
			}
		}
	}
}


// A window of a long line's columns found from its marks: as without them
@(test)
test_line_cols_with_marks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for text in long_lines() {
		cols, _ := columns_of(text)
		table: Col_Table
		defer col_table_destroy(&table)
		marks := col_table_marks(&table, 1, 0, text)
		last := cols[len(text)]

		for first := -3; first < last + 8; first += 2993 {
			w := [2]int{first, first + 61}
			lc := line_cols(text, w[0], w[1], marks)
			lo, hi := line_cols_window(&lc)
			check_window(t, text, w, lo, hi)

			plain := line_cols(text, w[0], w[1])
			plain_lo, plain_hi := line_cols_window(&plain)
			testing.expect_value(t, [2]int{lo, hi}, [2]int{plain_lo, plain_hi})

			// Inside it and before it, in order and back
			for i in 0 ..= len(text) {
				if !expect_col(t, text, i, line_cols_at(&lc, i), cols[clamp(i, lo, hi)]) do break
			}
			for i := hi; i >= 0; i -= 37 {
				if !expect_col(t, text, i, line_cols_exact(&lc, i), cols[i]) do break
			}
		}
	}
}


// An editor's table: a long line's columns, bytes at columns and indent as the
// line's line_text gives them, for the text as it is after an edit too; a
// line longer than line_text reads, as far as it reads
@(test)
test_col_table_follows_the_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lines := long_lines()
	over := make([]u8, MAX_LINE_SCAN + 300, context.temp_allocator)
	for &b, i in over {
		b = i % 9 == 0 ? '\t' : 'x'
	}

	doc := make([dynamic]u8, context.temp_allocator)
	append(&doc, "short\n")
	for line in lines {
		append(&doc, line)
		append(&doc, "\n")
	}
	append(&doc, string(over))
	append(&doc, "\nend")

	text: buffer.Buffer
	v := View{buf = &text}
	buffer.buffer_init(v.buf, slice.clone(doc[:]))
	defer buffer.buffer_destroy(v.buf)
	table: Col_Table
	defer col_table_destroy(&table)

	for round in 0 ..< 3 {
		// Every line, the over-long one at places past what is read too
		for line in 0 ..< buffer.line_count(v.buf) {
			text, start := line_text(&v, line)
			whole := buffer.line_end(v.buf, line) - start
			n := len(text)
			testing.expect_value(t, col_table_indent(&table, &v, line), indent_len(text))

			cols, bytes := columns_of(text)
			for i := 0; i <= whole; i += max(whole / 300, 1) {
				got := col_table_col(&table, &v, line, start + i)
				testing.expect_value(t, got, cols[min(i, n)])
			}
			last := cols[n]
			for col := 0; col <= last + 3; col += max(last / 300, 1) {
				got := col_table_offset(&table, &v, line, col)
				testing.expect_value(t, got, start + bytes[min(col, last)])
			}
		}

		// The lines in turn, more than the table keeps the text of
		for k in 0 ..< 600 {
			line := 1 + k * 7 % (len(lines) + 1)
			text, start := line_text(&v, line)
			i := k * 7919 % (len(text) + 1)
			got := col_table_col(&table, &v, line, start + i)
			if got != visual_col(text, i) {
				testing.expectf(t, false, "line %d, byte %d: column %d", line, i, got)
				break
			}

			col := k * 4099 % (got + 2)
			at := col_table_offset(&table, &v, line, col)
			if at != start + byte_at_col(text, col) {
				testing.expectf(t, false, "line %d, column %d: byte %d", line, col, at)
				break
			}
		}

		// An edit: three columns become one on the first long line, its start
		// and length as they were; then it is indented, every line after it
		// moved on
		at := len("short\n\t")
		buffer.begin(v.buf, .Other, now(), nil)
		if round == 0 {
			testing.expect_value(t, string(buffer.read_alloc(v.buf, at, at + 3)), "ppp")
			buffer.replace(v.buf, at, 3, "漢")
		} else {
			buffer.replace(v.buf, len("short\n"), 0, "\t \t")
		}
		buffer.end(v.buf, nil)
	}
}


// The lines the long-line tests use: tabs at every place of a stop, characters
// of two to four bytes, a combining mark, invalid and cut characters, long
// plain stretches and an indentation, each several strides long (temp)
@(private = "file")
long_lines :: proc() -> []string {
	mixed := make([dynamic]u8, context.temp_allocator)
	for k := 0; len(mixed) < 5 * COL_MARK_STRIDE; k += 1 {
		append(&mixed, TRICKY_LINES[k % len(TRICKY_LINES)])
		append(&mixed, "\t")
		if k % 7 == 0 do append(&mixed, plain_stretches())
	}

	wide := make([dynamic]u8, context.temp_allocator)
	append(&wide, "\t\t  ")
	for len(wide) < 4 * COL_MARK_STRIDE + 100 {
		append(&wide, "漢字\té,")
	}

	plain := make([]u8, 3 * COL_MARK_STRIDE + 5, context.temp_allocator)
	for &b in plain do b = 'p'

	lines := make([]string, 3, context.temp_allocator)
	lines[0] = string(mixed[:])
	lines[1] = string(wide[:])
	lines[2] = string(plain)
	return lines
}


// visual_col at every byte of a line, and byte_at_col at every column to its
// end, counted in one walk (temp)
@(private = "file")
columns_of :: proc(text: string) -> (cols, bytes: []int) {
	cols = make([]int, len(text) + 1, context.temp_allocator)
	byte_list := make([dynamic]int, context.temp_allocator)

	at, col := 0, 0
	for at < len(text) {
		r, size := utf8.decode_rune_in_string(text[at:])
		next := next_col(col, r)

		// A byte inside a character is a column on for each byte before it
		for k in 0 ..< size do cols[at + k] = col + k

		// Inside a wide character (a tab): the nearer edge
		for c in col ..< next {
			append(&byte_list, c - col <= next - c ? at : at + size)
		}

		at += size
		col = next
	}
	cols[len(text)] = col
	append(&byte_list, len(text))
	return cols, byte_list[:]
}


// columns_of's counts are visual_col's and byte_at_col's, at places a stride
// apart
@(private = "file")
check_columns_of :: proc(t: ^testing.T, text: string, cols, bytes: []int) {
	for i := 0; i <= len(text); i += 211 {
		testing.expect_value(t, cols[i], visual_col(text, i))
	}
	for col := 0; col < len(bytes); col += 211 {
		testing.expect_value(t, bytes[col], byte_at_col(text, col))
	}
}


// How many places of [0, n] to ask for, with place_in: all of them in order
// or backwards, some far apart
@(private = "file")
places :: proc(step, n: int) -> int {
	return abs(step) == 1 ? n : min(n, 1500)
}


// The k-th place of [0, n]: in order (step 1), backwards (-1), or `step`
// apart, wrapping round
@(private = "file")
place_in :: proc(k, step, n: int) -> int {
	switch step {
	case 1:  return k
	case -1: return n - k
	}
	return (k * abs(step)) %% (n + 1)
}


// The window covers columns [first, last): its start is a character's that
// reaches column `first`, its end the first character's at or past `last`
@(private = "file")
check_window :: proc(t: ^testing.T, text: string, w: [2]int, lo, hi: int) {
	at_chars := char_start(text, lo) && char_start(text, hi)
	testing.expectf(t, at_chars && lo <= hi, "%v: [%d, %d] isn't characters", w, lo, hi)

	if lo < len(text) {
		_, size := utf8.decode_rune_in_string(text[lo:])
		col := visual_col(text, lo)
		reaches := col <= max(w[0], 0) && visual_col(text, lo + size) > w[0]
		testing.expectf(t, reaches, "%v: the window starts at column %d", w, col)
	}

	if hi < len(text) {
		col := visual_col(text, hi)
		testing.expectf(t, col >= w[1], "%v: the window ends at column %d", w, col)

		_, size := utf8.decode_last_rune_in_string(text[:hi])
		first_past := hi == lo || visual_col(text, hi - size) < w[1]
		testing.expectf(t, first_past, "%v: the window ends a character late", w)
	}
}


@(private = "file")
char_start :: proc(text: string, i: int) -> bool {
	return i == len(text) || utf8.rune_start(text[i])
}


@(private = "file")
expect_col :: proc(
	t: ^testing.T,
	text: string,
	i, got, want: int,
	loc := #caller_location,
) -> bool {
	if got == want do return true

	shown := len(text) > 64 ? "the long line" : text
	testing.expectf(t, false, "%q at byte %d: column %d, want %d", shown, i, got, want, loc = loc)
	return false
}
