package textedit

import "../buffer"

// Looking at the text around a caret. A command runs at every caret, and
// thousands of them can be on one line of megabytes, so what a caret needs of
// the text near it is read a piece at a time, as far as it looks, never as the
// whole line for each. (What needs a line from its start, its columns, comes
// from the view's Col_Table, which reads the line once for all of them)


@(private = "file")
NEAR_PIECE :: 256
// Bytes a piece takes in behind the way it goes, for looking back at a neighbour
@(private = "file")
NEAR_MARGIN :: 4

// The text near a place, the piece last looked at kept
@(private)
Near_Text :: struct {
	buf:    ^buffer.Buffer,
	lo, hi: int, // the bytes in `piece`
	piece:  [NEAR_PIECE]u8,
}


// The byte at an offset, 0 outside the text
@(private)
near_byte :: proc(n: ^Near_Text, at: int) -> u8 {
	if at >= n.lo && at < n.hi {
		return n.piece[at - n.lo]
	}
	if at < 0 || at >= buffer.length(n.buf) {
		return 0
	}

	// The piece after the one kept, the one before it, or the first, around it
	lo: int
	switch {
	case n.hi == 0:  lo = at - NEAR_PIECE / 2
	case at >= n.hi: lo = at - NEAR_MARGIN
	case:            lo = at + 1 + NEAR_MARGIN - NEAR_PIECE
	}
	n.lo = max(lo, 0)
	n.hi = n.lo + len(buffer.read(n.buf, n.lo, n.lo + NEAR_PIECE, n.piece[:]))
	return n.piece[at - n.lo]
}


// Where on its line a walk from `offset` starts, and how far it may go: the
// line's text, at most MAX_LINE_SCAN / 2 bytes each way. An offset inside the
// line's ending, or past the text, starts at the line's end
@(private)
line_around :: proc(v: ^View, offset: int) -> (at, lo, hi: int) {
	line := buffer.offset_to_line(v.buf, offset)
	lo = buffer.line_start(v.buf, line)
	hi = buffer.line_end(v.buf, line)

	at = clamp(offset, lo, hi)
	lo = max(lo, at - MAX_LINE_SCAN / 2)
	hi = min(hi, at + MAX_LINE_SCAN / 2)
	return
}


// Where the spaces (and tabs) that end at `at` start, not before `limit`
@(private)
blanks_before :: proc(n: ^Near_Text, at, limit: int, tabs := true) -> int {
	i := at
	for i > limit && is_blank(near_byte(n, i - 1), tabs) {
		i -= 1
	}
	return i
}


// Where the spaces (and tabs) that start at `at` end, not past `limit`
@(private)
blanks_after :: proc(n: ^Near_Text, at, limit: int, tabs := true) -> int {
	i := at
	for i < limit && is_blank(near_byte(n, i), tabs) {
		i += 1
	}
	return i
}


// Where a line's text starts, after its indentation (at most MAX_LINE_SCAN bytes)
@(private)
text_start :: proc(v: ^View, line: int) -> int {
	near := Near_Text{buf = v.buf}
	start := buffer.line_start(v.buf, line)
	return blanks_after(&near, start, min(buffer.line_end(v.buf, line), start + MAX_LINE_SCAN))
}


@(private = "file")
is_blank :: proc(c: u8, tabs: bool) -> bool {
	return c == ' ' || (tabs && c == '\t')
}


// Whether the text at `at` is `s`
@(private)
text_is :: proc(n: ^Near_Text, at: int, s: string) -> bool {
	if at < 0 || at + len(s) > buffer.length(n.buf) {
		return false
	}

	for i in 0 ..< len(s) {
		if near_byte(n, at + i) != s[i] do return false
	}
	return true
}


// --- Lines kept while a command runs -----------------------------------------------

// Long lines a command keeps at a time: the ones its carets go between
@(private = "file")
KEPT_LINES :: 4

// The long lines read last while a command goes over a view's carets. Rendered
// Markdown works on a line's whole text at each caret: carets sharing a line
// share the text read (temp, never changed, so it stays good past an edit)
@(private)
Kept_Lines :: struct {
	depth: int, // keep_lines calls under way, nested
	lines: [KEPT_LINES]Kept_Line,
	next:  int, // the one the next line read replaces
}

@(private = "file")
Kept_Line :: struct {
	line, start: int,
	version:     u64, // of the text it was read from
	text:        string,
	whole:       bool, // its whole text; else cut at a limit
}


