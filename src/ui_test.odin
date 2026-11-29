package editor

import "core:strings"
import "core:testing"

import "gfx"

// Widgets: long words broken so wrapped text keeps within its width. Without a
// text engine (unit tests) every character is half the font size wide, so at
// FONT_SIZE_SMALL ten characters fill 60 pixels


@(private = "file")
TEN_CHARS :: f32(FONT_SIZE_SMALL / 2 * 10)


@(test)
test_break_long_words_leaves_short_text :: proc(t: ^testing.T) {
	assert(gfx.text_system.engine == nil)

	texts := [?]string{"", "short words only", "ten chars!\nand more", "exactly10c"}
	for s in texts {
		got := break_long_words(s, TEN_CHARS, FONT_SIZE_SMALL)
		testing.expectf(t, raw_data(got) == raw_data(s), "%q was copied: %q", s, got)
	}
	free_all(context.temp_allocator)
}


@(test)
test_break_long_words_breaks_paths :: proc(t: ^testing.T) {
	Case :: struct {
		text, want: string,
	}
	cases := [?]Case {
		{"abcdefghijklmnopqrstuvwxyz", "abcdefghij\nklmnopqrst\nuvwxyz"},
		{"see C:/a/very/long/path ok", "see C:/a/very/\nlong/path ok"},
		{"first\nC:/a/very/long/path", "first\nC:/a/very/\nlong/path"},
		{"ends with a space abcdefghijkl ", "ends with a space abcdefghij\nkl "},
		{"héllöwörld€€", "héllöwörld\n€€"},
	}

	for c in cases {
		got := break_long_words(c.text, TEN_CHARS, FONT_SIZE_SMALL)
		testing.expectf(t, got == c.want, "%q: got %q, want %q", c.text, got, c.want)

		// Every word now fits, and nothing but line breaks was added
		for word in strings.fields(got, context.temp_allocator) {
			fits := gfx.text_width(&gfx.text_system, .Body, FONT_SIZE_SMALL, word) <= TEN_CHARS
			testing.expectf(t, fits, "%q: %q is too wide", c.text, word)
		}
		testing.expect(t, strings.count(got, "\n") > strings.count(c.text, "\n"))
		got_joined, _ := strings.replace_all(got, "\n", "", context.temp_allocator)
		text_joined, _ := strings.replace_all(c.text, "\n", "", context.temp_allocator)
		testing.expectf(t, got_joined == text_joined, "%q: text changed", c.text)
	}
	free_all(context.temp_allocator)
}
