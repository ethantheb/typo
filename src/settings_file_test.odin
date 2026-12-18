package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "gfx"
import "langs"

// Settings files edited in place: a change writes only what it changed, into
// the file as it is; nothing is written to a file that doesn't parse, and a
// project's settings never reach another project's file. Tests don't start
// the config thread, so its jobs run at once


// settings.toml with a syntax error: a toggle (the shelf's pinned switch)
// leaves it as it is, keybindings and server tables included, and says why.
// Once it is fixed and read again, a toggle writes that one key
@(test)
test_broken_settings_not_overwritten :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("broken-settings")
	defer os.remove_all(dir)

	broken := `[keybindings]
save = "F2"

[lsp.ty]
path = "C:/tools/ty.exe"

[appearance]
theme = "one-light"
font_size = = 3
`
	path := write_in(dir, "settings.toml", broken)
	saved := user_fixture(path)
	defer user_fixture_end(saved)

	unsaved := strings.contains(g.settings.error, "line 9") &&
	           strings.contains(g.settings.error, NOT_SAVED)
	testing.expectf(t, unsaved, "the problem shown: %q", g.settings.error)

	// A toggle: in effect, not written, said in a notice
	persist_set_wanted(true)
	testing.expect_value(t, g.settings.terminal_backend, "herdr")
	testing.expect_value(t, read_in(dir, "settings.toml"), broken)
	testing.expect(t, strings.contains(g.settings.error, NOT_SAVED), "still said")
	testing.expect(t, g.dialog.open, "said in a notice")
	dialog_close()

	// Fixed by hand and read again: the toggle writes its key alone
	fixed := `# mine
[keybindings]
save = "F2"

[lsp.ty]
path = "C:/tools/ty.exe"

[appearance]
theme = "one-light"
`
	write_in(dir, "settings.toml", fixed)
	settings_load(&g.settings)
	testing.expect_value(t, g.settings.error, "")
	testing.expect_value(t, g.settings.terminal_backend, "local")

	persist_set_wanted(true)
	toggled := "\n[terminal]\nbackend = \"herdr\"\n"
	want := strings.concatenate({fixed, toggled}, context.temp_allocator)
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
}


// A change writes its key in place: comments, the alignment, keys and tables
// typo doesn't know (a newer typo's) and a server's unknown key stay
@(test)
test_unknown_keys_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("unknown-keys")
	defer os.remove_all(dir)

	text := `# typo settings, by hand
[appearance]
theme         = "one-light"   # light for the day
newer_setting = true

[lsp.ty]
path       = "C:/tools/ty.exe"
newer_flag = "kept"

[from_a_newer_typo]
x = [1, 2]
`
	path := write_in(dir, "settings.toml", text)
	saved := user_fixture(path)
	defer user_fixture_end(saved)

	// The theme and a server's switch, as the settings window changes them
	set_string(&g.settings.user.theme, "typo-light")
	ty := langs.find_server_override(g.settings.servers[:], "ty")
	if !testing.expect(t, ty != nil) do return
	ty.enabled = false
	settings_changed()

	want := `# typo settings, by hand
[appearance]
theme         = "typo-light"   # light for the day
newer_setting = true

[lsp.ty]
path       = "C:/tools/ty.exe"
newer_flag = "kept"
enabled    = false

[from_a_newer_typo]
x = [1, 2]
`
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
}


