package lsp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:math/rand"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import "../buffer"
import "../localpath"
import "../safejson"


// --- Framing -----------------------------------------------------------------------

@(test)
test_framing :: proc(t: ^testing.T) {
	f: Framer
	defer framer_destroy(&f)

	// Two messages in one read, the second split across reads
	stream := make([dynamic]u8, context.temp_allocator)
	frame_append(&stream, `{"a":1}`)
	append(&stream, "Content-Type: x\r\nContent-Length: 7\r\n\r\n{\"b\":2}")
	frame_append(&stream, `{"c":"é"}`)

	got := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(stream); i += 5 {
		framer_feed(&f, stream[i:min(i + 5, len(stream))])
		for body in framer_next(&f) {
			append(&got, strings.clone(string(body), context.temp_allocator))
		}
	}

	testing.expect_value(t, len(got), 3)
	if len(got) == 3 {
		testing.expect_value(t, got[0], `{"a":1}`)
		testing.expect_value(t, got[1], `{"b":2}`)
		testing.expect_value(t, got[2], `{"c":"é"}`)
	}
}


@(test)
test_framing_skips_header_without_length :: proc(t: ^testing.T) {
	f: Framer
	defer framer_destroy(&f)

	framer_feed(&f, transmute([]u8)string("X-Junk: 1\r\n\r\nContent-length: 2\r\n\r\n{}"))
	body, ok := framer_next(&f)
	testing.expect(t, ok)
	testing.expect_value(t, string(body), "{}")
}


// --- Positions and URIs ------------------------------------------------------------

@(test)
test_columns :: proc(t: ^testing.T) {
	text := "aé😀b" // 1, 2, 4 and 1 bytes; 1, 1, 2 and 1 UTF-16 units

	testing.expect_value(t, to_column(text, len(text), .UTF16), 5)
	testing.expect_value(t, to_column(text, 3, .UTF16), 2)
	testing.expect_value(t, to_column(text, 7, .UTF16), 4)
	testing.expect_value(t, to_column(text, 7, .UTF8), 7)

	// Valid UTF-8 reads the same either way
	for reading in Reading {
		testing.expect_value(t, from_column(text, 2, .UTF16, reading), 3)
		testing.expect_value(t, from_column(text, 4, .UTF16, reading), 7)
		// Inside the pair: after it
		testing.expect_value(t, from_column(text, 3, .UTF16, reading), 7)
		testing.expect_value(t, from_column(text, 99, .UTF16, reading), len(text))
		testing.expect_value(t, from_column(text, 2, .UTF8, reading), 3) // inside é: after it
		testing.expect_value(t, from_column(text, 99, .UTF8, reading), len(text))
		testing.expect_value(t, from_column(text, -1, .UTF8, reading), 0)
	}
}


// A byte that starts no character went to the server as U+FFFD: one UTF-16
// unit, three UTF-8 bytes
@(test)
test_columns_invalid_utf8 :: proc(t: ^testing.T) {
	// Latin-1 "é", "t", "€", a cut "€" (two bytes that start no character),
	// "x", an emoji
	text := "\xe9t\xe2\x82\xac\xe2\x82x\xf0\x9f\x98\x80"
	x := strings.index_byte(text, 'x')

	testing.expect_value(t, to_column(text, len(text), .UTF16), 8)
	testing.expect_value(t, to_column(text, len(text), .UTF8), 18)
	testing.expect_value(t, to_column(text, x, .UTF16), 5)
	testing.expect_value(t, to_column(text, x, .UTF8), 13)
	testing.expect_value(t, to_column(text, 3, .UTF8), 4) // inside "€": its start

	testing.expect_value(t, from_column(text, 5, .UTF16, .Decoded), x)
	testing.expect_value(t, from_column(text, 13, .UTF8, .Decoded), x)
	testing.expect_value(t, from_column(text, 2, .UTF8, .Decoded), 1) // inside a U+FFFD: after it
	testing.expect_value(t, from_column(text, 18, .UTF8, .Decoded), len(text))
}


// A file the server read itself counts its own way: its bytes in UTF-8, and in
// UTF-16 a character as long as its first byte says (clangd's count)
@(test)
test_columns_raw :: proc(t: ^testing.T) {
	// Latin-1 "é" (to clangd's UTF-16 count, a three-byte character taking
	// ` %` with it), then "count"; "€" and a lone continuation byte
	text :: "printf(\"Caf\xe9 %d\", count); \xe2\x82\xac\x80!"
	count := strings.index(text, "count")
	testing.expect_value(t, from_column(text, count, .UTF8, .Raw), count)
	testing.expect_value(t, from_column(text, count - 2, .UTF16, .Raw), count)

	// Read as typo sends it, the same columns are elsewhere
	testing.expect_value(t, from_column(text, count + 2, .UTF8, .Decoded), count)
	testing.expect_value(t, from_column(text, count, .UTF16, .Decoded), count)

	// Never inside a valid character; a lone continuation byte is one
	euro := strings.index(text, "\xe2")
	testing.expect_value(t, from_column(text, euro + 1, .UTF8, .Raw), euro + 3)
	testing.expect_value(t, from_column(text, euro + 3, .UTF8, .Raw), euro + 3)
	testing.expect_value(t, from_column(text, euro + 4, .UTF8, .Raw), euro + 4)

	// In a document: positions both ways
	b: buffer.Buffer
	buffer.buffer_init(&b, transmute([]u8)strings.clone("first\n" + text))
	defer buffer.buffer_destroy(&b)

	at := len("first\n") + count
	testing.expect_value(t, position_at(&b, at, .UTF8, .Raw), Position{1, count})
	testing.expect_value(t, position_at(&b, at, .UTF16, .Raw), Position{1, count - 2})
	testing.expect_value(t, position_at(&b, at, .UTF8, .Decoded), Position{1, count + 2})
	testing.expect_value(t, offset_at(&b, {1, count}, .UTF8, .Raw), at)
	testing.expect_value(t, offset_at(&b, {1, count - 2}, .UTF16, .Raw), at)

	// An offset inside "€" is its start
	inside := len("first\n") + euro + 1
	testing.expect_value(t, position_at(&b, inside, .UTF8, .Raw), Position{1, euro})
}


// Edits beside bytes that start no character are widened over the bytes they
// join into a character or split out of one; others go as they are
@(test)
test_server_edits :: proc(t: ^testing.T) {
	Case :: struct {
		text:     string,
		lo, hi:   int,
		insert:   string,
		from, to: int,
		with:     string,
	}
	cases := []Case {
		{"aé b", 3, 4, "x", 3, 4, "x"},
		{"caf\xe9 = 1", 4, 4, "x", 4, 4, "x"},             // beside Latin-1 "é"
		{"caf\xe9", 3, 3, "é", 3, 3, "é"},
		{"\xe2A\x82\xac", 1, 2, "", 0, 4, "\xe2\x82\xac"}, // "A" deleted: "€"
		{"\xe2\x82\xac", 1, 1, "A", 0, 3, "\xe2A\x82\xac"}, // "€" split
		{"x\xc3", 2, 2, "\xa9", 1, 2, "\xc3\xa9"},          // "é" completed
		{"\xc3\xa9!", 1, 3, "", 0, 3, "\xc3"},              // "é" cut
	}
	for c in cases {
		b: buffer.Buffer
		buffer.buffer_init(&b, transmute([]u8)strings.clone(c.text))
		defer buffer.buffer_destroy(&b)

		from, to, with := server_edit(&b, c.lo, c.hi, c.insert)
		got := [2]int{from, to}
		want := [2]int{c.from, c.to}
		testing.expectf(t, got == want && with == c.with, "%q: got %v %q", c.text, got, with)
	}
}


// A server's edit over bytes that start no character changes only what it
// changes, keeping those bytes where it keeps their U+FFFD; over valid text it
// is as it came
@(test)
test_kept_edits :: proc(t: ^testing.T) {
	Case :: struct {
		text:     string,
		lo, hi:   int,
		insert:   string,
		from, to: int,
		with:     string,
	}
	cases := []Case {
		// A formatter's line: only "1" changes
		{"caf\xe9 = 1;", 0, 9, "caf\uFFFD = 2;", 7, 8, "2"},
		{"x\xe9  =  1", 0, 8, "x\uFFFD = 1", 3, 6, "="},
		// Changed around one kept, at either end
		{"\xe9a\xe9", 0, 3, "\uFFFDb\uFFFD", 1, 2, "b"},
		{"a\xe9", 0, 2, "b\uFFFD", 0, 1, "b"},
		// Each U+FFFD in the changed part the next such byte, if as many
		{"a\xe9b\xff", 0, 4, "x\uFFFDy\uFFFDz", 0, 4, "x\xe9y\xffz"},
		{"a\xe9b", 0, 3, "x\uFFFD\uFFFDy", 0, 3, "x\uFFFD\uFFFDy"},
		// The byte itself replaced or deleted
		{"a\xe9b", 0, 3, "aéb", 1, 2, "é"},
		{"a\xe9b", 0, 3, "ab", 1, 2, ""},
		// Valid text as it came, even where it starts or ends the same
		{"abc", 0, 3, "abd", 0, 3, "abd"},
		{"\xe9 abc", 2, 5, "abd", 2, 5, "abd"},
	}
	for c in cases {
		b: buffer.Buffer
		buffer.buffer_init(&b, transmute([]u8)strings.clone(c.text))
		defer buffer.buffer_destroy(&b)

		from, to, with := kept_edit(&b, c.lo, c.hi, c.insert)
		got := [2]int{from, to}
		want := [2]int{c.from, c.to}
		testing.expectf(t, got == want && with == c.with, "%q: got %v %q", c.text, got, with)

		// What the server holds either way
		after := applied(c.text, {from, to - from, with})
		server := decoded_text(applied(c.text, {c.lo, c.hi - c.lo, c.insert}))
		testing.expectf(t, decoded_text(after) == server, "%q: %q", c.text, after)
	}

	// Random ones: a piece of the server's copy changed, the edit sent over more
	// of it (as a formatter's line)
	pieces := []string{"", "x", "\uFFFD", "é", "\uFFFDx", "\uFFFD\uFFFD"}
	for _ in 0 ..< RANDOM_ROUNDS / 2 {
		text := random_bytes(rand.int_max(14))
		b: buffer.Buffer
		buffer.buffer_init(&b, transmute([]u8)strings.clone(text))
		defer buffer.buffer_destroy(&b)

		// The edit's range [a, d), and the change [x, y) in it
		server := decoded_text(text)
		a := char_start(server, rand.int_max(len(server) + 1))
		d := char_start(server, a + rand.int_max(len(server) - a + 1))
		x := char_start(server, a + rand.int_max(d - a + 1))
		y := char_start(server, x + rand.int_max(d - x + 1))
		changed := []string{server[a:x], rand.choice(pieces), server[y:d]}
		insert := strings.concatenate(changed, context.temp_allocator)

		// What the server has; or, where the bytes beside the edit make a
		// character whatever it keeps, the edit as it came
		lo := doc_offset(text, a)
		hi := doc_offset(text, d)
		from, to, with := kept_edit(&b, lo, hi, insert)
		after := applied(text, {from, to - from, with})
		want := strings.concatenate({server[:a], insert, server[d:]}, context.temp_allocator)
		as_it_came := from == lo && to == hi && with == insert
		if decoded_text(after) != want && !as_it_came {
			testing.expectf(t, false, "%q [%d, %d) to %q: %q", text, lo, hi, insert, after)
			break
		}
		free_all(context.temp_allocator)
	}
}


