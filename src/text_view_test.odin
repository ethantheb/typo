package editor

import "core:strings"
import "core:testing"

import "buffer"
import "syntax"
import "textedit"
import sdl "../vendor/sdl3"

// The text view edited through its keys, as typing reaches it: letters,
// spaces, Tab, Enter, Backspace and Delete on every kind of line, word keys,
// undo and redo, and lines longer than the editing core scans at once. A "|"
// in a text is the caret


// An editor on `text`, its caret at the "|"
@(private = "file")
text_editor_at :: proc(text: string) -> ^Editor {
	g.settings.font_size = 15

	at := strings.index_byte(text, '|')
	doc := strings.concatenate({text[:at], text[at + 1:]})

	e := new(Editor)
	buffer.buffer_init(&e.buf, transmute([]u8)doc)
	e.status = .Text
	e.kind = &TEXT_KIND
	append(&e.sels, Selection{at, at, -1})
	return e
}


// An editor on `text` with a caret at each "|" and a selection over each
// "[...]", as tv_shown writes them ("]...[" for a selection whose head is at
// its start)
text_editor_marked :: proc(text: string) -> ^Editor {
	g.settings.font_size = 15

	// The text without the marks, and the selections they make
	doc := strings.builder_make()
	sels: [dynamic]Selection
	open := -1 // where a selection began: "[" its anchor, "]" its head
	for c in transmute([]u8)text {
		at := len(doc.buf)
		switch {
		case c == '|':
			append(&sels, Selection{at, at, -1})
		case (c == '[' || c == ']') && open < 0:
			open = at
		case c == ']':
			append(&sels, Selection{open, at, -1})
			open = -1
		case c == '[':
			append(&sels, Selection{at, open, -1})
			open = -1
		case:
			strings.write_byte(&doc, c)
		}
	}

	e := new(Editor)
	buffer.buffer_init(&e.buf, doc.buf[:])
	e.status = .Text
	e.kind = &TEXT_KIND
	e.sels = sels
	return e
}


destroy_text_editor :: proc(e: ^Editor) {
	syntax.highlighter_close(&e.hl)
	buffer.buffer_destroy(&e.buf)
	delete(e.sels)
	delete(e.path)
	free(e)
}


// The text with "|" at each caret, "[...]" around each selection ("]...[" when
// its head is at its start)
tv_shown :: proc(e: ^Editor) -> string {
	text := buffer.text(&e.buf)
	sb := strings.builder_make(context.temp_allocator)
	at := 0
	for s in e.sels {
		lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
		strings.write_string(&sb, text[at:lo])
		forward := s.head > s.anchor
		if lo == hi {
			strings.write_byte(&sb, '|')
		} else {
			strings.write_byte(&sb, forward ? '[' : ']')
			strings.write_string(&sb, text[lo:hi])
			strings.write_byte(&sb, forward ? ']' : '[')
		}
		at = hi
	}
	strings.write_string(&sb, text[at:])
	return strings.to_string(sb)
}


// A key pressed in an editor, as its pane gets it
tv_key :: proc(e: ^Editor, k: sdl.Keycode, mod: sdl.Keymod = {}) {
	editor_handle_key(e, {key = k, mod = mod})
}


// Text as typing sends it to the view (without the language server's side)
tv_type :: proc(e: ^Editor, text: string) {
	e.kind.text_input(e, text)
}


