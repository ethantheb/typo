package mdview

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import "../buffer"
import "../markdown"
import sdl "../../vendor/sdl3"
import "../textedit"

// Markdown commands in the rendered view. Texts mark the selections: "‸" a
// caret, "«" and "»" a selection's start and end. Each command is one undo
// step, leaves the parse as a full parse gives it, and works at every caret


// One command on a text, and the text it gives
@(private = "file")
Command_Case :: struct {
	cmd:         Command,
	before, want: string,
}


@(test)
test_md_command_spans :: proc(t: ^testing.T) {
	cases := [?]Command_Case {
		// The word at the caret, or the selection
		{.Bold, "a wo‸rd b", "a **wo‸rd** b"},
		{.Bold, "a **wo‸rd** b", "a wo‸rd b"},
		{.Bold, "a «word» b", "a **«word»** b"},
		{.Bold, "a «**word**» b", "a «word» b"},
		{.Bold, "a __wo‸rd__ b", "a wo‸rd b"},
		{.Bold, "«word »next", "**«word»** next"},

		// A caret outside a word gets a pair to type in, taken away again
		{.Bold, "a ‸ b", "a **‸** b"},
		{.Bold, "a **‸** b", "a ‸ b"},

		// Italic and bold together
		{.Italic, "**wo‸rd**", "***wo‸rd***"},
		{.Italic, "***wo‸rd***", "**wo‸rd**"},
		{.Bold, "***wo‸rd***", "*wo‸rd*"},
		{.Bold, "*wo‸rd*", "***wo‸rd***"},
		{.Italic, "_wo‸rd_", "wo‸rd"},
		{.Italic, "wo‸rd", "*wo‸rd*"},

		// Strikethrough and code
		{.Strikethrough, "«gone»", "~~«gone»~~"},
		{.Strikethrough, "~~go‸ne~~", "go‸ne"},
		{.Inline_Code, "x = ‸y", "x = `‸y`"},
		{.Inline_Code, "x = `‸y`", "x = ‸y"},

		// Every caret
		{.Bold, "‸one two‸", "**‸one** **two‸**"},
		{.Bold, "‸one\n- t‸wo\n> «three»", "**‸one**\n- **t‸wo**\n> **«three»**"},
		{.Bold, "**‸one** **two‸**", "‸one two‸"},

		// Two carets in one word make it bold once
		{.Bold, "o‸n‸e", "**o‸ne**"},

		// Links
		{.Link, "see th‸is", "see [this](‸)"},
		{.Link, "see «this text»", "see [this text](‸)"},
		{.Link, "«https://x.y»", "[‸](https://x.y)"},
		{.Link, "a ‸ b", "a [‸]() b"},
		{.Link, "‸one two‸", "[one](‸) [two](‸)"},
	}
	expect_commands(t, cases[:])
}


// A selection over a table's cells is styled or linked in each cell, never
// around a pipe; on a delimiter row, or where it has no text, nothing
@(test)
test_md_command_spans_in_cells :: proc(t: ^testing.T) {
	head :: "| a | b |\n|---|---|\n"
	cases := [?]Command_Case {
		{.Bold, head + "| «one | two» |", head + "| **«one»** | **«two»** |"},
		{.Bold, head + "| «**one** | **two**» |", head + "| «one» | «two» |"},
		{.Italic, head + "| «x | y» |", head + "| *«x»* | *«y»* |"},
		{.Strikethrough, head + "| o«ne | t»wo |", head + "| o~~«ne»~~ | ~~«t»~~wo |"},
		{.Inline_Code, head + "| «x | y» |", head + "| `«x»` | `«y»` |"},
		{.Link, head + "| «one | two» |", head + "| [one](‸) | [two](‸) |"},

		// Over the header, the delimiter row and a row; from a paragraph above
		{
			.Bold,
			"| «a | b |\n|---|---|\n| 1» | 2 |",
			"| **«a»** | **«b»** |\n|---|---|\n| **«1»** | 2 |",
		},
		{.Bold, "«text\n| a» | b |\n|---|---|", "**«text»**\n| **«a»** | b |\n|---|---|"},

		// Only spaces and pipes: the selection stays
		{.Bold, head + "| one« | »two |", head + "| one« | »two |"},
	}
	expect_commands(t, cases[:])

	// Cells dragged across, as the mouse selects them: one selection a row
	e := marked_view(head + "| 1 | 2 |")
	defer destroy_view(e)
	origin := Selection{2, 2, -1}
	textedit.set_single_selection(e, origin)
	testing.expect(t, cell_drag(e, origin, strings.index(md_text_of(e), "2 |") + 1))
	testing.expect_value(t, len(e.sels), 2)

	run_command(e, .Bold)
	testing.expect_value(t, md_text_of(e), "| **a** | **b** |\n|---|---|\n| **1** | **2** |")
}