// Without settings.toml nothing is written until a change, and then only
// that; a value put back to its default is taken out. Reset all takes out
// every key typo knows, the defaults an older typo wrote too, and leaves the
// rest
@(test)
test_defaults_not_written :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("defaults")
	defer os.remove_all(dir)

	path := in_dir(dir, "settings.toml")
	saved := user_fixture(path)
	defer user_fixture_end(saved)

	settings_changed()
	testing.expect(t, !os.exists(path), "nothing to write")

	// One change: that alone
	g.settings.user.recent_files = 9
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), "[general]\nrecent_files = 9\n")

	// Back to its default: taken out
	setting_reset(&g.settings.user, .Recent_Files)
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), "")
	testing.expect_value(t, g.settings.error, "")

	// Reset all, from a file an older typo wrote with defaults in it
	older := `# kept
[general]
restore_session = true
recent_files    = 7
newer           = 1

[keybindings]
save = "Ctrl+S"
`
	write_in(dir, "settings.toml", older)
	settings_load(&g.settings)
	settings_file_reset_all(&g.settings)
	settings_reset_all(&g.settings)
	settings_changed()
	reset := "# kept\n[general]\nnewer           = 1\n"
	testing.expect_value(t, read_in(dir, "settings.toml"), reset)
}


// settings.toml deleted while typo runs: the user's settings are the defaults
// again, and a change writes only itself
@(test)
test_deleted_settings_back_to_defaults :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("deleted-settings")
	defer os.remove_all(dir)

	path := write_in(dir, "settings.toml", "[general]\nrecent_files = 9\n")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	testing.expect_value(t, g.settings.user.recent_files, 9)

	// Deleted, as the watcher reads it
	_ = os.remove(path)
	loaded := settings_read_file(path, .User)
	settings_file_read(.User_Settings, &loaded)
	testing.expect_value(t, g.settings.recent_files, SETTINGS[.Recent_Files].default.(int))

	g.settings.user.indent_size = 2
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), "[editing]\nindent_size = 2\n")
}


// A file whose [general] is a value: that is a problem, a change under it is
// left out, saying which key and the line, and changes elsewhere are written
@(test)
test_edit_left_out_others_made :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("edit-left-out")
	defer os.remove_all(dir)

	path := write_in(dir, "settings.toml", "# mine\ngeneral = 5\n")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	testing.expect_value(t, g.settings.error, "general must be a table, [general]")

	// Under it: left out, said
	g.settings.user.recent_files = 9
	settings_changed()
	named := strings.contains(g.settings.error, "general.recent_files") &&
	         strings.contains(g.settings.error, "line 2")
	testing.expectf(t, named, "the problem shown: %q", g.settings.error)
	testing.expect(t, g.dialog.open, "said in a notice")
	testing.expect_value(t, config_watched_time(.User_Settings), CONFIG_READ_AGAIN)
	dialog_close()

	// Elsewhere: written
	g.settings.user.indent_size = 2
	settings_changed()
	want := "# mine\ngeneral = 5\n\n[editing]\nindent_size = 2\n"
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
}


// Keys are edited where they are: a dotted key at the top, an inline table,
// a byte-order mark and CRLF line breaks stay; a value the user wrote equal
// to its default stays when another changes
@(test)
test_edits_where_keys_are :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("edit-shapes")
	defer os.remove_all(dir)

	default_theme := SETTINGS[.Theme].default.(string)
	text := strings.concatenate(
		{
			"\xEF\xBB\xBF# mine\r\n",
			"editing.indent_size = 3 # dotted\r\n",
			"general = { recent_files = 4 }\r\n",
			"[appearance]\r\n",
			"theme = \"", default_theme, "\" # the default, written\r\n",
		},
		context.temp_allocator,
	)
	path := write_in(dir, "settings.toml", text)
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	testing.expect_value(t, g.settings.error, "")

	g.settings.user.indent_size = 2
	g.settings.user.recent_files = 9
	settings_changed()

	want := strings.concatenate(
		{
			"\xEF\xBB\xBF# mine\r\n",
			"editing.indent_size = 2 # dotted\r\n",
			"general = { recent_files = 9 }\r\n",
			"[appearance]\r\n",
			"theme = \"", default_theme, "\" # the default, written\r\n",
		},
		context.temp_allocator,
	)
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
}


