package diff

import "core:testing"


@(test)
test_endings_of_a_text :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		want: Endings,
	}
	cases := []Case {
		{"", .None},
		{"one line", .None},
		{"a\r", .None}, // a '\r' alone isn't a line break
		{"a\nb", .LF},
		{"a\nb\n", .LF},
		{"\n", .LF},
		{"a\r\nb", .CRLF},
		{"\r\n\r\n", .CRLF},
		{"a\r\nb\n", .Mixed},
		{"a\nb\r\nc", .Mixed},
		{"a\r\rb\n", .LF},
	}
	for c in cases {
		got := endings(transmute([]u8)c.text)
		testing.expectf(t, got == c.want, "%q: %v, not %v", c.text, got, c.want)
	}
}


// Each line ending becomes the one asked for, "\r\n" whole; text going into
// a text with both kinds or none stays as it is
@(test)
test_text_with_endings :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		to:   Endings,
		want: string,
	}
	cases := []Case {
		{"a\r\nb\nc", .LF, "a\nb\nc"},
		{"a\r\nb\nc", .CRLF, "a\r\nb\r\nc"},
		{"\r\nend", .LF, "\nend"},
		{"\nend", .CRLF, "\r\nend"},
		{"a\r\n\r\n", .LF, "a\n\n"},
		{"a\n\n", .CRLF, "a\r\n\r\n"},
		{"a\rb\n", .CRLF, "a\rb\r\n"},
		{"a\r\nb\nc", .Mixed, "a\r\nb\nc"},
		{"a\r\nb\nc", .None, "a\r\nb\nc"},
		{"", .CRLF, ""},
	}
	for c in cases {
		got := with_endings(transmute([]u8)c.text, c.to, context.temp_allocator)
		testing.expectf(t, string(got) == c.want, "%q to %v: %q", c.text, c.to, string(got))
	}
}
