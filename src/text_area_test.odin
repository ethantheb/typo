package editor

import "core:strings"
import "core:sync"
import "core:testing"

import sdl "../vendor/sdl3"
import "textedit"

// The text area's sideways scroll: only while a line is wider than the box.
// Without a text engine (unit tests) every character is half the font size wide


// Each character's width
@(private = "file")
CHAR_W :: f32(TEXT_AREA_SIZE) / 2


// A box `chars` characters wide (plus the caret's room), as last frame laid it out
@(private = "file")
area_box :: proc(ta: ^Text_Area, chars: int) {
	ta.view = {0, 0, f32(chars) * CHAR_W + FIELD_CARET_WIDTH, 5 * text_area_line_height()}
}


@(private = "file")
type_text :: proc(ta: ^Text_Area, text: string) {
	event: sdl.Event
	event.type = .TEXT_INPUT
	event.text.text = strings.clone_to_cstring(text, context.temp_allocator)
	text_area_event(ta, &event)
}


@(private = "file")
press_enter :: proc(ta: ^Text_Area) {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = sdl.K_RETURN
	text_area_event(ta, &event)
}


@(private = "file")
backspace :: proc(ta: ^Text_Area) {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = sdl.K_BACKSPACE
	text_area_event(ta, &event)
}


// A frame of the box: its scroll, as text_area does it
@(private = "file")
area_frame :: proc(ta: ^Text_Area) {
	textedit.take_changes(ta)
	text_area_scroll(ta)
}


@(private = "file")
press_key :: proc(ta: ^Text_Area, key: sdl.Keycode) {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = key
	text_area_event(ta, &event)
}


// With `wrap`, typing past the box's edge breaks the line after a space onto
// another row (a word wider than the box at the edge) instead of scrolling
// sideways; the box grows by rows, Up and Down move by rows, and a press past
// a wrapped row's end stays on it
@(test)
test_text_area_wraps :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)
	ta.wrap = true

	// Typed into a box ten characters wide
	area_box(&ta, 10)
	area_frame(&ta)
	type_text(&ta, "aaaa bbbb cccc")
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 0)

	rows := area_rows(&ta)
	if testing.expect_value(t, len(rows), 2) {
		testing.expect_value(t, rows[0], Area_Row{0, 0, 10, false})
		testing.expect_value(t, rows[1], Area_Row{0, 10, 14, true})
	}

	// Up and Down by rows, keeping the column
	press_key(&ta, sdl.K_UP)
	testing.expect_value(t, ta.sels[0].head, 4)
	press_key(&ta, sdl.K_DOWN)
	testing.expect_value(t, ta.sels[0].head, 14)

	// A press past the first row's end stays on it
	at := ta.kind.offset_at(&ta, {12 * CHAR_W, text_area_line_height() / 2})
	testing.expect_value(t, at, 9)

	// A word wider than the box, at the edge; the box grows by rows
	press_enter(&ta)
	type_text(&ta, strings.repeat("x", 25, context.temp_allocator))
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 0)
	testing.expect_value(t, len(area_rows(&ta)), 5)
	five := 5 * text_area_line_height() + 2 * TEXT_AREA_PADDING
	testing.expect_value(t, text_area_height(&ta), five)
	free_all(context.temp_allocator)
}


// With `wrap`, Home and End go to the row's ends (End before the space the
// row broke after, or its last character at an edge, so the caret stays on
// the row), and pressed again to the line's
@(test)
test_text_area_home_end_by_rows :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)
	ta.wrap = true
	area_box(&ta, 10)
	area_frame(&ta)

	// Rows "aaaa bbbb " and "cccc"; the caret at the end
	type_text(&ta, "aaaa bbbb cccc")
	area_frame(&ta)

	// Home: the second row's start, then the line's
	press_key(&ta, sdl.K_HOME)
	testing.expect_value(t, ta.sels[0].head, 10)
	press_key(&ta, sdl.K_HOME)
	testing.expect_value(t, ta.sels[0].head, 0)

	// End: before the first row's space, then the line's end
	press_key(&ta, sdl.K_END)
	testing.expect_value(t, ta.sels[0].head, 9)
	press_key(&ta, sdl.K_END)
	testing.expect_value(t, ta.sels[0].head, 14)

	// A row cut at the edge: End before its last character
	press_enter(&ta)
	type_text(&ta, strings.repeat("x", 15, context.temp_allocator))
	area_frame(&ta)
	press_key(&ta, sdl.K_UP)
	press_key(&ta, sdl.K_HOME)
	testing.expect_value(t, ta.sels[0].head, 15)
	press_key(&ta, sdl.K_END)
	testing.expect_value(t, ta.sels[0].head, 24)

	// On a line's last row, the line's end at once
	press_key(&ta, sdl.K_DOWN)
	press_key(&ta, sdl.K_END)
	testing.expect_value(t, ta.sels[0].head, 30)
	free_all(context.temp_allocator)
}


// Text set from outside reads from the start, even in a box narrower than its
// lines and with its caret at the end
@(test)
test_text_area_set_shows_the_start :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)

	area_box(&ta, 10)
	area_frame(&ta)
	text_area_set(&ta, "Draft the commit message\n\nIts body, a longer line than the box")
	for _ in 0 ..< 3 do area_frame(&ta)

	testing.expect_value(t, ta.scroll_x, 0)
	testing.expect_value(t, ta.scroll_y, 0)
	testing.expect_value(t, ta.sels[0].head, len(text_area_string(&ta)))
	free_all(context.temp_allocator)
}


// Typing past a narrow box's edge scrolls sideways; once the box is wide enough
// for every line, or the long line is gone, the text shows from the start
@(test)
test_text_area_scrolls_sideways_only_when_wider :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)

	// Typed into a box ten characters wide
	area_box(&ta, 10)
	area_frame(&ta)
	type_text(&ta, "Short")
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 0)

	press_enter(&ta)
	type_text(&ta, "A line of twenty chr")
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 10 * CHAR_W)

	// The box widens to the widest line, then past it
	area_box(&ta, 15)
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 5 * CHAR_W)

	area_box(&ta, 40)
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 0)

	// Narrow again: scrolled to the caret, then the long line is deleted
	area_box(&ta, 10)
	type_text(&ta, "!")
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 11 * CHAR_W)

	for _ in 0 ..< 21 do backspace(&ta)
	area_frame(&ta)
	testing.expect_value(t, ta.scroll_x, 0)
	testing.expect_value(t, text_area_string(&ta), "Short\n")
	free_all(context.temp_allocator)
}


// The box doesn't close pairs, so Backspace between brackets typed there
// deletes only the opener
@(test)
test_text_area_backspace_in_brackets :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)

	typed := "fix()"
	for i in 0 ..< len(typed) do type_text(&ta, typed[i:][:1])
	press_key(&ta, sdl.K_LEFT)
	backspace(&ta)
	testing.expect_value(t, text_area_string(&ta), "fix)")
	free_all(context.temp_allocator)
}