@(test)
test_md_command_blocks :: proc(t: ^testing.T) {
	table := "|  |  |  |\n| --- | --- | --- |\n|  |  |  |"
	table_at := "| ‸ |  |  |\n| --- | --- | --- |\n|  |  |  |"

	cases := [?]Command_Case {
		// A table on a blank line, or after the block the caret is in, with
		// blank lines around it; the caret in its first header cell
		{.Table, "‸", table_at},
		{.Table, "text‸", fmt.tprintf("text\n\n%s", table_at)},
		{.Table, "one\nt‸wo\n\nnext", fmt.tprintf("one\ntwo\n\n%s\n\nnext", table_at)},
		{.Table, "one\n‸\ntwo", fmt.tprintf("one\n\n%s\n\ntwo", table_at)},
		{.Table, "# Ti‸tle\nnext", fmt.tprintf("# Title\n\n%s\n\nnext", table_at)},
		{.Table, "```\nco‸de\n```", fmt.tprintf("```\ncode\n```\n\n%s", table_at)},
		{.Table, "```\n‸\n```", fmt.tprintf("```\n\n```\n\n%s", table_at)},
		{.Table, "a‸\n\nb‸", fmt.tprintf("a\n\n%s\n\nb\n\n%s", table_at, table_at)},

		// Two carets in one paragraph put one table after it
		{.Table, "a‸ b‸", fmt.tprintf("a b\n\n%s", table_at)},

		// A table after a table
		{.Table, fmt.tprintf("%s‸", table), fmt.tprintf("%s\n\n%s", table, table_at)},

		// A code block, the caret where its language goes; over a selection,
		// around the lines selected
		{.Code_Block, "text‸", "text\n\n```‸\n\n```"},
		{.Code_Block, "‸", "```‸\n\n```"},
		{.Code_Block, "a\n«b\nc»\nd", "a\n\n```‸\nb\nc\n```\n\nd"},
		{.Code_Block, "«b\nc»\n", "```‸\nb\nc\n```\n"},

		// A rule, the caret on the line after it
		{.Rule, "text‸", "text\n\n---\n‸"},
		{.Rule, "text‸\n\nnext", "text\n\n---\n‸\nnext"},
		{.Rule, "a\n‸\nb", "a\n\n---\n‸\nb"},

		// In a quote or a list item, in it
		{.Table, "> quo‸te", "> quote\n>\n> | ‸ |  |  |\n> | --- | --- | --- |\n> |  |  |  |"},
		{
			.Table,
			"- it‸em\n- next",
			"- item\n\n  | ‸ |  |  |\n  | --- | --- | --- |\n  |  |  |  |\n\n- next",
		},
		{.Code_Block, "> te‸xt", "> text\n>\n> ```‸\n> \n> ```"},
		{.Code_Block, "> a\n> «b\n> c»\n> d", "> a\n>\n> ```‸\n> b\n> c\n> ```\n>\n> d"},
		{.Rule, "> te‸xt", "> text\n>\n> ---\n> ‸"},

		// Windows line endings
		{
			.Table,
			"text‸\r\n\r\nnext",
			"text\r\n\r\n| ‸ |  |  |\r\n| --- | --- | --- |\r\n|  |  |  |\r\n\r\nnext",
		},
		{.Rule, "text‸\r\n\r\nnext", "text\r\n\r\n---\r\n‸\r\nnext"},

		// After front matter, not in it
		{.Rule, "---\na: b\n---\n\nte‸xt", "---\na: b\n---\n\ntext\n\n---\n‸"},
	}
	expect_commands(t, cases[:])
}


