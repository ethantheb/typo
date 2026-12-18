package textedit

import "core:slice"
import "core:strings"
import "core:unicode"

import "../buffer"

// Line and text commands, as VS Code, Zed and Sublime have them: deleting,
// copying, joining, sorting and inserting lines, comments, case and
// transposing. Each is one undo step over every selection


// --- Lines -----------------------------------------------------------------------------

// Deletes the lines the selections cover, each caret going to its column on the
// line after them (or before, at the end of the file)
delete_lines :: proc(v: ^View) {
	blocks, block_of := line_blocks(v)
	count := buffer.line_count(&v.buf)

	// The selection each block's caret takes its column from: the primary if
	// in the block, else the block's last
	chosen := make([]int, len(blocks), context.temp_allocator)
	for k, i in block_of do chosen[k] = i
	chosen[block_of[v.primary]] = v.primary

	edits := make([]Text_Edit, len(blocks), context.temp_allocator)
	for block, k in blocks {
		head := v.sels[chosen[k]].head
		text, start := line_text_at(v, head)
		col := visual_col(text, head - start)

		lo := buffer.line_start(&v.buf, block.first)
		hi: int
		caret: int // relative to lo, after the edit
		if block.last + 1 < count {
			hi = buffer.line_start(&v.buf, block.last + 1)
			next, _ := line_text(v, block.last + 1)
			caret = byte_at_col(next, col)
		} else if block.first > 0 {
			// The last lines: the line break before them goes too
			prev, prev_start := line_text(v, block.first - 1)
			lo = buffer.line_end(&v.buf, block.first - 1)
			hi = buffer.length(&v.buf)
			caret = prev_start + byte_at_col(prev, col) - lo
		} else {
			hi = buffer.length(&v.buf)
		}

		primary := k == block_of[v.primary]
		edits[k] = {lo = lo, hi = hi, selects = true, sel = {caret, caret}, primary = primary}
	}

	apply_edits(v, .Other, edits)
}


// Copies the lines the selections cover above them (dir = -1: the selections
// stay on the upper copy) or below (the selections go to the lower copy)
copy_lines :: proc(v: ^View, dir: int) {
	blocks, block_of := line_blocks(v)
	nl := buffer.newline(&v.buf)

	// Each run's copy goes before it
	edits := make([]Text_Edit, len(blocks), context.temp_allocator)
	shifts := make([]int, len(blocks), context.temp_allocator)
	delta := 0
	for block, k in blocks {
		lo := buffer.line_start(&v.buf, block.first)
		hi := buffer.line_end(&v.buf, block.last)
		text := string(buffer.read_alloc(&v.buf, lo, hi))
		copied := strings.concatenate({text, nl}, context.temp_allocator)
		edits[k] = {lo = lo, hi = lo, text = copied}

		delta += len(copied)
		shifts[k] = dir > 0 ? delta : delta - len(copied)
	}

	// The selections, moved by the copies before them (and their own copy
	// when going down)
	moved := make([]Selection, len(v.sels), context.temp_allocator)
	for s, i in v.sels {
		shift := shifts[block_of[i]]
		moved[i] = {s.anchor + shift, s.head + shift, s.col}
	}
	apply_edits(v, .Other, edits, moved = moved)
}


// The whole of a line (without its line ending), however long
@(private = "file")
whole_line :: proc(v: ^View, line: int) -> (text: string, start: int) {
	start = buffer.line_start(&v.buf, line)
	end := buffer.line_end(&v.buf, line)
	return string(buffer.read_alloc(&v.buf, start, end)), start
}


