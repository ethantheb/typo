package editor

import "core:os"
import "core:time"
import win "core:sys/windows"

import sdl "../vendor/sdl3"

foreign import user32 "system:User32.lib"

@(private = "file", default_calling_convention = "system")
foreign user32 {
	AllowSetForegroundWindow :: proc(dwProcessId: win.DWORD) -> win.BOOL ---
}

// How long a new typo has to show its window, and how often to look for it
@(private = "file")
FRONT_WAIT :: 20 * time.Second
@(private = "file")
FRONT_POLL :: 25 * time.Millisecond


// Lets a process this one started bring its window to the front (a restart:
// this typo has ended when the new one shows). Windows lets a window come
// forward only while the user works in its process or one that allowed it,
// which this one may while it is in front; the leave ends at the user's next
// input elsewhere
allow_foreground :: proc(pid: int) {
	_ = AllowSetForegroundWindow(win.DWORD(pid))
}


// Waits for the window of a typo this one started (launch_window) to show,
// then brings it to the front if the user is still in this typo. The new
// typo's own leave to come forward ends at the user's next input elsewhere (a
// move of the pointer while it starts), so the typo the user is in hands the
// front over once the window is there. Runs on the launch's thread; false if
// the new typo ended first, its handle closed
front_when_shown :: proc(p: os.Process) -> (running: bool) {
	for waited: time.Duration; waited < FRONT_WAIT; waited += FRONT_POLL {
		window := shown_window(p.pid)
		if window != nil {
			bring_forward(window, p.pid)
			return true
		}

		// Waiting for its end is the pause between looks
		_, err := os.process_wait(p, FRONT_POLL)
		if err != os.General_Error.Timeout do return false
	}

	sdl.Log("New window: not shown in time, left where it comes")
	return true
}


// Brings a new typo's window forward, unless the user is in another program
// now or it came forward by itself
@(private = "file")
bring_forward :: proc(window: win.HWND, pid: int) {
	front: win.DWORD
	_ = win.GetWindowThreadProcessId(win.GetForegroundWindow(), &front)

	switch {
	case front == win.DWORD(pid):
		sdl.Log("New window: in front")
	case front != win.GetCurrentProcessId():
		sdl.Log("New window: left behind, as another program is in front")
	case bool(win.SetForegroundWindow(window)):
		sdl.Log("New window: brought to the front")
	case:
		sdl.Log("New window: Windows didn't let it come to the front")
	}
}


// The visible top-level window of the process `pid`, if it shows one
@(private = "file")
shown_window :: proc(pid: int) -> win.HWND {
	look := Window_Look{pid = win.DWORD(pid)}
	_ = win.EnumWindows(look_at_window, win.LPARAM(uintptr(&look)))
	return look.found
}


@(private = "file")
Window_Look :: struct {
	pid:   win.DWORD,
	found: win.HWND,
}


// EnumWindows' callback: stops at the first visible window of its own that
// the process shows
@(private = "file")
look_at_window :: proc "system" (window: win.HWND, param: win.LPARAM) -> win.BOOL {
	look := (^Window_Look)(uintptr(param))

	pid: win.DWORD
	_ = win.GetWindowThreadProcessId(window, &pid)
	if pid != look.pid do return true
	if !win.IsWindowVisible(window) do return true
	if win.GetWindow(window, win.GW_OWNER) != nil do return true

	look.found = window
	return false
}
