package textedit

import "core:strings"

import "../buffer"
import "../syntax"

// Selection commands, as VS Code, Zed and Sublime have them: the next and all
// occurrences of the selection, removing the last caret, matching and
// enclosing brackets, growing and shrinking the selection by syntax, column
// selections, carets at line ends, and moving by parts of words


// Bytes read at a time while searching
@(private = "file")
SEARCH_CHUNK :: 1 << 16

// Occurrences Select all occurrences takes at most
MAX_OCCURRENCES :: 10_000

// Bytes of text an occurrence command searches at most, around the primary
// selection: what the find bar searches in a frame
OCCURRENCE_SCAN :: 4 << 20

// Rows a column selection has at most
MAX_BOX_ROWS :: 10_000

// Carets Add cursors to line ends makes at most
MAX_LINE_CARETS :: 10_000

// How far a bracket's match is looked for
MATCH_SCAN :: 1 << 20


// --- Occurrences -----------------------------------------------------------------------

// Add next occurrence: with every selection empty, selects the word at each
// caret; else adds the next occurrence of the primary selection's text after
// it (going round past the end), whole words only when it is a whole word,
// as the new primary
select_next :: proc(v: ^View) {
	if select_words(v) do return

	s := v.sels[v.primary]
	needle, whole := selection_needle(v, s)
	if needle == "" do return

	lo, found := find_from(v, needle, sel_hi(s), whole)
	if !found do return

	append(&v.sels, Selection{lo, lo + len(needle), -1})
	v.primary = len(v.sels) - 1
	normalize(v)
	v.reveal = true
}


// Skip occurrence: the primary selection moves to the next occurrence of its
// text
skip_occurrence :: proc(v: ^View) {
	s := v.sels[v.primary]
	needle, whole := selection_needle(v, s)
	if needle == "" do return

	ordered_remove(&v.sels, v.primary)
	lo, found := find_from(v, needle, sel_hi(s), whole)
	if !found do lo = sel_lo(s)

	append(&v.sels, Selection{lo, lo + len(needle), -1})
	v.primary = len(v.sels) - 1
	normalize(v)
	v.reveal = true
}


// Select all occurrences: every occurrence of the primary selection's text (of
// the word at the caret, whole words only, when it is empty), at most
// MAX_OCCURRENCES within OCCURRENCE_SCAN bytes around it, the primary staying
// where it was
select_all_occurrences :: proc(v: ^View) {
	s := v.sels[v.primary]
	if s.anchor == s.head {
		lo, hi := word_span(v, s.head)
		if lo == hi do return
		s = {lo, hi, -1}
	}
	needle, whole := selection_needle(v, s)
	if needle == "" do return

	// The text around it, centred on it unless an end of the text is near
	length := buffer.length(v.buf)
	from := max(sel_lo(s) - OCCURRENCE_SCAN / 2, 0)
	to := min(from + OCCURRENCE_SCAN, length)
	from = max(to - OCCURRENCE_SCAN, 0)

	// One pass over it; occurrences don't overlap
	set_single_selection(v, s)
	found := find_all(v, needle, from, to, whole, MAX_OCCURRENCES, apart = true)
	for lo in found {
		if lo != sel_lo(s) do append(&v.sels, Selection{lo, lo + len(needle), -1})
	}

	v.primary = 0
	normalize(v)
	for sel, i in v.sels {
		if sel_lo(sel) == sel_lo(s) do v.primary = i
	}
	v.reveal = true
}


// Removes the primary caret when there are others (the last one added); the
// one before it becomes the primary
remove_last_caret :: proc(v: ^View) -> bool {
	if len(v.sels) < 2 do return false

	forget_closers(v)
	ordered_remove(&v.sels, v.primary)
	v.primary = max(v.primary - 1, 0)
	v.reveal = true
	return true
}


// With every selection empty, selects the word at each caret (carets on no
// word stay). Returns false, doing nothing, otherwise
@(private = "file")
select_words :: proc(v: ^View) -> bool {
	for s in v.sels {
		if s.anchor != s.head do return false
	}

	for &s in v.sels {
		lo, hi := word_span(v, s.head)
		if lo < hi do s = {lo, hi, -1}
	}
	normalize(v)
	v.reveal = true
	return true
}


