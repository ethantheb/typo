package toml

import "core:strings"
import "core:testing"


// A table goes to JSON with its keys sorted, and back to TOML as it was:
// strings escaped, numbers, booleans, lists and nested tables kept
@(test)
test_json_round_trip :: proc(t: ^testing.T) {
	src := `[x]
name = "a \"quoted\"\nline"
count = 3
ratio = 0.5
on = true
list = ["one", "two"]
nested = { "key with space" = 1, b = [] }
`
	doc, err := parse(src)
	defer destroy(doc)
	if !testing.expectf(t, err.line == 0, "line %d: %s", err.line, err.msg) do return

	text := to_json(doc.root["x"])
	defer delete(text)
	want := `{"count":3,"list":["one","two"],"name":"a \"quoted\"\nline",` +
		`"nested":{"b":[],"key with space":1},"on":true,"ratio":0.5}`
	testing.expect_value(t, text, want)

	// Back as an inline table, which parses to the same JSON
	inline := from_json(text)
	again, again_err := parse(concat_line("y = ", inline))
	defer destroy(again)
	testing.expectf(t, again_err.line == 0, "%s: %s", inline, again_err.msg)
	if again_err.line == 0 {
		round := to_json(again.root["y"], context.temp_allocator)
		testing.expect_value(t, round, want)
	}

	// Nulls are left out, and text that isn't JSON is an empty string
	testing.expect_value(t, from_json(`{"a":null,"b":1}`), `{ b = 1 }`)
	testing.expect_value(t, from_json(`not json`), `""`)
	testing.expect_value(t, key("plain_key-1"), "plain_key-1")
	testing.expect_value(t, key("has space"), `"has space"`)
}


// Floats stay floats both ways (1.0 isn't 1), inf and nan go as null (JSON
// has neither), and control characters are escaped in TOML strings
@(test)
test_json_floats_and_controls :: proc(t: ^testing.T) {
	src := "[x]\nwhole = 1.0\nbig = 1e20\nhuge = inf\nnone = nan\nneg = -2.0\n"
	doc, err := parse(src)
	defer destroy(doc)
	if !testing.expectf(t, err.line == 0, "line %d: %s", err.line, err.msg) do return

	text := to_json(doc.root["x"])
	defer delete(text)
	testing.expect_value(t, text, `{"big":1e+20,"huge":null,"neg":-2.0,"none":null,"whole":1.0}`)
	testing.expect_value(t, from_json(text), `{ big = 1e+20, neg = -2.0, whole = 1.0 }`)

	// In a list too: left out, not written as another value
	list, list_err := parse("[x]\nlimits = [1.0, inf, 2]\n")
	defer destroy(list)
	if list_err.line == 0 {
		list_json := to_json(list.root["x"])
		defer delete(list_json)
		testing.expect_value(t, list_json, `{"limits":[1.0,null,2]}`)
		testing.expect_value(t, from_json(list_json), `{ limits = [1.0, 2] }`)
	}
	testing.expect_value(t, from_json(`[null, 1, null]`), `[1]`)

	// A control character escaped (TOML forbids them raw), read back as itself
	original := "a\x01b\x7f"
	quoted := quote(original)
	testing.expectf(t, !strings.contains_any(quoted, "\x01\x7f"), "%q", quoted)
	again, again_err := parse(concat_line("k = ", quote(original)))
	defer destroy(again)
	testing.expectf(t, again_err.line == 0, "%s: %s", quote(original), again_err.msg)
	if again_err.line == 0 do testing.expect_value(t, again.root["k"].(string), original)
}


@(private = "file")
concat_line :: proc(a, b: string) -> string {
	out := make([]u8, len(a) + len(b) + 1, context.temp_allocator)
	copy(out, a)
	copy(out[len(a):], b)
	out[len(out) - 1] = '\n'
	return string(out)
}
