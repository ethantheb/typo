package editor

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

import "buffer"
import sdl "../vendor/sdl3"
import "textedit"

// The editing commands, run by their default chords as a key press runs them
// (or by name, as the palette does, when they have none), on texts marked as
// for text_editor_marked: "|" a caret, "[...]" a selection, "]...[" one whose
// head is at its start


// An editor focused in a pane, with the default bindings, and what was there
// before (focus_editor, restore_focus)
@(private = "file")
Focus :: struct {
	pane:     Pane,
	bindings: Bindings,
	focused:  ^Pane,
}


@(private = "file")
focus_editor :: proc(f: ^Focus, e: ^Editor) {
	f.bindings = g.settings.bindings
	f.focused = g.panes.focused
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	f.pane = Pane{content = e}
	g.panes.focused = &f.pane
}


@(private = "file")
restore_focus :: proc(f: ^Focus) {
	g.settings.bindings = f.bindings
	g.panes.focused = f.focused
}


// Presses a chord through the app's key handling (handle_key_event): the
// command bound to it runs, and a key no command takes (or whose command does
// nothing) reaches the editor. The editor is focused (focus_editor)
@(private = "file")
press :: proc(t: ^testing.T, chord: string) {
	pressed, parsed := parse_chord(chord)
	testing.expectf(t, parsed, "%s doesn't parse", chord)

	event := chord_event(pressed)

	_, bound := command_for_key(event.key)
	testing.expectf(t, bound, "%s isn't bound", chord)
	handle_key_event(&event)
}


@(private = "file")
Command_Case :: struct {
	path, before: string,
	chords:       []string, // a chord, or a command's settings key when it has none
	after:        string,
}


@(private = "file")
run_command_cases :: proc(t: ^testing.T, cases: []Command_Case) {
	for c in cases {
		e := pair_editor(c.path, c.before)
		defer destroy_text_editor(e)
		focus: Focus
		focus_editor(&focus, e)
		defer restore_focus(&focus)

		// Each chord pressed, or each command named run as the palette runs it
		for chord in c.chords {
			if cmd, named := command_from_key(chord); named {
				run_command(cmd)
			} else {
				press(t, chord)
			}
		}
		got := tv_shown(e)
		testing.expectf(t, got == c.after, "%q %v: got %q", c.before, c.chords, got)
	}
}


// Add next occurrence, select all occurrences, skip and remove the last caret
@(test)
test_occurrence_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	D :: "Ctrl+D"
	cases := []Command_Case {
		{"a.odin", "foo| bar foo foo", {D}, "[foo] bar foo foo"},
		{"a.odin", "foo| bar foo foo", {D, D}, "[foo] bar [foo] foo"},
		{"a.odin", "foo| bar foo foo", {D, D, D, D}, "[foo] bar [foo] [foo]"},
		{"a.odin", "|ab abc ab", {D, D}, "[ab] abc [ab]"},
		{"a.odin", "[a.]b a.c", {D}, "[a.]b [a.]c"},
		{"a.odin", "x foo y [foo]", {D}, "x [foo] y [foo]"},
		{"a.odin", "a| b|", {D}, "[a] [b]"},
		{"a.odin", "|  ", {D}, "|  "},
		{"a.odin", "foo| x foo foofoo foo", {"Ctrl+Shift+L"}, "[foo] x [foo] foofoo [foo]"},
		{"a.odin", "foo| foo foo", {D, D, D, "Ctrl+U"}, "[foo] [foo] foo"},
		{"a.odin", "foo|", {"Ctrl+U"}, "foo|"},
		{"a.odin", "[foo] foo foo", {"skip_occurrence"}, "foo [foo] foo"},
		{"a.odin", "[ab\ncd\nef]", {"Shift+Alt+I"}, "ab|\ncd|\nef|"},

		// The primary selection's line gets the line inserted above it
		{"a.odin", "foo| foo", {D, D, "insert_line_above"}, "|\nfoo foo"},
	}
	run_command_cases(t, cases)
}