// The text a selection searches for, and whether as a whole word (it is one,
// with no word character just outside it)
selection_needle :: proc(v: ^View, s: Selection) -> (needle: string, whole: bool) {
	lo, hi := sel_lo(s), sel_hi(s)
	if lo == hi || hi - lo > SEARCH_CHUNK {
		return "", false
	}

	needle = string(buffer.read_alloc(v.buf, lo, hi))
	whole = whole_word_at(v, lo, hi)
	for c in transmute([]u8)needle {
		if !is_word_byte(c) do whole = false
	}
	return
}


// The first occurrence of `needle` at or after `from`, going round past the
// end to the start, that no selection covers, within OCCURRENCE_SCAN bytes.
// Read a batch of occurrences at a time: one more than the selections, as
// most cover one each
@(private = "file")
find_from :: proc(v: ^View, needle: string, from: int, whole: bool) -> (lo: int, ok: bool) {
	length := buffer.length(v.buf)
	ahead := min(from + OCCURRENCE_SCAN, length)
	round := min(from, OCCURRENCE_SCAN - (ahead - from))
	ranges := [2][2]int{{from, ahead}, {0, round}}
	for r in ranges {
		at := r[0]
		for at < r[1] {
			found := find_all(v, needle, at, r[1], whole, len(v.sels) + 1)
			if len(found) == 0 do break

			for o in found {
				if !selected(v, o, o + len(needle)) do return o, true
			}
			at = found[len(found) - 1] + 1
		}
	}
	return 0, false
}


// The occurrences of `needle` starting in [from, to), whole words if `whole`,
// at most `limit` (temp), reading each chunk of the text once. With `apart`,
// one starts only after the last ends
@(private = "file")
find_all :: proc(
	v: ^View,
	needle: string,
	from, to: int,
	whole: bool,
	limit: int,
	apart := false,
) -> []int {
	found := make([dynamic]int, context.temp_allocator)
	length := buffer.length(v.buf)
	next := from // where the next occurrence may start
	chunk := from
	for chunk < to && len(found) < limit {
		// Read a little past the chunk so an occurrence across its end is found
		end := min(chunk + SEARCH_CHUNK, to)
		text := string(buffer.read_alloc(v.buf, chunk, min(end + len(needle) - 1, length)))

		i := max(next - chunk, 0)
		for len(found) < limit && i < len(text) {
			j := strings.index(text[i:], needle)
			if j < 0 do break

			at := chunk + i + j
			if at >= end do break

			i += j + 1
			if whole && !whole_word_at(v, at, at + len(needle)) {
				continue
			}
			append(&found, at)
			if apart {
				next = at + len(needle)
				i = next - chunk
			}
		}
		chunk = end
	}
	return found[:]
}


@(private = "file")
whole_word_at :: proc(v: ^View, lo, hi: int) -> bool {
	word_before := lo > 0 && is_word_byte(buffer.byte_at(v.buf, lo - 1))
	word_after := hi < buffer.length(v.buf) && is_word_byte(buffer.byte_at(v.buf, hi))
	return !word_before && !word_after
}


// Whether a selection covers any of [lo, hi)
@(private = "file")
selected :: proc(v: ^View, lo, hi: int) -> bool {
	i := first_selection_at(v, lo)
	return i < len(v.sels) && sel_lo(v.sels[i]) < hi && sel_hi(v.sels[i]) > lo
}


// --- Brackets --------------------------------------------------------------------------

// The offset of the bracket matching the one at `offset` (counting nested pairs
// of its kind), if it is one of the language's brackets and the match is within
// `scan` bytes
match_bracket :: proc(v: ^View, offset: int, scan := MATCH_SCAN) -> (other: int, ok: bool) {
	if offset < 0 || offset >= buffer.length(v.buf) {
		return
	}

	lang := editing(v)
	c := buffer.byte_at(v.buf, offset)
	if !is_bracket(lang, c) do return

	// Only brackets in the same scope count: a ")" in a string doesn't close
	// code's "("
	scope := scope_of_byte(v, offset)
	if p, opens := pair_opened_by(lang, c); opens {
		return scan_for(v, offset + 1, +1, {p.open, p.close}, scan, scope)
	}
	p, _ := pair_closed_by(lang, c)
	return scan_for(v, offset - 1, -1, {p.close, p.open}, scan, scope)
}


// Bytes scan_for reads (and highlights) at a time: the first chunk is small,
// as most matches are near, and each next one twice the last, up to the most
@(private = "file")
BRACKET_CHUNK_FIRST :: 256
@(private = "file")
BRACKET_CHUNK :: 4096

