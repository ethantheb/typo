#+build windows
package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import win "core:sys/windows"

import "textedit"

// The system ending the session, as its messages tell typo's window: sent here
// to a hidden window of the test's own, never to any other

foreign import user32 "system:User32.lib"

@(private = "file", default_calling_convention = "system")
foreign user32 {
	ShutdownBlockReasonQuery :: proc(
		hwnd: win.HWND,
		buffer: win.LPWSTR,
		size: ^win.DWORD,
	) -> win.BOOL ---
}

@(private = "file")
ENDSESSION_CLOSEAPP :: 0x1
@(private = "file")
ENDSESSION_CRITICAL :: 0x4000_0000

// Every option the messages come with: a shutdown, an installer, one the user
// forces
@(private = "file")
OPTIONS :: [3]win.LPARAM{0, ENDSESSION_CLOSEAPP, ENDSESSION_CRITICAL}


// A window answered as typo's is. Its class's own procedure is the system's,
// as SDL leaves these messages to it
@(private = "file")
session_window :: proc() -> win.HWND {
	class: cstring16 = "Static"
	hwnd := win.CreateWindowExW(0, class, nil, 0, 0, 0, 0, 0, nil, nil, nil, nil)
	session_end_follow(rawptr(hwnd))
	return hwnd
}


// The reason the system would show for the window, "" for none
@(private = "file")
shown_reason :: proc(hwnd: win.HWND) -> string {
	buf: [512]u16
	size := win.DWORD(len(buf))
	if !ShutdownBlockReasonQuery(hwnd, &buf[0], &size) do return ""

	return win.utf16_to_utf8(buf[:], context.temp_allocator) or_else ""
}


// With nothing unsaved the session may end, whatever the system is ending it
// for, and nothing is asked
@(test)
test_session_may_end_with_nothing_unsaved :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	g.ctx = context
	hwnd := session_window()
	defer {
		win.DestroyWindow(hwnd)
		session_end_follow(nil)
	}

	for option in OPTIONS {
		testing.expect_value(t, win.SendMessageW(hwnd, win.WM_QUERYENDSESSION, 0, option), 1)
	}
	session_end_frame()
	testing.expect_value(t, shown_reason(hwnd), "")
	testing.expect(t, !user_asked() && !g.quit)

	// The session goes on after all
	win.SendMessageW(hwnd, win.WM_ENDSESSION, 0, 0)
	testing.expect(t, !g.quit)
}


// With unsaved changes the session doesn't end: the system has a reason to
// show, typo asks as when its window is closed, once, and the reason goes with
// the answer. Forced, the session's state is saved before the message returns
@(test)
test_session_end_asks_about_unsaved_changes :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	g.ctx = context
	root := temp_project("session-end")
	defer os.remove_all(root)
	hwnd := session_window()
	defer {
		// The refusal at the end settles with nothing left unsaved
		close_test_project()
		session_end_frame()
		win.DestroyWindow(hwnd)
		session_end_follow(nil)
		dialog_destroy()
		g.unsaved = {}
		g.quit = false
	}

	file := write_in(root, "a.txt", "text\n")
	open_project(root)
	pane := panes_open_file(file)
	e := pane.content.(^Editor)
	editor_wait_loaded(e)
	textedit.insert(e, "edited ")

	// Refused, whatever for; asked about at the next frame, not in the message
	for option in OPTIONS {
		testing.expect_value(t, win.SendMessageW(hwnd, win.WM_QUERYENDSESSION, 0, option), 0)
	}
	testing.expect_value(t, shown_reason(hwnd), "a.txt has unsaved changes.")
	testing.expect(t, !g.dialog.open, "asked in the middle of a frame")
	session_end_frame()
	_, asks := g.dialog.purpose.(Unsaved_Step)
	testing.expect(t, g.dialog.open && asks, "typo asks")

	// The user cancels the shutdown, then asks for it again: the question and
	// the reason stay
	win.SendMessageW(hwnd, win.WM_ENDSESSION, 0, 0)
	g.dialog.focus = 1
	testing.expect_value(t, win.SendMessageW(hwnd, win.WM_QUERYENDSESSION, 0, 0), 0)
	session_end_frame()
	testing.expect(t, g.dialog.focus == 1 && !g.quit, "asked once")
	testing.expect_value(t, shown_reason(hwnd), "a.txt has unsaved changes.")

	// Cancel: the reason goes, and typo with its edits stays
	g.dialog.choice = g.dialog.cancel
	dialog_frame()
	session_end_frame()
	testing.expect_value(t, shown_reason(hwnd), "")
	testing.expect(t, !g.quit && pane_modified(pane))

	// Forced after a refusal
	session := project_file(root, PROJECT_SESSION)
	_ = os.remove(session)
	win.SendMessageW(hwnd, win.WM_QUERYENDSESSION, 0, ENDSESSION_CRITICAL)
	win.SendMessageW(hwnd, win.WM_ENDSESSION, 1, ENDSESSION_CRITICAL)
	data, _ := os.read_entire_file(session, context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `"a.txt"`), "the state is saved")
	testing.expect(t, g.quit, "and typo quits")
}


// A write under way when the session ends is finished before the message
// returns, as typo may be ended right after
@(test)
test_session_end_waits_for_writes :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	g.ctx = context
	root := temp_project("session-end-writes")
	defer os.remove_all(root)
	io_init()
	hwnd := session_window()
	defer {
		win.DestroyWindow(hwnd)
		session_end_follow(nil)
		close_test_project()
		io_destroy()
		g.quit = false
	}

	text := strings.repeat("0123456789abcdef", 1 << 20, context.temp_allocator)
	file := write_in(root, "a.txt", text)
	pane := panes_open_file(file)
	e := pane.content.(^Editor)
	editor_wait_loaded(e)
	textedit.insert(e, "edited ")
	editor_save(e)

	win.SendMessageW(hwnd, win.WM_ENDSESSION, 1, 0)
	testing.expect(t, !io_writing(), "nothing is still being written")
	info, _ := os.stat(file, context.temp_allocator)
	testing.expect_value(t, int(info.size), len(text) + len("edited "))
	testing.expect(t, wait_for_landed(e), "the save lands as any other")
}


@(private = "file")
wait_for_landed :: proc(e: ^Editor) -> bool {
	wait_for_saves()
	return !editor_is_modified(e)
}


// The reason says which file, or how many
@(test)
test_session_end_reason :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer {
		for len(g.panes.open) > 0 do pane_close(g.panes.open[0], ask = false)
		delete(g.panes.open)
		g.panes.open = {}
	}

	root := temp_project("session-end-reason")
	defer os.remove_all(root)
	names := [3]string{"a.txt", "b.txt", "c.txt"}
	for name, i in names {
		e := new(Editor)
		pane := new(Pane)
		pane.content = e
		append(&g.panes.open, pane)
		editor_open(e, write_in(root, name, "text\n"))
		editor_wait_loaded(e)

		// The first has no unsaved changes
		if i > 0 do textedit.insert(e, "edited ")
		if i == 1 do testing.expect_value(t, session_end_reason(), "b.txt has unsaved changes.")
	}
	testing.expect_value(t, session_end_reason(), "2 files have unsaved changes.")
}
