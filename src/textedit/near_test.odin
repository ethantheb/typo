package textedit

import "core:math/rand"
import "core:strings"
import "core:testing"

import "../buffer"

// Looking around carets a piece at a time finds what reading their whole lines
// does, which the procs here do the plain way, and many carets, sharing what
// the ones before them found, what each finds alone


@(private = "file")
near_view :: proc(text: string) -> (v: View) {
	v.buf = new(buffer.Buffer)
	buffer.buffer_init(v.buf, transmute([]u8)strings.clone(text))
	return
}


@(private = "file")
near_view_destroy :: proc(v: ^View) {
	buffer.buffer_destroy(v.buf)
	free(v.buf)
	delete(v.sels)
}


// Text of short and long lines (past a piece, and past two), made of runs of
// the kinds of characters the commands tell apart (temp)
@(private = "file")
random_text :: proc() -> string {
	RUNS := [?]string{" ", "\t", "a", "aB", "ABCd", "9", "_", "é", "(", ")", "[", "]", "{", "}",
		"\"", "'", "`", "\\", "\n", "\r\n", ";"}
	sb := strings.builder_make(context.temp_allocator)
	for strings.builder_len(sb) < 1000 {
		run := rand.choice(RUNS[:])
		long := rand.int_max(20) == 0 && run != "\n"
		count := long ? 1 + rand.int_max(600) : 1 + rand.int_max(3)
		for _ in 0 ..< count do strings.write_string(&sb, run)
	}
	return strings.to_string(sb)
}


// The word boundary, on the line's whole text
@(private = "file")
plain_word_boundary :: proc(v: ^View, offset, dir: int) -> int {
	text, start := line_text(v, buffer.offset_to_line(v.buf, offset))
	i := clamp(offset - start, 0, len(text))
	if dir < 0 {
		if i == 0 do return prev_boundary(v, offset)

		for i > 0 && char_class(text[i - 1]) == .Space {
			i -= 1
		}
		if i == 0 do return start
		class := char_class(text[i - 1])
		for i > 0 && char_class(text[i - 1]) == class {
			i -= 1
		}
		return start + i
	}

	if i == len(text) do return next_boundary(v, offset)
	for i < len(text) && char_class(text[i]) == .Space {
		i += 1
	}
	if i == len(text) do return start + i
	class := char_class(text[i])
	for i < len(text) && char_class(text[i]) == class {
		i += 1
	}
	return start + i
}


// The quotes around [lo, hi), walking its line from the start
@(private = "file")
plain_quotes_around :: proc(v: ^View, lo, hi: int) -> (open, close: int, ok: bool) {
	text, start := line_text(v, buffer.offset_to_line(v.buf, lo))
	quote: u8
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		switch {
		case c == '\\':
			i += 1
		case quote == 0 && (c == '"' || c == '\'' || c == '`'):
			quote, open = c, start + i
		case quote != 0 && c == quote:
			quote = 0
			if open < lo && start + i >= hi {
				return open, start + i, true
			}
		}
	}
	return 0, 0, false
}


// Words, parts of words, strings and brackets around every place of random
// texts, in order as a command's carets are
@(test)
test_near_as_whole_lines :: proc(t: ^testing.T) {
	for _ in 0 ..< 20 {
		defer free_all(context.temp_allocator)
		text := random_text()
		v := near_view(text)
		defer near_view_destroy(&v)

		words := [2]Word_Walk{word_walk(&v), word_walk(&v)}
		parts := [2]Word_Walk{word_walk(&v), word_walk(&v)}
		quotes: Quote_Walk
		brackets: Bracket_Walk
		for at := 0; at <= len(text); at += 1 + rand.int_max(6) {
			for dir, k in ([2]int{-1, 1}) {
				want := plain_word_boundary(&v, at, dir)
				ok := word_boundary(&v, at, dir) == want
				ok &&= word_boundary(&v, at, dir, &words[k]) == want
				testing.expectf(t, ok, "word at %d by %d in %q", at, dir, text)

				alone := word_walk(&v)
				part := subword_boundary(&v, at, dir, &alone)
				shared := subword_boundary(&v, at, dir, &parts[k])
				testing.expectf(t, part == shared, "part at %d by %d in %q", at, dir, text)
				if !ok || part != shared {
					return
				}
			}

			hi := min(at + rand.int_max(3), len(text))
			qa, qb, quoted := plain_quotes_around(&v, at, hi)
			a, b, found := quotes_around(&quotes, &v, at, hi)
			same := found == quoted && (!found || (a == qa && b == qb))
			testing.expectf(t, same, "string around %d in %q", at, text)

			oa, ca, enclosed := enclosing_brackets(&v, at, at)
			ob, cb, enclosed_shared := enclosing_brackets(&v, at, at, &brackets)
			same_pair := oa == ob && ca == cb && enclosed == enclosed_shared
			testing.expectf(t, same_pair, "brackets around %d in %q", at, text)
			if !same || !same_pair {
				return
			}
		}
	}
}


