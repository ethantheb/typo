package editor

import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

import sdl "../vendor/sdl3"

// The command palette, its keys replayed through the finder's handler: what it
// lists with no pane focused, typing and Enter running a command, the command
// run coming first next time, and its own chord or Esc closing it


@(test)
test_command_palette_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_visible := g.sidebar_visible
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.sidebar_visible = saved_visible
		g.panes.focused = saved_focus
		finder_destroy()
		g.finder = {}
		state_destroy()
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	g.panes.focused = nil

	// With no pane: no commands on a pane or an editor's text, nor the palette
	f := &g.finder
	testing.expect(t, send_chord(.P, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT, palette_closed = true))
	testing.expect(t, f.open && f.source == .Commands)
	testing.expect_value(t, f.recent, 0)
	listed := f.commands[:]
	for cmd in ([]Command{.Save, .Copy, .Close_Pane, .Maximize_Pane, .Command_Palette}) {
		testing.expectf(t, !slice.contains(listed, cmd), "%v listed", cmd)
	}
	for cmd in ([]Command{.Toggle_Sidebar, .New_Terminal, .Open_Settings, .Restart_App}) {
		testing.expectf(t, slice.contains(listed, cmd), "%v not listed", cmd)
	}

	// By name, with no query
	sorted := slice.is_sorted_by(listed, proc(a, b: Command) -> bool {
		x := strings.to_lower(COMMANDS[a].name, context.temp_allocator)
		y := strings.to_lower(COMMANDS[b].name, context.temp_allocator)
		return x < y
	})
	testing.expect(t, sorted)

	// Typing narrows the list to the command
	for c in "sidebr" do testing.expect(t, send_text(c))
	query := line_edit_string(&f.query)
	for search_busy(&f.search) do search_step(&f.search, query)
	testing.expect(t, len(f.results) >= 1)
	if len(f.results) > 0 {
		testing.expect_value(t, f.commands[f.results[0].index], Command.Toggle_Sidebar)
	}

	// Enter closes the palette and runs it
	visible := g.sidebar_visible
	testing.expect(t, send_key(sdl.K_RETURN))
	testing.expect(t, !f.open)
	testing.expect(t, g.sidebar_visible != visible)

	// Next time it comes first, marked recent
	command_palette_toggle()
	testing.expect_value(t, f.recent, 1)
	testing.expect(t, len(f.commands) > 0 && f.commands[0] == .Toggle_Sidebar)
	testing.expect_value(t, len(f.commands), len(listed))

	// Its chord closes it; so does Esc
	testing.expect(t, send_chord(.P, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT))
	testing.expect(t, !f.open)
	command_palette_toggle()
	testing.expect(t, send_key(sdl.K_ESCAPE))
	testing.expect(t, !f.open)
	testing.expect_value(t, len(f.commands), 0)
}


@(private = "file")
send_text :: proc(c: rune) -> bool {
	event: sdl.Event
	event.type = .TEXT_INPUT
	text := strings.clone_to_cstring(string([]u8{u8(c)}), context.temp_allocator)
	event.text.text = text
	return finder_handle_event(&event)
}


@(private = "file")
send_key :: proc(key: sdl.Keycode) -> bool {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = key
	return finder_handle_event(&event)
}


// A shortcut, with the scancode the chords match on. With the palette closed,
// the chord goes where an unhandled key goes: run as a command
@(private = "file")
send_chord :: proc(scancode: sdl.Scancode, mod: sdl.Keymod, palette_closed := false) -> bool {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.scancode = scancode
	event.key.key = sdl.GetKeyFromScancode(scancode, {}, true)
	event.key.mod = mod
	if !palette_closed do return finder_handle_event(&event)

	cmd, bound := command_for_key(event.key)
	return bound && run_command(cmd)
}