// The occurrence commands search a window of OCCURRENCE_SCAN bytes around the
// primary selection, not the whole text
@(test)
test_occurrences_within_scan :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	gap := strings.repeat(".", textedit.OCCURRENCE_SCAN, context.temp_allocator)
	text := strings.concatenate({"x |foo foo", gap, "foo"}, context.temp_allocator)
	e := pair_editor("a.txt", text)
	defer destroy_text_editor(e)

	editor_run_command(e, .Select_All_Occurrences)
	testing.expect_value(t, len(e.sels), 2)

	// Add next occurrence goes round to the start rather than past the window
	editor_run_command(e, .Add_Next_Occurrence)
	testing.expect_value(t, len(e.sels), 2)
}


// Add cursors to line ends over more lines than it makes carets: the first
// MAX_LINE_CARETS lines get one, the last of them the primary
@(test)
test_line_end_carets_capped :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	lines := strings.repeat("ab\n", textedit.MAX_LINE_CARETS + 5, context.temp_allocator)
	e := pair_editor("a.txt", strings.concatenate({"|", lines}, context.temp_allocator))
	defer destroy_text_editor(e)
	focus: Focus
	focus_editor(&focus, e)
	defer restore_focus(&focus)

	press(t, "Ctrl+A")
	press(t, "Shift+Alt+I")
	testing.expect_value(t, len(e.sels), textedit.MAX_LINE_CARETS)
	last := e.sels[len(e.sels) - 1]
	testing.expect_value(t, last.head, 3 * textedit.MAX_LINE_CARETS - 1)
	testing.expect_value(t, e.primary, len(e.sels) - 1)
}


// Column select by keys: the rows of the rectangle, a caret on a line too short
@(test)
test_column_select_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	DOWN :: "Ctrl+Shift+Alt+Down"
	RIGHT :: "Ctrl+Shift+Alt+Right"
	cases := []Command_Case {
		{"a.odin", "a|bc\nd\nefgh", {DOWN, DOWN, RIGHT, RIGHT}, "a[bc]\nd|\ne[fg]h"},
		{"a.odin", "ab|\ncd", {DOWN}, "ab|\ncd|"},
		{"a.odin", "ab\ncd|", {"Ctrl+Shift+Alt+Up", "Ctrl+Shift+Alt+Left"}, "a]b[\nc]d["},
		{"a.odin", "\tx|\nabcdefg", {DOWN}, "\tx|\nabcde|fg"},
	}
	run_command_cases(t, cases)

	// The column selection goes on as long as its selections are untouched
	e := pair_editor("a.odin", "a|bc\nd\nefgh")
	defer destroy_text_editor(e)
	focus: Focus
	focus_editor(&focus, e)
	defer restore_focus(&focus)

	press(t, DOWN)
	textedit.move(e, .Right, false)
	press(t, DOWN)
	testing.expect_value(t, tv_shown(e), "abc\nd\n|efgh")
}


// Expand and shrink selection: word, string, brackets' contents, brackets,
// line, lines, everything; and back
@(test)
test_expand_selection :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	E :: "Shift+Alt+Right"
	S :: "Shift+Alt+Left"
	text := "x\n\tf(a, |bcd)\ny"
	cases := []Command_Case {
		{"a.odin", text, {E}, "x\n\tf(a, [bcd])\ny"},
		{"a.odin", text, {E, E}, "x\n\tf([a, bcd])\ny"},
		{"a.odin", text, {E, E, E}, "x\n\tf[(a, bcd)]\ny"},
		{"a.odin", text, {E, E, E, E}, "x\n\t[f(a, bcd)]\ny"},
		{"a.odin", text, {E, E, E, E, E}, "x\n[\tf(a, bcd)\n]y"},
		{"a.odin", text, {E, E, E, E, E, E}, "[x\n\tf(a, bcd)\ny]"},
		{"a.odin", text, {E, E, E, S}, "x\n\tf([a, bcd])\ny"},
		{"a.odin", text, {E, E, S, S}, "x\n\tf(a, |bcd)\ny"},
		{"a.odin", "s := \"ab |cd\"", {E, E, E}, "s := [\"ab cd\"]"},
		{"a.odin", "s := \"ab |cd\"", {E, E}, "s := \"[ab cd]\""},
		{"a.odin", "{(|)}", {E}, "{[()]}"},
		{"a.odin", "{(|)}", {E, E}, "[{()}]"},

		// With nothing to shrink back to, the keys do nothing (they don't reach
		// the editor as Shift+Left)
		{"a.odin", "ab|c", {S}, "ab|c"},
		{"a.odin", "a[bc]", {S}, "a[bc]"},
	}
	run_command_cases(t, cases)
}


