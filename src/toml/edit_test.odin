package toml

import "core:strings"
import "core:testing"

// Editing a TOML text in place: what an edit doesn't touch stays as written,
// comments and formatting included


// A key there gets its new value in place; the rest of the line, the other
// keys, the comments and keys typo doesn't know stay as they were
@(test)
test_edit_replaces_in_place :: proc(t: ^testing.T) {
	text := `# my settings
[appearance]
theme     = "one-dark" # the dark one
font_size = 15
future    = "a newer typo's"

[future_section]
x = 1
`
	want := `# my settings
[appearance]
theme     = "one-light" # the dark one
font_size = 15
future    = "a newer typo's"

[future_section]
x = 1
`
	expect_edit(t, text, {{path = {"appearance", "theme"}, value = `"one-light"`}}, want)

	// A value over several lines, all of it
	pins := "[project]\npinned = [\n\t\"a\",\n\t\"b\",\n] # kept\n"
	new_pins := "[\n\t\"c\",\n]"
	want_pins := "[project]\npinned = [\n\t\"c\",\n] # kept\n"
	expect_edit(t, pins, {{path = {"project", "pinned"}, value = new_pins}}, want_pins)
}


// A new key goes after the last key of its table, indented and lined up as
// that one is; a new table goes at the end after a blank line
@(test)
test_edit_inserts :: proc(t: ^testing.T) {
	text := `[appearance]
theme     = "one-dark"
font_size = 15
# a note at the end

[editing]
  tabs = true`
	edits := []Edit {
		{path = {"appearance", "ui_font"}, value = `"Inter"`},
		{path = {"editing", "rulers"}, value = `"80"`},
		{path = {"lsp", "ty", "enabled"}, value = "false"},
	}
	want := `[appearance]
theme     = "one-dark"
font_size = 15
ui_font   = "Inter"
# a note at the end

[editing]
  tabs = true
  rulers = "80"

[lsp.ty]
enabled = false
`
	expect_edit(t, text, edits, want)

	// Into an empty text, and a table with no keys
	expect_edit(t, "", {{path = {"general", "x"}, value = "1"}}, "[general]\nx = 1\n")
	expect_edit(t, "[a]\n[b]\n", {{path = {"a", "k"}, value = "2"}}, "[a]\nk = 2\n[b]\n")

	// Beside the dotted keys that make its table
	dotted_text := "[lsp]\nty.path = \"x\"\n"
	dotted_want := "[lsp]\nty.path = \"x\"\nty.enabled = false\n"
	expect_edit(t, dotted_text, {{path = {"lsp", "ty", "enabled"}, value = "false"}}, dotted_want)

	// A name that can't be bare is quoted
	quoted_want := "[plugins.\"my plugin\"]\nlevel = 2\n"
	expect_edit(t, "", {{path = {"plugins", "my plugin", "level"}, value = "2"}}, quoted_want)
}


// Removing takes the key's line, its comment with it; a table left empty goes,
// and so do the blank lines that would double
@(test)
test_edit_removes :: proc(t: ^testing.T) {
	text := `[general]
recent_files = 3

[appearance]
theme = "one-light" # mine

[editing]
tabs = true
`
	remove_theme := []Edit{{path = {"appearance", "theme"}}}
	expect_edit(t, text, remove_theme, "[general]\nrecent_files = 3\n\n[editing]\ntabs = true\n")

	// The first and the last tables
	remove_ends := []Edit{{path = {"general", "recent_files"}}, {path = {"editing", "tabs"}}}
	expect_edit(t, text, remove_ends, "[appearance]\ntheme = \"one-light\" # mine\n")

	// A table with a comment under it stays, and a key that isn't there is no edit
	commented := "[a]\n# why\nk = 1\n"
	expect_edit(t, commented, {{path = {"a", "k"}}}, "[a]\n# why\n")
	expect_edit(t, commented, {{path = {"a", "missing"}}}, commented)
	expect_edit(t, "a = 1\n", {{path = {"a", "b", "c"}}}, "a = 1\n")

	// Everything: nothing left
	expect_edit(t, "[a]\nk = 1\n", {{path = {"a", "k"}}}, "")
}


// Removing a table takes its section and the tables under it; the comment
// over the next table is that table's and stays
@(test)
test_edit_removes_tables :: proc(t: ^testing.T) {
	text := `[lsp.ty]
path = "C:/ty.exe"
colour = "unknown to typo"

[lsp.ty.settings]
a = 1

# Python
[lsp.pyright]
enabled = false
`
	want := `# Python
[lsp.pyright]
enabled = false
`
	expect_edit(t, text, {{path = {"lsp", "ty"}}}, want)

	// Set where a table is: the table goes, the key takes its place
	sub := "[lsp.p]\nx = 1\n\n[lsp.p.settings]\na = 1\n"
	sub_want := "[lsp.p]\nx = 1\nsettings = { b = 2 }\n"
	expect_edit(t, sub, {{path = {"lsp", "p", "settings"}, value = "{ b = 2 }"}}, sub_want)
}


// A key inside an inline table: that value is written again with the change
@(test)
test_edit_inline_tables :: proc(t: ^testing.T) {
	text := "[lsp]\nty = { path = \"x\", enabled = true } # mine\n"
	set := []Edit{{path = {"lsp", "ty", "enabled"}, value = "false"}}
	expect_edit(t, text, set, "[lsp]\nty = { enabled = false, path = \"x\" } # mine\n")

	add := []Edit{{path = {"lsp", "ty", "settings", "a"}, value = "1"}}
	add_want := "[lsp]\nty = { enabled = true, path = \"x\", settings = { a = 1 } } # mine\n"
	expect_edit(t, text, add, add_want)

	remove := []Edit{{path = {"lsp", "ty", "path"}}}
	expect_edit(t, text, remove, "[lsp]\nty = { enabled = true } # mine\n")
}


