#+build windows
package editor

import win "core:sys/windows"

// Windows sends WM_QUERYENDSESSION to every top-level window, then
// WM_ENDSESSION with the outcome. SDL leaves both to DefWindowProc, which lets
// the session end at once, so typo answers them in a subclass of its own: the
// caption strip's (window_frame_windows.odin) isn't there with the system's
// frame

@(private = "file")
SUBCLASS_ID :: 1

foreign import user32 "system:User32.lib"

@(private = "file", default_calling_convention = "system")
foreign user32 {
	ShutdownBlockReasonCreate :: proc(hwnd: win.HWND, reason: win.LPCWSTR) -> win.BOOL ---
	ShutdownBlockReasonDestroy :: proc(hwnd: win.HWND) -> win.BOOL ---
}


// The window whose messages are answered
@(private = "file")
answered: win.HWND


// Answers the messages of typo's window. Done again for each native window SDL
// makes; on the same one it changes nothing
session_end_follow :: proc(window: rawptr) {
	answered = win.HWND(window)
	if answered == nil do return
	win.SetWindowSubclass(answered, session_end_subclass, SUBCLASS_ID, 0)
}


// Has the system show why typo doesn't let the session end
session_end_refuse :: proc(reason: string) {
	text := win.utf8_to_wstring(reason, context.temp_allocator)
	ShutdownBlockReasonCreate(answered, text)
}


// Takes the reason back
session_end_allow :: proc() {
	ShutdownBlockReasonDestroy(answered)
}


@(private = "file")
session_end_subclass :: proc "system" (
	hwnd: win.HWND,
	msg: win.UINT,
	wparam: win.WPARAM,
	lparam: win.LPARAM,
	id: win.UINT_PTR,
	data: win.DWORD_PTR,
) -> win.LRESULT {
	switch msg {
	// Refused whatever `lparam` says: where typo has no say (the user chose to
	// shut down anyway), the system goes on
	case win.WM_QUERYENDSESSION:
		context = g.ctx
		return win.LRESULT(session_may_end())

	// False when the session goes on after all: a question typo asks stays
	case win.WM_ENDSESSION:
		context = g.ctx
		if wparam != 0 do session_ends()
		return 0

	case win.WM_NCDESTROY:
		RemoveWindowSubclass(hwnd, session_end_subclass, SUBCLASS_ID)
	}
	return win.DefSubclassProc(hwnd, msg, wparam, lparam)
}