// Go to bracket, and moving by parts of words
@(test)
test_bracket_and_subword_moves :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	M :: "Ctrl+M"
	R :: "Ctrl+Alt+Right"
	cases := []Command_Case {
		{"a.odin", "f|(a(b)c)", {M}, "f(a(b)c|)"},
		{"a.odin", "f|(a(b)c)", {M, M}, "f|(a(b)c)"},
		{"a.odin", "f(a(b)c)|", {M}, "f|(a(b)c)"},
		{"a.odin", "f(a |b)", {M}, "f|(a b)"},
		{"a.odin", "{\n\tx|\n}", {M}, "|{\n\tx\n}"},
		{"a.odin", "|fooBarBaz_qux", {R}, "foo|BarBaz_qux"},
		{"a.odin", "|fooBarBaz_qux", {R, R, R}, "fooBarBaz|_qux"},
		{"a.odin", "|HTTPServer2", {R, R}, "HTTPServer|2"},
		{"a.odin", "fooBar|", {"Ctrl+Alt+Left"}, "foo|Bar"},
		{"a.odin", "fooBar|", {"select_subword_left"}, "foo]Bar["},
	}
	run_command_cases(t, cases)
}


// Deleting, copying, joining, sorting and inserting lines; indenting them
@(test)
test_line_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	K :: "Ctrl+Shift+K"
	cases := []Command_Case {
		{"a.odin", "a\nb|b\nc", {K}, "a\nc|"},
		{"a.odin", "a\nb|", {K}, "a|"},
		{"a.odin", "ab|", {K}, "|"},
		{"a.odin", "a|b|\nc", {K}, "c|"},
		{"a.odin", "[a\nb]\nc", {K}, "c|"},
		{"a.odin", "a\r\nb|\r\nc", {K}, "a\r\nc|"},
		{"a.odin", "a|b\nc", {"Shift+Alt+Down"}, "ab\na|b\nc"},
		{"a.odin", "a|b\nc", {"Shift+Alt+Up"}, "a|b\nab\nc"},
		{"a.odin", "x\na|b", {"Shift+Alt+Down"}, "x\nab\na|b"},
		{"a.odin", "a|\nb|\nc", {"Shift+Alt+Down"}, "a\nb\na|\nb|\nc"},
		{"a.odin", "a|\n   b\nc", {"Ctrl+J"}, "a| b\nc"},
		{"a.odin", "[a\nb\nc]", {"Ctrl+J"}, "[a b c]"},
		{"a.odin", "f(|\n\t)", {"Ctrl+J"}, "f(|)"},
		{"a.odin", "a  |\n\n", {"Ctrl+J"}, "a|\n"},
		{"a.odin", "[c\nb\na]", {"sort_lines"}, "[a\nb\nc]"},
		{"a.odin", "b|\na\nc", {"sort_lines"}, "a|\nb\nc"},

		// Only one caret sorts every line; a selection on a line or carets on
		// lines apart sort nothing, carets on lines together sort those
		{"a.odin", "[c]\nb\na", {"sort_lines"}, "[c]\nb\na"},
		{"a.odin", "c|\nx\nb\na|", {"sort_lines"}, "c|\nx\nb\na|"},
		{"a.odin", "b|\na|\nc", {"sort_lines"}, "a|\nb|\nc"},
		{"a.odin", "ab|c\nd", {"Ctrl+Return"}, "abc\n|\nd"},
		{"a.odin", "if x {|} y", {"Ctrl+Return"}, "if x {} y\n|"},
		{"a.odin", "\tif x {|", {"Ctrl+Return"}, "\tif x {\n\t\t|"},
		{"a.odin", "x\n\ta|b", {"insert_line_above"}, "x\n\t|\n\tab"},
		{"a.odin", "a|b", {"Ctrl+]"}, "\ta|b"},
		{"a.odin", "\ta|b", {"Ctrl+["}, "a|b"},
	}
	run_command_cases(t, cases)
}


