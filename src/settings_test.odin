package editor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "core:time"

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
// only: free text (a string with no list of choices, not picked from a list),
// but for the rulers, which are only read as columns
@(test)
test_free_text_settings_are_users_only :: proc(t: ^testing.T) {
	for info, x in SETTINGS {
		_, is_string := info.default.(string)
		free_text := is_string && info.choices == nil && !info.picker
		if !free_text || x == .Rulers {
			continue
		}

		is_users := project_policy(x) == .Never
		testing.expectf(t, is_users, "%v is free text a project could set", x)
	}
}


// A project sets its rulers. Only columns are read of them, and only so many,
// as a file can hold any text there
@(test)
test_project_sets_rulers :: proc(t: ^testing.T) {
	l := project_file_with(.Rulers, `"80, 100"`)
	defer loaded_settings_destroy(&l)
	testing.expect_value(t, l.problems, "")
	testing.expect_value(t, l.values.rulers, "80, 100")

	columns, count := ruler_columns(l.values.rulers)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, columns[0], 80)
	testing.expect_value(t, columns[1], 100)

	columns, count = ruler_columns("x, -3, 0, , 72 ,1e9")
	testing.expect_value(t, count, 1)
	testing.expect_value(t, columns[0], 72)

	many := strings.repeat("80,", 100_000, context.temp_allocator)
	_, count = ruler_columns(many)
	testing.expect_value(t, count, RULERS_MAX)
	free_all(context.temp_allocator)
}


// Every setting in a project's file is taken or refused as its policy says
// (which each has: project_policy names them all), a refusal said
@(test)
test_project_policy_holds_for_every_setting :: proc(t: ^testing.T) {
	for info, x in SETTINGS {
		// Its default, as a file has it
		value: string
		switch v in info.default {
		case bool:   value = v ? "true" : "false"
		case int:    value = fmt.tprintf("%d", v)
		case f64:    value = fmt.tprintf("%f", v)
		case string: value = fmt.tprintf("%q", v)
		}
		l := project_file_with(x, value)
		defer loaded_settings_destroy(&l)

		taken := x in l.set
		said := strings.contains(l.problems, setting_path(x))
		switch project_policy(x) {
		case .Any:
			testing.expectf(t, taken && !said, "%v wasn't taken: %s", x, l.problems)
		case .Never:
			testing.expectf(t, !taken && said, "%v was taken", x)
		case .Only_Off:
			on := project_file_with(x, "true")
			defer loaded_settings_destroy(&on)
			off := project_file_with(x, "false")
			defer loaded_settings_destroy(&off)
			testing.expectf(t, x not_in on.set, "a project turned %v on", x)
			testing.expect(t, strings.contains(on.problems, setting_path(x)))
			testing.expectf(t, x in off.set, "a project couldn't turn %v off", x)
			testing.expect_value(t, off.problems, "")
		}
	}

	// What starts programs or outlives the window
	never := []Setting{.Terminal_Shell, .Terminal_Backend, .Ask_Above_Mb, .Show_Fps, .Agent_Run}
	for x in never {
		testing.expect_value(t, project_policy(x), Project_Policy.Never)
	}
	testing.expect_value(t, project_policy(.Lsp_Enabled), Project_Policy.Only_Off)
	testing.expect_value(t, project_policy(.Keep_Unsaved), Project_Policy.Only_Off)
}


@(private = "file")
project_file_with :: proc(x: Setting, value: string) -> Loaded_Settings {
	info := SETTINGS[x]
	text := fmt.tprintf("[%s]\n%s = %s\n", SECTION_KEYS[info.section], info.key, value)
	return settings_parse(text, .Project)
}


// Language servers: a project turns them off, and turned on again for it they
// follow the user's switch, so they stay off where the user has them off
@(test)
test_project_turns_servers_off_only :: proc(t: ^testing.T) {
	s: Settings
	settings_reset_all(&s)
	defer settings_destroy(&s)
	testing.expect(t, s.lsp_enabled)

	s.project.set += {.Lsp_Enabled}
	settings_resolve(&s)
	testing.expect(t, !s.lsp_enabled, "the project couldn't turn them off")

	// On for the project, as the settings window's switch does it
	s.project.values.lsp_enabled = true
	settings_resolve(&s)
	testing.expect(t, s.lsp_enabled && .Lsp_Enabled not_in s.project.set)

	s.user.lsp_enabled = false
	s.project.values.lsp_enabled = true
	s.project.set += {.Lsp_Enabled}
	settings_resolve(&s)
	testing.expect(t, !s.lsp_enabled, "a project turned them on over the user's off")
}


// nan and the infinities are out of every number setting's range
@(test)
test_numbers_that_are_not_finite :: proc(t: ^testing.T) {
	for info, x in SETTINGS {
		_, is_float := info.default.(f64)
		_, is_int := info.default.(int)
		is_number := is_float || is_int
		if !is_number do continue

		for value in ([]string{"nan", "-nan", "inf", "-inf"}) {
			section := SECTION_KEYS[info.section]
			text := fmt.tprintf("[%s]\n%s = %s\n", section, info.key, value)
			l := settings_parse(text, .User)
			defer loaded_settings_destroy(&l)

			said := strings.contains(l.problems, setting_path(x))
			testing.expectf(t, said, "%v took %s", x, value)
			if is_float {
				got := setting_value(&l.values, x).(^f64)^
				testing.expect_value(t, got, info.default.(f64))
			}
		}
	}
}


// A control request's time: what isn't one is the default, a huge one the most
@(test)
test_control_numbers_that_are_not_finite :: proc(t: ^testing.T) {
	SECOND :: time.Second
	testing.expect_value(t, asked_timeout(0, 3 * SECOND, 60 * SECOND), 3 * SECOND)
	testing.expect_value(t, asked_timeout(2, 3 * SECOND, 60 * SECOND), 2 * SECOND)
	testing.expect_value(t, asked_timeout(1e300, 3 * SECOND, 60 * SECOND), 60 * SECOND)
	testing.expect_value(t, asked_timeout(math.nan_f64(), 3 * SECOND, 60 * SECOND), 3 * SECOND)

	for place in ([]string{"nan,5", "5,inf", "-inf,5", "1e30,5"}) {
		_, ok := click_target(place)
		testing.expectf(t, !ok, "%s is a place to click", place)
	}
	pos, ok := click_target("12.5, 40")
	testing.expect(t, ok && pos == {12.5, 40})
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
