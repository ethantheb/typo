package editor

import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"

import "buffer"
import "syntax"
import "textedit"
import sdl "../vendor/sdl3"

// Brackets and quotes typed in pairs, replayed key by key through the text
// view's handlers, with each language's highlighter telling strings and
// comments. A "|" in a text is a caret, "[...]" a selection


// Keys for `keys` that aren't characters
@(private = "file")
LEFT :: "\x01"
@(private = "file")
RIGHT :: "\x02"


// An editor on a file called `path` holding `text` (marked as for
// text_editor_marked), highlighted as that file is, with pairs on (call with
// app_state_lock held)
pair_editor :: proc(path, text: string) -> ^Editor {
	textedit.options.auto_close = true

	e := text_editor_marked(text)
	e.path = strings.clone(path)
	editor_attach(e)
	e.on_edit = pair_test_on_edit
	syntax.highlighter_open(&e.hl, &e.buf, path)
	return e
}


// The highlighter follows the edits; nothing else is attached in these tests
@(private = "file")
pair_test_on_edit :: proc(v: ^textedit.View, changes: []buffer.Change) {
	e := editor_of(v)
	syntax.highlighter_update(&e.hl, &e.buf, changes)
}


// Presses each key: characters are typed, '\b' is Backspace, '\n' Enter, '\t'
// Tab, LEFT and RIGHT the arrows
@(private = "file")
keys :: proc(e: ^Editor, typed: string) {
	for i in 0 ..< len(typed) {
		switch typed[i] {
		case '\b':     tv_key(e, sdl.K_BACKSPACE)
		case '\n':     tv_key(e, sdl.K_RETURN)
		case '\t':     tv_key(e, sdl.K_TAB)
		case LEFT[0]:  tv_key(e, sdl.K_LEFT)
		case RIGHT[0]: tv_key(e, sdl.K_RIGHT)
		case:          tv_type(e, typed[i:][:1])
		}
	}
}


@(private = "file")
Pair_Case :: struct {
	path, before, typed, after: string,
}


@(private = "file")
run_pair_cases :: proc(t: ^testing.T, cases: []Pair_Case) {
	for c in cases {
		e := pair_editor(c.path, c.before)
		defer destroy_text_editor(e)

		keys(e, c.typed)
		got := tv_shown(e)
		testing.expectf(t, got == c.after, "%s %q + %q: got %q", c.path, c.before, c.typed, got)
	}
}


// An opener puts its closer after the caret before whitespace, a line's end or
// a closing character, and not before a word; its closer typed then steps over
// the one put there, also after typing inside the pair
@(test)
test_pairs_auto_close :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Pair_Case {
		{"a.odin", "|", "(", "(|)"},
		{"a.odin", "|", "(x)", "(x)|"},
		{"a.odin", "|", "foo(bar, [1, 2])", "foo(bar, [1, 2])|"},
		{"a.odin", "|", "{", "{|}"},
		{"a.odin", "f(|)", "[", "f([|])"},
		{"a.odin", "x |;", "(", "x (|);"},
		{"a.odin", "a |b", "(", "a (|b"},
		{"a.odin", "|x", "[", "[|x"},
		{"a.odin", "line|\nnext", "(", "line(|)\nnext"},
		{"a.odin", "crlf|\r\nnext", "(", "crlf(|)\r\nnext"},

		// A closer not put there by typing is typed in
		{"a.odin", "|)", ")", ")|)"},
		{"a.odin", "(|)", ")", "()|)"},

		// Moving the caret forgets the closers typing put
		{"a.odin", "|", "(" + LEFT + RIGHT + ")", "()|)"},

		// Quotes: not after a word or the same quote; a prefix of strings counts
		{"a.odin", "|", "\"", "\"|\""},
		{"a.odin", "|", "\"ab\"", "\"ab\"|"},
		{"a.odin", "x := |", "'", "x := '|'"},
		{"a.odin", "x := |", "`", "x := `|`"},
		{"a.py", "don|", "'", "don'|"},
		{"a.py", "x = f|", "\"", "x = f\"|\""},
		{"a.py", "x = rb|", "'", "x = rb'|'"},
		{"a.py", "x = elf|", "\"", "x = elf\"|"},
		{"a.rs", "b|", "\"", "b\"|\""},

		// An escaped quote is typed in; after an escaped backslash it closes
		{"a.py", "x = |", "\"\\\"", "x = \"\\\"|\""},
		{"a.py", "p = |", "\"C:\\\\\"", "p = \"C:\\\\\"|"},
		{"a.odin", "c == |", "'\\\\'", "c == '\\\\'|"},
		{"a.odin", "s := |", "\"\\\\\\\"", "s := \"\\\\\\\"|\""},

		// Rust's quote is a lifetime's; prose doesn't close quotes or marks
		{"a.rs", "fn f<|", "'", "fn f<'|"},
		{"a.md", "|", "\"*_`", "\"*_`|"},
		{"a.md", "|", "(", "(|)"},
		{"a.txt", "|", "'", "'|"},
		{"a.txt", "|", "[", "[|]"},
	}
	run_pair_cases(t, cases)
}


