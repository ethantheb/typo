#+build windows
package editor

import "core:os"
import win32 "core:sys/windows"
import "core:testing"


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
	written := state_file_write(path, `{"project": "x"}`)
	win32.CloseHandle(h)
	testing.expect(t, !written, "written over")
	testing.expect_value(t, read_in(dir, "state.json"), text)

	// Free again: written, the newer field kept
	testing.expect(t, state_file_write(path, `{"project": "x"}`))
	both := "{\n\t\"project\": \"x\",\n\t\"newer\": 1\n}"
	testing.expect_value(t, read_in(dir, "state.json"), both)
}