// The start of the character of valid UTF-8 `text` that `at` is in
@(private = "file")
char_start :: proc(text: string, at: int) -> int {
	at := at
	for at > 0 && at < len(text) && text[at] & 0xC0 == 0x80 {
		at -= 1
	}
	return at
}


// The offset in `text` of offset `at` of it decoded
@(private = "file")
doc_offset :: proc(text: string, at: int) -> int {
	n := 0
	for r, i in text {
		if n >= at do return i
		n += utf8.rune_size(r)
	}
	return len(text)
}


@(test)
test_uris :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		uri := uri_from_path(`C:\src\a b\x#.odin`, context.temp_allocator)
		testing.expect_value(t, uri, "file:///C:/src/a%20b/x%23.odin")

		path, ok := path_from_uri("file:///c%3A/src/a%20b/x%23.odin", context.temp_allocator)
		testing.expect(t, ok)
		testing.expect_value(t, path, `C:\src\a b\x#.odin`)

		unc := uri_from_path(`\\server\share\f.py`, context.temp_allocator)
		testing.expect_value(t, unc, "file://server/share/f.py")
		back, _ := path_from_uri(unc, context.temp_allocator)
		testing.expect_value(t, back, `\\server\share\f.py`)
	} else {
		uri := uri_from_path("/src/a b/x.odin", context.temp_allocator)
		testing.expect_value(t, uri, "file:///src/a%20b/x.odin")

		path, ok := path_from_uri(uri, context.temp_allocator)
		testing.expect(t, ok)
		testing.expect_value(t, path, "/src/a b/x.odin")
	}

	_, is_file := path_from_uri("untitled:1", context.temp_allocator)
	testing.expect(t, !is_file)
}


// --- Registry ----------------------------------------------------------------------

@(test)
test_languages :: proc(t: ^testing.T) {
	testing.expect_value(t, language_for_path("src/main.odin"), "odin")
	testing.expect_value(t, language_for_path("a/B.PY"), "python")
	testing.expect_value(t, language_for_path("x/CMakeLists.txt"), "cmake")
	testing.expect_value(t, language_for_path("notes.txt"), "")
	testing.expect_value(t, language_for_path("Makefile"), "")

	extra := []Language{{id = "fortran", extensions = {"f90"}}}
	testing.expect_value(t, language_for_path("x.f90", extra), "fortran")
	testing.expect_value(t, language_name("fortran", extra), "fortran")
	testing.expect_value(t, language_name("cpp"), "C++")

	testing.expect(t, serves(SERVERS[0], "odin"))
	testing.expect(t, !serves(SERVERS[0], "python"))
}


@(test)
test_find_root :: proc(t: ^testing.T) {
	sep := os.Path_Separator_String
	temp := os.get_env("TEMP", context.temp_allocator)
	if temp == "" do temp = "/tmp"
	base := fmt.tprintf("%s%stypo-lsp-root-%d", temp, sep, os.get_pid())
	defer os.remove_all(base)

	project := fmt.tprintf("%s%sproject", base, sep)
	src := fmt.tprintf("%s%ssrc", project, sep)
	_ = os.make_directory_all(src)
	_ = os.write_entire_file(fmt.tprintf("%s%sCargo.toml", project, sep), "")
	file := fmt.tprintf("%s%smain.rs", src, sep)

	root := find_root(file, base, {"Cargo.toml"}, context.temp_allocator)
	testing.expect_value(t, root, project)

	root = find_root(file, base, {"nothing"}, context.temp_allocator)
	testing.expect_value(t, root, base)

	// Outside the workspace: the file's own folder
	elsewhere := fmt.tprintf("%s%selsewhere", src, sep)
	root = find_root(file, elsewhere, {"Cargo.toml"}, context.temp_allocator)
	testing.expect_value(t, root, src)
}


// --- Protocol ----------------------------------------------------------------------

@(test)
test_capabilities :: proc(t: ^testing.T) {
	v := parse_json(
		`{"textDocumentSync": {"openClose": true, "change": 2, "save": {"includeText": true}},` +
		`"hoverProvider": {}, "definitionProvider": false, "renameProvider": ` +
		`{"prepareProvider": true}, "completionProvider": {"triggerCharacters": [".", ":"]}}`,
	)
	caps := parse_capabilities(v)
	defer capabilities_destroy(&caps)

	testing.expect_value(t, caps.sync, Sync_Kind.Incremental)
	testing.expect(t, caps.open_close)
	testing.expect(t, caps.save_text)
	features := bit_set[Feature]{.Hover, .Rename, .Prepare_Rename, .Completion}
	testing.expect_value(t, caps.features, features)
	testing.expect_value(t, len(caps.completion_triggers), 2)

	// A bare sync kind
	full := parse_capabilities(parse_json(`{"textDocumentSync": 1}`))
	defer capabilities_destroy(&full)
	testing.expect_value(t, full.sync, Sync_Kind.Full)
	testing.expect(t, full.open_close)
}


// Hover contents in each shape servers send
@(test)
test_hover_markdown :: proc(t: ^testing.T) {
	markup := parse_json(`{"contents": {"kind": "markdown", "value": "**x**"}}`)
	testing.expect_value(t, hover_markdown(markup), "**x**")

	plain := parse_json(`{"contents": "just text"}`)
	testing.expect_value(t, hover_markdown(plain), "just text")

	code := parse_json(`{"contents": {"language": "odin", "value": "x :: 1"}}`)
	testing.expect_value(t, hover_markdown(code), "```odin\nx :: 1\n```")

	list := parse_json(`{"contents": [{"language": "c", "value": "int x"}, "doc"], ` +
		`"range": {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 3}}}`)
	testing.expect_value(t, hover_markdown(list), "```c\nint x\n```\n\ndoc")
	r, has_range := hover_range(list)
	testing.expect(t, has_range)
	testing.expect_value(t, r, Range{{1, 2}, {1, 3}})

	testing.expect_value(t, hover_markdown(nil), "")
}


// Definition results: one location, a list, or links (their selection range)
@(test)
test_locations :: proc(t: ^testing.T) {
	RANGE :: `{"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 9}}`

	one := parse_locations(parse_json(`{"uri": "file:///a", "range": ` + RANGE + `}`))
	testing.expect_value(t, len(one), 1)
	if len(one) == 1 {
		testing.expect_value(t, one[0].uri, "file:///a")
		testing.expect_value(t, one[0].range.start, Position{3, 4})
	}

	many := parse_locations(parse_json(`[{"uri": "file:///a", "range": ` + RANGE + `}, ` +
		`{"uri": "file:///b", "range": ` + RANGE + `}]`))
	testing.expect_value(t, len(many), 2)

	links := parse_locations(parse_json(`[{"targetUri": "file:///c", "targetRange": ` + RANGE +
		`, "targetSelectionRange": {"start": {"line": 3, "character": 6}, ` +
		`"end": {"line": 3, "character": 7}}}]`))
	testing.expect_value(t, len(links), 1)
	if len(links) == 1 {
		testing.expect_value(t, links[0].uri, "file:///c")
		testing.expect_value(t, links[0].range.start, Position{3, 6})
	}

	testing.expect_value(t, len(parse_locations(nil)), 0)
}


// Symbol results: a tree of DocumentSymbols (flattened, parents first) or a
// list of SymbolInformation
@(test)
test_symbols :: proc(t: ^testing.T) {
	RANGE :: `{"start": {"line": 1, "character": 0}, "end": {"line": 9, "character": 1}}`
	NAME :: `{"start": {"line": 1, "character": 4}, "end": {"line": 1, "character": 7}}`

	tree := parse_symbols(parse_json(`[{"name": "Foo", "detail": "struct", "kind": 23, ` +
		`"range": ` + RANGE + `, "selectionRange": ` + NAME + `, "children": [` +
		`{"name": "bar", "kind": 8, "range": ` + RANGE + `, "selectionRange": ` + NAME +
		`}]}, {"name": "baz", "kind": 12, "range": ` + RANGE + `, "selectionRange": ` + NAME +
		`}]`), "file:///a")
	testing.expect_value(t, len(tree), 3)
	if len(tree) == 3 {
		testing.expect_value(t, tree[0].name, "Foo")
		testing.expect_value(t, tree[0].detail, "struct")
		testing.expect_value(t, tree[0].start, Position{1, 4})
		testing.expect_value(t, tree[0].uri, "file:///a")
		testing.expect_value(t, tree[1].name, "bar")
		testing.expect_value(t, tree[1].depth, 1)
		testing.expect_value(t, tree[1].container, "Foo")
		testing.expect_value(t, tree[2].depth, 0)
	}

	flat := parse_symbols(parse_json(`[{"name": "qux", "kind": 12, "containerName": "M", ` +
		`"location": {"uri": "file:///b", "range": ` + NAME + `}}, ` +
		`{"name": "noRange", "kind": 13, "location": {"uri": "file:///c"}}]`))
	testing.expect_value(t, len(flat), 2)
	if len(flat) == 2 {
		testing.expect_value(t, flat[0].uri, "file:///b")
		testing.expect_value(t, flat[0].container, "M")
		testing.expect_value(t, flat[0].start, Position{1, 4})
		testing.expect_value(t, flat[1].start, Position{0, 0})
	}

	testing.expect_value(t, len(parse_symbols(nil)), 0)
}