@(test)
test_md_command_lines :: proc(t: ^testing.T) {
	cases := [?]Command_Case {
		// Tasks
		{.Task, "buy milk‸", "- [ ] buy milk‸"},
		{.Task, "‸buy", "- [ ] ‸buy"},
		{.Task, "- bu‸y", "- [ ] bu‸y"},
		{.Task, "1. bu‸y", "1. [ ] bu‸y"},
		{.Task, "- [ ] bu‸y", "- [x] bu‸y"},
		{.Task, "- [x] bu‸y", "- [ ] bu‸y"},
		{.Task, "«- [ ] a\n- [x] b»", "«- [x] a\n- [x] b»"},
		{.Task, "«- [x] a\n- [x] b»", "«- [ ] a\n- [ ] b»"},
		{.Task, "«a\n\nb»", "«- [ ] a\n\n- [ ] b»"},
		{.Task, "‸a\n‸b", "- [ ] ‸a\n- [ ] ‸b"},
		{.Task, "> qu‸ote", "> - [ ] qu‸ote"},
		{.Task, "‸", "- [ ] ‸"},

		// Bulleted lists
		{.Bullets, "«a\nb»", "«- a\n- b»"},
		{.Bullets, "«- a\n- b»", "«a\nb»"},
		{.Bullets, "«- a\nb»", "«- a\n- b»"},
		{.Bullets, "«1. a\n2. b»", "«- a\n- b»"},
		{.Bullets, "  - nes‸ted", "  nes‸ted"},
		{.Bullets, "- [ ] ta‸sk", "ta‸sk"},

		// Numbered lists, counting on from an item above
		{.Numbers, "«a\nb\nc»", "«1. a\n2. b\n3. c»"},
		{.Numbers, "«- a\n- b»", "«1. a\n2. b»"},
		{.Numbers, "«1. a\n2. b»", "«a\nb»"},
		{.Numbers, "«3. a\nb»", "«1. a\n2. b»"},
		{.Numbers, "1. x\n‸y", "1. x\n2. ‸y"},

		// Headings
		{.Heading_Up, "Tit‸le", "# Tit‸le"},
		{.Heading_Up, "# Tit‸le", "## Tit‸le"},
		{.Heading_Up, "###### Tit‸le", "###### Tit‸le"},
		{.Heading_Down, "## Tit‸le", "# Tit‸le"},
		{.Heading_Down, "# Tit‸le", "Tit‸le"},
		{.Heading_Down, "Tit‸le", "Tit‸le"},
		{.Heading_Up, "‸a\n‸## b", "# ‸a\n### ‸b"},

		// Setext headings are headings; written as ATX headings when changed
		{.Heading_Up, "Tit‸le\n===", "## Tit‸le"},
		{.Heading_Down, "Tit‸le\n---", "# Tit‸le"},
		{.Heading_Down, "Tit‸le\n===", "Tit‸le"},
		{.Heading_Up, "Title\n---‸", "### Title‸"},
		{.Bullets, "«Title\n---»", "«Title\n---»"},
		{.Heading_Up, "a\nb‸\n===", "a\nb‸\n==="},

		// Code, tables, rules, front matter and definitions keep their lines
		{.Bullets, "```\nco‸de\n```", "```\nco‸de\n```"},
		{.Heading_Up, "| a‸ |\n|---|\n| 1 |", "| a‸ |\n|---|\n| 1 |"},
		{.Heading_Up, "a\n\n---‸", "a\n\n---‸"},
		{.Bullets, "[x]: http://a.b‸", "[x]: http://a.b‸"},
		{.Task, "[^1]: no‸te", "[^1]: no‸te"},
		{.Bullets, "---\nti‸tle: x\n---\n\nbody", "---\nti‸tle: x\n---\n\nbody"},

		// Windows line endings
		{.Bullets, "«a\r\nb»", "«- a\r\n- b»"},
		{.Heading_Up, "Tit‸le\r\n===\r\nnext", "## Tit‸le\r\nnext"},
	}
	expect_commands(t, cases[:])
}


