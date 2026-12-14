package textedit

import "core:strings"

import "../buffer"

// Typing brackets and quotes in pairs, as Zed and VS Code do: an opener puts
// its closer after the caret where one can go, a closer typed just before one
// typing put there types over it, an opener typed over selections wraps them,
// and Backspace between an opener and a closer typing put deletes both. Every
// caret at once, as one undo step with the typing around it. Options.auto_close
// turns it off


// Auto-inserted closers at most kept; a caret past them types closers in
MAX_CLOSERS :: 64

// The closers typing put after carets, which typing the same character types
// over. They move with the edits apply and apply_edits make; any other change
// to the text, or moving the carets, forgets them
Closers :: struct {
	at:      [MAX_CLOSERS]int, // offsets, unordered
	count:   int,
	version: u64, // the buffer's when they were last moved with it
}


forget_closers :: proc(v: ^View) {
	v.closers.count = 0
}


// The index of the closer typing put at `offset`, or -1
@(private = "file")
closer_at :: proc(v: ^View, offset: int) -> int {
	c := &v.closers
	if c.version != v.buf.version do c.count = 0

	for i in 0 ..< c.count {
		if c.at[i] == offset do return i
	}
	return -1
}


@(private = "file")
add_closer :: proc(v: ^View, offset: int) {
	c := &v.closers
	if c.count == MAX_CLOSERS do return

	c.at[c.count] = offset
	c.count += 1
	c.version = v.buf.version
}


@(private = "file")
remove_closer :: proc(v: ^View, i: int) {
	c := &v.closers
	c.at[i] = c.at[c.count - 1]
	c.count -= 1
}


// After apply or apply_edits made `edits` (sorted, in the text before them)
// over the text at `version`: the closers move with them, and one an edit
// replaced is dropped. An insertion at a closer goes before it
@(private)
shift_closers :: proc(v: ^View, version: u64, edits: []Text_Edit) {
	c := &v.closers
	if c.version != version {
		c.count = 0
		return
	}

	for i := c.count - 1; i >= 0; i -= 1 {
		at := c.at[i]
		delta := 0
		replaced := false
		for e in edits {
			if e.lo > at do break
			if e.lo < e.hi && at < e.hi {
				replaced = true
				break
			}
			delta += len(e.text) - (e.hi - e.lo)
		}

		if replaced {
			remove_closer(v, i)
		} else {
			c.at[i] = at + delta
		}
	}
	c.version = v.buf.version
}


// --- Typing ----------------------------------------------------------------------------

// Text typed at every selection, as one undo step with the typing around it.
// With auto-close on, a single bracket or quote wraps the selections when all
// have text; otherwise, at a caret, it types over a closer typing put just
// after it, or puts its closer after it where one can go (can_auto_close)
type_text :: proc(v: ^View, text: string) {
	if !options.auto_close || len(text) != 1 {
		insert(v, text)
		return
	}

	lang := editing(v)
	c := text[0]
	if wrap_selections(v, lang, c) do return

	// What each caret does: types over a closer, adds one, or types
	edits := make([]Text_Edit, len(v.sels), context.temp_allocator)
	closes := make([]bool, len(v.sels), context.temp_allocator)
	over := 0
	for s, i in v.sels {
		lo, hi := sel_lo(s), sel_hi(s)
		edits[i] = {lo = lo, hi = hi, text = text, selects = true, sel = {1, 1}}
		edits[i].primary = i == v.primary
		if lo != hi do continue

		if types_over(v, lang, lo, c) {
			edits[i].hi = lo + 1
			over += 1
		} else if p, ok := pair_opened_by(lang, c); ok && can_auto_close(v, lang, p, lo) {
			edits[i].text = string([]u8{c, p.close})
			edits[i].text = strings.clone(edits[i].text, context.temp_allocator)
			closes[i] = true
		}
	}

	// Every caret types over a closer: they only move past them
	if over == len(v.sels) {
		for &s in v.sels {
			remove_closer(v, closer_at(v, s.head))
			s = {s.head + 1, s.head + 1, -1}
		}
		normalize(v)
		v.reveal = true
		return
	}

	// The new closers, where the edits put them
	at := make([dynamic]int, 0, len(v.sels), context.temp_allocator)
	delta := 0
	for e, i in edits {
		if closes[i] do append(&at, e.lo + delta + 1)
		delta += len(e.text) - (e.hi - e.lo)
	}

	apply_edits(v, .Typing, edits)
	for offset in at do add_closer(v, offset)
}


