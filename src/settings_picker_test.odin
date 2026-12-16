package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import sdl "../vendor/sdl3"
import "gfx"

// The settings window's option lists (theme, fonts), their keys replayed
// through its event handler: moving through a list applies each option, and
// however the list closes (Esc, Enter, the window closing, quitting) the one
// shown stays, saved to the file of the layer being edited. Tests don't start
// the config thread, so the files are written at once


// Esc in the theme list keeps the theme it shows: written to settings.toml,
// or in Project scope to the project's .typo/settings.toml, the user's file
// as it was
@(test)
test_picker_esc_keeps_theme :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("picker-theme")
	defer os.remove_all(root)
	picker_fixture(root)
	defer picker_fixture_end()
	w := &g.settings_window

	// User scope: Down shows the next theme, Esc keeps it and goes back
	testing.expect(t, open_list(.Theme))
	first := strings.clone(g.settings.theme, context.temp_allocator)
	testing.expect(t, settings_key(sdl.K_DOWN))
	shown := strings.clone(g.settings.theme, context.temp_allocator)
	testing.expect(t, shown != first)
	testing.expect_value(t, gfx.theme, gfx.theme_by_name(shown))

	testing.expect(t, settings_key(sdl.K_ESCAPE))
	testing.expect(t, w.open && !w.picking)
	testing.expect_value(t, g.settings.theme, shown)
	user := settings_read_file(g.settings.path, .User)
	defer loaded_settings_destroy(&user)
	testing.expect_value(t, user.values.theme, shown)

	// Project scope: the next one again, in the project's file only
	w.scope = .Project
	testing.expect(t, open_list(.Theme))
	testing.expect(t, settings_key(sdl.K_DOWN))
	project_shown := strings.clone(g.settings.theme, context.temp_allocator)
	testing.expect(t, project_shown != shown)
	testing.expect(t, settings_key(sdl.K_ESCAPE))
	testing.expect_value(t, g.settings.theme, project_shown)

	project := settings_read_file(project_file(root, PROJECT_SETTINGS), .Project)
	defer loaded_settings_destroy(&project)
	testing.expect(t, .Theme in project.set)
	testing.expect_value(t, project.values.theme, project_shown)
	user_again := settings_read_file(g.settings.path, .User)
	defer loaded_settings_destroy(&user_again)
	testing.expect_value(t, user_again.values.theme, shown)
}


// A font list keeps what it shows too: the interface font after Esc, the
// editor font's size stepped below its list, the Markdown font when the
// window closes and when typo quits with the list open
@(test)
test_picker_esc_keeps_fonts :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("picker-fonts")
	defer os.remove_all(root)
	picker_fixture(root)
	defer picker_fixture_end()
	w := &g.settings_window

	// The interface font: the next one listed (the bundled ones come first)
	testing.expect(t, open_list(.Ui_Font))
	ui := strings.clone(g.settings.ui_font, context.temp_allocator)
	testing.expect(t, settings_key(sdl.K_DOWN))
	shown := strings.clone(g.settings.ui_font, context.temp_allocator)
	testing.expect(t, shown != ui)
	testing.expect(t, settings_key(sdl.K_ESCAPE))
	saved := settings_read_file(g.settings.path, .User)
	testing.expect_value(t, saved.values.ui_font, shown)
	loaded_settings_destroy(&saved)

	// The editor font's size: Tab to it below the list, Right steps it
	testing.expect(t, open_list(.Font_Family))
	size := g.settings.font_size
	testing.expect(t, settings_key(sdl.K_TAB))
	testing.expect(t, settings_key(sdl.K_RIGHT))
	testing.expect(t, g.settings.font_size > size)
	stepped := g.settings.font_size
	testing.expect(t, settings_key(sdl.K_ESCAPE))
	saved = settings_read_file(g.settings.path, .User)
	testing.expect_value(t, saved.values.font_size, stepped)
	loaded_settings_destroy(&saved)

	// The Markdown font: kept as the window closes (its shortcut)
	testing.expect(t, open_list(.Markdown_Font))
	testing.expect(t, settings_key(sdl.K_DOWN))
	markdown := strings.clone(g.settings.markdown_font, context.temp_allocator)
	settings_window_toggle()
	testing.expect(t, !w.open && !w.picking)
	saved = settings_read_file(g.settings.path, .User)
	testing.expect_value(t, saved.values.markdown_font, markdown)
	loaded_settings_destroy(&saved)

	// And as typo quits with the list open
	settings_window_toggle()
	testing.expect(t, open_list(.Markdown_Font))
	testing.expect(t, settings_key(sdl.K_DOWN))
	markdown = strings.clone(g.settings.markdown_font, context.temp_allocator)
	settings_picker_keep()
	saved = settings_read_file(g.settings.path, .User)
	testing.expect_value(t, saved.values.markdown_font, markdown)
	loaded_settings_destroy(&saved)
}


// The app's settings and theme while a test has its own
@(private = "file")
picker_saved: struct {
	settings: Settings,
	theme:    gfx.Theme,
}


// Settings of their own, in a file in the folder, the folder the project, and
// the settings window open on its list
@(private = "file")
picker_fixture :: proc(root: string) {
	picker_saved = {g.settings, gfx.theme}
	g.settings = {}
	settings_reset_all(&g.settings)
	g.settings.path = strings.clone(in_dir(root, "settings.toml"))
	set_string(&g.project.root, root)

	settings_window_toggle()
}


@(private = "file")
picker_fixture_end :: proc() {
	if g.settings_window.open do settings_window_toggle()
	settings_window_destroy()
	g.settings_window = {}

	gfx.fonts_destroy(&g.fonts) // the list's look for installed fonts
	project_destroy()
	settings_destroy(&g.settings)
	config_destroy()
	lsp_destroy()

	g.settings = picker_saved.settings
	gfx.theme = picker_saved.theme
}


// Enter on a setting's row, its list's only row, as the window lists them.
// Returns whether its list opened
@(private = "file")
open_list :: proc(x: Setting) -> bool {
	w := &g.settings_window
	clear(&w.items)
	append(&w.items, Setting_Item(x))
	w.focus = 0

	settings_key(sdl.K_RETURN)
	return w.picking && w.picker == x
}


@(private = "file")
settings_key :: proc(key: sdl.Keycode) -> bool {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = key
	return settings_window_handle_event(&event)
}
