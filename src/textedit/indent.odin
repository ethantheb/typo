package textedit

import "core:strings"

import "../buffer"

// Indentation: what a level is in a file (a tab, or spaces, found from the file
// as VS Code and Sublime do), Enter keeping and adding levels, and Backspace
// over a level of spaces


// Lines detect_indent looks at
@(private = "file")
DETECT_LINES :: 2000


// A level of indentation as text
indent_unit :: proc(v: ^View) -> string {
	if v.indent.spaces <= 0 do return "\t"
	return strings.repeat(" ", v.indent.spaces, context.temp_allocator)
}


// The columns a level of indentation takes
indent_width :: proc(v: ^View) -> int {
	return v.indent.spaces > 0 ? v.indent.spaces : TAB_WIDTH
}


// What Tab puts in at `offset`: a tab, or spaces to the next level's column,
// counted with the view's table
indent_at :: proc(t: ^Col_Table, v: ^View, offset: int) -> string {
	if v.indent.spaces <= 0 do return "\t"

	col := col_table_col(t, v, buffer.offset_to_line(v.buf, offset), offset)
	n := v.indent.spaces - col % v.indent.spaces
	return strings.repeat(" ", n, context.temp_allocator)
}


// How a file indents, from its first lines: by tabs if more lines start with
// one than with spaces, else by the step most often between the indentation of
// one line and the next. ok is false when no line is indented
detect_indent :: proc(text: []u8) -> (indent: Indent, ok: bool) {
	tabs, spaced := 0, 0
	steps: [9]int // how often the indentation changed by that many spaces
	prev := 0     // spaces before the last line with text
	first := 0    // the first indentation by spaces

	pos := 0
	for _ in 0 ..< DETECT_LINES {
		if pos >= len(text) do break

		// The next line
		end := pos
		for end < len(text) && text[end] != '\n' {
			end += 1
		}
		line := string(text[pos:end])
		pos = end + 1

		n := indent_len(line)
		if len(strings.trim_space(line)) == 0 do continue

		// Indented by a tab, or by spaces
		if n > 0 && line[0] == '\t' {
			tabs += 1
			continue
		}
		if strings.index_byte(line[:n], '\t') >= 0 do continue

		// A single space is a block comment's " * ", not indentation
		if n == 1 do continue
		if n > 1 {
			spaced += 1
			if first == 0 do first = n
		}
		step := abs(n - prev)
		if step >= 2 && step < len(steps) {
			steps[step] += 1
		}
		prev = n
	}

	if tabs == 0 && spaced == 0 {
		return {}, false
	}
	if tabs > spaced do return {}, true

	// The commonest step, the first indentation if none
	best := 0
	for count, step in steps {
		if count > 0 && (best == 0 || count > steps[best]) {
			best = step
		}
	}
	if best == 0 do best = clamp(first, 2, 8)
	return {spaces = best}, true
}


// Where Backspace at `offset` goes in indentation of spaces: back to the
// previous level's column, when only spaces are before it on its line and the
// view indents with spaces. ok is false elsewhere
@(private)
indent_stop_before :: proc(v: ^View, offset: int) -> (lo: int, ok: bool) {
	if v.indent.spaces <= 0 do return

	line := buffer.offset_to_line(v.buf, offset)
	start := buffer.line_start(v.buf, line)
	n := offset - start
	if n < 2 || n > 256 {
		return
	}

	before := string(buffer.read_alloc(v.buf, start, offset))
	for c in transmute([]u8)before {
		if c != ' ' do return
	}

	w := v.indent.spaces
	return start + (n - 1) / w * w, true
}


// --- Enter -----------------------------------------------------------------------------