// Strings and comments, as the highlighter has them: quotes don't close in a
// string, a character quote not in a comment either; brackets still do
@(test)
test_pairs_in_strings_and_comments :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Pair_Case {
		{"a.odin", "x := \"a| b\"", "\"", "x := \"a\"| b\""},
		{"a.odin", "x := \"ab|\"", "'", "x := \"ab'|\""},
		{"a.odin", "// see |\n", "'", "// see '|\n"},
		{"a.odin", "// see |\n", "\"", "// see \"|\"\n"},
		{"a.odin", "x := \"a | b\"", "(", "x := \"a (|) b\""},
		{"a.odin", "x := \"a |\"", "(", "x := \"a (|\""},
		{"a.py", "# it |\n", "'", "# it '|\n"},
		{"a.py", "s = 'a |'", "\"", "s = 'a \"|'"},

		// After a string's closing quote, outside it again
		{"a.odin", "f(\"a\"|)", ", \"", "f(\"a\", \"|\")"},
		{"a.odin", "/* c */ |\n", "'", "/* c */ '|'\n"},
	}
	run_pair_cases(t, cases)
}


// A comment or string typed just now counts while its re-parse is still under
// way on another thread (every parse goes there here, and none has landed when
// the key asks): what the tree is behind on is lexed
@(test)
test_pairs_scopes_while_parsing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	syntax.parse_budget_override = 0
	defer syntax.parse_budget_override = nil

	cases := []struct {
		text, typed: string,
		line:        int,
		want:        string,
	} {
		// Opened by what was just typed, on this line or one above
		{"x := |\ny := 1", "// '", 0, "x := // '"},
		{"x := |\ny := 1", "/* a\n'", 1, "'"},

		// Opened on a line above the edits
		{"s := `a\nb|\n`\ny := 1", " '", 1, "b '"},
		{"a = '''\nx |\n'''\nb = 1", " '", 1, "x  '"},

		// A TOML literal string has no escapes: it ends at its next quote
		{"a = { p = 'C:\\', q =|}", " '", 0, "a = { p = 'C:\\', q = ''}"},
	}
	for c in cases {
		path := strings.has_prefix(c.text, "a =") ? "a.toml" : "a.odin"
		e := pair_editor(path, c.text)
		keys(e, c.typed)

		line, _ := textedit.line_text(e, c.line)
		if !testing.expect_value(t, line, c.want) {
			log.infof("in %s: %q, typed %q", path, c.text, c.typed)
		}
		destroy_text_editor(e)
	}
}


