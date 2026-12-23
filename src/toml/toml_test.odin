package toml

import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_settings_like :: proc(t: ^testing.T) {
	src := `# typo settings
title = "editor" # trailing comment

[appearance]
theme = 'dark'
font_size = 15
scale = 1.25
big = 1_000_000
hex = 0xFF
on = true

[keybindings]
find_file = "Ctrl+E"
redo = ["Ctrl+Y", "Ctrl+Shift+Z",]
quoted."with space" = "a\tb é"
nested = [[1, 2], [],
  [3]]
inline = { a = 1, b.c = "x" }
`
	doc, err := parse(src)
	defer destroy(doc)
	if !testing.expectf(t, err.line == 0, "parse error at line %d: %s", err.line, err.msg) {
		return
	}

	// Values
	v, ok := get(doc.root, "title")
	testing.expect_value(t, v.(string), "editor")
	v, ok = get(doc.root, "appearance.theme")
	testing.expect_value(t, v.(string), "dark")
	v, ok = get(doc.root, "appearance.font_size")
	testing.expect_value(t, v.(i64), 15)
	v, ok = get(doc.root, "appearance.scale")
	testing.expect_value(t, v.(f64), 1.25)
	v, ok = get(doc.root, "appearance.big")
	testing.expect_value(t, v.(i64), 1_000_000)
	v, ok = get(doc.root, "appearance.hex")
	testing.expect_value(t, v.(i64), 255)
	v, ok = get(doc.root, "appearance.on")
	testing.expect_value(t, v.(bool), true)
	v, ok = get(doc.root, "keybindings.find_file")
	testing.expect_value(t, v.(string), "Ctrl+E")

	// Arrays and tables
	v, ok = get(doc.root, "keybindings.redo")
	arr := v.([]Value)
	testing.expect_value(t, len(arr), 2)
	testing.expect_value(t, arr[1].(string), "Ctrl+Shift+Z")
	v, ok = get(doc.root, "keybindings.quoted")
	inner := v.(^Table)
	testing.expect_value(t, inner["with space"].(string), "a\tb é")
	v, ok = get(doc.root, "keybindings.nested")
	testing.expect_value(t, len(v.([]Value)), 3)
	v, ok = get(doc.root, "keybindings.inline.b.c")
	testing.expect_value(t, v.(string), "x")

	_, ok = get(doc.root, "appearance.missing")
	testing.expect(t, !ok)
}


@(test)
test_errors :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"a = ", "expected a value"},
		{"a = 1\na = 2", "duplicate key 'a'"},
		{"[x\n", "expected ']'"},
		{"s = \"open", "unterminated string"},
		{"a = 1 2", "expected end of line"},
		{"a = [1 2]", "expected ',' or ']' in array"},
		{"\n\nd = 1979-05-27", "typo can't read dates and times yet"},
		{"s = \"\"\"\nx\n\"\"\"", "typo can't read multi-line strings yet"},
		{"[[arr]\n", "expected ']]'"},
		{"arr = 1\n[[arr]]", "'arr' is not an array of tables"},
		{"arr = [{ a = 1 }]\n[[arr]]", "'arr' is not an array of tables"},
		{"arr = []\n[[arr]]", "'arr' is not an array of tables"},
		{"[[arr]]\n[arr]", "'arr' is an array, not a table"},
		{"arr = [{ a = 1 }]\n[arr.b]", "'arr' is not a table"},
	}
	for c in cases {
		doc, err := parse(c[0], context.temp_allocator)
		destroy(doc)
		testing.expectf(t, err.msg == c[1], "%q: got %q, want %q", c[0], err.msg, c[1])
	}

	_, err := parse("ok = 1\n\nbad = ", context.temp_allocator)
	testing.expect_value(t, err.line, 3)

	// A quoted string reads back as itself
	original := `a"b\c` + "\n"
	q := quote(original)
	doc, perr := parse(strings.concatenate({"k = ", q}, context.temp_allocator))
	defer destroy(doc)
	testing.expect_value(t, perr.line, 0)
	testing.expect_value(t, doc.root["k"].(string), original)
}


