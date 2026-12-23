package textedit

import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../buffer"
import "../markdown"
import "../syntax"

// --- Selections --------------------------------------------------------------------

sel_lo :: proc(s: Selection) -> int {return min(s.anchor, s.head)}
sel_hi :: proc(s: Selection) -> int {return max(s.anchor, s.head)}


// Sorts selections and merges any that overlap (or are identical carets),
// keeping track of which one is primary. Every way of setting carets ends here,
// so one set from what was worked out for another text (a server's problem, a
// place kept while the text got shorter) is put inside this one
normalize :: proc(v: ^View) {
	if len(v.sels) == 0 do return

	length := buffer.length(v.buf)
	for &s in v.sels {
		s.anchor = clamp(s.anchor, 0, length)
		s.head = clamp(s.head, 0, length)
	}
	if v.kind != nil && v.kind.snap != nil {
		v.kind.snap(v)
	}

	primary_head := v.sels[v.primary].head
	slice.sort_by(v.sels[:], starts_before)

	// Merge
	out := 0
	for i in 1 ..< len(v.sels) {
		cur := &v.sels[out]
		next := v.sels[i]
		overlaps := sel_lo(next) < sel_hi(cur^) || sel_lo(next) == sel_lo(cur^)
		if overlaps {
			lo, hi := min(sel_lo(cur^), sel_lo(next)), max(sel_hi(cur^), sel_hi(next))
			// Keep the direction of the existing selection
			if cur.head >= cur.anchor {
				cur^ = {lo, hi, -1}
			} else {
				cur^ = {hi, lo, -1}
			}
		} else {
			out += 1
			v.sels[out] = next
		}
	}
	resize(&v.sels, out + 1)

	// The primary is the one holding its caret
	v.primary = 0
	for s, i in v.sels {
		if sel_lo(s) <= primary_head && primary_head <= sel_hi(s) {
			v.primary = i
			break
		}
	}
}


@(private = "file")
starts_before :: proc(a, b: Selection) -> bool {
	return sel_lo(a) < sel_lo(b)
}


set_single_selection :: proc(v: ^View, s: Selection) {
	forget_closers(v)
	clear(&v.sels)
	append(&v.sels, s)
	v.primary = 0
	normalize(v)
}


// Index of the first selection that ends at or after `offset`
first_selection_at :: proc(v: ^View, offset: int) -> int {
	return first_selection_in(v.sels[:], offset)
}


