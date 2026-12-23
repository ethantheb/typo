#+build windows
package cli

import "core:fmt"
import "core:os"
import win "core:sys/windows"

foreign import user32 "system:User32.lib"

@(private = "file", default_calling_convention = "system")
foreign user32 {
	AllowSetForegroundWindow :: proc(dwProcessId: win.DWORD) -> win.BOOL ---
}


@(private = "file")
ATTACH_PARENT_PROCESS :: ~win.DWORD(0)

@(private = "file")
console_out: ^os.File


// A release build has no console, so its output goes nowhere unless redirected.
// When started from a terminal, print to that terminal instead. cmd and
// PowerShell don't wait for a GUI program, so the output follows their next
// prompt: typo.com (src/console), which they run before typo.exe, is a
// console program and prints in its place
attach_console :: proc() {
	if console_out != nil do return
	if win.GetStdHandle(win.STD_OUTPUT_HANDLE) != nil do return // a console or a redirect
	if !win.AttachConsole(ATTACH_PARENT_PROCESS) do return

	handle := win.CreateFileW(
		win.L("CONOUT$"),
		win.GENERIC_READ | win.GENERIC_WRITE,
		win.FILE_SHARE_WRITE,
		nil,
		win.OPEN_EXISTING,
		0,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE do return

	console_out = os.new_file(uintptr(handle), "CONOUT$")
	os.stdout = console_out
	os.stderr = console_out
	fmt.println()
}


detach_console :: proc() {
	if console_out == nil do return

	_ = os.close(console_out)
	console_out = nil
}


// Lets a window this process started come to the front: Windows lets one
// come forward only from the program the user works in, or one it allowed
allow_foreground :: proc(pid: int) {
	_ = AllowSetForegroundWindow(win.DWORD(pid))
}