// A chunk of the text looked through for brackets. Not in the temp allocator:
// a command looks from every caret, through as much as MATCH_SCAN bytes
@(private = "file")
Bracket_Text :: struct {
	lo:          int,
	text:        []u8,
	highlighted: bool, // `highlights` are the chunk's: once it has a bracket
	bytes:       [BRACKET_CHUNK]u8,
	highlights:  [BRACKET_CHUNK]syntax.Highlight,
}


@(private = "file")
read_chunk :: proc(c: ^Bracket_Text, v: ^View, lo, hi: int) {
	c.lo = lo
	c.text = buffer.read(v.buf, lo, hi, c.bytes[:])
	c.highlighted = false
}


// Whether the chunk's byte i is in `scope` (all are, in a view without highlights)
@(private = "file")
in_scope :: proc(c: ^Bracket_Text, v: ^View, i: int, scope: Scopes) -> bool {
	if v.highlight == nil do return true

	if !c.highlighted {
		v.highlight(v, c.lo, c.highlights[:len(c.text)])
		c.highlighted = true
	}
	return byte_scope(c.highlights[i]) == scope
}


// The scope of the byte at `offset`, from the view's highlights
@(private = "file")
scope_of_byte :: proc(v: ^View, offset: int) -> Scopes {
	if v.highlight == nil do return {}

	h: [1]syntax.Highlight
	v.highlight(v, offset, h[:])
	return byte_scope(h[0])
}


// Scans from `from` in `dir` for the bracket that closes the nesting the
// first of `pair` (the same as the one matched) opens, within `scan` bytes,
// counting only brackets in `scope`
@(private = "file")
scan_for :: proc(
	v: ^View,
	from, dir: int,
	pair: [2]u8,
	scan: int,
	scope: Scopes,
) -> (
	at: int,
	ok: bool,
) {
	same, want := pair[0], pair[1]
	length := buffer.length(v.buf)
	limit := dir > 0 ? min(length, from + scan) : max(0, from - scan)
	depth := 0

	chunk: Bracket_Text = ---
	pos := from
	size := BRACKET_CHUNK_FIRST
	for (dir > 0 && pos < limit) || (dir < 0 && pos >= limit) {
		// A chunk in the direction of the scan
		lo, hi: int
		if dir > 0 {
			lo, hi = pos, min(pos + size, limit)
		} else {
			lo, hi = max(pos + 1 - size, limit), pos + 1
		}
		size = min(size * 2, BRACKET_CHUNK)
		read_chunk(&chunk, v, lo, hi)

		for k in 0 ..< len(chunk.text) {
			i := dir > 0 ? k : len(chunk.text) - 1 - k
			c := chunk.text[i]
			bracket := c == same || c == want
			if !bracket || !in_scope(&chunk, v, i, scope) {
				continue
			}

			if c == same {
				depth += 1
			} else if depth == 0 {
				return lo + i, true
			} else {
				depth -= 1
			}
		}
		pos = dir > 0 ? hi : lo - 1
	}
	return 0, false
}


// The innermost bracket pair around [lo, hi): its opener's and closer's offsets.
// Brackets count only in what lo is in (a ")" in a string doesn't close code's
// "("); in a string or comment without a pair, code's pair around it. A command
// asking for many selections, in order, passes the same `walk` for all of them
enclosing_brackets :: proc(
	v: ^View,
	lo, hi: int,
	walk: ^Bracket_Walk = nil,
) -> (
	open, close: int,
	ok: bool,
) {
	own: Bracket_Walk
	w := walk != nil ? walk : &own

	scope := scopes_at(v, lo)
	last := scope == {} ? &w.code : &w.other
	last^ = enclosing_in(v, lo, hi, scope, last^)
	if !last.ok && scope != {} {
		last = &w.code
		last^ = enclosing_in(v, lo, hi, {}, last^)
	}
	return last.open, last.close, last.ok
}


// The brackets last found around a selection in code, and in a string or
// comment: a later selection from which the way back comes to that one, outside
// any pair, has the same around it, so many selections between two brackets far
// apart cost one look for them
Bracket_Walk :: struct {
	code, other: Enclosing,
}

@(private = "file")
Enclosing :: struct {
	asked:       bool,
	lo, hi:      int, // the selection
	scope:       Scopes,
	open, close: int, // the pair around it, if ok
	ok:          bool,
}


