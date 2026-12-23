#+build windows
package editor

import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import "core:testing"

import "safejson"


// A state.json that can't be read for a moment isn't written over: what other
// windows and a newer typo keep in it would be lost
@(test)
test_held_state_not_written :: proc(t: ^testing.T) {
	dir := temp_project("held-state")
	defer os.remove_all(dir)
	text := `{"newer": 1}`
	path := write_in(dir, "state.json", text)

	// Held so that it can't be read, but could be replaced
	h := win32.CreateFileW(
		win32.utf8_to_wstring(path),
		win32.GENERIC_READ,
		win32.FILE_SHARE_DELETE,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	testing.expect(t, h != win32.INVALID_HANDLE_VALUE)
	job := one_change(path, .project, .Set, `"x"`)
	written := state_change_file(&job)
	win32.CloseHandle(h)
	testing.expect(t, !written, "written over")
	testing.expect_value(t, read_in(dir, "state.json"), text)

	// Free again: the change kept is made with the next one, and the newer
	// field stays
	job = one_change(path, .recent, .First, "z")
	testing.expect(t, state_change_file(&job))
	saved := read_in(dir, "state.json")
	project, _ := safejson.member(saved, "project")
	newer, _ := safejson.member(saved, "newer")
	testing.expect_value(t, project, `"x"`)
	testing.expect_value(t, newer, "1")
	testing.expect(t, strings.contains(saved, `"z"`), saved)
}


@(private = "file")
one_change :: proc(
	path: string,
	field: State_Field,
	what: State_Change_Kind,
	text: string,
) -> Config_State {
	changes := make([dynamic]State_Change)
	append(&changes, State_Change{field, what, strings.clone(text)})
	return {strings.clone(path), changes}
}