first_selection_in :: proc(sels: []Selection, offset: int) -> int {
	lo, hi := 0, len(sels)
	for lo < hi {
		mid := (lo + hi) / 2
		if sel_hi(sels[mid]) < offset {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}


selection_ranges :: proc(v: ^View) -> [][2]int {
	ranges := make([][2]int, len(v.sels), context.temp_allocator)
	for s, i in v.sels do ranges[i] = {sel_lo(s), sel_hi(s)}
	return ranges
}


// --- Text helpers ------------------------------------------------------------------

// The content of the line holding `offset` (without its line ending), at most
// MAX_LINE_SCAN bytes of it: on a longer line, a window centred on `offset`, so
// `offset` is at the window's edge only at the line's
line_text_at :: proc(v: ^View, offset: int) -> (text: string, start: int) {
	line := buffer.offset_to_line(v.buf, offset)
	line_lo := buffer.line_start(v.buf, line)
	line_hi := buffer.line_end(v.buf, line)

	start = max(line_lo, min(offset, line_hi) - MAX_LINE_SCAN / 2)
	end := min(line_hi, start + MAX_LINE_SCAN)
	return string(buffer.read_alloc(v.buf, start, end)), start
}


// [lo, hi) of a whole line including its line break
line_span :: proc(v: ^View, line: int) -> (lo, hi: int) {
	lo = buffer.line_start(v.buf, line)
	if line + 1 < buffer.line_count(v.buf) {
		hi = buffer.line_start(v.buf, line + 1)
	} else {
		hi = buffer.length(v.buf)
	}
	return
}


// Length of a line's leading spaces and tabs
indent_len :: proc(text: string) -> int {
	n := 0
	for n < len(text) && (text[n] == ' ' || text[n] == '\t') {
		n += 1
	}
	return n
}


// The visual column after character `r` at column `col` (tabs jump to the next stop)
next_col :: proc(col: int, r: rune) -> int {
	return r == '\t' ? (col / TAB_WIDTH + 1) * TAB_WIDTH : col + 1
}


// Visual column of byte index i in a line, with tabs expanded
visual_col :: proc(text: string, i: int) -> int {
	// ASCII without tabs takes a column per byte, which is checked much faster
	// than characters are decoded (a long line's column is asked every frame)
	before := text[:clamp(i, 0, len(text))]
	if plain_columns(before) do return len(before)

	col := 0
	for r in before {
		col = next_col(col, r)
	}
	return col
}


// Whether text is ASCII without tabs
@(private = "file")
plain_columns :: proc(text: string) -> bool {
	bits: u8
	tabs := 0
	for c in transmute([]u8)text {
		bits |= c
		tabs += int(c == '\t')
	}
	return bits < 0x80 && tabs == 0
}


// Byte index in a line nearest to visual column `col`
byte_at_col :: proc(text: string, col: int) -> int {
	c := 0
	for r, j in text {
		next := next_col(c, r)
		if col < next {
			// Inside a wide character (tab): snap to the nearer edge
			return col - c <= next - col ? j : j + utf8.rune_size(r)
		}
		c = next
	}
	return len(text)
}


// Offset of the character boundary before `offset`, treating "\r\n" as one
prev_boundary :: proc(v: ^View, offset: int) -> int {
	if offset <= 0 do return 0

	buf: [4]u8
	lo := max(offset - 4, 0)
	b := buffer.read(v.buf, lo, offset, buf[:])
	if b[len(b) - 1] == '\n' && len(b) >= 2 && b[len(b) - 2] == '\r' {
		return offset - 2
	}

	_, size := utf8.decode_last_rune(b)
	return offset - max(size, 1)
}


next_boundary :: proc(v: ^View, offset: int) -> int {
	n := buffer.length(v.buf)
	if offset >= n do return n

	buf: [4]u8
	b := buffer.read(v.buf, offset, min(offset + 4, n), buf[:])
	if b[0] == '\r' && len(b) >= 2 && b[1] == '\n' {
		return offset + 2
	}

	_, size := utf8.decode_rune(b)
	return offset + max(size, 1)
}


Char_Class :: enum {
	Space,
	Word,
	Punct,
}


char_class :: proc(c: u8) -> Char_Class {
	switch c {
	case ' ', '\t', '\r', '\n':
		return .Space
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', 0x80 ..= 0xff:
		return .Word
	}
	return .Punct
}


// Letters, digits, '_' and the bytes of non-ASCII characters
is_word_byte :: proc(c: u8) -> bool {
	return char_class(c) == .Word
}


// The word around an offset (the one it is in, or ends), on its line, looking at
// most `max_len` bytes each way; empty if there is none
word_span :: proc(v: ^View, offset: int, max_len := 256) -> (lo, hi: int) {
	at, first, last := line_around(v, offset)
	first = max(first, at - max_len)
	last = min(last, at + max_len)

	near := Near_Text{buf = v.buf}
	lo, hi = at, at
	for lo > first && is_word_byte(near_byte(&near, lo - 1)) {
		lo -= 1
	}
	for hi < last && is_word_byte(near_byte(&near, hi)) {
		hi += 1
	}
	return
}


// The word of `text` around `at` (the one it is in, or ends); empty there if
// there is none. A place past the text counts as its end
word_bounds :: proc(text: string, at: int) -> (lo, hi: int) {
	lo = clamp(at, 0, len(text))
	hi = lo
	for lo > 0 && is_word_byte(text[lo - 1]) {
		lo -= 1
	}
	for hi < len(text) && is_word_byte(text[hi]) {
		hi += 1
	}
	return
}


// Word boundary left/right of `offset`, staying within the line unless already
// at its edge (then it moves to the adjacent line). A command moving many
// carets, in order, passes the same `walk` for all of them
word_boundary :: proc(v: ^View, offset: int, dir: int, walk: ^Word_Walk = nil) -> int {
	own: Word_Walk
	w := walk
	if w == nil {
		own = word_walk(v)
		w = &own
	}

	at, first, last := line_around(v, offset)
	if dir < 0 && at <= first {
		return prev_boundary(v, offset)
	}
	if dir > 0 && at >= last {
		return next_boundary(v, offset)
	}

	// Past the blanks, then the characters of one class after them
	limit := dir < 0 ? first : last
	i := class_edge(&w.near, at, limit, dir, .Space, &w.blanks)
	if i == limit do return i

	class := char_class(near_byte(&w.near, dir < 0 ? i - 1 : i))
	return class_edge(&w.near, i, limit, dir, class, &w.word)
}


// The word (or run of punctuation/space) around offset, for double-click
word_at :: proc(v: ^View, offset: int) -> (lo, hi: int) {
	at, first, last := line_around(v, offset)
	if first == last do return at, at

	near := Near_Text{buf = v.buf}
	probe := min(at, last - 1)
	class := char_class(near_byte(&near, probe))
	lo, hi = probe, probe
	for lo > first && char_class(near_byte(&near, lo - 1)) == class {
		lo -= 1
	}
	for hi < last && char_class(near_byte(&near, hi)) == class {
		hi += 1
	}
	return
}


// --- Editing -----------------------------------------------------------------------

// Replaces ranges[i] (one per selection) with texts[i] (or texts[0] for all) as
// one undo step and leaves a caret after each insertion. Overlapping ranges are
// merged first
apply :: proc(v: ^View, kind: buffer.Edit_Kind, ranges: [][2]int, texts: []string) {
	assert(len(ranges) == len(v.sels))

	// In document order: a word delete can reach back past an earlier range
	order := make([]Ordered_Range, len(ranges), context.temp_allocator)
	for r, i in ranges {
		order[i] = {r, i}
	}
	slice.stable_sort_by(order, proc(a, b: Ordered_Range) -> bool {
		return a.r[0] < b.r[0]
	})

	// Merge overlapping ranges (e.g. word deletes from adjacent carets)
	merged := make([dynamic][2]int, 0, len(ranges), context.temp_allocator)
	merged_texts := make([dynamic]string, 0, len(ranges), context.temp_allocator)
	primary := 0
	for o in order {
		r, i := o.r, o.index
		t := texts[min(i, len(texts) - 1)]
		if len(merged) > 0 && r[0] < merged[len(merged) - 1][1] {
			merged[len(merged) - 1][1] = max(merged[len(merged) - 1][1], r[1])
		} else {
			append(&merged, r)
			append(&merged_texts, t)
		}
		if i == v.primary do primary = len(merged) - 1
	}

	// Replace each, with a caret after it
	version := v.buf.version
	buffer.begin(v.buf, kind, now(), v.sels[:])
	clear(&v.sels)
	delta := 0
	for r, i in merged {
		lo, hi := r[0] + delta, r[1] + delta
		t := merged_texts[i]
		buffer.replace(v.buf, lo, hi - lo, t)
		caret := lo + len(t)
		append(&v.sels, Selection{caret, caret, -1})
		delta += len(t) - (hi - lo)
	}

	v.primary = primary
	normalize(v)
	buffer.end(v.buf, v.sels[:])
	v.reveal = true

	// Closers typing put move with the edits
	if v.closers.count > 0 {
		edits := make([]Text_Edit, len(merged), context.temp_allocator)
		for r, i in merged {
			edits[i] = {lo = r[0], hi = r[1], text = merged_texts[i]}
		}
		shift_closers(v, version, edits)
	}
	take_changes(v)
}


// A range of apply's, with the selection it is for
@(private = "file")
Ordered_Range :: struct {
	r:     [2]int,
	index: int,
}


// One replacement of apply_edits, in the text as it was before any of them. One
// with no range and no text only places its selection
Text_Edit :: struct {
	lo, hi:  int,
	text:    string,
	selects: bool,   // a selection goes inside the inserted text:
	sel:     [2]int, // its anchor and head, as offsets in `text`
	primary: bool,   // that selection is the primary one
}


// Makes edits (sorted, not overlapping) as one undo step. The selections become
// the ones the edits ask for, the primary the one marked so (else the one
// nearest the primary caret); if none do, they become `moved` when given (one
// per selection, in the text after the edits), else they stay where they were
// in the text, moved by the edits (`reveal` scrolls to the primary one)
apply_edits :: proc(
	v: ^View,
	kind: buffer.Edit_Kind,
	edits: []Text_Edit,
	reveal := true,
	moved: []Selection = nil,
) {
	if len(edits) == 0 do return

	selects := false
	for e in edits {
		if e.selects do selects = true
	}
	primary_head := moved_offset(v.sels[v.primary].head, edits)

	// The selections, unless the edits make them
	version := v.buf.version
	buffer.begin(v.buf, kind, now(), v.sels[:])
	switch {
	case selects:
		clear(&v.sels)
	case len(moved) == len(v.sels):
		copy(v.sels[:], moved)
	case:
		for &s in v.sels {
			s = {moved_offset(s.anchor, edits), moved_offset(s.head, edits), -1}
		}
	}

	primary := -1
	delta := 0
	for e in edits {
		lo, hi := e.lo + delta, e.hi + delta
		buffer.replace(v.buf, lo, hi - lo, e.text)
		if e.selects {
			if e.primary do primary = len(v.sels)
			append(&v.sels, Selection{lo + e.sel[0], lo + e.sel[1], -1})
		}
		delta += len(e.text) - (hi - lo)
	}

	if selects {
		v.primary = primary >= 0 ? primary : nearest_selection(v, primary_head)
	}
	normalize(v)
	buffer.end(v.buf, v.sels[:])
	if reveal do v.reveal = true
	if v.closers.count > 0 do shift_closers(v, version, edits)
	take_changes(v)
}


// The index of the selection whose caret is nearest to `offset`
@(private = "file")
nearest_selection :: proc(v: ^View, offset: int) -> int {
	best := 0
	for s, i in v.sels {
		if abs(s.head - offset) < abs(v.sels[best].head - offset) {
			best = i
		}
	}
	return best
}


// Where an offset is after edits (sorted, in the text before them): moved by the
// edits before it; inside a replaced range, at the same distance into the new
// text (at most its end). An insertion at the offset goes after it
@(private = "file")
moved_offset :: proc(offset: int, edits: []Text_Edit) -> int {
	delta := 0
	for e in edits {
		if e.lo > offset || (e.lo == e.hi && e.lo == offset) {
			break
		}
		if offset < e.hi {
			return e.lo + delta + min(offset - e.lo, len(e.text))
		}
		delta += len(e.text) - (e.hi - e.lo)
	}
	return offset + delta
}


// Moves a view's selections through edits another view of the same buffer made
// (each in the text the ones before it left): a place before an edit stays,
// one after it moves with the text, and one inside what it replaced goes to
// the end of what it put there
follow_changes :: proc(v: ^View, changes: []buffer.Change) {
	if len(changes) == 0 || len(v.sels) == 0 {
		return
	}

	for &s in v.sels {
		for c in changes do s = selection_through(s, c)
	}
	forget_closers(v)
	normalize(v)
}


// Where a selection goes through an edit made elsewhere (follow_changes)
selection_through :: proc(s: Selection, c: buffer.Change) -> Selection {
	return {moved_through(s.anchor, c), moved_through(s.head, c), s.col}
}


@(private = "file")
moved_through :: proc(at: int, c: buffer.Change) -> int {
	switch {
	case at <= c.offset:            return at
	case at >= c.offset + c.old_len: return at + c.new_len - c.old_len
	}
	return c.offset + c.new_len
}


// The time (ns) an edit is stamped with (buffer.begin), to tell which ones are
// close enough to merge. Every edit to a view's buffer uses it
now :: proc() -> u64 {
	return u64(time.tick_now()._nsec)
}


insert :: proc(v: ^View, text: string, kind := buffer.Edit_Kind.Typing) {
	apply(v, kind, selection_ranges(v), {text})
}


// Backspace/Delete: removes the selection, or the character/word next to each
// caret. Backspace between an opener and the closer typing put after it
// deletes both (and with `indent_stops`, in indentation of spaces, back to the
// previous stop)
delete_text :: proc(v: ^View, dir: int, word: bool, indent_stops := false) {
	ranges := selection_ranges(v)
	walk := word_walk(v)
	for &r, i in ranges {
		if r[0] != r[1] do continue

		h := v.sels[i].head
		if dir < 0 && !word {
			if lo, hi, ok := pair_around(v, h); ok {
				r = {lo, hi}
				continue
			}
			if lo, ok := indent_stop_before(v, h); ok && indent_stops {
				r[0] = lo
				continue
			}
		}

		if dir < 0 {
			r[0] = word ? word_boundary(v, h, -1, &walk) : prev_boundary(v, h)
		} else {
			r[1] = word ? word_boundary(v, h, +1, &walk) : next_boundary(v, h)
		}
	}
	apply(v, .Deleting, ranges, {""})
}


// --- Drawing helpers ---------------------------------------------------------------

Run :: struct {
	text:  string,
	col:   int, // visual column where the run starts
	hl:    syntax.Highlight,
	style: markdown.Text_Styles,
}


// Splits the part of a line covering visual columns [first_col, first_col+count)
// into runs of one highlight and style, with tabs expanded to spaces. Whitespace
// joins the current run (it draws nothing), so runs break only where the color
// or style changes. line_hl may be shorter than text (highlight cap); the rest
// is uncolored. line_style may be nil. A character the font lacks (`has_glyph`
// false) is drawn by a fallback font with its own advance, so it gets a run of
// its own, keeping later columns on the grid. With letter spacing (`spaced`)
// every character is a run of its own. The walk along the line starts at byte
// `from`, at column `from_col`: a character's start no character before which
// reaches past first_col (a Line_Cols window's), so a long line scrolled
// sideways isn't walked from its start
visible_runs :: proc(
	text: string,
	line_hl: []syntax.Highlight,
	line_style: []markdown.Text_Styles,
	first_col, count: int,
	spaced: bool,
	has_glyph: proc(r: rune) -> bool,
	from := 0,
	from_col := 0,
) -> []Run {
	Span :: struct {
		lo, hi: int, // into sb
		col:    int,
		hl:     syntax.Highlight,
		style:  markdown.Text_Styles,
	}

	// The characters in view, as spans of text with tabs expanded
	spans := make([dynamic]Span, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	open := false // the last span may be extended
	col := from_col
	for r, k in text[from:] {
		i := from + k
		if col >= first_col + count do break
		next := next_col(col, r)
		defer col = next
		if next <= first_col do continue

		h := i < len(line_hl) ? line_hl[i] : .None
		st := i < len(line_style) ? line_style[i] : {}
		own := !spaced && has_glyph(r)
		space := r == ' ' || r == '\t'

		// A new span, unless this character continues the last one
		new_span := !open || !own
		if !new_span && !space {
			last := &spans[len(spans) - 1]
			new_span = h != last.hl || st != last.style
		}
		if new_span {
			append(&spans, Span{len(sb.buf), len(sb.buf), col, h, st})
		}

		if r == '\t' {
			for _ in col ..< next do strings.write_byte(&sb, ' ')
		} else {
			strings.write_rune(&sb, r)
		}
		spans[len(spans) - 1].hi = len(sb.buf)
		open = own
	}

	// The spans that draw something
	runs := make([dynamic]Run, 0, len(spans), context.temp_allocator)
	for span in spans {
		run := string(sb.buf[span.lo:span.hi])
		if len(strings.trim_space(run)) > 0 {
			append(&runs, Run{run, span.col, span.hl, span.style})
		}
	}
	return runs[:]
}