// Snippets become plain text, selecting the first tabstop's placeholder
@(test)
test_snippets :: proc(t: ^testing.T) {
	Case :: struct {
		snippet, text: string,
		sel:           [2]int,
	}
	cases := []Case {
		{"call(${1:arg}, $2)$0", "call(arg, )", {5, 8}},
		{"for ${2:i} in ${1:list} {\n\t$0\n}", "for i in list {\n\t\n}", {9, 13}},
		{"x$0y", "xy", {1, 1}},
		{"plain", "plain", {5, 5}},
		{"${1|one,two|} \\$5 ${TM_FILENAME:file} $NAME", "one $5 file ", {0, 3}},
		{"${1:outer ${2:inner}}", "outer inner", {0, 11}},
	}
	for c in cases {
		text, sel := snippet_text(c.snippet)
		testing.expectf(t, text == c.text, "%q: got %q", c.snippet, text)
		testing.expectf(t, sel == c.sel, "%q: got %v", c.snippet, sel)
	}
}


// Completion results: a list or a CompletionList (with item defaults); edits
// of both shapes
@(test)
test_completions :: proc(t: ^testing.T) {
	RANGE :: `{"start": {"line": 2, "character": 1}, "end": {"line": 2, "character": 4}}`
	OTHER :: `{"start": {"line": 2, "character": 1}, "end": {"line": 2, "character": 9}}`

	items, incomplete := parse_completions(parse_json(`[` +
		`{"label": "a", "kind": 3, "detail": "fn()", "documentation": {"kind": "markdown", ` +
		`"value": "**a**"}, "textEdit": {"range": ` + RANGE + `, "newText": "aaa"}}, ` +
		`{"label": "b", "insertText": "b($1)", "insertTextFormat": 2, ` +
		`"labelDetails": {"detail": "(x)", "description": "mod"}, ` +
		`"textEdit": {"newText": "b", "insert": ` + RANGE + `, "replace": ` + OTHER + `}}, ` +
		`{"label": "c", "additionalTextEdits": [{"range": ` + RANGE + `, "newText": "i"}]}]`))
	testing.expect(t, !incomplete)
	testing.expect_value(t, len(items), 3)
	if len(items) == 3 {
		testing.expect_value(t, items[0].text, "aaa")
		testing.expect_value(t, items[0].range.?, Range{{2, 1}, {2, 4}})
		testing.expect_value(t, items[0].detail, "fn()")
		testing.expect_value(t, items[0].documentation, "**a**")
		testing.expect_value(t, items[1].signature, "(x)")
		testing.expect_value(t, items[1].detail, "mod")
		testing.expect_value(t, items[1].range.?, Range{{2, 1}, {2, 4}}) // the insert range
		testing.expect_value(t, items[2].text, "c")
		testing.expect(t, items[2].range == nil)
		testing.expect_value(t, len(items[2].more), 1)
	}

	// A list with defaults
	items, incomplete = parse_completions(parse_json(`{"isIncomplete": true, ` +
		`"itemDefaults": {"editRange": ` + RANGE + `, "insertTextFormat": 2}, ` +
		`"items": [{"label": "d", "textEditText": "d($0)"}]}`))
	testing.expect(t, incomplete)
	testing.expect_value(t, len(items), 1)
	if len(items) == 1 {
		testing.expect_value(t, items[0].text, "d($0)")
		testing.expect(t, items[0].snippet)
		testing.expect_value(t, items[0].range.?, Range{{2, 1}, {2, 4}})
	}

	// A label lined up with blanks (clangd's) is shown and inserted without them
	items, _ = parse_completions(parse_json(`[{"label": " Point", "kind": 22}]`))
	testing.expect_value(t, len(items), 1)
	if len(items) == 1 {
		testing.expect_value(t, items[0].label, "Point")
		testing.expect_value(t, items[0].text, "Point")
	}
}


// The active signature and parameter, given as text or as columns
@(test)
test_signature_help :: proc(t: ^testing.T) {
	help := parse_signature_help(parse_json(`{"activeSignature": 1, "activeParameter": 1, ` +
		`"signatures": [{"label": "f()"}, {"label": "f(a, b)", "documentation": "F.", ` +
		`"parameters": [{"label": "a"}, {"label": [5, 6], "documentation": "B."}]}]}`))
	testing.expect_value(t, help.label, "f(a, b)")
	testing.expect_value(t, help.index, 1)
	testing.expect_value(t, help.count, 2)
	testing.expect_value(t, help.param.?, [2]int{5, 6})
	testing.expect_value(t, help.documentation, "B.\n\nF.")

	testing.expect_value(t, parse_signature_help(nil).count, 0)
}


@(test)
test_rename_results :: proc(t: ^testing.T) {
	RANGE :: `{"start": {"line": 0, "character": 1}, "end": {"line": 0, "character": 3}}`

	// prepareRename: a range, a range and a name, the default, or nothing
	prep, ok := parse_prepare_rename(parse_json(RANGE))
	testing.expect(t, ok)
	testing.expect_value(t, prep.range.?, Range{{0, 1}, {0, 3}})
	prep, ok = parse_prepare_rename(parse_json(`{"range": ` + RANGE + `, "placeholder": "ab"}`))
	testing.expect(t, ok)
	testing.expect_value(t, prep.placeholder, "ab")
	prep, ok = parse_prepare_rename(parse_json(`{"defaultBehavior": true}`))
	testing.expect(t, ok)
	testing.expect(t, prep.range == nil)
	_, ok = parse_prepare_rename(nil)
	testing.expect(t, !ok)

	// A WorkspaceEdit's documentChanges, with versions
	docs: []Document_Edit_Info
	docs, ok = parse_workspace_edit(parse_json(`{"documentChanges": [` +
		`{"textDocument": {"uri": "file:///a", "version": 4}, ` +
		`"edits": [{"range": ` + RANGE + `, "newText": "y"}]}, ` +
		`{"textDocument": {"uri": "file:///b", "version": null}, "edits": []}]}`))
	testing.expect(t, ok)
	testing.expect_value(t, len(docs), 2)
	if len(docs) == 2 {
		testing.expect_value(t, docs[0].version.?, 4)
		testing.expect_value(t, docs[0].edits[0].text, "y")
		testing.expect(t, docs[1].version == nil)
	}

	// Or its changes by URI; file operations aren't taken
	docs, ok = parse_workspace_edit(parse_json(`{"changes": {"file:///c": ` +
		`[{"range": ` + RANGE + `, "newText": "z"}]}}`))
	testing.expect(t, ok)
	testing.expect_value(t, len(docs), 1)
	_, ok = parse_workspace_edit(parse_json(`{"documentChanges": [` +
		`{"kind": "create", "uri": "file:///d"}]}`))
	testing.expect(t, !ok)
}


@(test)
test_diagnostics :: proc(t: ^testing.T) {
	params := parse_json(`{"uri": "file:///a", "diagnostics": [` +
		`{"range": {"start": {"line": 0, "character": 1}, "end": {"line": 0, "character": 2}}, ` +
		`"severity": 2, "message": "careful", "source": "lint"}, ` +
		`{"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 0}}, ` +
		`"message": "no severity"}]}`)
	diags := parse_diagnostics(params)

	testing.expect_value(t, len(diags), 2)
	if len(diags) == 2 {
		testing.expect_value(t, diags[0].severity, 2)
		testing.expect_value(t, diags[0].message, "careful")
		testing.expect_value(t, diags[0].source, "lint")
		testing.expect_value(t, diags[1].severity, 1) // an error when unsaid
	}
}


@(test)
test_json_params :: proc(t: ^testing.T) {
	change := Did_Change_Params {
		document = {"file:///a", 3},
		changes  = {{range = Range{{0, 1}, {0, 2}}, text = "x"}, {text = "all"}},
	}
	testing.expect_value(
		t,
		to_json(change),
		`{"textDocument":{"uri":"file:///a","version":3},"contentChanges":[` +
		`{"range":{"start":{"line":0,"character":1},"end":{"line":0,"character":2}},` +
		`"text":"x"},{"text":"all"}]}`,
	)
}


// Strings go as the UTF-8 they are, escaping only what JSON must; a byte that
// starts no character goes as U+FFFD, so the JSON is valid whatever the text
@(test)
test_json_strings :: proc(t: ^testing.T) {
	Case :: struct {
		text, json, read: string, // written, as JSON, and as a server reads it
	}
	cases := []Case {
		{"plain", `"plain"`, "plain"},
		{"q\"b\\s/\n\r\t\b\f\x01\x1f\x7f", `"q\"b\\s/\n\r\t\b\f\u0001\u001f` + "\x7f\"", ""},
		{"é€😀中文\u00ad\u2028", "\"é€😀中文\u00ad\u2028\"", ""},
		{"caf\xe9!", "\"caf\uFFFD!\"", "caf\uFFFD!"},                 // Latin-1
		{"\xe2\x82 \xe2\x82\xac", "\"\uFFFD\uFFFD €\"", "\uFFFD\uFFFD €"}, // a cut "€"
		{"\xed\xa0\x80", "\"\uFFFD\uFFFD\uFFFD\"", "\uFFFD\uFFFD\uFFFD"}, // a surrogate
		{"\xc0\xaf\xff", "\"\uFFFD\uFFFD\uFFFD\"", "\uFFFD\uFFFD\uFFFD"}, // overlong, never
		{"\uFFFD", "\"\uFFFD\"", ""},
	}
	for c in cases {
		got := to_json(c.text)
		testing.expectf(t, got == c.json, "%q: got %q", c.text, got)

		// Strict JSON (not JSON5, which has "\x" escapes) in UTF-8
		v, err := json.parse_string(got, .JSON, allocator = context.temp_allocator)
		testing.expectf(t, err == nil && utf8.valid_string(got), "%q: %v", got, err)
		read := c.read != "" ? c.read : c.text
		testing.expect_value(t, v.(json.String) or_else "", read)
	}

	// Map keys too
	keys := make(json.Object, context.temp_allocator)
	keys["k\xe9"] = json.Integer(1)
	testing.expect_value(t, to_json(keys), "{\"k\uFFFD\":1}")
}


// Everything but strings is written as core:encoding/json writes it
@(test)
test_json_values :: proc(t: ^testing.T) {
	Inner :: struct {
		n:     int `json:"n,omitempty"`, // numbers are written even when 0
		s:     string `json:"s,omitempty"`,
		m:     Maybe(Range) `json:"m,omitempty"`,
		list:  []int `json:"list,omitempty"`,
		skip:  int `json:"-"`,
		plain: f64,
	}
	Outer :: struct {
		inner:  []Inner `json:"inner"`,
		value:  json.Value `json:"value"`,
		none:   Maybe(int) `json:"none"`,
		flag:   bool `json:"flag"`,
		kind:   Completion_Trigger `json:"kind"`,
		dynamo: [dynamic]string `json:"dynamo"`,
	}

	list := make(json.Array, context.temp_allocator)
	append(&list, json.Integer(-3), json.Float(0.5), json.Boolean(true), json.String("s"))
	object := make(json.Object, context.temp_allocator)
	object["null"] = json.Null(nil)
	object["list"] = list
	dynamo := make([dynamic]string, context.temp_allocator)
	append(&dynamo, "a", "b")

	inner := []Inner{{}, {n = 2, s = "x", m = Range{{1, 2}, {3, 4}}, list = {5}, plain = 1.5}}
	v := Outer{inner, object, nil, true, .Incomplete, dynamo}
	want, err := json.marshal(v, {}, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, to_json(v), string(want))

	testing.expect_value(t, to_json(nil), "null")
}