// The innermost pair around [lo, hi) of brackets in `scope`; `last` is what was
// found around another selection
@(private = "file")
enclosing_in :: proc(v: ^View, lo, hi: int, scope: Scopes, last: Enclosing) -> Enclosing {
	lang := editing(v)
	limit := max(0, lo - MATCH_SCAN)
	found := Enclosing{asked = true, lo = lo, hi = hi, scope = scope}
	shares := last.asked && last.scope == scope && last.lo <= lo && last.hi <= hi

	// Back from lo, past pairs closed before it, in chunks growing as scan_for's
	depth: [16]int // per pair, by its index in the language's pairs
	chunk: Bracket_Text = ---
	pos := lo - 1
	size := BRACKET_CHUNK_FIRST
	for pos >= limit {
		// At the other selection, outside any pair: what is around that one is
		// around this one too, unless it ends before this one does
		if shares && pos == last.lo - 1 && depth == {} {
			if !last.ok || last.open < limit {
				return found
			}
			if last.close >= hi {
				found.open, found.close, found.ok = last.open, last.close, true
				return found
			}
		}

		// A chunk, stopping at the other selection
		start := max(pos + 1 - size, limit)
		if shares && pos >= last.lo {
			start = max(start, last.lo)
		}
		size = min(size * 2, BRACKET_CHUNK)
		read_chunk(&chunk, v, start, pos + 1)

		for k := len(chunk.text) - 1; k >= 0; k -= 1 {
			c := chunk.text[k]
			if !is_bracket(lang, c) || !in_scope(&chunk, v, k, scope) {
				continue
			}

			for p, j in lang.pairs {
				if p.open == p.close || j >= len(depth) {
					continue
				}

				if c == p.close {
					depth[j] += 1
				} else if c == p.open {
					if depth[j] > 0 {
						depth[j] -= 1
						continue
					}
					at := start + k
					m, matched := match_bracket(v, at)
					if matched && m >= hi {
						found.open, found.close, found.ok = at, m, true
						return found
					}
				}
			}
		}
		pos = start - 1
	}
	return found
}


// Go to bracket: each caret beside a bracket (on it, else just after it) goes
// to its match; elsewhere to the opener of the brackets around it
go_to_bracket :: proc(v: ^View) {
	walk: Bracket_Walk
	for &s in v.sels {
		h := s.head
		target := -1
		if m, ok := match_bracket(v, h); ok {
			target = m
		} else if m2, ok2 := match_bracket(v, h - 1); ok2 {
			target = m2
		} else if open, _, ok3 := enclosing_brackets(v, h, h, &walk); ok3 {
			target = open
		}
		if target >= 0 do s = {target, target, -1}
	}

	forget_closers(v)
	normalize(v)
	v.reveal = true
}


// --- Expanding the selection -----------------------------------------------------------

// Selections expand_selection grew from, newest last, while there is one
// selection and it is the one expanding made
Expanded :: struct {
	from:    [32][2]int,
	count:   int,
	last:    [2]int, // the selection expanding made
	version: u64,
}


// Expand selection: each selection grows to the next larger piece of syntax
// around it: the word, a string's text and then the string, a bracket's
// contents and then the brackets too, the lines, and the whole text
expand_selection :: proc(v: ^View) {
	ex := &v.expanded
	single := len(v.sels) == 1
	if !single || !expanded_current(v) {
		ex.count = 0
	}

	walk: Grow_Walk
	for &s in v.sels {
		lo, hi := sel_lo(s), sel_hi(s)
		nlo, nhi := grow(v, lo, hi, &walk)
		if nlo == lo && nhi == hi {
			continue
		}

		if single && ex.count < len(ex.from) {
			ex.from[ex.count] = {s.anchor, s.head}
			ex.count += 1
		}
		s = {nlo, nhi, -1}
	}

	forget_closers(v)
	normalize(v)
	if single {
		s := v.sels[0]
		ex.last = {s.anchor, s.head}
		ex.version = v.buf.version
	}
	v.reveal = true
}


// Shrink selection: back to what the selection was before it last expanded
shrink_selection :: proc(v: ^View) -> bool {
	ex := &v.expanded
	if len(v.sels) != 1 || !expanded_current(v) || ex.count == 0 {
		return false
	}

	ex.count -= 1
	r := ex.from[ex.count]
	v.sels[0] = {r[0], r[1], -1}
	ex.last = r
	forget_closers(v)
	v.reveal = true
	return true
}