// Letters, spaces and Tab on an empty, an indented and the last line
@(test)
test_text_typing :: proc(t: ^testing.T) {
	Case :: struct {
		before, typed, after: string,
	}
	cases := [?]Case {
		{"|", "ab c", "ab c|"},
		{"one\n|\ntwo", "x y", "one\nx y|\ntwo"},
		{"\t\tif x {\n\t\t|", "y := 1", "\t\tif x {\n\t\ty := 1|"},
		{"last|", " line", "last line|"},
		{"crlf\r\n|\r\n", "é😀", "crlf\r\né😀|\r\n"},
	}
	for c in cases {
		e := text_editor_at(c.before)
		defer destroy_text_editor(e)

		tv_type(e, c.typed)
		testing.expect_value(t, tv_shown(e), c.after)
	}

	e := text_editor_at("a|b")
	defer destroy_text_editor(e)
	tv_key(e, sdl.K_TAB)
	testing.expect_value(t, tv_shown(e), "a\t|b")
	tv_key(e, sdl.K_TAB, sdl.KMOD_SHIFT) // Shift+Tab inserts nothing in text
	testing.expect_value(t, tv_shown(e), "a\t|b")
}


// Shift+Tab takes every line the selections are on back a level, to the tab
// stop before its indentation's end, keeping carets and selections on their
// text
@(test)
test_text_shift_tab :: proc(t: ^testing.T) {
	Case :: struct {
		before, after: string,
	}
	cases := [?]Case {
		// A caret on an indented line, anywhere in it
		{"\t\tx|y", "\tx|y"},
		{"\t|x", "|x"},
		{"|\tx", "|x"},
		{"        a|", "    a|"},
		{"  |  a", "|a"},

		// Nothing to take
		{"x|y", "x|y"},
		{"|", "|"},
		{"a\t|b", "a\t|b"},

		// Less than a level, a level and a bit, mixed tabs and spaces
		{"  a|", "a|"},
		{"      a|", "    a|"},
		{"\t  a|", "\ta|"},
		{"  \ta|", "a|"},
		{"\t\t|", "\t|"},

		// Lines of a selection, each with its own indentation
		{"[\tone\n    two\n  three\nfour\n\t\tfive]", "[one\ntwo\nthree\nfour\n\tfive]"},
		{"\tz[one\n\ttw]o", "z[one\ntw]o"},

		// A selection ending at the next line's start doesn't take it
		{"\t[a\n]\tb", "[a\n]\tb"},

		// Carets on several lines, two on one
		{"\ta|\n\tb|\nc|", "a|\nb|\nc|"},
		{"\t\ta| b|", "\ta| b|"},

		// CRLF lines
		{"\tone\r\n[\ttwo\r\n\tthree]", "\tone\r\n[two\r\nthree]"},
	}
	for c in cases {
		e := text_editor_marked(c.before)
		defer destroy_text_editor(e)

		tv_key(e, sdl.K_TAB, sdl.KMOD_SHIFT)
		testing.expectf(t, tv_shown(e) == c.after, "%q: got %q", c.before, tv_shown(e))
	}
}


// Tab with a selection over several lines indents each line that isn't empty
// instead of replacing the selection; on one line it still replaces it
@(test)
test_text_tab_indents_lines :: proc(t: ^testing.T) {
	Case :: struct {
		before, after: string,
	}
	cases := [?]Case {
		{"[one\n\n  two]", "[\tone\n\n\t  two]"},
		{"o[ne\ntw]o", "\to[ne\n\ttw]o"},
		{"[a\n]b", "[\ta\n]b"},
		{"a[bc]d", "a\t|d"},
		{"a|\nb|", "a\t|\nb\t|"},
	}
	for c in cases {
		e := text_editor_marked(c.before)
		defer destroy_text_editor(e)

		tv_key(e, sdl.K_TAB)
		testing.expectf(t, tv_shown(e) == c.after, "%q: got %q", c.before, tv_shown(e))
	}
}


// Tab and Shift+Tab over several lines are one undo step each, and undo puts
// the selections back too
@(test)
test_text_indent_undo :: proc(t: ^testing.T) {
	before := "[\tone\n  two\nthree]\n\tfour|"
	e := text_editor_marked(before)
	defer destroy_text_editor(e)

	tv_key(e, sdl.K_TAB, sdl.KMOD_SHIFT)
	testing.expect_value(t, tv_shown(e), "[one\ntwo\nthree]\nfour|")
	textedit.undo(e)
	testing.expect_value(t, tv_shown(e), before)
	textedit.redo(e)
	testing.expect_value(t, tv_shown(e), "[one\ntwo\nthree]\nfour|")

	textedit.undo(e)
	tv_key(e, sdl.K_TAB)
	testing.expect_value(t, tv_shown(e), "[\t\tone\n\t  two\n\tthree]\n\t\tfour|")
	textedit.undo(e)
	testing.expect_value(t, tv_shown(e), before)
}