// Two windows on one settings.toml: each writes only what it changed, so
// neither undoes the other's change
@(test)
test_two_windows_keep_both :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("two-windows")
	defer os.remove_all(dir)
	path := write_in(dir, "settings.toml", "[appearance]\ntheme = \"one-light\"\n")

	a, b: Settings
	for s in ([]^Settings{&a, &b}) {
		settings_reset_all(s)
		s.path = strings.clone(path)
		settings_load(s)
	}
	defer settings_destroy(&a)
	defer settings_destroy(&b)

	set_string(&a.user.theme, "typo-light")
	settings_save(&a)
	b.user.font_size = 18
	settings_save(&b)

	want := "[appearance]\ntheme = \"typo-light\"\neditor_font_size = 18\n"
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
}


// Project A's settings don't carry over to project B when B's file doesn't
// parse, and pinning or a Project-scope change there leaves B's file as it
// is; once B's file is fixed and read again, a pin is written into it
@(test)
test_project_settings_stay_in_their_project :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	a_root := temp_project("layer-a")
	b_root := temp_project("layer-b")
	defer os.remove_all(a_root)
	defer os.remove_all(b_root)

	write_in(in_dir(a_root, PROJECT_DIR), PROJECT_SETTINGS, "[appearance]\ntheme = \"one-light\"\n")
	b_text := "[general]\nrecent_files = 2\nbroken =\n"
	b_path := write_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS, b_text)
	saved_theme := gfx.theme
	defer close_layer_test(saved_theme)

	// A's theme in effect, then B's file unreadable: the user's again
	open_project(a_root)
	testing.expect_value(t, g.settings.theme, "one-light")
	project_leave()
	open_project(b_root)
	testing.expect_value(t, g.settings.theme, g.settings.user.theme)
	testing.expect(t, .Theme not_in g.settings.project.set, "A's layer is gone")
	testing.expect(t, strings.contains(g.settings.project_error, NOT_SAVED))

	// A pin: refused, saying why; B's file as it was
	project_pin(write_in(b_root, "b.txt", "b\n"))
	testing.expect_value(t, len(g.project.pinned), 0)
	testing.expect(t, g.dialog.open, "the refusal is shown")
	dialog_close()
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), b_text)

	// A Project-scope change: in effect, not written
	g.settings.project.set += {.Theme}
	set_string(&g.settings.project.values.theme, "typo-light")
	project_settings_changed()
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), b_text)

	// Fixed and read again (as the watcher does): a pin is written into it
	fixed := "[general]\nrecent_files = 2\n"
	write_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS, fixed)
	loaded := settings_read_file(b_path, .Project)
	settings_file_read(.Project_Settings, &loaded)
	testing.expect_value(t, g.settings.project_error, "")

	project_pin(in_dir(b_root, "b.txt"))
	want := "[general]\nrecent_files = 2\n\n[project]\npinned = [\n\t\"b.txt\",\n]\n"
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), want)
}


// Closes what a test of projects' layers opened, the project's layer with it
@(private)
close_layer_test :: proc(theme: gfx.Theme) {
	gfx.theme = theme
	dialog_close()
	settings_clear_project(&g.settings)
	set_string(&g.settings.project_error, "")
	settings_file_destroy(&g.settings.files[.Project])
	close_test_project()
}


// What user_fixture replaced, to put back
@(private)
User_Fixture :: struct {
	settings: Settings,
	theme:    gfx.Theme,
}


// g.settings on a settings file of the test's own, read as at startup and
// watched
@(private)
user_fixture :: proc(path: string) -> User_Fixture {
	saved := User_Fixture{g.settings, gfx.theme}

	g.settings = {}
	settings_reset_all(&g.settings)
	g.settings.path = strings.clone(path)
	settings_load(&g.settings)
	mtime, _ := os.last_write_time_by_name(path)
	config_watch(.User_Settings, path, mtime)
	return saved
}


@(private)
user_fixture_end :: proc(saved: User_Fixture) {
	dialog_close()
	settings_destroy(&g.settings)
	config_destroy()
	lsp_destroy()

	g.settings = saved.settings
	gfx.theme = saved.theme
}