@(test)
test_bom :: proc(t: ^testing.T) {
	// UTF-8 byte-order mark (EF BB BF) followed by a key
	bom := [3]u8{0xEF, 0xBB, 0xBF}
	src := strings.concatenate({string(bom[:]), "a = 1"}, context.temp_allocator)

	doc, err := parse(src)
	defer destroy(doc)
	testing.expect_value(t, err.line, 0)
	if doc != nil do testing.expect_value(t, doc.root["a"].(i64), 1)
}


@(test)
test_arrays_of_tables :: proc(t: ^testing.T) {
	src := `name = "p"

[[commands]]
id = "open"

[[commands]]
id = "close"
key = "Ctrl+W"

[commands.when]
pane = "agent"
`
	doc, err := parse(src)
	defer destroy(doc)
	if !testing.expectf(t, err.line == 0, "line %d: %s", err.line, err.msg) do return

	list, is_list := doc.root["commands"].([]Value)
	if !testing.expect(t, is_list && len(list) == 2) do return

	first := list[0].(^Table)
	second := list[1].(^Table)
	testing.expect_value(t, first["id"].(string), "open")
	testing.expect_value(t, len(first), 1)
	testing.expect_value(t, second["key"].(string), "Ctrl+W")

	// A [table] after an array of tables goes in its last table
	pane, _ := get(second, "when.pane")
	testing.expect_value(t, pane.(string), "agent")
}


// Text to `levels` arrays or tables deep, the root the first, in each way a
// file nests them (temp)
@(private = "file")
nested :: proc(levels: int) -> [6]string {
	context.allocator = context.temp_allocator
	n := levels - 1
	arrays := strings.concatenate({"v = ", strings.repeat("[", n), strings.repeat("]", n)})
	tables := strings.concatenate({"v = ", strings.repeat("{a=", n), "1", strings.repeat("}", n)})
	dotted := strings.concatenate({strings.repeat("a.", n), "b = 1"})
	header := strings.concatenate({"[", strings.repeat("a.", n - 1), "b]"})
	array := strings.concatenate({"[[", strings.repeat("a.", n - 2), "b]]"})
	inner := strings.concatenate({strings.repeat("[", n - 4), "1", strings.repeat("]", n - 4)})
	mixed := strings.concatenate({"[[a]]\n[a.b]\nc.d = ", inner})
	return {arrays, tables, dotted, header, array, mixed}
}


// Reads each text at the depth limit, writes its values and edits it
@(private = "file")
read_at_limit :: proc(ok: ^bool) {
	ok^ = true
	for text in nested(MAX_DEPTH) {
		doc, err := parse(text, context.temp_allocator)
		if err.line != 0 {
			ok^ = false
			continue
		}

		inline := from_json(to_json(doc.root, context.temp_allocator))
		if inline == `""` do ok^ = false
		added := []Edit{{path = {"other"}, value = "[[1]]"}}
		_, failures, edit_err := edit(text, added, context.temp_allocator)
		if len(failures) > 0 || edit_err.line != 0 do ok^ = false
		destroy(doc, context.temp_allocator)
	}
	free_all(context.temp_allocator)
}


// Text at the depth limit is read, and its values written as JSON and back,
// on a thread with an ordinary stack; a level more is an error on its line,
// and so is text nested so deep that reading it would overflow the stack
@(test)
test_nesting_limit :: proc(t: ^testing.T) {
	ok: bool
	worker := thread.create_and_start_with_poly_data(&ok, read_at_limit)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, ok, "text at the limit wasn't read or written")

	for levels in ([]int{MAX_DEPTH + 1, 200_000}) {
		for text, i in nested(levels) {
			lines := strings.concatenate({"ok = 1\n\n", text, "\n"}, context.temp_allocator)
			doc, err := parse(lines, context.temp_allocator)
			testing.expect(t, doc == nil)
			testing.expect_value(t, err.line, i == 5 ? 5 : 3)
			testing.expectf(t, strings.contains(err.msg, "nested too deep"), "%d: %s", i, err.msg)
		}
	}
}


// An array of many tables takes room for them, not for a copy per table
@(test)
test_many_tables_in_an_array :: proc(t: ^testing.T) {
	COUNT :: 20_000
	doc, err := parse(strings.repeat("[[a]]\n", COUNT, context.temp_allocator))
	defer destroy(doc)
	if !testing.expect_value(t, err.line, 0) do return

	testing.expect_value(t, len(doc.root["a"].([]Value)), COUNT)
	testing.expect(t, doc.arena.total_used < 64 << 20, "the arena grew too large")
}
