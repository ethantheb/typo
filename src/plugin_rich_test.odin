package editor

// Text with spans in plugin panes, laid out here a line at a time: words onto
// lines within the room, a piece per style, words wider than a line broken,
// "…" past max_lines and the rest left plain past the lines it was counted
// for. Without a text engine every character is half the font's size wide
// (7 at the body's 14, 6.5 in code at 13)

import "core:strings"
import "core:testing"
import "core:time"

import "plugins"


// Each line's text, its pieces' joined
@(private = "file")
line_texts :: proc(n: ^plugins.Node, lay: Rich_Layout) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for line in lay.lines {
		sb := strings.builder_make(context.temp_allocator)
		for p in lay.pieces[line.first:][:line.count] {
			strings.write_string(&sb, n.text[p.start:p.end])
		}
		if line.ellipsis do strings.write_string(&sb, "…")
		append(&out, strings.to_string(sb))
	}
	return out[:]
}


@(private = "file")
same_strings :: proc(a, b: []string) -> bool {
	if len(a) != len(b) do return false
	for s, i in a {
		if s != b[i] do return false
	}
	return true
}


@(test)
test_plugin_rich_layout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	bold := []plugins.Text_Span{{start = 4, end = 7, style = {.Bold}}}
	n := plugins.Node{kind = .Text, text = "aaa bbb ccc ddd", spans = bold}

	// Words fill a line to the room (11 characters), a piece per style
	lay := rich_layout(&n, 77, 14, .Body, 100)
	got := line_texts(&n, lay)
	testing.expectf(t, same_strings(got, {"aaa bbb ccc", "ddd"}), "lines %q", got)
	if len(lay.lines) == 2 {
		testing.expect_value(t, lay.lines[0].count, 3)
		testing.expect_value(t, lay.lines[0].w, 77)
		testing.expect_value(t, lay.pieces[1].style, plugins.Span_Styles{.Bold})
	}
	testing.expect_value(t, lay.rest, len(n.text))

	// Past the lines it may take, the rest is plain
	lay = rich_layout(&n, 77, 14, .Body, 1)
	testing.expect_value(t, len(lay.lines), 1)
	testing.expect_value(t, lay.rest, 12)

	// Past max_lines a line ends with "…", within the room
	n.max_lines = 1
	lay = rich_layout(&n, 77, 14, .Body, 100)
	got = line_texts(&n, lay)
	testing.expectf(t, same_strings(got, {"aaa bbb…"}), "cut %q", got)
	n.max_lines = 0

	// A word wider than a line is broken where the room ends
	long := plugins.Node{kind = .Text, text = "x xxxxxxxxxxxxxxxxxxxx y"}
	long.spans = []plugins.Text_Span{{start = 0, end = 1, style = {.Italic}}}
	lay = rich_layout(&long, 50, 14, .Body, 100)
	got = line_texts(&long, lay)
	want := []string{"x", "xxxxxxx", "xxxxxxx", "xxxxxx", "y"}
	testing.expectf(t, same_strings(got, want), "broken %q", got)
	for line in lay.lines {
		testing.expectf(t, line.w <= 50, "a line %v wide in 50", line.w)
	}

	// A code piece is in the editor's font, with its box's padding; a line
	// break ends a line
	code := plugins.Node{kind = .Text, text = "a b c\nd"}
	code.spans = []plugins.Text_Span{{start = 2, end = 3, style = {.Code}}}
	lay = rich_layout(&code, 200, 14, .Body, 100)
	got = line_texts(&code, lay)
	testing.expectf(t, same_strings(got, {"a b c", "d"}), "code %q", got)
	if len(lay.pieces) >= 3 {
		testing.expect_value(t, lay.pieces[1].w, 6.5 + 6)
		testing.expect_value(t, lay.lines[0].w, 14 + 12.5 + 14)
	}
	testing.expect_value(t, rich_width(&code, 14, .Body), 14 + 12.5 + 14)
}


// A long word (base64, minified JSON) is broken in time that grows with it,
// not with its square: each piece is measured, not the rest of the word
@(test)
test_plugin_long_word_linear :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	WORD :: 400_000
	word := strings.repeat("x", WORD, context.temp_allocator)

	// Plain text, as tooltips and texts without spans break it
	start := time.tick_now()
	broken := break_long_words(word, 200, 14, .Body)
	plain := time.tick_since(start)
	testing.expectf(t, plain < 500 * time.Millisecond, "plain: %v", plain)
	lines := 0
	rest := broken
	for line in strings.split_lines_iterator(&rest) {
		testing.expect(t, clay_text_width(line, .Body, 14) <= 200)
		lines += 1
	}
	testing.expect(t, lines > 1)

	// Text with spans, as the rich layout breaks it
	n := plugins.Node{kind = .Text, text = word}
	n.spans = []plugins.Text_Span{{start = 0, end = WORD, style = {.Bold}}}
	start = time.tick_now()
	lay := rich_layout(&n, 200, 14, .Body, plugins.rich_rows(&n) - 1)
	rich := time.tick_since(start)
	testing.expectf(t, rich < 500 * time.Millisecond, "rich: %v", rich)
	testing.expect(t, len(lay.lines) > 1)
	for line in lay.lines {
		testing.expectf(t, line.w <= 200, "a line %v wide in 200", line.w)
	}
}