// Enter keeps the line's indentation and its line ending
@(test)
test_text_enter :: proc(t: ^testing.T) {
	Case :: struct {
		before, after: string,
	}
	cases := [?]Case {
		{"|", "\n|"},
		{"\tif x {|", "\tif x {\n\t\t|"},
		{"\tif x {  |", "\tif x {\n\t\t|"},
		{"\tif x {|}", "\tif x {\n\t\t|\n\t}"},
		{"f(|  )", "f(\n\t|\n)"},
		{"\tx = 1|", "\tx = 1\n\t|"},
		{"    a|b", "    a\n    |b"},
		{"crlf|\r\nnext", "crlf\r\n|\r\nnext"},
		{"  |", "  \n  |"},
	}
	for c in cases {
		e := text_editor_at(c.before)
		defer destroy_text_editor(e)

		tv_key(e, sdl.K_RETURN)
		testing.expect_value(t, tv_shown(e), c.after)
	}
}


// Backspace and Delete on every kind of line: an empty one joins its
// neighbors, a line break is one step (CRLF too), the start and end of the
// file do nothing
@(test)
test_text_deleting :: proc(t: ^testing.T) {
	Case :: struct {
		before: string,
		k:      sdl.Keycode,
		after:  string,
	}
	cases := [?]Case {
		{"|", sdl.K_BACKSPACE, "|"},
		{"|", sdl.K_DELETE, "|"},
		{"|abc", sdl.K_BACKSPACE, "|abc"},
		{"abc|", sdl.K_DELETE, "abc|"},
		{"one\n|\ntwo", sdl.K_BACKSPACE, "one|\ntwo"},
		{"one\n|\ntwo", sdl.K_DELETE, "one\n|two"},
		{"one\r\n|two", sdl.K_BACKSPACE, "one|two"},
		{"one|\r\ntwo", sdl.K_DELETE, "one|two"},
		{"\t\t|x", sdl.K_BACKSPACE, "\t|x"},
		{"é😀|", sdl.K_BACKSPACE, "é|"},
		{"|é😀", sdl.K_DELETE, "|😀"},
	}
	for c in cases {
		e := text_editor_at(c.before)
		defer destroy_text_editor(e)

		tv_key(e, c.k)
		testing.expectf(t, tv_shown(e) == c.after, "%q: got %q", c.before, tv_shown(e))
	}
}


// Ctrl+Backspace with a selection and a caret whose word reaches back over
// it deletes all of both
@(test)
test_text_word_delete_over_selection :: proc(t: ^testing.T) {
	e := text_editor_at("abcdefghijkl|")
	defer destroy_text_editor(e)

	clear(&e.sels)
	append(&e.sels, Selection{2, 10, -1}, Selection{12, 12, -1})
	tv_key(e, sdl.K_BACKSPACE, sdl.KMOD_CTRL)
	testing.expect_value(t, tv_shown(e), "|")
}


