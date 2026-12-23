package editor

import "core:strings"
import "core:testing"

// Settings layers: what a project's .typo/settings.toml may set. A project's
// settings travel with its repository, so nothing in them may run a program


// A project file setting the shell gets a problem, and its value isn't taken
@(test)
test_project_cannot_set_the_shell :: proc(t: ^testing.T) {
	text := "[terminal]\nshell = \"calc.exe\"\n[appearance]\neditor_font_size = 18\n"
	l := settings_parse(text, .Project)
	defer loaded_settings_destroy(&l)

	testing.expect(t, l.read)
	testing.expect(t, .Terminal_Shell not_in l.set, "the project's shell was taken")
	testing.expect(t, .Font_Size in l.set, "an ordinary setting wasn't taken")
	testing.expect(t, strings.contains(l.problems, "terminal.shell"))
}


// A shell whose program is a path that isn't absolute would be read from
// typo's current folder (the system folder): a problem, and not taken. A name
// on PATH and an absolute path, quoted or with spaces, are
@(test)
test_relative_shell_is_a_problem :: proc(t: ^testing.T) {
	relative := []string{`bin\sh.exe -l`, `".\my shell.cmd"`, "./zsh"}
	for shell in relative {
		text := strings.concatenate({"[terminal]\nshell = '", shell, "'\n"}, context.temp_allocator)
		l := settings_parse(text, .User)
		testing.expectf(t, l.values.terminal_shell == "", "%s was taken", shell)
		testing.expect_value(t, l.problems, SHELL_PATH_PROBLEM)
		loaded_settings_destroy(&l)
	}

	taken := []string{"zsh -l", "/bin/zsh"}
	when ODIN_OS == .Windows {
		taken = {
			"pwsh -NoLogo",
			`"C:\Program Files\Git\bin\bash.exe" --login`,
			`C:\Program Files\PowerShell\7\pwsh.exe`,
		}
	}
	for shell in taken {
		text := strings.concatenate({"[terminal]\nshell = '", shell, "'\n"}, context.temp_allocator)
		l := settings_parse(text, .User)
		testing.expect_value(t, l.values.terminal_shell, shell)
		testing.expect_value(t, l.problems, "")
		loaded_settings_destroy(&l)
	}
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


// The editor font's settings moved from [font] to [appearance]: a file that
// still has [font] keeps its font, a problem there names the place it was read
// from, and the new place wins when both are there
@(test)
test_font_settings_read_from_old_section :: proc(t: ^testing.T) {
	old := "[font]\nfamily = \"Cascadia Code\"\nsize = 18\nweight = 300\n" +
	       "line_height = 1.6\nletter_spacing = 0.5\n"
	l := settings_parse(old, .User)
	defer loaded_settings_destroy(&l)

	testing.expect_value(t, l.values.font_family, "Cascadia Code")
	testing.expect_value(t, l.values.font_size, 18)
	testing.expect_value(t, l.values.font_weight, 300)
	testing.expect_value(t, l.values.line_height, 1.6)
	testing.expect_value(t, l.values.letter_spacing, 0.5)
	testing.expect_value(t, l.problems, "")

	// A project's file too
	project := settings_parse("[font]\nsize = 13\n", .Project)
	defer loaded_settings_destroy(&project)
	testing.expect(t, .Font_Size in project.set, "a project's old [font] size wasn't taken")

	// A bad value, reported where it is
	bad := settings_parse("[font]\nsize = 99\n", .User)
	defer loaded_settings_destroy(&bad)
	testing.expect(t, strings.contains(bad.problems, "font.size"), bad.problems)

	both := "[font]\nsize = 18\n[appearance]\neditor_font_size = 20\n"
	l2 := settings_parse(both, .User)
	defer loaded_settings_destroy(&l2)
	testing.expect_value(t, l2.values.font_size, 20)
	testing.expect_value(t, setting_path(.Font_Size), "appearance.editor_font_size")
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


// A repository's settings nested deep enough to overflow the stack are a
// problem naming the line, as any file that doesn't parse, and none are taken
@(test)
test_settings_nested_too_deep :: proc(t: ^testing.T) {
	arrays := strings.repeat("[", 100_000, context.temp_allocator)
	text := strings.concatenate(
		{"[appearance]\neditor_font_size = 20\nx = ", arrays},
		context.temp_allocator,
	)
	l := settings_parse(text, .Project)
	defer loaded_settings_destroy(&l)
	testing.expect(t, strings.contains(l.problems, "line 3"), l.problems)
	testing.expect(t, strings.contains(l.problems, "nested too deep"), l.problems)
	testing.expect(t, .Font_Size not_in l.set)
}


// Every setting shown says what it does in a line or two of its row
@(test)
test_setting_descriptions_are_short :: proc(t: ^testing.T) {
	LONGEST :: 110
	for info, x in SETTINGS {
		if info.name == "" do continue

		n := len(info.description)
		testing.expectf(t, n > 0 && n <= LONGEST, "%v's description has %d characters", x, n)
	}
}