// Joins each selection's lines (a caret's line with the next) with one space
// in place of the line breaks and the indentation after them; none after an
// empty line or before a closing bracket. One edit per run of lines, from the
// first line's trailing spaces to the last line's end
join_lines :: proc(v: ^View) {
	blocks, _ := line_blocks(v)
	count := buffer.line_count(&v.buf)

	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for block in blocks {
		last := min(max(block.last, block.first + 1), count - 1)
		if last <= block.first do continue

		first_text, first_start := whole_line(v, block.first)
		joined := strings.trim_right(first_text, " \t")
		lo := first_start + len(joined)

		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, joined)
		for line in block.first + 1 ..= last {
			next, _ := whole_line(v, line)
			rest := next[indent_len(next):]
			if line < last do rest = strings.trim_right(rest, " \t")

			so_far := strings.to_string(sb)
			after_text := len(strings.trim_right(so_far, " \t")) > 0
			closer := len(rest) > 0 && strings.contains_rune(")]}", rune(rest[0]))
			if after_text && len(rest) > 0 && !closer {
				strings.write_byte(&sb, ' ')
			}
			strings.write_string(&sb, rest)
		}

		hi := buffer.line_end(&v.buf, last)
		text := strings.to_string(sb)[len(joined):]
		append(&edits, Text_Edit{lo = lo, hi = hi, text = text})
	}

	apply_edits(v, .Other, edits[:])
}


// Sorts the lines each run of selections covers, or with one caret every line
// (but for the empty line after a last line break), as VS Code does
sort_lines :: proc(v: ^View) {
	blocks, _ := line_blocks(v)
	one_caret := len(v.sels) == 1 && v.sels[0].anchor == v.sels[0].head
	if one_caret {
		last := buffer.line_count(&v.buf) - 1
		if last > 0 && buffer.line_end(&v.buf, last) == buffer.line_start(&v.buf, last) {
			last -= 1
		}
		blocks = {{0, last}}
	}

	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for block in blocks {
		if block.first == block.last do continue

		lines := make([]string, block.last - block.first + 1, context.temp_allocator)
		for &l, i in lines {
			l, _ = whole_line(v, block.first + i)
		}
		slice.sort(lines)

		lo := buffer.line_start(&v.buf, block.first)
		hi := buffer.line_end(&v.buf, block.last)
		sorted := strings.join(lines, buffer.newline(&v.buf), context.temp_allocator)
		append(&edits, Text_Edit{lo = lo, hi = hi, text = sorted})
	}

	apply_edits(v, .Other, edits[:])
}


// A new line below each caret's line (dir = 1), indented as Enter at its end
// would, or above it (dir = -1) with its indentation; the carets go there
insert_line :: proc(v: ^View, dir: int) {
	if dir > 0 {
		for &s in v.sels {
			end := buffer.line_end(&v.buf, buffer.offset_to_line(&v.buf, s.head))
			s = {end, end, -1}
		}
		normalize(v)
		newline(v)
		return
	}

	nl := buffer.newline(&v.buf)
	edits := make([dynamic]Text_Edit, 0, len(v.sels), context.temp_allocator)
	done := -1
	for s, i in v.sels {
		// Carets on one line share its new line
		line := buffer.offset_to_line(&v.buf, s.head)
		if line == done {
			if i == v.primary do edits[len(edits) - 1].primary = true
			continue
		}
		done = line

		text, start := line_text(v, line)
		indent := text[:indent_len(text)]
		added := strings.concatenate({indent, nl}, context.temp_allocator)
		n := len(indent)
		append(&edits, Text_Edit{start, start, added, true, {n, n}, i == v.primary})
	}

	apply_edits(v, .Other, edits[:])
}


// Removes spaces and tabs at the ends of lines, but for a caret's own line up to
// the caret. True if there were any. Lines inside multi-line strings too, as in
// VS Code. The text is read once, in one pass
trim_trailing_whitespace :: proc(v: ^View) -> bool {
	text := buffer.read_alloc(&v.buf, 0, buffer.length(&v.buf))

	edits := make([dynamic]Text_Edit, context.temp_allocator)
	i := 0
	for i <= len(text) {
		kept, end, next := line_trailing(text, i)

		// Not the spaces a caret is after (typing paused at a line's end)
		lo := kept
		for s in v.sels {
			if s.head > lo && s.head <= end {
				lo = s.head
			}
		}
		if lo < end {
			append(&edits, Text_Edit{lo = lo, hi = end})
		}
		i = next
	}

	apply_edits(v, .Other, edits[:], reveal = false)
	return len(edits) > 0
}