// Word keys on a line longer than MAX_LINE_SCAN, at its end and in its middle
@(test)
test_text_word_keys_on_long_line :: proc(t: ^testing.T) {
	n := textedit.MAX_LINE_SCAN + 1000
	long := strings.repeat("word ", n / 5, context.temp_allocator)
	e := text_editor_at(strings.concatenate({long, "end|"}, context.temp_allocator))
	defer destroy_text_editor(e)
	length := buffer.length(&e.buf)

	// At the end: Ctrl+Left goes to the last word's start, Ctrl+Backspace
	// deletes it
	tv_key(e, sdl.K_LEFT, sdl.KMOD_CTRL)
	testing.expect_value(t, e.sels[0].head, length - 3)
	tv_key(e, sdl.K_END)
	tv_key(e, sdl.K_BACKSPACE, sdl.KMOD_CTRL)
	testing.expect_value(t, buffer.length(&e.buf), length - 3)

	// In the middle, past the first MAX_LINE_SCAN bytes: a word at a time. The
	// last "word " is [l - 5, l), the one before it [l - 10, l - 5)
	l := len(long)
	mid := l - 4
	textedit.set_single_selection(e, {mid, mid, -1})
	tv_key(e, sdl.K_RIGHT, sdl.KMOD_CTRL)
	testing.expect_value(t, e.sels[0].head, l - 1)
	tv_key(e, sdl.K_LEFT, sdl.KMOD_CTRL)
	testing.expect_value(t, e.sels[0].head, l - 5)
	tv_key(e, sdl.K_LEFT, sdl.KMOD_CTRL)
	testing.expect_value(t, e.sels[0].head, l - 10)

	// Double-click's word there
	lo, hi := textedit.word_at(e, mid)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{l - 5, l - 1})
}


// A key that changes nothing after an undo keeps what can be redone
@(test)
test_text_redo_survives_no_op :: proc(t: ^testing.T) {
	e := text_editor_at("|")
	defer destroy_text_editor(e)

	tv_type(e, "abc")
	textedit.undo(e)
	testing.expect_value(t, tv_shown(e), "|")

	tv_key(e, sdl.K_BACKSPACE) // nothing to delete at the start
	tv_key(e, sdl.K_DELETE)    // nor at the end
	textedit.redo(e)
	testing.expect_value(t, tv_shown(e), "abc|")

	// A real edit after an undo still drops the redo branch
	textedit.undo(e)
	tv_type(e, "x")
	textedit.redo(e)
	testing.expect_value(t, tv_shown(e), "x|")
}


// The bracket beside the caret and its match are marked, but not an empty
// pair, whose brackets are in plain sight; typed brackets too
@(test)
test_text_bracket_marks :: proc(t: ^testing.T) {
	g.settings.highlight_brackets = true

	Case :: struct {
		text: string,
		a, b: int, // the brackets marked, if any
		ok:   bool,
	}
	cases := [?]Case {
		{"|{x}", 0, 2, true},
		{"{x}|", 2, 0, true},
		{"{x|}", 2, 0, true},
		{"|{}", 0, 0, false},
		{"{|}", 0, 0, false},
		{"{}|", 0, 0, false},
		{"|()", 0, 0, false},
		{"a[|]b", 0, 0, false},
		{"(|[])", 0, 3, true}, // the empty pair gives way to the one around it
		{"{\n}|", 2, 0, true},
	}
	for c in cases {
		e := text_editor_at(c.text)
		defer destroy_text_editor(e)

		a, b, ok := matching_brackets(e)
		testing.expectf(t, ok == c.ok, "%q: marked %v", c.text, ok)
		if c.ok {
			testing.expectf(t, a == c.a && b == c.b, "%q: marked %d and %d", c.text, a, b)
		}
	}

	// Typed: an empty pair isn't marked until it holds something
	e := text_editor_at("|")
	defer destroy_text_editor(e)

	tv_type(e, "(")
	tv_type(e, ")")
	tv_key(e, sdl.K_LEFT)
	testing.expect_value(t, tv_shown(e), "(|)")
	_, _, empty_marked := matching_brackets(e)
	testing.expect(t, !empty_marked)

	tv_type(e, "x")
	testing.expect_value(t, tv_shown(e), "(x|)")
	a, b, ok := matching_brackets(e)
	testing.expect(t, ok && a == 2 && b == 0)

	tv_key(e, sdl.K_BACKSPACE)
	_, _, emptied_marked := matching_brackets(e)
	testing.expect(t, !emptied_marked)
}