// Line and block comments, by language
@(test)
test_comment_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	C :: "Ctrl+/"
	B :: "Shift+Alt+A"
	cases := []Command_Case {
		{"a.odin", "\tfoo|", {C}, "\t// foo|"},
		{"a.lua", "x = 1|", {C}, "-- x = 1|"},
		{"a.sh", "ls|", {C}, "# ls|"},
		{"a.yaml", "k: 1|", {C}, "# k: 1|"},
		{"Makefile", "all:|", {C}, "# all:|"},
		{"a.css", "a {}|", {C}, "/* a {}| */"},
		{"a.odin", "[\tfoo\n\t\tbar]", {C}, "[\t// foo\n\t// \tbar]"},
		{"a.odin", "[\tfoo\n\t\tbar]", {C, C}, "[\tfoo\n\t\tbar]"},
		{"a.odin", "\t// foo|", {C}, "\tfoo|"},
		{"a.odin", "\t//foo|", {C}, "\tfoo|"},
		{"a.odin", "[a\n\nb]", {C}, "[// a\n\n// b]"},
		{"a.odin", "[// a\nb]", {C}, "[// // a\n// b]"},
		{"a.py", "x = 1|", {C}, "# x = 1|"},
		{"a.toml", "# k = 1|", {C}, "k = 1|"},
		{"a.md", "note|", {C}, "<!-- note| -->"},
		{"a.txt", "plain|", {C}, "plain|"},
		{"a.odin", "x [abc] y", {B}, "x /* [abc] */ y"},
		{"a.odin", "x [abc] y", {B, B}, "x [abc] y"},
		{"a.odin", "x [/* abc */] y", {B}, "x [abc] y"},
		{"a.odin", "x | y", {B}, "x /* | */ y"},
		{"a.py", "x [abc]", {B}, "x [abc]"},
	}
	run_command_cases(t, cases)
}


// Case changes, transposing, trimming and converting indentation
@(test)
test_text_transform_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Command_Case {
		{"a.odin", "[abc]", {"upper_case"}, "[ABC]"},
		{"a.odin", "]abc[", {"upper_case"}, "]ABC["},
		{"a.odin", "ab|c d", {"upper_case"}, "AB|C d"},
		{"a.odin", "[ÄBC]", {"lower_case"}, "[äbc]"},
		{"a.odin", "[hello wORLD it's]", {"title_case"}, "[Hello World It's]"},
		{"a.odin", "ab|c", {"transpose"}, "acb|"},
		{"a.odin", "ab|", {"transpose"}, "ba|"},
		{"a.odin", "|ab", {"transpose"}, "|ab"},
		{"a.odin", "aé|b", {"transpose"}, "abé|"},

		// Characters taking other bytes in the other case: the carets stay
		// between the same characters, carets in one word change it once
		{"a.odin", "ı|ı", {"upper_case"}, "I|I"},
		{"a.odin", "ı|ı|", {"upper_case"}, "I|I|"},
		{"a.odin", "a[bc]d|", {"upper_case"}, "A[BC]D|"},

		// Carets with nothing to swap, or whose characters the caret before
		// swapped, and selections stay; the primary one too
		{"a.odin", "ab|\nc", {"Ctrl+Alt+Down", "transpose"}, "ba|\nc|"},
		{"a.odin", "a|b|cd", {"transpose"}, "ba|cd"},
		{"a.odin", "[ab] c|d", {"transpose"}, "[ab] dc|"},
		{"a.odin", "a  \nb\t|\n c ", {"trim_trailing_whitespace"}, "a\nb\t|\n c"},
		{"a.odin", "\ta|\n\t\tb\n  c", {"indent_with_spaces"}, "    a|\n        b\n  c"},
		{"a.odin", "    a|\n      b", {"indent_with_tabs"}, "\ta|\n\t  b"},
	}
	run_command_cases(t, cases)

	// The view indents the new way after converting
	e := pair_editor("a.odin", "\ta|")
	defer destroy_text_editor(e)
	editor_run_command(e, .Indent_With_Spaces)
	testing.expect_value(t, e.indent, textedit.Indent{spaces = 4})
	editor_run_command(e, .Indent_With_Tabs)
	testing.expect_value(t, e.indent, textedit.Indent{})
}