// Whether the one selection is the one expanding last made, in the same text
@(private = "file")
expanded_current :: proc(v: ^View) -> bool {
	ex := &v.expanded
	s := v.sels[0]
	return ex.version == v.buf.version && ex.last == {s.anchor, s.head}
}


// What growing one selection found that the next goes on from: the strings of
// its line, the brackets around it and those around these
@(private = "file")
Grow_Walk :: struct {
	quotes: Quote_Walk,
	inside: Bracket_Walk,
	around: Bracket_Walk,
}


// The smallest piece of syntax strictly larger than [lo, hi) that holds it
@(private = "file")
grow :: proc(v: ^View, lo, hi: int, walk: ^Grow_Walk) -> (nlo, nhi: int) {
	best := [2]int{0, buffer.length(v.buf)}

	// The word
	wlo, whi := word_span(v, lo)
	if whi >= hi do consider(&best, lo, hi, wlo, whi)

	// A string on the line, its text and then itself
	qlo, qhi, quoted := quotes_around(&walk.quotes, v, lo, hi)
	if quoted {
		consider(&best, lo, hi, qlo + 1, qhi)
		consider(&best, lo, hi, qlo, qhi + 1)
	}

	// Brackets: their contents, then with them; the pair around those next
	open, close, ok := enclosing_brackets(v, lo, hi, &walk.inside)
	if ok {
		consider(&best, lo, hi, open + 1, close)
		consider(&best, lo, hi, open, close + 1)
		if open + 1 == lo && close == hi || open == lo && close + 1 == hi {
			if o2, c2, ok2 := enclosing_brackets(v, open, close + 1, &walk.around); ok2 {
				consider(&best, lo, hi, o2 + 1, c2)
			}
		}
	}

	// The lines: their text, then whole
	first, last := selected_lines(v, {lo, hi, -1})
	whole_lo, _ := line_span(v, first)
	_, whole_hi := line_span(v, last)
	consider(&best, lo, hi, text_start(v, first), buffer.line_end(v.buf, last))
	consider(&best, lo, hi, whole_lo, whole_hi)

	return best[0], best[1]
}


// Takes [a, b) as the best so far if it holds [lo, hi), is larger, and is
// smaller than the best
@(private = "file")
consider :: proc(best: ^[2]int, lo, hi, a, b: int) {
	holds := a <= lo && b >= hi && b - a > hi - lo
	if holds && b - a < best[1] - best[0] {
		best^ = {a, b}
	}
}


// --- Column selections -----------------------------------------------------------------

// A column selection's corners, as lines and visual columns, and the
// selections it last made (to tell when they have changed since)
Box :: struct {
	active:       bool,
	anchor, head: [2]int, // line, column
	version:      u64,
	count:        int,
	primary_head: int,
}


// Makes the selections the rows of a column selection between two corners
// (line, visual column): on each line the columns between theirs, a caret at
// the end of a line too short. The columns reach no further than the widest
// row's end, and the rows from the anchor's line at most MAX_BOX_ROWS. The
// head's row is the primary
box_select :: proc(v: ^View, anchor, head: [2]int) {
	anchor, head := anchor, head
	forget_closers(v)
	clear(&v.sels)

	// The rows, from the anchor's line toward the head's
	if head[0] - anchor[0] >= MAX_BOX_ROWS {
		head[0] = anchor[0] + MAX_BOX_ROWS - 1
	} else if anchor[0] - head[0] >= MAX_BOX_ROWS {
		head[0] = anchor[0] - MAX_BOX_ROWS + 1
	}
	top := min(anchor[0], head[0])
	bottom := max(anchor[0], head[0])
	texts := make([]string, bottom - top + 1, context.temp_allocator)
	starts := make([]int, len(texts), context.temp_allocator)
	widest := 0
	for &text, i in texts {
		text, starts[i] = line_text(v, top + i)
		widest = max(widest, visual_col(text, len(text)))
	}
	anchor[1] = min(anchor[1], widest)
	head[1] = min(head[1], widest)

	for text, i in texts {
		a := starts[i] + byte_at_col(text, anchor[1])
		h := starts[i] + byte_at_col(text, head[1])
		append(&v.sels, Selection{a, h, head[1]})
		if top + i == head[0] do v.primary = len(v.sels) - 1
	}

	normalize(v)
	v.box = {
		active       = true,
		anchor       = anchor,
		head         = head,
		version      = v.buf.version,
		count        = len(v.sels),
		primary_head = v.sels[v.primary].head,
	}
	v.reveal = true
}