// A text that doesn't parse isn't edited
@(test)
test_edit_refuses_broken_text :: proc(t: ^testing.T) {
	out, failures, err := edit("[a]\nk = \n", {{path = {"a", "k"}, value = "1"}})
	defer delete(err.msg)
	defer delete(failures)
	testing.expect_value(t, out, "")
	testing.expect_value(t, err.line, 2)
	testing.expect_value(t, len(failures), 0)
}


// Nothing is edited in an array of tables or under a value that isn't a
// table: that edit is left out, named with its line, and the others are made
@(test)
test_edit_refuses_only_that_edit :: proc(t: ^testing.T) {
	cases := [?]struct {
		text: string,
		edit: Edit,
		line: int,
	} {
		{"[[x]]\nk = 1\n", {path = {"x", "k"}, value = "2"}, 1},
		{"a = 1\n", {path = {"a", "b"}, value = "2"}, 1},
		{"# mine\n\ngeneral = 5\n", {path = {"general", "recent_files"}, value = "9"}, 3},
	}
	for c in cases {
		others := []Edit{c.edit, {path = {"z"}, value = "1"}}
		out, failures, err := edit(c.text, others, context.temp_allocator)
		testing.expect_value(t, err.line, 0)
		testing.expect(t, strings.contains(out, "z = 1\n"))
		testing.expect(t, strings.contains(out, c.text))
		if !testing.expect_value(t, len(failures), 1) do continue

		testing.expect_value(t, failures[0].index, 0)
		testing.expect_value(t, failures[0].err.line, c.line)
	}

	// Lines are the text's as given, not as the edits before moved them
	text := "[b]\nk = 2\n"
	moved := []Edit {
		{path = {"new"}, value = "[\n1,\n2,\n]"},
		{path = {"b", "k", "x"}, value = "1"},
	}
	_, failures, _ := edit(text, moved, context.temp_allocator)
	if testing.expect_value(t, len(failures), 1) {
		testing.expect_value(t, failures[0].index, 1)
		testing.expect_value(t, failures[0].err.line, 2)
	}

	// One an edit before it made fail has no line in the text
	made := []Edit{{path = {"g"}, value = "5"}, {path = {"g", "k"}, value = "1"}}
	out, made_failures, _ := edit("x = 1\n", made, context.temp_allocator)
	testing.expect_value(t, out, "x = 1\ng = 5\n")
	if testing.expect_value(t, len(made_failures), 1) {
		testing.expect_value(t, made_failures[0].index, 1)
		testing.expect_value(t, made_failures[0].err.line, 0)
	}
}


// Line breaks stay the file's, and a byte-order mark stays first
@(test)
test_edit_keeps_line_breaks :: proc(t: ^testing.T) {
	crlf := "[a]\r\nk = 1\r\n"
	edits := []Edit {
		{path = {"a", "j"}, value = "[\n\t\"x\",\n]"},
		{path = {"b", "m"}, value = "2"},
	}
	want := "[a]\r\nk = 1\r\nj = [\r\n\t\"x\",\r\n]\r\n\r\n[b]\r\nm = 2\r\n"
	expect_edit(t, crlf, edits, want)

	// As the file was before the edits, even when they empty it first
	emptied := []Edit{{path = {"a"}}, {path = {"b", "m"}, value = "2"}}
	expect_edit(t, crlf, emptied, "[b]\r\nm = 2\r\n")

	bom := "\xEF\xBB\xBFk = 1\n[a]\nx = 1\n"
	expect_edit(t, bom, {{path = {"k"}}}, "\xEF\xBB\xBF[a]\nx = 1\n")
	expect_edit(t, bom, {{path = {"j"}, value = "2"}}, "\xEF\xBB\xBFk = 1\nj = 2\n[a]\nx = 1\n")
}


// The spans parse records: where each line's key, value and end are
@(test)
test_spans :: proc(t: ^testing.T) {
	text := "top = 1\n[lsp.ty] # c\n  path = \"x\" # c\n"
	doc, err := parse(text)
	defer destroy(doc)
	testing.expect_value(t, err.line, 0)
	if !testing.expect_value(t, len(doc.spans), 3) do return

	header := doc.spans[1]
	testing.expect_value(t, header.kind, Span_Kind.Table)
	testing.expect_value(t, strings.join(header.path, ".", context.temp_allocator), "lsp.ty")
	testing.expect_value(t, text[header.start:header.end], "[lsp.ty] # c\n")

	pair := doc.spans[2]
	testing.expect_value(t, strings.join(pair.path, ".", context.temp_allocator), "lsp.ty.path")
	testing.expect_value(t, pair.table_len, 2)
	testing.expect_value(t, text[pair.line_start:pair.start], "  ")
	testing.expect_value(t, text[pair.value[0]:pair.value[1]], `"x"`)
	testing.expect_value(t, text[pair.equals:pair.equals + 1], "=")
	testing.expect_value(t, pair.end, len(text))
}


// Checks that `edits` take `text` to `want`
@(private = "file")
expect_edit :: proc(
	t: ^testing.T,
	text: string,
	edits: []Edit,
	want: string,
	loc := #caller_location,
) {
	out, failures, err := edit(text, edits, context.temp_allocator)
	testing.expectf(t, err.line == 0, "line %d: %s", err.line, err.msg, loc = loc)
	testing.expect_value(t, len(failures), 0, loc = loc)
	testing.expect_value(t, out, want, loc = loc)
}
