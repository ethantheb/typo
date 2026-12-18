#+build windows
package savefile

import "core:fmt"
import win "core:sys/windows"

import "../longpath"


// Moves `from` to `to` unless something has that name. `problem` says why it
// failed (temp)
move :: proc(from, to: string) -> (err: Move_Error, problem: string) {
	from_w := longpath.wide(from)
	to_w := longpath.wide(to)
	if from_w == nil || to_w == nil {
		return .Failed, "a name isn't valid"
	}
	if win.MoveFileExW(from_w, to_w, 0) do return .None, ""

	code := win.GetLastError()
	if code == win.ERROR_ALREADY_EXISTS || code == win.ERROR_FILE_EXISTS {
		return .Exists, "something has that name"
	}
	return .Failed, fmt.tprintf("error %d", code)
}
