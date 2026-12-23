package editor

import "core:sync"
import "core:testing"

import sdl "../vendor/sdl3"
import "gfx"


// The window first shows once the fallback fonts its text needs are open, so no
// character is blank in it, but doesn't wait for them for long
@(test)
test_window_waits_for_fallback_fonts :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ts := &gfx.text_system
	awaited := g.fonts_awaited
	defer g.fonts_awaited = awaited
	g.fonts_awaited = 0
	testing.expect(t, window_ready())

	// A set on its way
	set := gfx.Fallback_Set{size = 12}
	append(&ts.fallback_sets, &set)
	defer {
		delete(ts.fallback_sets)
		ts.fallback_sets = nil
	}
	testing.expect(t, !window_ready(), "shows with characters blank")
	set.ready = true
	testing.expect(t, window_ready())

	// One that takes too long
	set.ready = false
	testing.expect(t, !window_ready())
	g.fonts_awaited = 1
	for sdl.GetTicksNS() <= EDITOR_SHOW_WAIT + 1 do sdl.Delay(20)
	testing.expect(t, window_ready(), "never shows")
}