// Column select (Ctrl+Shift+Alt+arrows): moves the column selection's head a
// line or a column, starting one from the primary selection
box_move :: proc(v: ^View, m: Move) {
	b := v.box
	current := b.active &&
	           b.version == v.buf.version &&
	           b.count == len(v.sels) &&
	           v.sels[v.primary].head == b.primary_head
	if !current {
		s := v.sels[v.primary]
		b.anchor = line_col(v, s.anchor)
		b.head = line_col(v, s.head)
	}

	last := buffer.line_count(v.buf) - 1
	#partial switch m {
	case .Up:    b.head[0] = max(b.head[0] - 1, 0)
	case .Down:  b.head[0] = min(b.head[0] + 1, last)
	case .Left:  b.head[1] = max(b.head[1] - 1, 0)
	case .Right: b.head[1] += 1
	}
	box_select(v, b.anchor, b.head)
}


// The line and visual column of an offset
line_col :: proc(v: ^View, offset: int) -> [2]int {
	text, start := line_text_at(v, offset)
	return {buffer.offset_to_line(v.buf, offset), visual_col(text, offset - start)}
}


// Add cursors to line ends: a caret at the end of every line each selection
// covers, on the first MAX_LINE_CARETS of them
carets_at_line_ends :: proc(v: ^View) {
	old := make([]Selection, len(v.sels), context.temp_allocator)
	copy(old, v.sels[:])

	forget_closers(v)
	clear(&v.sels)
	lines: for s in old {
		first, last := selected_lines(v, s)
		for line in first ..= last {
			if len(v.sels) == MAX_LINE_CARETS do break lines

			end := buffer.line_end(v.buf, line)
			append(&v.sels, Selection{end, end, -1})
		}
	}
	v.primary = len(v.sels) - 1
	normalize(v)
	v.reveal = true
}


// --- Parts of words --------------------------------------------------------------------

// The boundary of the next part of a word left (dir = -1) or right of `offset`:
// parts are split at case changes (camelCase, HTTPServer), underscores and
// digits. Off a word, as word_boundary (with its `walk`)
subword_boundary :: proc(v: ^View, offset: int, dir: int, walk: ^Word_Walk) -> int {
	n := &walk.near
	i, first, last := line_around(v, offset)
	inside: bool
	if dir > 0 {
		inside = i < last && is_word_byte(near_byte(n, i))
	} else {
		inside = i > first && is_word_byte(near_byte(n, i - 1))
	}
	if !inside do return word_boundary(v, offset, dir, walk)

	if dir > 0 {
		for i < last && near_byte(n, i) == '_' {
			i += 1
		}
		if i < last do i += 1
		return part_edge(n, i, last, +1, &walk.part)
	}

	for i > first && near_byte(n, i - 1) == '_' {
		i -= 1
	}
	if i > first do i -= 1
	return part_edge(n, i, first, -1, &walk.part)
}


// Where the part of a word at `at`, gone into by a character, ends going by
// `dir`, not past `limit`. No part starts between the ends of `known`, gone
// over before going the same way; it becomes what is gone over now
@(private = "file")
part_edge :: proc(n: ^Near_Text, at, limit, dir: int, known: ^[2]int) -> int {
	i := at
	for i != limit {
		c := near_byte(n, dir < 0 ? i - 1 : i)
		if !is_word_byte(c) || part_starts(n, i) {
			break
		}

		switch {
		case known[0] >= i || i >= known[1]:
			i += dir
		case dir < 0:
			i = max(known[0], limit)
		case:
			i = min(known[1], limit)
		}
	}

	known^ = dir < 0 ? {i, at + 1} : {at - 1, i}
	return i
}


// Whether a part of a word starts at `i` (the byte before is in the word)
@(private = "file")
part_starts :: proc(n: ^Near_Text, i: int) -> bool {
	a, b := near_byte(n, i - 1), near_byte(n, i)
	next := near_byte(n, i + 1)
	switch {
	case b == '_' || a == '_':          return true
	case is_lower(a) && is_upper(b):    return true
	case is_upper(a) && is_upper(b) && is_lower(next): return true
	case is_digit(a) != is_digit(b):    return true
	}
	return false
}


@(private = "file")
is_lower :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z'}


@(private = "file")
is_upper :: proc(c: u8) -> bool {return c >= 'A' && c <= 'Z'}


@(private = "file")
is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}