// On a line longer than textedit.MAX_LINE_SCAN, the word at a caret near its
// end is found in a window around the caret
@(test)
test_md_commands_long_line :: proc(t: ^testing.T) {
	long := strings.repeat("a ", textedit.MAX_LINE_SCAN, context.temp_allocator)
	text := strings.concatenate({long, "word"}, context.temp_allocator)
	e := make_view(text)
	defer destroy_view(e)
	at := len(text) - 2
	textedit.set_single_selection(e, {at, at, -1})

	run_command(e, .Bold)
	got := md_text_of(e)
	testing.expect(t, strings.has_suffix(got, "a **word**"), "the word wasn't bolded")
	testing.expect_value(t, len(got), len(text) + 4)

	run_command(e, .Link)
	testing.expect(t, strings.has_suffix(md_text_of(e), "a **[word]()**"), "no link")
}


// A new table is typed into with real keys: text, Tab to the next cell, Enter
// down to the body row
@(test)
test_md_insert_table_then_type :: proc(t: ^testing.T) {
	e := marked_view("Notes‸")
	defer destroy_view(e)

	run_command(e, .Table)
	keys(e, "Name")
	press_key(e, sdl.K_TAB)
	keys(e, "Value")
	press_key(e, sdl.K_RETURN)
	keys(e, "x")

	want := "Notes\n\n| Name | Value |  |\n| --- | --- | --- |\n|  | x‸ |  |"
	testing.expect_value(t, marked(e), want)
	testing.expect(t, markdown.is_table_header(e.md, 2), "the table isn't parsed as one")

	// Undo takes back the typing, then the table
	empty_table := "Notes\n\n|  |  |  |\n| --- | --- | --- |\n|  |  |  |"
	saw_table := false
	for _ in 0 ..< 20 {
		if md_text_of(e) == "Notes" do break
		textedit.undo(e)
		if md_text_of(e) == empty_table do saw_table = true
	}
	testing.expect(t, saw_table, "undo didn't come back to the empty table")
	testing.expect_value(t, md_text_of(e), "Notes")
}


// A closer typing put still types over after the line's markers change: the
// marker edits move closers with the text, as every edit of the editing core
@(test)
test_md_closer_follows_markers :: proc(t: ^testing.T) {
	e := marked_view("‸")
	defer destroy_view(e)

	keys(e, "(")
	run_command(e, .Task)
	keys(e, ")")
	testing.expect_value(t, marked(e), "- [ ] ()‸")

	// Undo takes back the marker, then the pair
	textedit.undo(e)
	testing.expect_value(t, md_text_of(e), "()")
	textedit.undo(e)
	testing.expect_value(t, md_text_of(e), "")
}