// Whether typing `c` at `offset` types over a closer typing put there
@(private = "file")
types_over :: proc(v: ^View, lang: ^Language_Editing, offset: int, c: u8) -> bool {
	_, closes := pair_closed_by(lang, c)
	if !closes do return false
	if offset >= buffer.length(&v.buf) || buffer.byte_at(&v.buf, offset) != c {
		return false
	}

	// An escaped quote is typed in
	if escaped(v, offset) do return false

	return closer_at(v, offset) >= 0
}


// Whether a backslash escapes the character at `offset`: an odd run of them
// before it ("\\" is an escaped backslash)
@(private = "file")
escaped :: proc(v: ^View, offset: int) -> bool {
	lo := max(offset - 64, 0)
	before := buffer.read_alloc(&v.buf, lo, offset)
	run := 0
	for i := len(before) - 1; i >= 0 && before[i] == '\\'; i -= 1 {
		run += 1
	}
	return run % 2 == 1
}


// Whether typing pair p's opener at `offset` puts its closer after it: before
// whitespace, a line's end or one of the language's autoclose_before, not in
// the scopes the pair stays out of, and for a quote not after a word (unless
// the word is a prefix of the language's strings, like Python's f) or another
// quote
@(private = "file")
can_auto_close :: proc(v: ^View, lang: ^Language_Editing, p: Pair, offset: int) -> bool {
	if !p.auto_close do return false

	length := buffer.length(&v.buf)
	if offset < length {
		next := buffer.byte_at(&v.buf, offset)
		space := next == ' ' || next == '\t' || next == '\r' || next == '\n'
		if !space && strings.index_byte(lang.autoclose_before, next) < 0 {
			return false
		}
	}

	if p.open == p.close && offset > 0 {
		prev := buffer.byte_at(&v.buf, offset - 1)
		if prev == p.open do return false
		if is_word_byte(prev) && !after_quote_prefix(v, lang, offset) {
			return false
		}
	}

	return scopes_at(v, offset) & p.outside == {}
}


// Whether the word before `offset` is one of the language's string prefixes
@(private = "file")
after_quote_prefix :: proc(v: ^View, lang: ^Language_Editing, offset: int) -> bool {
	if len(lang.quote_prefixes) == 0 do return false

	lo, _ := word_span(v, offset, 4)
	word := string(buffer.read_alloc(&v.buf, lo, offset))
	for prefix in lang.quote_prefixes {
		if strings.equal_fold(word, prefix) do return true
	}
	return false
}


// An opener typed with every selection holding text puts the pair around each,
// the text staying selected, as one undo step. Returns false, doing nothing,
// otherwise
@(private = "file")
wrap_selections :: proc(v: ^View, lang: ^Language_Editing, c: u8) -> bool {
	p := pair_opened_by(lang, c) or_return
	for s in v.sels {
		if s.anchor == s.head do return false
	}

	// The opener selects the text after it; the closer goes after the text
	open := strings.clone(string([]u8{p.open}), context.temp_allocator)
	close := strings.clone(string([]u8{p.close}), context.temp_allocator)
	edits := make([dynamic]Text_Edit, 0, 2 * len(v.sels), context.temp_allocator)
	for s, i in v.sels {
		lo, hi := sel_lo(s), sel_hi(s)
		n := hi - lo
		sel := s.head > s.anchor ? [2]int{1, 1 + n} : [2]int{1 + n, 1}
		append(&edits, Text_Edit{lo, lo, open, true, sel, i == v.primary})
		append(&edits, Text_Edit{lo = hi, hi = hi, text = close})
	}

	apply_edits(v, .Other, edits[:])
	return true
}


// Backspace's range at an empty caret between an opener and the closer typing
// put after it (as Zed and VS Code delete only those): both characters. ok is
// false elsewhere
@(private)
pair_around :: proc(v: ^View, offset: int) -> (lo, hi: int, ok: bool) {
	if !options.auto_close do return
	if offset <= 0 || offset >= buffer.length(&v.buf) {
		return
	}
	if closer_at(v, offset) < 0 do return

	before := buffer.byte_at(&v.buf, offset - 1)
	after := buffer.byte_at(&v.buf, offset)
	p := pair_opened_by(editing(v), before) or_return
	if p.close != after do return
	return offset - 1, offset + 1, true
}
