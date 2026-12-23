package gfx

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import ttf "../../vendor/sdl3/ttf"

@(private = "file")
Font_Step :: enum {
	Started,
	Opened,
	Closed,
}


// FreeType keeps a library's open faces in a list, which SDL_ttf locks only to
// open one: a font closed while another thread opens one would corrupt it. So
// both wait for font_lock
@(test)
test_fonts_open_and_close_in_turn :: proc(t: ^testing.T) {
	if !testing.expect(t, ttf.Init()) do return
	defer ttf.Quit()

	step: Font_Step // atomic
	sync.lock(&font_lock)
	th := thread.create_and_start_with_poly_data(&step, open_and_close)
	time.sleep(50 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&step), Font_Step.Started)

	// Opened, then held before it closes
	sync.unlock(&font_lock)
	for sync.atomic_load(&step) != .Opened do time.sleep(time.Millisecond)
	sync.lock(&font_lock)
	time.sleep(150 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&step), Font_Step.Opened)

	sync.unlock(&font_lock)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, step, Font_Step.Closed)
}


@(private = "file")
open_and_close :: proc(step: ^Font_Step) {
	font := open_font({data = ICON_FONT_DATA}, 12, .Unhinted, 0)
	sync.atomic_store(step, .Opened)

	// Time for the test to take the lock
	time.sleep(100 * time.Millisecond)
	if font != nil do close_font(font)
	sync.atomic_store(step, .Closed)
}