// Runs each case's command, checking the text, the selections, the parse and
// that undo puts the text back as it was
@(private = "file")
expect_commands :: proc(t: ^testing.T, cases: []Command_Case, loc := #caller_location) {
	for c in cases {
		e := marked_view(c.before)
		defer destroy_view(e)

		run_command(e, c.cmd)
		got := marked(e)
		testing.expectf(
			t,
			got == c.want,
			"%v on %q: got %q, want %q",
			c.cmd,
			c.before,
			got,
			c.want,
			loc = loc,
		)
		expect_parsed(t, e, c, loc)

		// One undo step back
		unmarked := md_text_of(e)
		textedit.undo(e)
		original := unmark(c.before)
		testing.expectf(
			t,
			md_text_of(e) == original,
			"%v on %q: undo gave %q",
			c.cmd,
			c.before,
			md_text_of(e),
			loc = loc,
		)
		textedit.redo(e)
		testing.expectf(
			t,
			md_text_of(e) == unmarked,
			"%v on %q: redo gave %q",
			c.cmd,
			c.before,
			md_text_of(e),
			loc = loc,
		)
	}
}


// The incremental parse after a command is a full parse's
@(private = "file")
expect_parsed :: proc(t: ^testing.T, e: ^View, c: Command_Case, loc: runtime.Source_Code_Location) {
	textedit.take_changes(e)
	markdown.doc_update(e.md, &e.buf, max(int), time.Hour)

	full: markdown.Doc
	defer markdown.doc_destroy(&full)
	markdown.doc_open(&full, &e.buf)
	markdown.doc_update(&full, &e.buf, max(int), time.Hour)

	testing.expectf(
		t,
		len(e.md.lines) == len(full.lines),
		"%v on %q: %d lines parsed, a full parse has %d",
		c.cmd,
		c.before,
		len(e.md.lines),
		len(full.lines),
		loc = loc,
	)
	for l, k in full.lines {
		if k >= len(e.md.lines) do break

		a := e.md.lines[k]
		same := a.kind == l.kind && a.flags == l.flags
		testing.expectf(
			t,
			same,
			"%v on %q: line %d parsed as %v, a full parse gives %v",
			c.cmd,
			c.before,
			k,
			a.kind,
			l.kind,
			loc = loc,
		)
	}
}


// A rendered view of `text`, its selections where the text marks them
@(private = "file")
marked_view :: proc(text: string) -> ^View {
	e := make_view(unmark(text))
	clear(&e.sels)

	at := 0
	anchor := -1
	for r in text {
		switch r {
		case '‸':
			append(&e.sels, Selection{at, at, -1})
		case '«':
			anchor = at
		case '»':
			append(&e.sels, Selection{anchor, at, -1})
		case:
			at += utf8.rune_size(r)
		}
	}
	if len(e.sels) == 0 do append(&e.sels, Selection{0, 0, -1})
	e.primary = 0
	textedit.normalize(e)
	return e
}


// The text without its selection marks
@(private = "file")
unmark :: proc(text: string) -> string {
	s, _ := strings.remove_all(text, "‸", context.temp_allocator)
	s, _ = strings.remove_all(s, "«", context.temp_allocator)
	s, _ = strings.remove_all(s, "»", context.temp_allocator)
	return s
}


// The view's text with its selections marked
@(private = "file")
marked :: proc(e: ^View) -> string {
	text := md_text_of(e)
	sb := strings.builder_make(context.temp_allocator)

	at := 0
	for s in e.sels {
		lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
		strings.write_string(&sb, text[at:lo])
		if lo == hi {
			strings.write_string(&sb, "‸")
		} else {
			strings.write_string(&sb, "«")
			strings.write_string(&sb, text[lo:hi])
			strings.write_string(&sb, "»")
		}
		at = hi
	}
	strings.write_string(&sb, text[at:])
	return strings.to_string(sb)
}


@(private = "file")
md_text_of :: proc(e: ^View) -> string {
	return string(buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf)))
}


// Typed text, as the app passes it to the view
@(private = "file")
keys :: proc(e: ^View, text: string) {
	e.kind.text_input(e, text)
	textedit.take_changes(e)
}


@(private = "file")
press_key :: proc(e: ^View, key: sdl.Keycode) {
	textedit.key(e, {key = key})
	textedit.take_changes(e)
}
