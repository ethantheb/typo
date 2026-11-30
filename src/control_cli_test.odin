package editor

import "core:testing"

// typo ctl's command-line side: text piped to `typo ctl git message -`


@(test)
test_piped_text_drops_a_byte_order_mark :: proc(t: ^testing.T) {
	Case :: struct {
		data, want: string,
	}
	cases := [?]Case {
		{"\xEF\xBB\xBFFix the build\r\n", "Fix the build"},
		{"\xEF\xBB\xBFSubject\r\n\r\nBody\r\n", "Subject\r\n\r\nBody"},
		{"Fix the build\n", "Fix the build"},
		{"Keeps \xEF\xBB\xBF inside", "Keeps \xEF\xBB\xBF inside"},
		{"\xEF\xBB\xBF", ""},
		{"", ""},
	}

	for c in cases {
		got := piped_text(c.data)
		testing.expectf(t, got == c.want, "%q: got %q, want %q", c.data, got, c.want)
	}
}
