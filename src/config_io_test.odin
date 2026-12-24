package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "gfx"

// The config thread with settings files: typo's changes and other programs'
// writes, in either order, all end up in the file and in typo; a file that
// can't be read is read again less and less often; an edit that can't be
// written is kept until it can. These tests start the thread (config_init);
// their fixtures stop it


// Another window's change, seen by the watcher, while a change of typo's is
// asked for before that read lands: the read is dropped for the change, then
// done again once it is written, so typo has both
@(test)
test_outside_change_during_a_change :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("outside-during")
	defer os.remove_all(dir)

	path := write_in(dir, "settings.toml", "[appearance]\ntheme = \"one-light\"\n")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	// Another window's change, which the watcher sees and has read
	time.sleep(50 * time.Millisecond)
	other := "[appearance]\ntheme = \"one-light\"\n\n[general]\nrecent_files = 9\n"
	write_in(dir, "settings.toml", other)
	mtime, _ := os.last_write_time_by_name(path)
	seen := false
	start := time.tick_now()
	for time.tick_since(start) < 2 * time.Second {
		if config_watched_time(.User_Settings) == mtime {
			seen = true
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expect(t, seen, "the watcher saw the other window's change")

	// typo's change, before that read is taken
	g.settings.user.indent_size = 2
	settings_changed()
	testing.expect(t, pump(3000, has_recent_files_9), "the other window's change is read in")

	want := strings.concatenate({other, "\n[editing]\nindent_size = 2\n"}, context.temp_allocator)
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
	testing.expect_value(t, g.settings.user.indent_size, 2)
	expect_settled(t, path)
}


// Another window's change just before one of typo's, the watcher not having
// looked yet: typo's edit keeps it, and it is read in
@(test)
test_outside_change_before_a_change :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("outside-before")
	defer os.remove_all(dir)

	path := write_in(dir, "settings.toml", "[appearance]\ntheme = \"one-light\"\n")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	other := "[appearance]\ntheme = \"one-light\"\n\n[general]\nrecent_files = 9\n"
	write_in(dir, "settings.toml", other)
	g.settings.user.indent_size = 2
	settings_changed()
	testing.expect(t, pump(3000, has_recent_files_9), "the other window's change is read in")

	want := strings.concatenate({other, "\n[editing]\nindent_size = 2\n"}, context.temp_allocator)
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
	expect_settled(t, path)
}


// Changes made quickly land in the order made (joined while they wait), as
// typo's own: nothing is read back. Then the watcher looks at the file again,
// so another program's change is read in
@(test)
test_quick_changes_in_order :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("quick-changes")
	defer os.remove_all(dir)

	path := write_in(dir, "settings.toml", "# mine\n")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	g.settings.user.indent_size = 2
	settings_changed()
	g.settings.user.recent_files = 9
	settings_changed()
	setting_reset(&g.settings.user, .Indent_Size)
	settings_changed()
	testing.expect(t, pump(2000, nothing_writing), "written")

	want := "# mine\n\n[general]\nrecent_files = 9\n"
	testing.expect_value(t, read_in(dir, "settings.toml"), want)
	testing.expect_value(t, g.settings.error, "")
	expect_settled(t, path)

	// Another program's change
	write_in(dir, "settings.toml", "[general]\nrecent_files = 4\n")
	testing.expect(t, pump(2000, has_recent_files_4), "another program's change is read in")
}


// A change whose write fails (a file is where settings.toml's folder goes) is
// kept, said once, and written with the changes after it once it can be
@(test)
test_failed_write_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("failed-write")
	defer os.remove_all(dir)

	blocker := write_in(dir, "folder", "not a folder\n")
	path := in_dir(blocker, "settings.toml")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	// Not written: said, and kept, holding the file
	g.settings.user.recent_files = 9
	settings_changed()
	testing.expect(t, pump(2000, user_pending), "kept to be tried again")
	pending_shown := strings.contains(g.settings.error, "could not write")
	testing.expectf(t, pending_shown, "the problem shown: %q", g.settings.error)
	testing.expect(t, g.dialog.open, "said in a notice")
	testing.expect_value(t, config_writing(.User_Settings), 1)
	dialog_close()

	// Another change joins it, and is tried at once: not said again
	g.settings.user.indent_size = 2
	settings_changed()
	pump(700)
	testing.expect(t, !g.dialog.open, "said once")
	testing.expect_value(t, config_writing(.User_Settings), 1)

	// The way cleared: both written, in order, and typo has what the file says
	_ = os.remove(blocker)
	testing.expect(t, pump(5000, user_saved), "written")
	want := "[general]\nrecent_files = 9\n\n[editing]\nindent_size = 2\n"
	testing.expect_value(t, read_in(blocker, "settings.toml"), want)
	testing.expect_value(t, g.settings.error, "")
	testing.expect(t, pump(2000, nothing_writing), "nothing waits")
	testing.expect_value(t, g.settings.user.indent_size, 2)
}