// Has line_text read each long line once, to the end of the caller's scope: for
// what looks at the line of every caret
@(deferred_in = keep_lines_end)
keep_lines :: proc(v: ^View) {
	if v.kept == nil do v.kept = new(Kept_Lines, context.temp_allocator)
	v.kept.depth += 1
}


@(private = "file")
keep_lines_end :: proc(v: ^View) {
	v.kept.depth -= 1
	if v.kept.depth == 0 do v.kept = nil
}


// Content of a line (without its line ending), capped at `limit` bytes (temp)
line_text :: proc(v: ^View, line: int, limit := MAX_LINE_SCAN) -> (text: string, start: int) {
	if v.kept != nil {
		for k in v.kept.lines {
			found := k.text != "" && k.line == line && k.version == v.buf.version
			if found && (k.whole || len(k.text) >= limit) {
				return k.text[:min(len(k.text), limit)], k.start
			}
		}
	}

	start = buffer.line_start(v.buf, line)
	line_end := buffer.line_end(v.buf, line)
	end := min(line_end, start + limit)
	text = string(buffer.read_alloc(v.buf, start, end))

	if v.kept != nil && len(text) >= COL_LONG_LINE {
		v.kept.lines[v.kept.next] = {line, start, v.buf.version, text, end == line_end}
		v.kept.next = (v.kept.next + 1) % KEPT_LINES
	}
	return
}


// --- Words -------------------------------------------------------------------------

// The stretches of blanks, of one class of characters and of a part of a word
// that a word move last went over: a caret in one of them goes on from its end,
// so carets in order all along one huge word walk over it once
@(private)
Word_Walk :: struct {
	near:               Near_Text,
	blanks, word, part: [2]int,
}


@(private)
word_walk :: proc(v: ^View) -> Word_Walk {
	return {near = {buf = v.buf}}
}


// Where the characters of class `class` from `at` on, going by `dir`, end, not
// past `limit`. `known` is a stretch of one class gone over before, and
// becomes the one gone over now
@(private)
class_edge :: proc(
	n: ^Near_Text,
	at, limit, dir: int,
	class: Char_Class,
	known: ^[2]int,
) -> int {
	i := at
	for i != limit {
		c := near_byte(n, dir < 0 ? i - 1 : i)
		if char_class(c) != class do break

		switch {
		case dir < 0 && known[0] < i && i <= known[1]:
			i = max(known[0], limit)
		case dir > 0 && known[0] <= i && i < known[1]:
			i = min(known[1], limit)
		case:
			i += dir
		}
	}

	if i != at do known^ = {min(i, at), max(i, at)}
	return i
}


// --- Strings along a line ----------------------------------------------------------

// The strings of a line, found walking over its quotes from its start (an
// escaped one doesn't count), on from one selection to the next: selections in
// order cost a pass over their line, however many are on it
@(private)
Quote_Walk :: struct {
	near:        Near_Text,
	line:        int, // the line walked, one more than its number (0 for none)
	at:          int, // the next byte to look at
	quote:       u8,  // the open string's quote, 0 outside one
	open, close: int, // the last string's quotes (its closing one once found)
}


// The quotes of the string around [lo, hi), on one line
@(private)
quotes_around :: proc(w: ^Quote_Walk, v: ^View, lo, hi: int) -> (open, close: int, ok: bool) {
	line := buffer.offset_to_line(v.buf, lo)
	_, first, last := line_around(v, lo)

	// Another line, back before the string found last, or far past where the
	// walk is: from the start
	if w.line != line + 1 || lo <= w.open || w.at < first {
		w^ = {near = {buf = v.buf}, line = line + 1, at = first, open = -1, close = -1}
	}

	for {
		// The first string to end at or after lo is the only one that can be
		// around it
		if w.quote == 0 && w.close >= lo {
			return w.open, w.close, w.open < lo && w.close >= hi
		}
		if w.at >= last || (w.quote == 0 && w.at >= lo) {
			return
		}

		c := near_byte(&w.near, w.at)
		switch {
		case c == '\\':
			w.at += 1
		case w.quote == 0 && (c == '"' || c == '\'' || c == '`'):
			w.quote, w.open = c, w.at
		case w.quote != 0 && c == w.quote:
			w.quote, w.close = 0, w.at
		}
		w.at += 1
	}
}