// What core:encoding/json leaves out as empty, and its map keys, enumerated
// arrays and runes, written as it writes them
@(test)
test_json_more_values :: proc(t: ^testing.T) {
	Color :: enum {
		Red,
		Green,
		Blue,
	}
	Empty :: struct {
		flags: bit_set[Color] `json:"flags,omitempty"`,
		thing: any `json:"thing,omitempty"`,
		id:    typeid `json:"id,omitempty"`,
		many:  [^]int `json:"many,omitempty"`,
		call:  proc() `json:"call,omitempty"`,
		name:  cstring `json:"name,omitempty"`,
		set:   bit_set[Color] `json:"set,omitempty"`, // not empty
	}
	Values :: struct {
		by_id:  map[int]string `json:"by_id"`,
		by_u8:  map[u8]bool `json:"by_u8"`,
		colors: [Color]int `json:"colors"`,
		letter: rune `json:"letter"`,
	}

	empty := Empty{set = {.Green}}
	want, err := json.marshal(empty, {}, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, to_json(empty), string(want))
	testing.expect_value(t, to_json(empty), `{"set":2}`)

	by_id := make(map[int]string, context.temp_allocator)
	by_id[-3] = "a"
	by_u8 := make(map[u8]bool, context.temp_allocator)
	by_u8[200] = true
	values := Values{by_id, by_u8, {.Red = 1, .Green = 2, .Blue = 3}, 'x'}
	want, err = json.marshal(values, {}, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, to_json(values), string(want))

	// A rune as UTF-8; an enum numbered from 1 (core numbers them from 0)
	Level :: enum {
		Low = 1,
		High,
	}
	testing.expect_value(t, to_json(rune('é')), `"é"`)
	testing.expect_value(t, to_json([Level]int{.Low = 5, .High = 6}), `{"Low":5,"High":6}`)
}


// --- A client and the fake server --------------------------------------------------

@(private = "file")
FAKE_SERVER :: "build/fake_lsp.exe" when ODIN_OS == .Windows else "build/fake_lsp"


@(private = "file")
no_wake :: proc "contextless" (userdata: rawptr) {}


// Polls until `done` or a few seconds pass; the events are collected in `got`
// (freed by free_events)
@(private = "file")
poll_until :: proc(
	c: ^Client,
	got: ^[dynamic]Event,
	done: proc(c: ^Client, got: []Event) -> bool,
) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		client_poll(c, got)
		if done(c, got[:]) do return true
		time.sleep(2 * time.Millisecond)
	}
	return false
}


@(private = "file")
free_events :: proc(got: ^[dynamic]Event) {
	for &ev in got do event_destroy(&ev)
	delete(got^)
}


@(private = "file")
start_fake :: proc(t: ^testing.T, c: ^Client, args: ..string) -> bool {
	cwd := os.get_working_directory(context.temp_allocator) or_else "."
	return start_fake_in(t, c, cwd, ..args)
}


// Starts the fake server with `root` as the project's folder
@(private = "file")
start_fake_in :: proc(t: ^testing.T, c: ^Client, root: string, args: ..string) -> bool {
	if !os.exists(FAKE_SERVER) {
		testing.fail_now(t, "build/fake_lsp missing; build.py --test builds it")
	}

	command := make([dynamic]string, context.temp_allocator)
	append(&command, FAKE_SERVER)
	append(&command, ..args)
	config := Client_Config{name = "fake", root = root, command = command[:]}
	client_start(c, config, no_wake, nil)

	got: [dynamic]Event
	defer free_events(&got)
	return poll_until(c, &got, proc(c: ^Client, _: []Event) -> bool {
		return c.state != .Starting
	})
}


// The first event of type T in `got`
@(private = "file")
find_event :: proc(got: []Event, $T: typeid) -> (T, bool) {
	for ev in got {
		x, is_t := ev.(T)
		if is_t do return x, true
	}
	return {}, false
}


@(private = "file")
has_response :: proc(c: ^Client, got: []Event) -> bool {
	_, found := find_event(got, Response)
	return found
}


@(private = "file")
has_diagnostics :: proc(c: ^Client, got: []Event) -> bool {
	_, found := find_event(got, Diagnostics)
	return found
}


@(private = "file")
open_text :: proc(c: ^Client, uri, text: string) {
	b: buffer.Buffer
	buffer.buffer_init(&b, transmute([]u8)strings.clone(text))
	defer buffer.buffer_destroy(&b)

	b.version = 1
	client_open(c, uri, "plaintext", buffer.snapshot(&b))
}


// Edits given as byte offsets reach the server as the same text, in both
// encodings (the client converts each against the text before it)
@(test)
test_client_sync :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"--utf16"}}) {
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c, ..args) {
			testing.fail_now(t, "the server never initialized")
		}
		testing.expect_value(t, c.state, State.Running)
		testing.expect_value(t, c.encoding, len(args) == 0 ? Encoding.UTF8 : Encoding.UTF16)

		// Open, then edit around wide characters
		uri := "file:///doc.txt"
		text := "héllo 😀 world\nsecond"
		open_text(&c, uri, text)

		emoji := strings.index(text, "😀")
		after_emoji := len(text) - len("😀") + len("X")
		edits := []Edit {
			{emoji, len("😀"), "X"},
			{after_emoji - 3, 3, "ond\nthird"}, // the end, as the first edit left it
		}
		client_change(&c, uri, 2, edits)
		testing.expect_value(t, server_text(t, &c, uri), "héllo X world\nsecond\nthird")

		// All of it, then more
		edits = []Edit{{0, -1, "whole"}, {5, 0, "ü😀"}, {1, 1, ""}}
		client_change(&c, uri, 3, edits)
		testing.expect_value(t, server_text(t, &c, uri), "woleü😀")
	}
}


// The server's copy of a document (fake/text), from the temp allocator
@(private = "file")
server_text :: proc(t: ^testing.T, c: ^Client, uri: string) -> string {
	return fake_answer(t, c, "fake/text", fmt.tprintf(`{{"uri":%s}}`, to_json(uri)))
}


// The last message of a method the server got, as it arrived (fake/last), from
// the temp allocator
@(private = "file")
last_message :: proc(t: ^testing.T, c: ^Client, method: string) -> string {
	return fake_answer(t, c, "fake/last", fmt.tprintf(`{{"method":%s}}`, to_json(method)))
}


// The fake server's answer to one of its own requests, a string (temp)
@(private = "file")
fake_answer :: proc(t: ^testing.T, c: ^Client, method, params: string) -> string {
	id := request_json(c, method, params)
	got: [dynamic]Event
	defer free_events(&got)
	if !poll_until(c, &got, has_response) {
		testing.fail_now(t, fmt.tprintf("no answer to %s (%v: %s)", method, c.state, c.reason))
	}

	r, _ := find_event(got[:], Response)
	testing.expect_value(t, r.id, id)
	raw, _ := r.result.(Raw_Result)
	text, _ := parse_json(string(raw)).(json.String)
	return text
}


// A document that isn't valid UTF-8 (a Latin-1 file) reaches the server as
// valid JSON, opened, changed and saved: each byte that starts no character as
// U+FFFD, other text as it is. Positions after such bytes go out and come back
// as the same offsets, and edits that join such bytes into a character or
// split one keep the server's copy the document as decoded, in both encodings
@(test)
test_client_invalid_utf8 :: proc(t: ^testing.T) {
	for args in ([][]string{{"--save-text"}, {"--save-text", "--utf16"}}) {
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c, ..args) do testing.fail_now(t, "the server never initialized")

		// Latin-1 "é", a cut "€", an emoji, CJK
		uri := "file:///latin1.txt"
		text := "caf\xe9 \xe2\x82 😀 中文 name FIXME\nuse name"
		open_text(&c, uri, text)
		got: [dynamic]Event
		defer free_events(&got)

		// Its problem after them, at its offset
		testing.expect(t, poll_until(&c, &got, has_diagnostics))
		d, _ := find_event(got[:], Diagnostics)
		testing.expect_value(t, len(d.problems), 1)
		if len(d.problems) == 1 {
			p := d.problems[0]
			fixme := strings.index(text, "FIXME")
			testing.expect_value(t, [2]int{p.lo, p.hi}, [2]int{fixme, fixme + 5})
		}

		// What it got: the emoji and CJK raw, not escaped
		decoded := "caf\uFFFD \uFFFD\uFFFD 😀 中文 name FIXME\nuse name"
		testing.expect_value(t, server_text(t, &c, uri), decoded)
		testing.expect(t, strings.contains(last_message(t, &c, "textDocument/didOpen"), "😀 中文"))

		// Hover on the first "name", after them
		first := strings.index(text, "name")
		for &ev in got do event_destroy(&ev)
		clear(&got)
		request(&c, "textDocument/hover", uri, first + 1)
		testing.expect(t, poll_until(&c, &got, has_response))
		r, _ := find_event(got[:], Response)
		hover, _ := r.result.(Hover)
		testing.expect_value(t, hover.markdown, "**name**")

		// From the second, its definition: the first, as the same offset
		for &ev in got do event_destroy(&ev)
		clear(&got)
		request(&c, "textDocument/definition", uri, strings.last_index(text, "name"))
		testing.expect(t, poll_until(&c, &got, has_response))
		r, _ = find_event(got[:], Response)
		places, _ := r.result.([]Place)
		testing.expect_value(t, len(places), 1)
		if len(places) == 1 do testing.expect_value(t, places[0].offset, first)

		// The cut "€" completed, split, joined again; then an edit after it (the
		// first "name", moved by the "€"'s last byte), then all of it
		cut := strings.index(text, "\xe2\x82") + 2
		steps := []Edit {
			{cut, 0, "\xac"},
			{cut - 1, 0, "A"},
			{cut - 1, 1, ""},
			{first + 1, 4, "nome"},
			{0, -1, "\xe9 whole 😀\xff"},
		}
		ours := text
		for edit, i in steps {
			client_change(&c, uri, u64(2 + i), {edit})
			ours = applied(ours, edit)
			testing.expect_value(t, server_text(t, &c, uri), decoded_text(ours))
		}

		// Saved, with the text
		client_save(&c, uri)
		saved := parse_json(last_message(t, &c, "textDocument/didSave"))
		testing.expect_value(t, get_string(saved, "params", "text"), "\uFFFD whole 😀\uFFFD")
		testing.expect_value(t, c.state, State.Running)
	}
}


