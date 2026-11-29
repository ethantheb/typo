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
