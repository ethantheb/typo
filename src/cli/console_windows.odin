#+build windows
package cli

import "core:fmt"
import "core:os"
import win "core:sys/windows"


@(private = "file")
ATTACH_PARENT_PROCESS :: ~win.DWORD(0)

@(private = "file")
console_out: ^os.File


// A release build has no console, so its output goes nowhere unless redirected.
// When started from a terminal, print to that terminal instead. The shell
// doesn't wait for a GUI program, so the output follows its next prompt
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