// A place past the text, or between a line ending's \r and \n, is no crash
// and counts as the end of the text or of its line
@(test)
test_places_past_the_end :: proc(t: ^testing.T) {
	v := near_view("one\r\ntwo")
	defer near_view_destroy(&v)

	lo, hi := word_span(&v, 100)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{5, 8})
	lo, hi = word_span(&v, 4)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{0, 3})
	lo, hi = word_at(&v, 100)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{5, 8})
	lo, hi = word_bounds("one two", 20)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{4, 7})
	lo, hi = word_bounds("one two", -3)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{0, 3})

	// A selection set there goes to the end
	set_single_selection(&v, {-4, 100, -1})
	testing.expect_value(t, v.sels[0], Selection{0, 8, -1})
	append(&v.sels, Selection{50, 60, -1}, Selection{70, 70, -1})
	normalize(&v)
	testing.expect_value(t, len(v.sels), 2)
	testing.expect_value(t, v.sels[1], Selection{8, 8, -1})
}


// Copying with several carets on a line and none selected takes it once
@(test)
test_copy_line_with_many_carets :: proc(t: ^testing.T) {
	kind: Kind
	v := near_view("first line\nsecond\nthird")
	v.kind = &kind
	defer near_view_destroy(&v)
	for at in ([]int{1, 3, 5, 12, 20}) do append(&v.sels, Selection{at, at, -1})

	testing.expect_value(t, copy_text(&v, cut = false), "first line\nsecond\nthird")
	clear(&v.sels)
	for at in ([]int{1, 3, 20}) do append(&v.sels, Selection{at, at, -1})
	testing.expect_value(t, copy_text(&v, cut = true), "first line\nthird")
	testing.expect_value(t, buffer.text(v.buf), "second\n")
}


// While lines are kept, a long line is read once and its text stays as it was
// read; a line cut at a limit is read again for more of it
@(test)
test_kept_lines :: proc(t: ^testing.T) {
	long := strings.repeat("x", 2 * COL_LONG_LINE, context.temp_allocator)
	v := near_view(strings.concatenate({"short\n", long, "\nend"}, context.temp_allocator))
	defer near_view_destroy(&v)
	append(&v.sels, Selection{6, 6, -1})

	{
		keep_lines(&v)
		cut, _ := line_text(&v, 1, COL_LONG_LINE)
		testing.expect_value(t, len(cut), COL_LONG_LINE)
		whole, start := line_text(&v, 1)
		testing.expect_value(t, start, 6)
		testing.expect_value(t, whole, long)

		again, _ := line_text(&v, 1)
		testing.expect(t, raw_data(again) == raw_data(whole), "the line was read again")
		cut, _ = line_text(&v, 1, 10)
		testing.expect_value(t, cut, long[:10])

		// Another text: read anew, what was handed out as it was
		insert(&v, "new ")
		changed, _ := line_text(&v, 1)
		testing.expect(t, strings.has_prefix(changed, "new x"))
		testing.expect_value(t, whole, long)
	}
	testing.expect(t, v.kept == nil, "lines were kept past the command")
}


// Passes a view's edits on to the view in its kind_data, as a document does
@(private = "file")
pass_changes :: proc(v: ^View, changes: []buffer.Change) {
	follow_changes((^View)(v.kind_data), changes)
}


// Another view's edits leave this one's selections inside the shorter text
@(test)
test_follow_changes_stays_inside :: proc(t: ^testing.T) {
	v := near_view("some text to delete")
	defer near_view_destroy(&v)
	n := buffer.length(v.buf)
	append(&v.sels, Selection{2, 9, -1}, Selection{n, n, -1})
	other := View{buf = v.buf, kind_data = &v, on_edit = pass_changes}
	defer delete(other.sels)
	append(&other.sels, Selection{0, n, -1})
	insert(&other, "x")

	for s in v.sels {
		inside := sel_lo(s) >= 0 && sel_hi(s) <= buffer.length(v.buf)
		testing.expectf(t, inside, "%v in %d bytes", s, buffer.length(v.buf))
	}
}