// Enter at every selection, as one undo step: a line break with the line's
// indentation, a level more after an opening bracket at the caret (or what the
// language indents after), a level less after what ends a block (Python's
// return). Between a bracket pair the closer goes on a line of its own
newline :: proc(v: ^View) {
	nl := buffer.newline(v.buf)
	unit := indent_unit(v)

	near := Near_Text{buf = v.buf}
	line := -1
	start, end: int     // the line's
	indentation: string // its whole indentation, read once for all its carets

	edits := make([]Text_Edit, len(v.sels), context.temp_allocator)
	for s, i in v.sels {
		lo, hi := sel_lo(s), sel_hi(s)
		if at := buffer.offset_to_line(v.buf, lo); at != line {
			line = at
			start = buffer.line_start(v.buf, line)
			end = buffer.line_end(v.buf, line)
			indentation = string(buffer.read_alloc(v.buf, start, text_start(v, line)))
		}

		// The indentation before the caret: what is after it moves down with it
		at := min(lo, end)
		indent := indentation[:min(len(indentation), at - start)]
		text_end := blanks_before(&near, at, start) // the text before the caret's

		// The other carets' edits on the line stay apart from this one
		prev_hi := i > 0 ? edits[i - 1].hi : 0
		next_lo := i + 1 < len(v.sels) ? sel_lo(v.sels[i + 1]) : max(int)

		e := Text_Edit{lo = lo, hi = hi, selects = true, primary = i == v.primary}
		switch block_change(v, &near, start + len(indent), text_end) {
		case .Opens:
			// The spaces before the caret go, and those before a closer
			e.lo = max(text_end, prev_hi)
			inner := strings.concatenate({nl, indent, unit}, context.temp_allocator)
			e.text = inner
			closer_end, closes := closer_after(v, &near, hi, e.lo)
			if closes && closer_end <= next_lo {
				e.hi = closer_end
				e.text = strings.concatenate({inner, nl, indent}, context.temp_allocator)
			}
			e.sel = {len(inner), len(inner)}
			edits[i] = e
			continue

		case .Ends:
			less := indent
			if strings.has_suffix(less, unit) {
				less = less[:len(less) - len(unit)]
			} else {
				less = less[:max(len(less) - 1, 0)]
			}
			indent = less

		case .None:
		}

		e.text = strings.concatenate({nl, indent}, context.temp_allocator)
		e.sel = {len(e.text), len(e.text)}
		edits[i] = e
	}

	apply_edits(v, .Other, edits)
}


@(private = "file")
Block_Change :: enum {
	None,
	Opens, // the text before the caret opens a block: the next line goes in a level
	Ends,  // it ends one: the next line goes out a level
}


// What the text before a caret on its line, [lo, hi) without the blanks around
// it, does to the next line's indentation
@(private = "file")
block_change :: proc(v: ^View, near: ^Near_Text, lo, hi: int) -> Block_Change {
	lang := editing(v)
	if hi <= lo do return .None
	if scopes_at(v, hi) != {} do return .None

	last := near_byte(near, hi - 1)
	if p, ok := pair_opened_by(lang, last); ok && p.newline {
		return .Opens
	}

	// The language's own: Python's "if x:" opens, "return" ends
	block_end := strings.index_byte(lang.indent_after, last) >= 0
	if block_end && starts_with_word(near, lo, hi, lang.block_words) {
		return .Opens
	}
	if starts_with_word(near, lo, hi, lang.end_words) {
		return .Ends
	}
	return .None
}


// Whether [lo, hi) starts with one of the words, followed by a non-word
// character or its end. None does when the list is empty
@(private = "file")
starts_with_word :: proc(near: ^Near_Text, lo, hi: int, words: []string) -> bool {
	for w in words {
		end := lo + len(w)
		if end > hi || !text_is(near, lo, w) {
			continue
		}
		if end == hi || !is_word_byte(near_byte(near, end)) {
			return true
		}
	}
	return false
}


// Where a closer of the bracket opened just before `opened` ends, if the
// rest of the line after `offset` starts with it (after spaces): the closer
// stays, the spaces before it go
@(private = "file")
closer_after :: proc(
	v: ^View,
	near: ^Near_Text,
	offset, opened: int,
) -> (
	closer: int,
	ok: bool,
) {
	if opened <= 0 do return

	p := pair_opened_by(editing(v), near_byte(near, opened - 1)) or_return
	end := buffer.line_end(v.buf, buffer.offset_to_line(v.buf, offset))
	i := blanks_after(near, offset, end)
	if i >= end || near_byte(near, i) != p.close {
		return
	}
	return i, true
}