// `text` with an edit made (temp)
@(private = "file")
applied :: proc(text: string, edit: Edit) -> string {
	if edit.old_len < 0 do return edit.text

	parts := []string{text[:edit.offset], edit.text, text[edit.offset + edit.old_len:]}
	return strings.concatenate(parts, context.temp_allocator)
}


// The text as a decoder reads it, as typo's own string loops do: each byte
// that starts no character as U+FFFD (temp)
@(private = "file")
decoded_text :: proc(text: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in text {
		strings.write_rune(&sb, r)
	}
	return strings.to_string(sb)
}


// Problems arrive as byte ranges in the document, whatever the server counts
@(test)
test_client_diagnostics :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"--utf16"}}) {
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c, ..args) do testing.fail_now(t, "the server never initialized")

		text := "é😀 FIXME b"
		open_text(&c, "file:///d.txt", text)
		got: [dynamic]Event
		defer free_events(&got)
		testing.expect(t, poll_until(&c, &got, has_diagnostics))

		d, _ := find_event(got[:], Diagnostics)
		testing.expect_value(t, d.uri, "file:///d.txt")
		testing.expect_value(t, len(d.problems), 1)
		if len(d.problems) == 1 {
			lo := strings.index(text, "FIXME")
			p := d.problems[0]
			testing.expect_value(t, [2]int{p.lo, p.hi}, [2]int{lo, lo + 5})
			testing.expect_value(t, p.severity, 2)
		}
	}
}


// Hover and definition answers come decoded, with offsets in the document
@(test)
test_client_requests :: proc(t: ^testing.T) {
	c: Client
	defer client_destroy(&c)
	if !start_fake(t, &c, "--utf16") do testing.fail_now(t, "the server never initialized")

	uri := "file:///r.txt"
	text := "😀 name = 1\nuse name"
	open_text(&c, uri, text)

	// Hover on the second "name"
	second := strings.last_index(text, "name")
	hover_id := request(&c, "textDocument/hover", uri, second + 1)
	got: [dynamic]Event
	defer free_events(&got)
	testing.expect(t, poll_until(&c, &got, has_response))

	r, _ := find_event(got[:], Response)
	testing.expect_value(t, r.id, hover_id)
	testing.expect_value(t, r.version, 1)
	hover, _ := r.result.(Hover)
	testing.expect_value(t, hover.markdown, "**name**")

	// Its definition: the first "name", as an offset in the open document
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request(&c, "textDocument/definition", uri, second + 1)
	testing.expect(t, poll_until(&c, &got, has_response))

	r, _ = find_event(got[:], Response)
	places, _ := r.result.([]Place)
	testing.expect_value(t, len(places), 1)
	if len(places) == 1 {
		testing.expect_value(t, places[0].offset, strings.index(text, "name"))
		testing.expect_value(t, places[0].position, Position{0, 3})
	}
}


// A document's symbols and the workspace's come decoded, with offsets in the
// open document; references come with their lines
@(test)
test_client_symbols_and_references :: proc(t: ^testing.T) {
	c: Client
	defer client_destroy(&c)
	if !start_fake(t, &c, "--utf16") do testing.fail_now(t, "the server never initialized")

	uri := "file:///s.txt"
	text := "😀 :: 1\nouter :: proc\n\tinner := outer\nother :: outer"
	open_text(&c, uri, text)
	got: [dynamic]Event
	defer free_events(&got)

	// The outline: two functions, one variable inside the first
	request(&c, "textDocument/documentSymbol", uri, 0)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ := find_event(got[:], Response)
	symbols, _ := r.result.([]Symbol)
	testing.expect_value(t, len(symbols), 4)
	if len(symbols) == 4 {
		testing.expect_value(t, symbols[1].name, "outer")
		testing.expect_value(t, symbols[1].detail, "proc")
		testing.expect_value(t, symbols[1].place.offset, strings.index(text, "outer"))
		testing.expect_value(t, symbols[2].name, "inner")
		testing.expect_value(t, symbols[2].depth, 1)
		testing.expect_value(t, symbols[2].detail, "outer") // what it is in
	}

	// The workspace's, by a query
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request_symbols(&c, "OTH")
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	symbols, _ = r.result.([]Symbol)
	testing.expect_value(t, len(symbols), 1)
	if len(symbols) == 1 {
		testing.expect_value(t, symbols[0].name, "other")
		testing.expect_value(t, symbols[0].place.offset, strings.index(text, "other"))
	}

	// References to "outer": its three places, each with its line
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request(&c, "textDocument/references", uri, strings.index(text, "outer") + 1)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	places, _ := r.result.([]Place)
	testing.expect_value(t, len(places), 3)
	if len(places) == 3 {
		testing.expect_value(t, places[1].preview, "inner := outer")
		testing.expect_value(t, places[1].offset, strings.index(text, "= outer") + 2)
		testing.expect_value(t, places[2].preview, "other :: outer")
	}
}


// Completions come with what they replace as offsets, a snippet as plain text
// and an import edit; resolving adds documentation; signature help has its
// active parameter as bytes of the label
@(test)
test_client_completion :: proc(t: ^testing.T) {
	c: Client
	defer client_destroy(&c)
	if !start_fake(t, &c, "--utf16") do testing.fail_now(t, "the server never initialized")

	uri := "file:///c.txt"
	text := "😀 alpha beta\nal"
	open_text(&c, uri, text)
	got: [dynamic]Event
	defer free_events(&got)

	// At the end: the word "al" is what items replace
	request_completion(&c, uri, len(text), .Invoked)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ := find_event(got[:], Response)
	list, _ := r.result.(Completions)
	alpha, snippet, import_item: Completion
	for item in list.items {
		switch item.label {
		case "alpha":        alpha = item
		case "fake_snippet": snippet = item
		case "fake_import":  import_item = item
		}
	}
	testing.expect_value(t, alpha.text, "alpha")
	testing.expect_value(t, alpha.lo, len(text) - 2)
	testing.expect_value(t, alpha.hi, len(text))
	testing.expect_value(t, snippet.text, "call(arg, )")
	testing.expect_value(t, snippet.select, [2]int{5, 8})
	testing.expect_value(t, snippet.lo, len(text) - 2) // the word before the caret
	testing.expect_value(t, len(import_item.more), 1)
	testing.expect(t, alpha.resolve != "")

	// Resolving it
	resolve := strings.clone(alpha.resolve, context.temp_allocator)
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request_resolve(&c, uri, resolve)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	resolved, _ := r.result.(Completion)
	testing.expect_value(t, resolved.documentation, "**alpha**\n\ndocs for alpha")

	// Signature help in "beta(x, " on a new line
	for &ev in got do event_destroy(&ev)
	clear(&got)
	call := "\nbeta(x, "
	client_change(&c, uri, 2, {{len(text), 0, call}})
	request(&c, "textDocument/signatureHelp", uri, len(text) + len(call))
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	help, _ := r.result.(Signature_Help)
	testing.expect_value(t, help.label, "beta(a, b, c)")
	testing.expect_value(t, help.label[help.param_lo:help.param_hi], "b")
}


// A rename comes as byte ranges: of the open document at its version, and of a
// file that isn't open (read from disk; write_file_edit rewrites it unless it
// changed since). The server's workspace/applyEdit comes as an event, and the
// answer given with reply_apply_edit reaches it
@(test)
test_client_rename :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "typo-rename-*", context.temp_allocator)
	if dir_err != nil do testing.fail_now(t, "no temp folder")
	defer os.remove_all(dir)

	closed, _ := filepath.join({dir, "closed.fake"}, context.temp_allocator)
	closed_text := "x := old\nold()\n"
	_ = os.write_entire_file(closed, transmute([]u8)closed_text)

	c: Client
	defer client_destroy(&c)
	if !start_fake_in(t, &c, dir, "--utf16") {
		testing.fail_now(t, "the server never initialized")
	}

	open_path, _ := filepath.join({dir, "open.fake"}, context.temp_allocator)
	uri := uri_from_path(open_path, context.temp_allocator)
	text := "😀 old = 1\nuse old FIXME"
	open_text(&c, uri, text)
	got: [dynamic]Event
	defer free_events(&got)

	// What the second "old" allows
	second := strings.last_index(text, "old")
	request(&c, "textDocument/prepareRename", uri, second + 1)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ := find_event(got[:], Response)
	prep, _ := r.result.(Prepare_Rename)
	testing.expect(t, prep.renamable)
	testing.expect_value(t, [2]int{prep.lo, prep.hi}, [2]int{second, second + 3})
	testing.expect_value(t, prep.placeholder, "old")

	// The rename: both files, sorted by path
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request_rename(&c, uri, second + 1, "new_name")
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	testing.expect_value(t, r.error, "")
	edit, _ := r.result.(Workspace_Edit)
	testing.expect_value(t, len(edit.files), 2)
	if len(edit.files) != 2 do return

	on_disk, in_doc := edit.files[0], edit.files[1]
	testing.expect(t, !on_disk.open)
	testing.expect_value(t, on_disk.size, len(closed_text))
	testing.expect(t, in_doc.open && !in_doc.stale)
	testing.expect_value(t, in_doc.version, 1)
	testing.expect_value(t, len(in_doc.edits), 2)
	if len(in_doc.edits) == 2 {
		first := Edit{strings.index(text, "old"), 3, "new_name"}
		testing.expect_value(t, in_doc.edits[0], first)
		testing.expect_value(t, in_doc.edits[1], Edit{second, 3, "new_name"})
	}

	// The file on disk rewritten; not again, as it changed since
	testing.expect_value(t, write_file_edit(on_disk), "")
	data, _ := os.read_entire_file(closed, context.temp_allocator)
	testing.expect_value(t, string(data), "x := new_name\nnew_name()\n")
	testing.expect(t, write_file_edit(on_disk) != "")

	// The server asks for "FIXME" to become "FIXED"; its request gets the answer
	for &ev in got do event_destroy(&ev)
	clear(&got)
	request_json(&c, "fake/apply", fmt.tprintf(`{{"uri":%s}}`, to_json(uri)))
	testing.expect(t, poll_until(&c, &got, has_apply_edit))
	apply, _ := find_event(got[:], Apply_Edit)
	testing.expect_value(t, apply.label, "fake")
	testing.expect_value(t, len(apply.edit.files), 1)
	if len(apply.edit.files) == 1 {
		fe := apply.edit.files[0]
		testing.expect(t, fe.open)
		testing.expect_value(t, fe.edits[0], Edit{strings.index(text, "FIXME"), 5, "FIXED"})
	}

	reply_apply_edit(&c, apply.id, true)
	testing.expect(t, poll_until(&c, &got, has_response))
	r, _ = find_event(got[:], Response)
	raw, _ := r.result.(Raw_Result)
	testing.expect_value(t, string(raw), `{"applied":true}`)
}