// Saving's tidying: a final line break, trailing spaces (kept in Markdown)
@(test)
test_save_tidying :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := pair_editor("a.odin", "a  \nb|")
	defer destroy_text_editor(e)

	testing.expect(t, textedit.add_final_newline(e))
	testing.expect(t, !textedit.add_final_newline(e))
	testing.expect(t, textedit.trim_trailing_whitespace(e))
	testing.expect_value(t, tv_shown(e), "a\nb|\n")
	textedit.undo(e)
	testing.expect_value(t, tv_shown(e), "a  \nb|\n")
}


// Lines that are only spaces, a last line break, Enter in the indentation,
// brackets in strings, a column past every line's end, comments over carets
// in the indentation
@(test)
test_editing_edge_cases :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := []Command_Case {
		{"a.odin", "[a\n  \nb]", {"Ctrl+J"}, "[a b]"},
		{"a.odin", "[a\n\t\n\nb]", {"Ctrl+J"}, "[a b]"},
		{"a.odin", "c|\nb\na\n", {"sort_lines"}, "a|\nb\nc\n"},
		{"a.odin", "f|(\")\")", {"Ctrl+M"}, "f(\")\"|)"},
		{"a.odin", "f(\")\"|)", {"Ctrl+M"}, "f|(\")\")"},
		{"a.odin", "x(/* ) */|)", {"Ctrl+M"}, "x|(/* ) */)"},

		// The brackets around a caret, past brackets in strings and comments;
		// from in a string, code's
		{"a.odin", "f(\")\", a|b)", {"Ctrl+M"}, "f|(\")\", ab)"},
		{"a.odin", "f(/* ( */ a|b)", {"Ctrl+M"}, "f|(/* ( */ ab)"},
		{"a.odin", "g(f(\")\", a|b))", {"Shift+Alt+Right", "Shift+Alt+Right"}, "g(f([\")\", ab]))"},
		{"a.odin", "f(\"a|b\")", {"Ctrl+M"}, "f|(\"ab\")"},
		{
			"a.odin",
			"ab|\ncd",
			{
				"Ctrl+Shift+Alt+Right",
				"Ctrl+Shift+Alt+Right",
				"Ctrl+Shift+Alt+Down",
				"Ctrl+Shift+Alt+Left",
			},
			"a]b[\nc]d[",
		},
		{"a.md", "  |  note\nx|y", {"Ctrl+/"}, "  |  <!-- note\nx|y -->"},
	}
	run_command_cases(t, cases)

	// Enter at a line's start or inside its indentation moves the rest down
	enter_cases := [][2]string {
		{"|    foo", "\n|    foo"},
		{"  |  foo", "  \n  |  foo"},
		{"\t|\tfoo", "\t\n\t|\tfoo"},
	}
	for c in enter_cases {
		e := pair_editor("a.odin", c[0])
		defer destroy_text_editor(e)
		tv_key(e, sdl.K_RETURN)
		testing.expectf(t, tv_shown(e) == c[1], "%q: got %q", c[0], tv_shown(e))
	}
}


// Lines over MAX_LINE_SCAN are read whole: joining, sorting and trimming keep
// all of their text
@(test)
test_line_commands_on_long_lines :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	long := strings.repeat("x", textedit.MAX_LINE_SCAN + 100, context.temp_allocator)

	// Joined with the next line
	e := pair_editor("a.txt", strings.concatenate({"|", long, "\ny"}, context.temp_allocator))
	defer destroy_text_editor(e)
	editor_run_command(e, .Join_Lines)
	joined := strings.concatenate({long, " y"}, context.temp_allocator)
	testing.expect(t, buffer.text(e.buf) == joined)

	// Sorted after a shorter line
	e2 := pair_editor("a.txt", strings.concatenate({"|b", long, "\na"}, context.temp_allocator))
	defer destroy_text_editor(e2)
	editor_run_command(e2, .Sort_Lines)
	want := strings.concatenate({"a\nb", long}, context.temp_allocator)
	testing.expect(t, buffer.text(e2.buf) == want)

	// Its trailing spaces trimmed
	e3 := pair_editor("a.txt", strings.concatenate({"|", long, "  \ny"}, context.temp_allocator))
	defer destroy_text_editor(e3)
	editor_run_command(e3, .Trim_Trailing_Whitespace)
	trimmed := strings.concatenate({long, "\ny"}, context.temp_allocator)
	testing.expect(t, buffer.text(e3.buf) == trimmed)

	// The last line deleted after it: the long line stays whole
	e4 := pair_editor("a.txt", strings.concatenate({long, "\ny|"}, context.temp_allocator))
	defer destroy_text_editor(e4)
	editor_run_command(e4, .Delete_Line)
	testing.expect(t, buffer.text(e4.buf) == long, "the line before was cut")
}