// The line of `text` starting at `i`: where the spaces and tabs at its end
// start, where it ends (before its line break, and a \r\n's \r) and where the
// next line starts
line_trailing :: proc(text: []u8, i: int) -> (blank, end, next: int) {
	end = i
	for end < len(text) && text[end] != '\n' {
		end += 1
	}
	next = end + 1
	if end > i && text[end - 1] == '\r' {
		end -= 1
	}

	blank = end
	for blank > i && (text[blank - 1] == ' ' || text[blank - 1] == '\t') {
		blank -= 1
	}
	return
}


// Ends the text with a line break if it has text and doesn't. True if it added
// one
add_final_newline :: proc(v: ^View) -> bool {
	n := buffer.length(&v.buf)
	if n == 0 || buffer.byte_at(&v.buf, n - 1) == '\n' {
		return false
	}

	edit := Text_Edit{lo = n, hi = n, text = buffer.newline(&v.buf)}
	apply_edits(v, .Other, {edit}, reveal = false)
	return true
}


// Indentation becomes `spaces` spaces a level (to_spaces) or a tab a level, on
// every line, by levels: a level is a tab or the view's indentation width in
// spaces; spaces short of a level stay. The view indents that way after
convert_indentation :: proc(v: ^View, to_spaces: bool, spaces: int) {
	width := max(spaces, 1)
	level := indent_width(v) // spaces to a level in the text as it is
	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for line in 0 ..< buffer.line_count(&v.buf) {
		start := buffer.line_start(&v.buf, line)
		end := min(buffer.line_end(&v.buf, line), start + MAX_LINE_SCAN)
		text := string(buffer.read_alloc(&v.buf, start, end))
		n := indent_len(text)
		if n == 0 do continue

		// Levels, and the spaces past the last
		levels, extra := 0, 0
		for c in transmute([]u8)text[:n] {
			if c == '\t' {
				levels += 1
				extra = 0
			} else {
				extra += 1
				if extra == level {
					levels += 1
					extra = 0
				}
			}
		}

		unit := to_spaces ? strings.repeat(" ", width, context.temp_allocator) : "\t"
		converted := strings.concatenate(
			{
				strings.repeat(unit, levels, context.temp_allocator),
				strings.repeat(" ", extra, context.temp_allocator),
			},
			context.temp_allocator,
		)
		if converted != text[:n] {
			append(&edits, Text_Edit{lo = start, hi = start + n, text = converted})
		}
	}

	apply_edits(v, .Other, edits[:], reveal = false)
	v.indent = to_spaces ? {spaces = width} : {}
}


// --- Comments --------------------------------------------------------------------------

// Comments out the lines the selections cover with the language's line comment
// (at the least indentation of each run, skipping blank lines), or, when every
// line with text is commented, uncomments them. A language without line
// comments puts each run in a block comment
toggle_line_comment :: proc(v: ^View) {
	lang := editing(v)
	token := lang.line_comment
	if token == "" {
		toggle_block_comment(v, whole_lines = true)
		return
	}

	blocks, _ := line_blocks(v)
	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for block in blocks {
		// Commented already, and the least indentation
		commented := true
		least := max(int)
		for line in block.first ..= block.last {
			text, _ := line_text(v, line)
			n := indent_len(text)
			if n == len(text) do continue

			least = min(least, n)
			if !strings.has_prefix(text[n:], token) do commented = false
		}
		if least == max(int) do continue

		for line in block.first ..= block.last {
			text, start := line_text(v, line)
			n := indent_len(text)
			if n == len(text) do continue

			if commented {
				hi := start + n + len(token)
				if strings.has_prefix(text[n + len(token):], " ") do hi += 1
				append(&edits, Text_Edit{lo = start + n, hi = hi})
			} else {
				added := strings.concatenate({token, " "}, context.temp_allocator)
				append(&edits, Text_Edit{lo = start + least, hi = start + least, text = added})
			}
		}
	}

	apply_edits(v, .Other, edits[:])
}