// A settings file that can't be read (a folder is where it goes) is read
// again less and less often, and read in once it can be
@(test)
test_unreadable_settings_back_off :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("unreadable")
	defer os.remove_all(dir)

	path := in_dir(dir, "settings.toml")
	_ = os.make_directory(path)
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	testing.expect(t, strings.contains(g.settings.error, NOT_SAVED))
	config_watch(.User_Settings, path, CONFIG_READ_AGAIN) // as settings_init has it
	config_init()

	// Over 2.7 s: read at about 0.5, 1 and 2 s, not every 0.5 s
	pump(2700)
	fails := config_read_failures(.User_Settings)
	testing.expectf(t, fails >= 1 && fails <= 3, "reads failed: %d", fails)

	// A file there: read in
	_ = os.remove_all(path)
	write_in(dir, "settings.toml", "[general]\nrecent_files = 9\n")
	testing.expect(t, pump(6000, has_recent_files_9), "read in")
	testing.expect_value(t, g.settings.error, "")
	testing.expect_value(t, config_read_failures(.User_Settings), 0)
}


// The waits before trying again double from the watcher's period, up to
// CONFIG_RETRY_MAX
@(test)
test_retry_waits :: proc(t: ^testing.T) {
	testing.expect_value(t, retry_wait(1), CONFIG_POLL_MS * time.Millisecond)
	testing.expect_value(t, retry_wait(2), 2 * CONFIG_POLL_MS * time.Millisecond)
	testing.expect_value(t, retry_wait(3), 4 * CONFIG_POLL_MS * time.Millisecond)
	testing.expect_value(t, retry_wait(40), CONFIG_RETRY_MAX)
}


// Project A's pin still waiting when project B opens: A's file gets it, and
// B's file and layer stay B's
@(test)
test_project_switch_with_an_edit_waiting :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	a_root := temp_project("switch-a")
	b_root := temp_project("switch-b")
	defer os.remove_all(a_root)
	defer os.remove_all(b_root)

	a_text := "[appearance]\ntheme = \"one-light\"\n"
	write_in(in_dir(a_root, PROJECT_DIR), PROJECT_SETTINGS, a_text)
	b_text := "# b\n[general]\nrecent_files = 2\n"
	write_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS, b_text)
	pin := write_in(a_root, "a.txt", "a\n")
	saved_theme := gfx.theme
	defer close_layer_test(saved_theme)
	config_init()

	open_project(a_root)
	testing.expect(t, pump(2000, project_loaded), "A opened")
	testing.expect_value(t, g.settings.theme, "one-light")

	project_pin(pin)
	project_leave()
	open_project(b_root)
	testing.expect(t, pump(2000, project_loaded), "B opened")
	pump(500)

	testing.expect_value(t, g.settings.theme, g.settings.user.theme)
	testing.expect_value(t, read_in(in_dir(b_root, PROJECT_DIR), PROJECT_SETTINGS), b_text)
	a_file := read_in(in_dir(a_root, PROJECT_DIR), PROJECT_SETTINGS)
	testing.expectf(t, strings.contains(a_file, "a.txt"), "A's pin: %q", a_file)
	testing.expect_value(t, g.settings.project_error, "")
}


// Takes the config thread's results for `ms`, or until `done` says so;
// whether it did
@(private)
pump :: proc(ms: int, done: proc() -> bool = nil) -> bool {
	start := time.tick_now()
	limit := time.Duration(ms) * time.Millisecond
	for time.tick_since(start) < limit {
		config_frame()
		if done != nil && done() {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}

	config_frame()
	return done == nil || done()
}


// Nothing of typo's waits to be written to the file, and the watcher has its
// time as it is
@(private = "file")
expect_settled :: proc(t: ^testing.T, path: string, loc := #caller_location) {
	testing.expect_value(t, config_writing(.User_Settings), 0, loc = loc)
	mtime, _ := os.last_write_time_by_name(path)
	testing.expect_value(t, config_watched_time(.User_Settings), mtime, loc = loc)
}


@(private = "file")
has_recent_files_9 :: proc() -> bool {
	return g.settings.user.recent_files == 9
}


@(private = "file")
has_recent_files_4 :: proc() -> bool {
	return g.settings.user.recent_files == 4
}


@(private)
nothing_writing :: proc() -> bool {
	return config_writing(.User_Settings) == 0
}


@(private)
user_pending :: proc() -> bool {
	return g.settings.files[.User].pending
}


// An edit kept was written: nothing is pending, and its result came in
@(private)
user_saved :: proc() -> bool {
	return !g.settings.files[.User].pending && g.settings.error == ""
}


@(private = "file")
project_loaded :: proc() -> bool {
	return !project_loading()
}


// The settings' folder doesn't answer (it is on a computer that is gone): quitting
// waits a while only
@(test)
test_quit_with_config_stuck :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("config-stuck")
	defer os.remove_all(dir)
	path := write_in(dir, "settings.toml", "")
	saved := user_fixture(path)
	defer user_fixture_end(saved)
	config_init()

	sync.atomic_store(&config_hold, true)
	g.settings.user.indent_size = 2
	settings_changed()
	start := time.tick_now()
	config_destroy()
	took := time.tick_since(start)
	testing.expectf(t, took < 6 * time.Second, "typo quit after %v", took)

	// What is asked of it after waits, never done on the UI thread
	testing.expect(t, config_busy())
	settings_changed()
	testing.expect_value(t, read_in(dir, "settings.toml"), "")

	sync.atomic_store(&config_hold, false)
	config_destroy()
	testing.expect(t, strings.contains(read_in(dir, "settings.toml"), "indent_size = 2"))
}