// An opener over selections puts the pair around each, keeping it selected and
// its direction; with a caret among them it types as usual
@(test)
test_pairs_wrap_selection :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Pair_Case {
		{"a.odin", "[abc]", "(", "([abc])"},
		{"a.odin", "]abc[", "\"", "\"]abc[\""},
		{"a.odin", "x[a]y[b]z", "[", "x[[a]]y[[b]]z"},
		{"a.odin", "[one\ntwo]", "{", "{[one\ntwo]}"},
		{"a.rs", "[a]", "'", "'[a]'"},
		{"a.md", "[word]", "*", "*[word]*"},
		{"a.md", "[word]", "`", "`[word]`"},
		{"a.odin", "[ab] |", "(", "(| (|)"},
		{"a.odin", "[ab]", "x", "x|"},
	}
	run_pair_cases(t, cases)
}


// Backspace between an opener and the closer typing put deletes both, also
// after typing inside the pair and deleting it again; elsewhere one character,
// as a pair typing didn't close (or one whose closer the caret left) is text
@(test)
test_pairs_backspace :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Pair_Case {
		{"a.odin", "|", "(\b", "|"},
		{"a.odin", "f|x", "(\b", "f|x"},
		{"a.odin", "|", "\"\b", "|"},
		{"a.odin", "|", "(x\b\b", "|"},
		{"a.odin", "|", "([\b\b", "|"},
		{"a.odin", "|", "(x\b", "(|)"},

		// Pairs typing didn't close
		{"a.odin", "(|)", "\b", "|)"},
		{"a.odin", "\"|\"", "\b", "|\""},
		{"a.odin", "|", "(" + LEFT + RIGHT + "\b", "|)"},
		{"a.odin", "(|x)", "\b", "|x)"},
		{"a.odin", "(|}", "\b", "|}"},
		{"a.md", "\"|\"", "\b", "|\""},
		{"a.odin", "[()]", "\b", "|"},
	}
	run_pair_cases(t, cases)
}


// Enter between brackets puts the closer on its own line and the caret a level
// in; after an opener at the line's end, a level in; Python indents after a
// block's colon and outdents after return
@(test)
test_pairs_enter :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Pair_Case {
		{"a.odin", "f :: proc() |", "{\n", "f :: proc() {\n\t|\n}"},
		{"a.odin", "\tif x |", "{\n", "\tif x {\n\t\t|\n\t}"},
		{"a.odin", "call(|", "\n", "call(\n\t|"},
		{"a.odin", "x := |", "[\n", "x := [\n\t|\n]"},
		{"a.odin", "// note {|", "\n", "// note {\n|"},
		{"a.odin", "s := \"{|\"", "\n", "s := \"{\n|\""},
		{"a.odin", "{|}\r\n", "\n", "{\r\n\t|\r\n}\r\n"},
		{"a.py", "def f(x):|", "\n", "def f(x):\n\t|"},
		{"a.py", "\tif x:|", "\n", "\tif x:\n\t\t|"},
		{"a.py", "d = {'a':|", "\n", "d = {'a':\n|"},
		{"a.py", "\t\treturn x|", "\n", "\t\treturn x\n\t|"},
		{"a.py", "\tpassword = 1|", "\n", "\tpassword = 1\n\t|"},
		{"a.odin", "|", "a(\n", "a(\n\t|\n)"},

		// Two carets between the brackets keep their edits apart
		{"a.odin", "{ | |}", "\n", "{\n\t|\n\n\t|}"},
	}
	run_pair_cases(t, cases)
}