// A closer typing put still types over after line commands move its line
// (through apply_edits, which moves closers with the text)
@(test)
test_closers_follow_line_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := pair_editor("a.odin", "|")
	defer destroy_text_editor(e)
	focus: Focus
	focus_editor(&focus, e)
	defer restore_focus(&focus)

	tv_type(e, "(")
	press(t, "Shift+Alt+Down")
	tv_type(e, ")")
	testing.expect_value(t, tv_shown(e), "()\n()|")
}


// Converting indentation goes by levels of the file's own width, and the
// indentation settings reach open editors whose files don't show their own
@(test)
test_indentation_by_levels_and_settings :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	// Two spaces a level become a tab each
	e := pair_editor("a.odin", "  a|\n    b\n     c")
	defer destroy_text_editor(e)
	e.indent = {spaces = 2}
	editor_run_command(e, .Indent_With_Tabs)
	testing.expect_value(t, tv_shown(e), "\ta|\n\t\tb\n\t\t c")

	// Tabs become the indentation size's spaces each
	e.indent = {}
	editor_run_command(e, .Indent_With_Spaces)
	testing.expect_value(t, buffer.text(e.buf), "    a\n        b\n         c")

	// A settings change reaches an open editor
	saved := g.settings.values
	defer g.settings.values = saved
	f := pair_editor("b.odin", "|x")
	defer destroy_text_editor(f)
	pane := new(Pane)
	defer free(pane)
	pane.content = f
	append(&g.panes.open, pane)
	defer {
		pop(&g.panes.open)
		if len(g.panes.open) == 0 {
			delete(g.panes.open)
			g.panes.open = {}
		}
	}

	g.settings.insert_spaces = true
	g.settings.indent_size = 2
	apply_editing_settings()
	testing.expect_value(t, f.indent, textedit.Indent{spaces = 2})
	g.settings.insert_spaces = false
	apply_editing_settings()
	testing.expect_value(t, f.indent, textedit.Indent{})
}


// Carets on a long line in test_many_carets_on_a_long_line, and the temp memory
// a key at them may use
@(private = "file")
LINE_CARETS :: 2000
@(private = "file")
KEY_TEMP_MAX :: 64 << 20


// A key pressed at many carets: a chord bound to a command, a key the editor
// takes, or text typed
@(private = "file")
Many_Carets_Key :: struct {
	chord: string,
	key:   sdl.Keycode,
	mod:   sdl.Keymod,
	typed: string,
}


