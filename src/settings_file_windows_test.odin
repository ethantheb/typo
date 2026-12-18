package editor

import "core:os"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import "core:testing"

import "gfx"


// A project's settings file another program holds locked while the project
// opens: the last project's settings don't carry over, and pinning doesn't
// write over it, even once the lock is gone, until it is read again (at the
// watcher's next look); then a pin is written into it
@(test)
test_locked_project_settings :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	a_root := temp_project("locked-a")
	b_root := temp_project("locked-b")
	defer os.remove_all(a_root)
	defer os.remove_all(b_root)

	write_in(in_dir(a_root, PROJECT_DIR), PROJECT_SETTINGS, "[appearance]\ntheme = \"one-light\"\n")
	b_text := "[project]\npinned = [\n\t\"kept.txt\",\n]\n"
	b_path := write_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS, b_text)
	write_in(b_root, "kept.txt", "k\n")
	saved_theme := gfx.theme
	defer close_layer_test(saved_theme)

	open_project(a_root)
	testing.expect_value(t, g.settings.theme, "one-light")
	project_leave()

	// B's file held while it is read
	lock := lock_file(b_path)
	testing.expect(t, lock != win32.INVALID_HANDLE_VALUE, "locked")
	open_project(b_root)
	win32.CloseHandle(lock)

	testing.expect_value(t, g.settings.theme, g.settings.user.theme)
	testing.expect(t, strings.contains(g.settings.project_error, "could not read"))

	// A pin: refused; B's pins as they were
	new_pin := write_in(b_root, "new.txt", "n\n")
	project_pin(new_pin)
	testing.expect(t, g.dialog.open, "the refusal is shown")
	dialog_close()
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), b_text)

	// Read again as the watcher's next look does: a pin then joins B's
	testing.expect_value(t, config_watched_time(.Project_Settings), CONFIG_READ_AGAIN)
	loaded := settings_read_file(b_path, .Project)
	settings_file_read(.Project_Settings, &loaded)
	testing.expect_value(t, g.settings.project_error, "")
	project_pin(new_pin)
	want := "[project]\npinned = [\n\t\"kept.txt\",\n\t\"new.txt\",\n]\n"
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), want)
}


// settings.toml held by another program when changes are saved: they are
// kept, said once, joined by the changes after them, and written in the
// order made once the file is let go
@(test)
test_locked_settings_edit_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("locked-settings")
	defer os.remove_all(dir)

	text := "[appearance]\ntheme = \"one-light\"\n"
	path := write_in(dir, "settings.toml", text)
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	// A toggle while it is held: kept, said
	lock := lock_file(path)
	testing.expect(t, lock != win32.INVALID_HANDLE_VALUE, "locked")
	persist_set_wanted(true)
	testing.expect(t, pump(3000, user_pending), "kept to be tried again")
	testing.expect(t, strings.contains(g.settings.error, "could not read"), g.settings.error)
	testing.expect(t, g.dialog.open, "said in a notice")
	dialog_close()

	// More changes, one taking back the first: they join it, not said again
	g.settings.user.indent_size = 2
	settings_changed()
	persist_set_wanted(false)
	pump(600)
	testing.expect(t, !g.dialog.open, "said once")
	testing.expect_value(t, config_writing(.User_Settings), 1)

	// Let go: written in order, and typo has what the file says
	win32.CloseHandle(lock)
	testing.expect(t, pump(5000, user_saved), "written")
	want := "[appearance]\ntheme = \"one-light\"\n\n[editing]\nindent_size = 2\n"
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
	testing.expect(t, pump(2000, nothing_writing), "nothing waits")
	testing.expect_value(t, g.settings.terminal_backend, "local")
	testing.expect_value(t, g.settings.user.indent_size, 2)
}


// settings.toml held by another program when typo starts: what typo has
// isn't what the file says, so a change isn't written even once the file is
// let go, as a list written from it (plugins turned off) would replace the
// file's. Once read, a change joins the file's list
@(test)
test_unread_settings_not_edited :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("unread-settings")
	defer os.remove_all(dir)

	text := "[plugins]\ndisabled = [\"a\"]\n"
	path := write_in(dir, "settings.toml", text)
	lock := lock_file(path)
	testing.expect(t, lock != win32.INVALID_HANDLE_VALUE, "locked")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	win32.CloseHandle(lock)
	testing.expect(t, strings.contains(g.settings.error, NOT_SAVED), g.settings.error)

	// A plugin turned off: in effect, not written, said
	plugin_set_disabled(&g.settings.plugins, "b", true)
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), text)
	testing.expect(t, g.dialog.open, "said in a notice")
	dialog_close()

	// Read: then a plugin turned off joins the file's
	settings_load(&g.settings)
	testing.expect_value(t, g.settings.error, "")
	plugin_set_disabled(&g.settings.plugins, "b", true)
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), "[plugins]\ndisabled = [\"a\", \"b\"]\n")
}


// Opens a file shared with no one, as a program holding it locked does
@(private = "file")
lock_file :: proc(path: string) -> win32.HANDLE {
	return win32.CreateFileW(
		win32.utf8_to_wstring(path),
		win32.GENERIC_READ,
		0,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
}