@(private = "file")
has_apply_edit :: proc(c: ^Client, got: []Event) -> bool {
	_, found := find_event(got, Apply_Edit)
	return found
}


// An edit of a file that starts with a byte order mark leaves it there, once,
// also from a server that counts columns without it or writes one itself
@(test)
test_file_edits_keep_the_mark :: proc(t: ^testing.T) {
	b: buffer.Buffer
	buffer.buffer_init(&b, transmute([]u8)strings.clone("\ufeffone\n"))
	defer buffer.buffer_destroy(&b)

	Case :: struct {
		from, to: Position,
		text:     string,
		want:     Edit,
	}
	cases := []Case {
		{{0, 0}, {0, 0}, "zero ", {3, 0, "zero "}},
		{{0, 0}, {1, 0}, "\ufeffall\n", {3, 4, "all\n"}},
		{{0, 1}, {0, 4}, "two", {3, 3, "two"}},
	}
	for c in cases {
		got := file_edit(&b, 3, Text_Edit{range = {c.from, c.to}, text = c.text}, .UTF16)
		defer delete(got.text)
		testing.expect_value(t, got, c.want)
	}
}


// A rename's edits in a file that isn't open count its columns over its bytes,
// as the server read it (clangd's count), not as typo would have sent it: a
// Latin-1 byte before the name leaves the name where the server said
@(test)
test_client_rename_in_files_read_raw :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"--utf16"}}) {
		dir, dir_err := os.make_directory_temp("", "typo-rename-*", context.temp_allocator)
		if dir_err != nil do testing.fail_now(t, "no temp folder")
		defer os.remove_all(dir)

		// A Latin-1 "é" before "count", and a lone continuation byte; a "€"
		closed, _ := filepath.join({dir, "closed.fake"}, context.temp_allocator)
		closed_text := "printf(\"Caf\xe9 %d\", count); \x80 count\n\xe2\x82\xac count\n"
		_ = os.write_entire_file(closed, transmute([]u8)closed_text)

		// A byte order mark, which the server counts on the first line
		marked, _ := filepath.join({dir, "marked.fake"}, context.temp_allocator)
		_ = os.write_entire_file(marked, "\ufeffcount = count\ncount\n")

		c: Client
		defer client_destroy(&c)
		if !start_fake_in(t, &c, dir, ..args) {
			testing.fail_now(t, "the server never initialized")
		}

		open_path, _ := filepath.join({dir, "open.fake"}, context.temp_allocator)
		uri := uri_from_path(open_path, context.temp_allocator)
		open_text(&c, uri, "use count")
		got: [dynamic]Event
		defer free_events(&got)

		request_rename(&c, uri, len("use c"), "total")
		testing.expect(t, poll_until(&c, &got, has_response))
		r, _ := find_event(got[:], Response)
		edit, _ := r.result.(Workspace_Edit)
		testing.expect_value(t, len(edit.files), 3)
		if len(edit.files) != 3 do continue

		testing.expect_value(t, write_file_edit(edit.files[1]), "")
		renamed, _ := os.read_entire_file(marked, context.temp_allocator)
		testing.expect_value(t, string(renamed), "\ufefftotal = total\ntotal\n")

		// Each "count" where it is, so the file comes out renamed
		on_disk := edit.files[0]
		testing.expect(t, !on_disk.open)
		testing.expect_value(t, len(on_disk.edits), 3)
		testing.expect_value(t, write_file_edit(on_disk), "")
		data, _ := os.read_entire_file(closed, context.temp_allocator)
		want := "printf(\"Caf\xe9 %d\", total); \x80 total\n\xe2\x82\xac total\n"
		testing.expectf(t, string(data) == want, "%v: %q", args, string(data))
	}
}


// A server's edit of a file on another machine or of a device, by its path or
// through a link, is refused with the reason before anything looks there; one
// outside the root is read, by its cleaned path
@(test)
test_client_edit_paths :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "typo-edit-paths-*", context.temp_allocator)
	if dir_err != nil do testing.fail_now(t, "no temp folder")
	defer os.remove_all(dir)
	root, _ := filepath.join({dir, "root"}, context.temp_allocator)
	_ = os.make_directory(root)
	outside, _ := filepath.join({dir, "outside.txt"}, context.temp_allocator)
	_ = os.write_entire_file(outside, "text")

	c: Client
	defer client_destroy(&c)
	if !start_fake_in(t, &c, root) do testing.fail_now(t, "the server never initialized")

	refused, remote := elsewhere_uris(t, root)
	defer os.remove(remote)
	for uri in refused {
		answer := ask_for_edit(t, &c, uri)
		no_file := strings.contains(answer, "is on another computer, or is no file")
		testing.expectf(t, no_file, "%s: %s", uri, answer)
	}

	// Out of the root through "..", asked as the file it is
	got: [dynamic]Event
	defer free_events(&got)
	uri := uri_from_path(root, context.temp_allocator)
	request_edit(&c, fmt.tprintf("%s/../outside.txt", uri))
	testing.expect(t, poll_until(&c, &got, has_apply_edit))
	apply, _ := find_event(got[:], Apply_Edit)
	if testing.expect_value(t, len(apply.edit.files), 1) {
		testing.expect(t, same_file(apply.edit.files[0].path, outside), apply.edit.files[0].path)
	}
	reply_apply_edit(&c, apply.id, false, "declined")
}


// A file the server names by two paths that lead to it is changed once, and
// refused when its edits by each differ
@(test)
test_client_edit_by_two_paths :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "typo-two-paths-*", context.temp_allocator)
	if dir_err != nil do testing.fail_now(t, "no temp folder")
	defer os.remove_all(dir)

	// "link" stands for a link to "real" (linked_path): the same file in each
	uris: [2]string
	for name, i in ([]string{"link", "real"}) {
		folder, _ := filepath.join({dir, name}, context.temp_allocator)
		_ = os.make_directory(folder)
		path, _ := filepath.join({folder, "a.txt"}, context.temp_allocator)
		_ = os.write_entire_file(path, "one two")
		uris[i] = uri_from_path(path, context.temp_allocator)
	}

	c: Client
	defer client_destroy(&c)
	if !start_fake_in(t, &c, dir) do testing.fail_now(t, "the server never initialized")
	c.real_path = linked_path

	// The document opened by the link, and the file on disk: the document's
	open_text(&c, uris[0], "one two")
	for order in ([][]string{{uris[0], uris[1]}, {uris[1], uris[0]}}) {
		got: [dynamic]Event
		defer free_events(&got)
		request_edits(&c, order, {"new", "new"})
		testing.expect(t, poll_until(&c, &got, has_apply_edit))

		apply, _ := find_event(got[:], Apply_Edit)
		if testing.expect_value(t, len(apply.edit.files), 1) {
			fe := apply.edit.files[0]
			testing.expect(t, fe.open)
			testing.expect(t, strings.contains(fe.path, "link"), fe.path)
			testing.expect_value(t, len(fe.edits), 1)
		}
		reply_apply_edit(&c, apply.id, false, "declined")
	}

	// Not the same edits
	got: [dynamic]Event
	defer free_events(&got)
	request_edits(&c, uris[:], {"new", "other"})
	testing.expect(t, poll_until(&c, &got, edit_answered))
	_, asked := find_event(got[:], Apply_Edit)
	testing.expect(t, !asked)
}


// Where a path of test_client_edit_by_two_paths leads (temp)
@(private = "file")
linked_path :: proc(path: string) -> string {
	real, _ := strings.replace_all(path, "link", "real", context.temp_allocator)
	return real
}


@(private = "file")
edit_answered :: proc(c: ^Client, got: []Event) -> bool {
	_, asked := find_event(got, Apply_Edit)
	for ev in got {
		r, is_response := ev.(Response)
		raw, _ := r.result.(Raw_Result)
		if is_response && strings.contains(string(raw), "by two paths") {
			return true
		}
	}
	return asked
}


// Has the fake server ask for a text at each file's start, in one edit
@(private = "file")
request_edits :: proc(c: ^Client, uris, texts: []string) {
	START :: `{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}`
	changes := make([]string, len(uris), context.temp_allocator)
	for uri, i in uris {
		edit := fmt.tprintf(`{{"range":%s,"newText":%q}}`, START, texts[i])
		document := fmt.tprintf(`{{"uri":%q,"version":null}}`, uri)
		changes[i] = fmt.tprintf(`{{"textDocument":%s,"edits":[%s]}}`, document, edit)
	}
	list := strings.join(changes, ",", context.temp_allocator)
	request_json(c, "fake/apply", fmt.tprintf(`{{"edit":{{"documentChanges":[%s]}}}}`, list))
}


