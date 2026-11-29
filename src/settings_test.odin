package editor

import "core:strings"
import "core:testing"

// Settings layers: what a project's .typo/settings.toml may set. A project's
// settings travel with its repository, so nothing in them may run a program


// A project file setting the shell gets a problem, and its value isn't taken
@(test)
test_project_cannot_set_the_shell :: proc(t: ^testing.T) {
	text := "[terminal]\nshell = \"calc.exe\"\n[font]\nsize = 18\n"
	l := settings_parse(text, .Project)
	defer loaded_settings_destroy(&l)

	testing.expect(t, l.read)
	testing.expect(t, .Terminal_Shell not_in l.set, "the project's shell was taken")
	testing.expect(t, .Font_Size in l.set, "an ordinary setting wasn't taken")
	testing.expect(t, strings.contains(l.problems, "terminal.shell"))
}


// Every setting a project could use to name something to run is the user's
// only: free text (a string with no list of choices, not picked from a list)
// has to say whether a project may set it
@(test)
test_free_text_settings_are_users_only :: proc(t: ^testing.T) {
	for info, x in SETTINGS {
		_, is_string := info.default.(string)
		free_text := is_string && info.choices == nil && !info.picker
		if !free_text do continue

		testing.expectf(t, info.user_only, "%v is free text a project could set", x)
	}
}


// A setting that moved to another section is still read where it was, and
// the new place wins when both are there
@(test)
test_moved_settings_read_from_old_place :: proc(t: ^testing.T) {
	old := "[appearance]\nsmooth_scroll = false\nscroll_lines = 7\n" +
	       "[terminal]\ntouchpad_speed = 2.5\n"
	l := settings_parse(old, .User)
	defer loaded_settings_destroy(&l)

	testing.expect_value(t, l.values.smooth_scroll, false)
	testing.expect_value(t, l.values.scroll_lines, 7)
	testing.expect_value(t, l.values.terminal_touchpad, 2.5)
	testing.expect_value(t, l.problems, "")

	both := "[appearance]\nscroll_lines = 7\n[scrolling]\nlines = 9\n"
	l2 := settings_parse(both, .User)
	defer loaded_settings_destroy(&l2)
	testing.expect_value(t, l2.values.scroll_lines, 9)
}


// Every section has a key and a title, and the settings a section lists are
// next to each other in Setting (the order the window and the file show them)
@(test)
test_settings_grouped_by_section :: proc(t: ^testing.T) {
	for section in Section {
		testing.expectf(t, SECTION_KEYS[section] != "", "%v has no key", section)
		testing.expectf(t, SECTION_TITLES[section] != "", "%v has no title", section)
	}

	last := min(Section)
	for info, x in SETTINGS {
		testing.expectf(t, info.section >= last, "%v is out of its section's place", x)
		last = info.section
	}
}