// Every caret types its pair, as one undo step with the typing around it
@(test)
test_pairs_multi_caret_undo :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := pair_editor("a.odin", "a|\nb|")
	defer destroy_text_editor(e)

	keys(e, "(")
	testing.expect_value(t, tv_shown(e), "a(|)\nb(|)")
	keys(e, "x")
	testing.expect_value(t, tv_shown(e), "a(x|)\nb(x|)")
	keys(e, ")")
	testing.expect_value(t, tv_shown(e), "a(x)|\nb(x)|")

	// Stepping over the closers changed no text: redo puts the carets where
	// the last edit left them
	textedit.undo(e)
	testing.expect_value(t, tv_shown(e), "a|\nb|")
	textedit.redo(e)
	testing.expect_value(t, tv_shown(e), "a(x|)\nb(x|)")

	// One caret steps over its closer while the other types its own in
	e2 := pair_editor("a.odin", "|\n|)")
	defer destroy_text_editor(e2)
	keys(e2, "(")
	testing.expect_value(t, tv_shown(e2), "(|)\n(|))")
}


// A closer typing put moves with other edits made through the editing core (a
// completion inserted inside the pair, a paste before it), so its closer typed
// still steps over it; an undo forgets it
@(test)
test_pairs_closer_follows_edits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := pair_editor("a.odin", "x|")
	defer destroy_text_editor(e)

	keys(e, "f(")
	edit := textedit.Text_Edit{lo = 3, hi = 3, text = "bar", selects = true, sel = {3, 3}}
	textedit.apply_edits(e, .Other, {edit})
	testing.expect_value(t, tv_shown(e), "xf(bar|)")
	textedit.paste(e, ", 1")
	keys(e, ")")
	testing.expect_value(t, tv_shown(e), "xf(bar, 1)|")

	keys(e, "(")
	textedit.undo(e)
	textedit.redo(e)
	keys(e, ")")
	testing.expect_value(t, tv_shown(e), "xf(bar, 1)()|)")
}


// With the setting off, typing is plain
@(test)
test_pairs_setting_off :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer textedit.options.auto_close = true

	cases := []Pair_Case {
		{"a.odin", "|", "(\"", "(\"|"},
		{"a.odin", "[ab]", "(", "(|"},
		{"a.odin", "(|)", "\b", "|)"},
	}
	for c in cases {
		e := pair_editor(c.path, c.before)
		defer destroy_text_editor(e)
		textedit.options.auto_close = false

		keys(e, c.typed)
		got := tv_shown(e)
		testing.expectf(t, got == c.after, "%q + %q: got %q", c.before, c.typed, got)
	}
}


// Spaces: Tab goes to the next level's column, Backspace in indentation back to
// the previous one, Enter keeps them
@(test)
test_indent_with_spaces :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	Case :: struct {
		before, typed, after: string,
	}
	cases := []Case {
		{"|", "\t", "    |"},
		{"ab|", "\t", "ab  |"},
		{"        |", "\b", "    |"},
		{"      |", "\b", "    |"},
		{"    x|", "\b", "    |"},
		{"  x  |", "\b", "  x |"},
		{"    if x {|", "\n", "    if x {\n        |"},
		{"    a|", "\n", "    a\n    |"},
		{"[a\nb]", "\t", "[    a\n    b]"},
	}
	for c in cases {
		e := pair_editor("a.odin", c.before)
		defer destroy_text_editor(e)
		e.indent = {spaces = 4}

		keys(e, c.typed)
		got := tv_shown(e)
		testing.expectf(t, got == c.after, "%q + %q: got %q", c.before, c.typed, got)
	}
}


// Shift+Tab with levels of two spaces: a tab, wider than a level, becomes the
// spaces of the level it goes back to
@(test)
test_outdent_tabs_by_narrow_levels :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := [][2]string {
		{"\t|foo", "  |foo"},
		{"\t\tfoo|", "\t  foo|"},
		{"    foo|", "  foo|"},
		{"  \tfoo|", "  foo|"},
		{" foo|", "foo|"},
	}
	for c in cases {
		e := pair_editor("a.odin", c[0])
		defer destroy_text_editor(e)
		e.indent = {spaces = 2}

		tv_key(e, sdl.K_TAB, sdl.KMOD_SHIFT)
		got := tv_shown(e)
		testing.expectf(t, got == c[1], "%q: got %q", c[0], got)
	}
}