// URIs of files on another machine or of a device (temp), the last through a
// link made in `root`: `link`, which the caller removes
@(private = "file")
elsewhere_uris :: proc(t: ^testing.T, root: string) -> (uris: []string, link: string) {
	when ODIN_OS != .Windows do return

	link, _ = filepath.join({root, "remote"}, context.temp_allocator)
	_ = os.make_directory(link)
	if !localpath.make_junction(link, `\??\UNC\typo-test.invalid\s\`) {
		os.remove(link)
		testing.fail_now(t, "no junction to a share could be made here")
	}
	through, _ := filepath.join({link, "a.txt"}, context.temp_allocator)

	out := make([dynamic]string, context.temp_allocator)
	append(&out, "file://typo-test.invalid/s/a.txt", "file:////typo-test.invalid/s/a.txt")
	append(&out, "file:///C:/x/NUL", "file://localhost/pipe/x")
	append(&out, uri_from_path(through, context.temp_allocator))
	return out[:], link
}


// Definitions, references and symbols in files on another machine, of a device
// or in no file are left out before anything looks there, by their paths and
// through links; with none left the answer says why. The rest are kept
@(test)
test_client_places_elsewhere :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "typo-places-*", context.temp_allocator)
	if dir_err != nil do testing.fail_now(t, "no temp folder")
	defer os.remove_all(dir)
	near, _ := filepath.join({dir, "near.txt"}, context.temp_allocator)
	_ = os.write_entire_file(near, "its line")

	c: Client
	defer client_destroy(&c)
	if !start_fake_in(t, &c, dir) do testing.fail_now(t, "the server never initialized")

	elsewhere, remote := elsewhere_uris(t, dir)
	defer if remote != "" do os.remove(remote)
	uris := make([dynamic]string, context.temp_allocator)
	append(&uris, ..elsewhere)
	append(&uris, "untitled:1", "jdt://contents/a.class")

	// Each alone
	for uri in uris {
		for method in PLACE_METHODS {
			got := ask_for_places(t, &c, method, {uri})
			defer free_events(&got)
			r, _ := find_event(got[:], Response)
			testing.expectf(t, r.error == NOT_OPENED, "%s of %s: %q", method, uri, r.error)
			testing.expect_value(t, len(paths_of(r)), 0)
		}
	}

	// With a file of this machine's
	append(&uris, uri_from_path(near, context.temp_allocator))
	for method in PLACE_METHODS {
		got := ask_for_places(t, &c, method, uris[:])
		defer free_events(&got)
		r, _ := find_event(got[:], Response)
		testing.expect_value(t, r.error, "")
		paths := paths_of(r)
		if testing.expect_value(t, len(paths), 1) {
			testing.expectf(t, same_file(paths[0], near), "%s: %s", method, paths[0])
		}

		places, has_lines := r.result.([]Place)
		if has_lines && len(places) == 1 {
			testing.expect_value(t, places[0].preview, "its line")
		}
	}
}


@(private = "file")
PLACE_METHODS :: []string{"textDocument/definition", "textDocument/references", "workspace/symbol"}


// The events up to the answer to a request the fake server answers with a
// place at the start of each file
@(private = "file")
ask_for_places :: proc(
	t: ^testing.T,
	c: ^Client,
	method: string,
	uris: []string,
) -> (
	got: [dynamic]Event,
) {
	START :: `{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}`
	items := make([dynamic]string, context.temp_allocator)
	for uri in uris {
		item := fmt.tprintf(`{{"uri":%q,"range":%s}}`, uri, START)
		if method == "workspace/symbol" {
			item = fmt.tprintf(`{{"name":"x","kind":12,"location":%s}}`, item)
		}
		append(&items, item)
	}
	result := strings.join(items[:], ",", context.temp_allocator)
	request_json(c, "fake/answer", fmt.tprintf(`{{"method":%q,"result":[%s]}}`, method, result))
	testing.expect(t, poll_until(c, &got, has_response))
	for &ev in got do event_destroy(&ev)
	clear(&got)

	if method == "workspace/symbol" {
		request_symbols(c, "x")
	} else {
		request_json(c, method, "{}")
	}
	testing.expect(t, poll_until(c, &got, has_response))
	return
}


// The files an answer's places are in (temp)
@(private = "file")
paths_of :: proc(r: Response) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	#partial switch x in r.result {
	case []Place:
		for p in x do append(&out, p.path)
	case []Symbol:
		for s in x do append(&out, s.place.path)
	}
	return out[:]
}


// Has the fake server ask for "new" at a file's start
@(private = "file")
request_edit :: proc(c: ^Client, uri: string) {
	START :: `{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}`
	edit := fmt.tprintf(`{{"changes":{{%q:[{{"range":%s,"newText":"new"}}]}}}}`, uri, START)
	request_json(c, "fake/apply", fmt.tprintf(`{{"edit":%s}}`, edit))
}


// The client's answer to such a request, as JSON (temp)
@(private = "file")
ask_for_edit :: proc(t: ^testing.T, c: ^Client, uri: string) -> string {
	got: [dynamic]Event
	defer free_events(&got)
	request_edit(c, uri)
	testing.expect(t, poll_until(c, &got, has_response))
	r, _ := find_event(got[:], Response)
	raw, _ := r.result.(Raw_Result)
	return strings.clone(string(raw), context.temp_allocator)
}


// A server's edit of whole lines over bytes that start no character (a
// formatter's) changes only what it changes, keeping those bytes
@(test)
test_client_apply_edit_keeps_bytes :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"--utf16"}}) {
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c, ..args) do testing.fail_now(t, "the server never initialized")

		uri := "file:///latin1.fake"
		text := "caf\xe9 FIXME \xff\xe2\x82\nok FIXME\n"
		open_text(&c, uri, text)
		got: [dynamic]Event
		defer free_events(&got)

		// Each line's "FIXME" made "FIXED", the bytes around it kept
		request_json(&c, "fake/apply", fmt.tprintf(`{{"uri":%s,"lines":true}}`, to_json(uri)))
		testing.expect(t, poll_until(&c, &got, has_apply_edit))
		apply, _ := find_event(got[:], Apply_Edit)
		testing.expect_value(t, len(apply.edit.files), 1)
		if len(apply.edit.files) != 1 do continue

		fe := apply.edit.files[0]
		testing.expect_value(t, len(fe.edits), 2)
		if len(fe.edits) != 2 do continue

		fixme := strings.index(text, "FIXME")
		testing.expect_value(t, fe.edits[0], Edit{fixme + 3, 2, "ED"})
		second := strings.index_byte(text, '\n') + 1
		testing.expect_value(t, fe.edits[1], Edit{second, len("ok FIXME"), "ok FIXED"})

		after := applied(applied(text, fe.edits[1]), fe.edits[0])
		testing.expect_value(t, after, "caf\xe9 FIXED \xff\xe2\x82\nok FIXED\n")
		reply_apply_edit(&c, apply.id, true)
	}
}


// A server's message nested too deep to parse is refused, and what waits for it
// isn't left waiting: a request gets an error, the server's own request is
// answered with one, and a server whose initialize can't be read has failed.
// One nested as deep as allowed is read
@(test)
test_client_deep_messages :: proc(t: ^testing.T) {
	c: Client
	defer client_destroy(&c)
	if !start_fake(t, &c) do testing.fail_now(t, "the server never initialized")

	// The message itself is a level
	for levels in ([]int{safejson.MAX_DEPTH - 1, 100_000}) {
		id := request_json(&c, "fake/deep", fmt.tprintf(`{{"levels":%d}}`, levels))
		got: [dynamic]Event
		defer free_events(&got)
		if !poll_until(&c, &got, has_response) do testing.fail_now(t, "no answer")

		r, _ := find_event(got[:], Response)
		testing.expect_value(t, r.id, id)
		answer := last_message(t, &c, "fake/deep-answer")
		if levels < safejson.MAX_DEPTH {
			testing.expect_value(t, r.error, "")
			raw, _ := r.result.(Raw_Result)
			testing.expect_value(t, len(raw), 2 * levels)
			testing.expect(t, strings.contains(answer, `"result"`), answer)
		} else {
			testing.expect(t, strings.contains(r.error, "nested too deep"), r.error)
			testing.expect(t, strings.contains(answer, `"error"`), answer)
		}
	}
	testing.expect_value(t, c.state, State.Running)

	failing: Client
	defer client_destroy(&failing)
	started := start_fake(t, &failing, "--deep-init")
	testing.expect(t, started, "still waiting for initialize")
	testing.expect_value(t, failing.state, State.Crashed)
	testing.expect(t, strings.contains(failing.reason, "nested too deep"), failing.reason)
}


@(test)
test_client_crash_and_stop :: proc(t: ^testing.T) {
	// A crash leaves it Crashed, with a reason
	{
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c) do testing.fail_now(t, "the server never initialized")

		request_json(&c, "fake/crash", "{}")
		got: [dynamic]Event
		defer free_events(&got)
		ended := poll_until(&c, &got, proc(c: ^Client, _: []Event) -> bool {
			return c.state == .Crashed
		})
		testing.expect(t, ended)
		testing.expect_value(t, c.reason, "exited with code 3: fake server started")
	}

	// A shutdown leaves it Stopped
	{
		c: Client
		defer client_destroy(&c)
		if !start_fake(t, &c) do testing.fail_now(t, "the server never initialized")

		client_stop(&c)
		got: [dynamic]Event
		defer free_events(&got)
		stopped := poll_until(&c, &got, proc(c: ^Client, _: []Event) -> bool {
			return c.state == .Stopped
		})
		testing.expect(t, stopped)
	}

	// A missing program fails to start
	{
		c: Client
		defer client_destroy(&c)
		config := Client_Config{name = "none", root = ".", command = {"no-such-server-xyz"}}
		client_start(&c, config, no_wake, nil)

		got: [dynamic]Event
		defer free_events(&got)
		failed := poll_until(&c, &got, proc(c: ^Client, _: []Event) -> bool {
			return c.state == .Crashed
		})
		testing.expect(t, failed)
		testing.expect(t, strings.contains(c.reason, "not found"))
	}

	// Freeing a running client ends it
	{
		c: Client
		if !start_fake(t, &c) do testing.fail_now(t, "the server never initialized")
		client_destroy(&c, wait_ms = 100)
	}
}


// --- Positions in a document -------------------------------------------------------

@(test)
test_document_positions :: proc(t: ^testing.T) {
	b: buffer.Buffer
	buffer.buffer_init(&b, transmute([]u8)strings.clone("first\r\naé😀b"))
	defer buffer.buffer_destroy(&b)

	// Valid UTF-8 reads the same either way
	for reading in Reading {
		at_b := buffer.length(&b) - 1
		testing.expect_value(t, position_at(&b, at_b, .UTF16, reading), Position{1, 4})
		testing.expect_value(t, position_at(&b, at_b, .UTF8, reading), Position{1, 7})
		testing.expect_value(t, offset_at(&b, {1, 4}, .UTF16, reading), at_b)
		testing.expect_value(t, offset_at(&b, {1, 7}, .UTF8, reading), at_b)

		// Clamped: past a line's end (before its "\r\n"), past the last line
		testing.expect_value(t, offset_at(&b, {0, 99}, .UTF8, reading), 5)
		testing.expect_value(t, offset_at(&b, {0, 99}, .UTF16, reading), 5)
		testing.expect_value(t, offset_at(&b, {9, 0}, .UTF8, reading), buffer.length(&b))

		// Never inside a character: column 2 is inside "é", byte 9 too
		testing.expect_value(t, offset_at(&b, {1, 2}, .UTF8, reading), 10)
		testing.expect_value(t, position_at(&b, 9, .UTF8, reading), Position{1, 1})
	}
}


// Positions counted on from a mark through a run of edits, going forward or
// back, are those counted from the line's start, in long lines with and
// without bytes that start no character
@(test)
test_line_mark :: proc(t: ^testing.T) {
	// "é€😀", a Latin-1 "é", a cut "€", in lines of about 10 KB
	pieces := []string{"ab", "é", "€", "😀", "\xe9", "\xe2\x82", " "}
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 20000 {
		strings.write_string(&sb, pieces[(i * 7 + i / 3) % len(pieces)])
		if i % 5000 == 0 do strings.write_byte(&sb, '\n')
	}
	text := strings.to_string(sb)

	for enc in Encoding {
		for reading in Reading {
			for backwards in ([]bool{false, true}) {
				b: buffer.Buffer
				buffer.buffer_init(&b, transmute([]u8)strings.clone(text))
				defer buffer.buffer_destroy(&b)

				// Edits as carets' come: going forward, each after the text the one
				// before typed; or back, each ending before the one before. Every
				// third cuts out points the mark counted
				mark := line_mark()
				lo := backwards ? buffer.length(&b) : 0
				for k in 0 ..< 200 {
					cut := k % 3 == 2 ? 250 : k % 4
					lo += backwards ? -(97 + cut) : 97
					if lo < 0 || lo + cut > buffer.length(&b) do break

					for at in ([]int{lo, lo + cut}) {
						want := position_at(&b, at, enc, reading)
						got := position_at(&b, at, enc, reading, &mark)
						if got != want {
							place := fmt.tprintf("%v %v %v at %d", enc, reading, backwards, at)
							testing.expectf(t, false, "%s: %v, not %v", place, got, want)
							return
						}
					}
					buffer.replace_untracked(&b, lo, cut, "x")
					mark_edited(&mark, lo)
					if !backwards do lo += 1
				}
			}
		}
	}
}


// A keystroke at 200 carets on a 1 MB line, and its undo, cost the client's
// thread little more than reading the line once: in both encodings, in valid
// UTF-8 and not (a position used to read the line up to it, each time)
@(test)
test_doc_changes_on_a_long_line :: proc(t: ^testing.T) {
	CARETS :: 200
	LINE   :: 1 << 20
	TRIES  :: 5
	LIMIT  :: 400 * time.Millisecond

	for valid in ([]bool{true, false}) {
		line := make([]u8, LINE)
		defer delete(line)
		pattern := "abcdéf"
		for i in 0 ..< LINE {
			line[i] = pattern[i % len(pattern)]
		}
		if !valid do line[10] = 0xe9

		for enc in Encoding {
			w: Worker
			w.caps.sync = .Incremental
			w.encoding = enc
			doc: Doc
			buffer.buffer_init(&doc.text, slice.clone(line))
			defer buffer.buffer_destroy(&doc.text)
			doc.valid = valid

			// "x" typed at each caret, each edit against the text the ones before
			// left; then undone, last first
			typed := make([]Edit, CARETS, context.temp_allocator)
			undone := make([]Edit, CARETS, context.temp_allocator)
			for k in 0 ..< CARETS {
				at := caret_at(k, CARETS, LINE, len(pattern))
				typed[k] = {at + k, 0, "x"}
				undone[CARETS - 1 - k] = {at + k, 1, ""}
			}

			// The quickest of a few tries: the machine may be busy with other tests
			changes: [dynamic]Content_Change
			took := time.MAX_DURATION
			for try := 0; try < TRIES && took >= LIMIT; try += 1 {
				start := time.tick_now()
				changes = doc_changes(&w, &doc, typed)
				doc_changes(&w, &doc, undone)
				took = min(took, time.tick_since(start))
			}
			testing.expect_value(t, len(changes), CARETS)

			// Reading the line once takes a few ms; each position reading it took
			// seconds
			testing.expectf(t, took < LIMIT, "%v, %v: %v", valid, enc, took)
			testing.expect(t, buffer.length(&doc.text) == LINE)

			// The last caret's position, counted on from the others': after the
			// "x"s typed before it
			last := caret_at(CARETS - 1, CARETS, LINE, len(pattern))
			want := position_at(&doc.text, last, enc, .Decoded)
			want.character += CARETS - 1
			got, _ := changes[CARETS - 1].range.?
			testing.expect_value(t, got.start, want)
			free_all(context.temp_allocator)
		}
	}
}


// Caret `k` of `n` spread over a line of a pattern repeated, at the start of
// one
@(private = "file")
caret_at :: proc(k, n, length, period: int) -> int {
	at := (k + 1) * (length / (n + 1))
	return at - at % period
}


// Random documents of bytes that make characters, cut ones and ones that start
// none, edited in random batches: the server's copy, which a strict server
// edits at the ranges it gets, stays the document as decoded; every offset
// goes out as a position that comes back no later, to the same position
@(test)
test_random_edits :: proc(t: ^testing.T) {
	for round in 0 ..< RANDOM_ROUNDS {
		enc := round % 2 == 0 ? Encoding.UTF8 : Encoding.UTF16
		w: Worker
		w.caps.sync = .Incremental
		w.encoding = enc

		text := random_bytes(rand.int_max(24))
		doc: Doc
		buffer.buffer_init(&doc.text, transmute([]u8)strings.clone(text))
		defer buffer.buffer_destroy(&doc.text)
		doc.valid = utf8.valid_string(text)
		server := server_string(t, text)

		// A batch: carets' edits in order, or any, now and then all of it
		edits := random_batch(len(text))
		changes := doc_changes(&w, &doc, edits)
		for change in changes {
			r, has_range := change.range.?
			if !has_range {
				server = server_string(t, change.text)
				continue
			}

			lo := server_offset(server, r.start, enc)
			hi := max(server_offset(server, r.end, enc), lo)
			parts := []string{server[:lo], server_string(t, change.text), server[hi:]}
			server = strings.concatenate(parts, context.temp_allocator)
		}

		ours := text
		for edit in edits do ours = applied(ours, edit)
		if server != decoded_text(ours) || buffer.text(&doc.text) != ours {
			testing.expectf(t, false, "%v: %q then %v: %q", enc, text, edits, server)
			return
		}
		if doc.valid && !utf8.valid_string(ours) {
			testing.expectf(t, false, "%q then %v: not valid", text, edits)
			return
		}

		// Positions there and back, every fourth round (in either encoding)
		if round % 8 > 1 {
			free_all(context.temp_allocator)
			continue
		}
		for reading in Reading {
			for p in 0 ..= len(ours) {
				pos := position_at(&doc.text, p, enc, reading)
				back := offset_at(&doc.text, pos, enc, reading)
				again := position_at(&doc.text, back, enc, reading)
				if back > p || again != pos {
					place := fmt.tprintf("%v %v %q at %d", enc, reading, ours, p)
					testing.expectf(t, false, "%s: %v, back %d", place, pos, back)
					return
				}

				// Where the server has it, as decoded
				if reading == .Raw do continue
				if decoded_text(ours[:back]) != server[:server_offset(server, pos, enc)] {
					testing.expectf(t, false, "%v %q at %d: %v", enc, ours, p, pos)
					return
				}
			}
		}
		free_all(context.temp_allocator)
	}
}


// More with -define:RANDOM_ROUNDS=n
@(private = "file")
RANDOM_ROUNDS :: #config(RANDOM_ROUNDS, 8000)

@(private = "file")
ALPHABET := []u8 {
	'a', 'b', '\n', 0xE2, 0x82, 0xAC, 0xC3, 0xA9, 0xF0, 0x9F, 0x98, 0x80, 0xED, 0xA0,
	0xE9, 0xFF, 0xC0, 0xF4, 0x90, 0xE0, 0xBF,
}


// `n` bytes from ALPHABET (temp)
@(private = "file")
random_bytes :: proc(n: int) -> string {
	out := make([]u8, n, context.temp_allocator)
	for i in 0 ..< n do out[i] = rand.choice(ALPHABET)
	return string(out)
}


// A few edits of a text `length` bytes long, each against the text the ones
// before left: going forward as carets' do, or anywhere; one may be all of it
// (temp)
@(private = "file")
random_batch :: proc(length: int) -> []Edit {
	edits := make([dynamic]Edit, context.temp_allocator)
	length := length
	in_order := rand.int_max(2) == 0
	next := 0
	for _ in 0 ..< 1 + rand.int_max(5) {
		if rand.int_max(20) == 0 {
			text := random_bytes(rand.int_max(12))
			append(&edits, Edit{0, -1, text})
			length = len(text)
			next = 0
			continue
		}

		if in_order && next > length do break
		lo := in_order ? next + rand.int_max(length - next + 1) : rand.int_max(length + 1)
		hi := lo + rand.int_max(min(4, length - lo) + 1)
		text := random_bytes(rand.int_max(4))
		append(&edits, Edit{lo, hi - lo, text})
		length += len(text) - (hi - lo)
		next = lo + len(text)
	}
	return edits[:]
}


// What a server holds for text typo sends: through the JSON writer and a
// strict parser (temp)
@(private = "file")
server_string :: proc(t: ^testing.T, s: string) -> string {
	j := to_json(s)
	v, err := json.parse_string(j, .JSON, allocator = context.temp_allocator)
	if err != nil {
		testing.fail_now(t, fmt.tprintf("bad JSON %q for %q", j, s))
	}
	return string(v.(json.String))
}


// A position in valid UTF-8 text as a strict server reads it: an offset
@(private = "file")
server_offset :: proc(text: string, p: Position, enc: Encoding) -> int {
	i := 0
	for _ in 0 ..< p.line {
		nl := strings.index_byte(text[i:], '\n')
		if nl < 0 do return len(text)
		i += nl + 1
	}

	units := 0
	for i < len(text) && text[i] != '\n' && units < p.character {
		_, size := utf8.decode_rune_in_string(text[i:])
		units += enc == .UTF8 ? size : (size == 4 ? 2 : 1)
		i += size
	}
	return i
}


// --- Lookups -----------------------------------------------------------------------

@(test)
test_lookups :: proc(t: ^testing.T) {
	l: Lookups
	lookups_init(&l, no_wake, nil)
	defer lookups_destroy(&l)

	lookup_program(&l, "fake", FAKE_SERVER)
	lookup_program(&l, "none", "no-such-server-xyz")
	cwd := os.get_working_directory(context.temp_allocator) or_else "."
	file, _ := filepath.join({cwd, "src", "lsp", "lsp.odin"}, context.temp_allocator)
	lookup_root(&l, "root", file, cwd, {"build.py"})

	// The answers, by key
	answers := make(map[string]string, context.temp_allocator)
	got: [dynamic]Lookup
	defer delete(got)
	start := time.tick_now()
	for len(answers) < 3 && time.tick_since(start) < 5 * time.Second {
		lookups_take(&l, &got)
		for &x in got {
			answers[strings.clone(x.key, context.temp_allocator)] = strings.clone(
				x.answer,
				context.temp_allocator,
			)
			lookup_destroy(&x)
		}
		clear(&got)
		time.sleep(2 * time.Millisecond)
	}

	program := filepath.base(FAKE_SERVER)
	testing.expect(t, strings.has_suffix(answers["fake"], program))
	testing.expect(t, filepath.is_abs(answers["fake"]))
	testing.expect_value(t, answers["none"], "")
	testing.expect_value(t, answers["root"], cwd)
}
