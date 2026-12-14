package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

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


// Narrower than one character: a piece a character, each kept whole
@(test)
test_break_long_words_keeps_characters_whole :: proc(t: ^testing.T) {
	cases := [?]string{"日本語", "€a€", "ab"}
	for s in cases {
		got := break_long_words(s, 1, FONT_SIZE_SMALL)
		testing.expectf(t, utf8.valid_string(got), "%q: broke a character: %q", s, got)

		joined, _ := strings.replace_all(got, "\n", "", context.temp_allocator)
		testing.expectf(t, joined == s, "%q: text changed: %q", s, got)
		pieces := strings.count(got, "\n") + 1
		testing.expectf(t, pieces == utf8.rune_count(s), "%q: %d pieces", s, pieces)
	}
	free_all(context.temp_allocator)
}


// A dialog's button labels outlive the frame that showed it, as the delete
// dialog's "Move to Recycle Bin" (a temp string) must
@(test)
test_dialog_keeps_its_labels :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	testing.expect(t, !g.dialog.open)

	label := fmt.tprintf("Move to %s", TRASH_NAME)
	buttons := []Dialog_Button{{label, .Danger}, {"Cancel", .Normal}}
	dialog_show("Delete?", "It goes.", .Trash, buttons, 0, 1, Notice{})
	free_all(context.temp_allocator)

	// The next frame's temp strings take the freed memory
	_ = fmt.tprintf("%s", strings.repeat("x", 64, context.temp_allocator))
	want := fmt.tprintf("Move to %s", TRASH_NAME)
	testing.expect_value(t, g.dialog.buttons[0].label, want)
	testing.expect_value(t, g.dialog.buttons[1].label, "Cancel")

	dialog_close()
	free_all(context.temp_allocator)
}