// Keys at thousands of carets on one line of a megabyte, in a file the lexer
// highlights: each caret reads what is near it, not the line, which took
// gigabytes for one key
@(test)
test_many_carets_on_a_long_line :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ITEM :: `{"someKey": {1, "two words", (a + b)}}, `
	line := strings.repeat(ITEM, textedit.MAX_LINE_SCAN / len(ITEM), context.temp_allocator)
	line = strings.clone(line)
	defer delete(line)

	keys := []Many_Carets_Key {
		{key = sdl.K_LEFT, mod = sdl.KMOD_CTRL},
		{key = sdl.K_RIGHT, mod = sdl.KMOD_CTRL},
		{key = sdl.K_BACKSPACE, mod = sdl.KMOD_CTRL},
		{key = sdl.K_DELETE, mod = sdl.KMOD_CTRL},
		{key = sdl.K_RETURN},
		{key = sdl.K_TAB},
		{typed = "("},
		{chord = "Ctrl+Alt+Left"},
		{chord = "Ctrl+Alt+Right"},
		{chord = "Shift+Alt+Right"},
		{chord = "Ctrl+M"},
		{chord = "Shift+Alt+A"},
	}
	for k in keys {
		free_all(context.temp_allocator)
		e := pair_editor("a.js", line)
		defer destroy_text_editor(e)
		focus: Focus
		focus_editor(&focus, e)
		defer restore_focus(&focus)
		e.indent = {spaces = 4}

		// Inside an item's brackets, on a word
		clear(&e.sels)
		step := len(line) / len(ITEM) / LINE_CARETS * len(ITEM)
		for i in 0 ..< LINE_CARETS {
			at := i * step + len(`{"someKey": {1, "two wo`)
			append(&e.sels, textedit.Selection{at, at, -1})
		}

		before := runtime.global_default_temp_allocator_data.arena.total_used
		switch {
		case k.chord != "": press(t, k.chord)
		case k.typed != "": tv_type(e, k.typed)
		case:               tv_key(e, k.key, k.mod)
		}
		used := runtime.global_default_temp_allocator_data.arena.total_used - before
		testing.expectf(t, used < KEY_TEMP_MAX, "%v used %d MB", k, used >> 20)
		testing.expectf(t, len(e.sels) == LINE_CARETS, "%v left %d carets", k, len(e.sels))
	}
}


// The parts one after the other (temp)
@(private = "file")
join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}


// Enter and a block comment where the indentation, the blanks before the
// caret and those before a marker are longer than what is read at a time
@(test)
test_edits_past_a_piece :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	pad := strings.repeat(" ", 700, context.temp_allocator)
	text := strings.repeat("x", 700, context.temp_allocator)
	opened := join(pad, text, "{\n", pad, "\t|\n", pad, "}")
	returned := join(pad, "return ", text, pad, "\n", pad[1:], "|")

	cases := []Command_Case {
		{"a.odin", join(pad, text, "{", pad, "|", pad, "}"), {}, opened},
		{"a.odin", join(pad, "|"), {}, join(pad, "\n", pad, "|")},
		{"a.odin", join(pad, "|", text), {}, join(pad, "\n", pad, "|", text)},
		{"a.py", join(pad, "return ", text, pad, "|"), {}, returned},
		{"a.py", join(pad, "if ", text, ":|"), {}, join(pad, "if ", text, ":\n", pad, "\t|")},
	}
	for c in cases {
		e := pair_editor(c.path, c.before)
		defer destroy_text_editor(e)
		tv_key(e, sdl.K_RETURN)
		got := tv_shown(e)
		testing.expectf(t, got == c.after, "%s: got %q, want %q", c.path, got, c.after)
	}

	A :: "Shift+Alt+A"
	comments := []Command_Case {
		{"a.odin", join("/*", pad, "[b]", pad, "*/"), {A}, join(pad[1:], "[b]", pad[1:])},
		{"a.odin", join("/", pad, "[b]", pad, "*/"), {A}, join("/", pad, "/* [b] */", pad, "*/")},
	}
	run_command_cases(t, comments)
}


// A document's other view deletes the text a view's carets are in: they stay
// inside what is left, and typing, word moves and Enter there go on
@(test)
test_carets_past_another_views_edit :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := pair_editor("a.odin", "one two three|")
	defer destroy_text_editor(e)
	other := new(Editor)
	defer free(other)
	editor_attach(e)
	editor_attach(other)
	view_join(other, e.doc)
	defer delete(other.sels)
	defer textedit.col_table_destroy(&other.col_table)
	end := buffer.length(e.buf)
	append(&other.sels, textedit.Selection{4, 7, -1}, textedit.Selection{end, end, -1})

	textedit.set_single_selection(e, {3, end, -1})
	tv_key(e, sdl.K_DELETE)
	testing.expect_value(t, tv_shown(other), "one|")

	tv_key(other, sdl.K_LEFT, sdl.KMOD_CTRL)
	testing.expect_value(t, tv_shown(other), "|one")
	tv_key(other, sdl.K_RIGHT, sdl.KMOD_CTRL)
	tv_key(other, sdl.K_RETURN)
	tv_type(other, "x")
	testing.expect_value(t, tv_shown(other), "one\nx|")
	testing.expect_value(t, tv_shown(e), "one|\nx")
}