// Puts each selection in a block comment, the text staying selected, or takes
// it out of one when it is one or the markers are just outside it (spaces
// inside them aside); a caret gets an empty comment with the caret inside.
// With `whole_lines`, each run of selected lines is the selection
toggle_block_comment :: proc(v: ^View, whole_lines := false) {
	markers := editing(v).block_comment
	if markers[0] == "" do return

	// What each comments, with the selection it keeps
	Range :: struct {
		lo, hi:  int,
		sel:     Selection,
		primary: bool,
	}
	ranges := make([dynamic]Range, 0, len(v.sels), context.temp_allocator)
	if whole_lines {
		blocks, block_of := line_blocks(v)
		for block, k in blocks {
			text, start := line_text(v, block.first)
			lo := start + indent_len(text)
			hi := buffer.line_end(&v.buf, block.last)
			s := v.sels[slice.linear_search(block_of, k) or_else 0]
			append(&ranges, Range{lo, hi, s, k == block_of[v.primary]})
		}
	} else {
		for s, i in v.sels {
			append(&ranges, Range{sel_lo(s), sel_hi(s), s, i == v.primary})
		}
	}

	edits := make([dynamic]Text_Edit, 0, 2 * len(ranges), context.temp_allocator)
	uncommenting := false
	for r in ranges {
		if lo, a, b, hi, found := comment_around(v, r.lo, r.hi, markers); found {
			append(&edits, Text_Edit{lo = lo, hi = a}, Text_Edit{lo = b, hi = hi})
			uncommenting = true
			continue
		}

		// The opener selects what the selection did, inside the markers
		before := strings.concatenate({markers[0], " "}, context.temp_allocator)
		after := strings.concatenate({" ", markers[1]}, context.temp_allocator)
		anchor := len(before) + r.sel.anchor - r.lo
		head := len(before) + r.sel.head - r.lo
		edit := Text_Edit{r.lo, r.lo, before, true, {anchor, head}, r.primary}
		append(&edits, edit, Text_Edit{lo = r.hi, hi = r.hi, text = after})
	}

	// Uncommenting, or commenting whole lines (whose carets may be anywhere on
	// them, several to a run), keeps the selections where they were in the text
	if uncommenting || whole_lines {
		for &e in edits do e.selects = false
	}
	apply_edits(v, .Other, edits[:])
}


// The block comment [lo, hi) that [from, to) is, or is just inside: where its
// opener's text and its closer's start (a, b: past the markers and a space
// inside each)
@(private = "file")
comment_around :: proc(
	v: ^View,
	from, to: int,
	markers: [2]string,
) -> (
	lo, a, b, hi: int,
	ok: bool,
) {
	open, close := markers[0], markers[1]

	// The selection is the comment
	text := string(buffer.read_alloc(&v.buf, from, to))
	inner := strings.trim_space(text)
	is_comment :=
		len(inner) >= len(open) + len(close) &&
		strings.has_prefix(inner, open) &&
		strings.has_suffix(inner, close)
	if is_comment {
		lo = from + strings.index(text, open)
		hi = from + strings.last_index(text, close) + len(close)
	} else {
		// The markers are just outside it, on its lines
		before, start := line_text_at(v, from)
		after, after_start := line_text_at(v, to)
		left := strings.trim_right(before[:from - start], " ")
		right := strings.trim_left(after[to - after_start:], " ")
		if !strings.has_suffix(left, open) || !strings.has_prefix(right, close) {
			return
		}
		lo = start + len(left) - len(open)
		hi = to + (len(after) - (to - after_start) - len(right)) + len(close)
	}

	// A space inside each marker goes with it
	a = lo + len(open)
	b = hi - len(close)
	if a < b && buffer.byte_at(&v.buf, a) == ' ' {
		a += 1
	}
	if a < b && buffer.byte_at(&v.buf, b - 1) == ' ' {
		b -= 1
	}
	return lo, a, b, hi, true
}


// --- Case and transposing --------------------------------------------------------------

Case_Change :: enum {
	Upper,
	Lower,
	Title,
}


// Changes the case of each selection (a caret's word), which stays selected. A
// changed character may take more or fewer bytes: the selections keep their
// places in the text by its characters
change_case :: proc(v: ^View, to: Case_Change) {
	// What each selection changes, in order
	ranges := make([dynamic][2]int, 0, len(v.sels), context.temp_allocator)
	for s in v.sels {
		lo, hi := sel_lo(s), sel_hi(s)
		if lo == hi {
			lo, hi = word_span(v, lo)
		}
		if lo < hi do append(&ranges, [2]int{lo, hi})
	}
	slice.sort_by(ranges[:], range_before)

	// Ranges that overlap (carets in one word) are one edit
	edits := make([dynamic]Text_Edit, 0, len(ranges), context.temp_allocator)
	for r in ranges {
		n := len(edits)
		if n > 0 && r[0] < edits[n - 1].hi {
			edits[n - 1].hi = max(edits[n - 1].hi, r[1])
			continue
		}
		append(&edits, Text_Edit{lo = r[0], hi = r[1]})
	}
	for &e in edits {
		e.text = case_changed(string(buffer.read_alloc(&v.buf, e.lo, e.hi)), to)
	}

	moved := make([]Selection, len(v.sels), context.temp_allocator)
	for s, i in v.sels {
		anchor := case_moved(v, edits[:], s.anchor, to)
		moved[i] = {anchor, case_moved(v, edits[:], s.head, to), -1}
	}
	apply_edits(v, .Other, edits[:], moved = moved)
}


@(private = "file")
range_before :: proc(a, b: [2]int) -> bool {
	return a[0] < b[0]
}


@(private = "file")
case_changed :: proc(text: string, to: Case_Change) -> string {
	switch to {
	case .Upper: return strings.to_upper(text, context.temp_allocator)
	case .Lower: return strings.to_lower(text, context.temp_allocator)
	case .Title: return title_case(text)
	}
	return text
}


// Where an offset is after case changes: inside a changed range, as far in as
// the changed text before it reaches (each character changes on its own)
@(private = "file")
case_moved :: proc(v: ^View, edits: []Text_Edit, offset: int, to: Case_Change) -> int {
	delta := 0
	for e in edits {
		if offset < e.lo do break
		if offset <= e.hi {
			before := string(buffer.read_alloc(&v.buf, e.lo, offset))
			return e.lo + delta + len(case_changed(before, to))
		}
		delta += len(e.text) - (e.hi - e.lo)
	}
	return offset + delta
}


// Each word's first letter upper case, the rest lower
@(private = "file")
title_case :: proc(text: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	start := true
	for r in text {
		in_word := unicode.is_letter(r) || unicode.is_digit(r) || r == '\''
		switch {
		case !in_word: strings.write_rune(&sb, r)
		case start:    strings.write_rune(&sb, unicode.to_upper(r))
		case:          strings.write_rune(&sb, unicode.to_lower(r))
		}
		start = !in_word
	}
	return strings.to_string(sb)
}


// Swaps the characters on both sides of each caret and moves it past them; at
// a line's end, the two before it. Selections, and carets with nothing to swap
// or whose characters the caret before swapped, stay as they are
transpose :: proc(v: ^View) {
	edits := make([dynamic]Text_Edit, 0, len(v.sels), context.temp_allocator)
	swapped_to := 0 // where the last swap ended
	any_swap := false
	for s, i in v.sels {
		primary := i == v.primary
		lo, mid, hi, ok := transpose_span(v, s)
		if ok && lo >= swapped_to {
			a := string(buffer.read_alloc(&v.buf, lo, mid))
			b := string(buffer.read_alloc(&v.buf, mid, hi))
			swapped := strings.concatenate({b, a}, context.temp_allocator)
			n := len(swapped)
			append(&edits, Text_Edit{lo, hi, swapped, true, {n, n}, primary})
			swapped_to = hi
			any_swap = true
			continue
		}

		// Kept where it is
		at := max(sel_lo(s), swapped_to)
		sel := [2]int{s.anchor - at, s.head - at}
		append(&edits, Text_Edit{lo = at, hi = at, selects = true, sel = sel, primary = primary})
	}

	if any_swap do apply_edits(v, .Other, edits[:])
}


// The characters a caret swaps: [lo, mid) and [mid, hi), on its line
@(private = "file")
transpose_span :: proc(v: ^View, s: Selection) -> (lo, mid, hi: int, ok: bool) {
	if s.anchor != s.head do return

	line := buffer.offset_to_line(&v.buf, s.head)
	start := buffer.line_start(&v.buf, line)
	end := buffer.line_end(&v.buf, line)
	mid = s.head == end ? prev_boundary(v, s.head) : s.head
	lo = prev_boundary(v, mid)
	hi = next_boundary(v, mid)
	ok = lo >= start && hi <= end && lo != mid
	return
}
