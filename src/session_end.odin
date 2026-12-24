package editor

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:time"

// The system ends the user's session: they log off or shut down, or an update
// restarts the machine or typo. Windows asks every window first
// (session_end_windows.odin). With unsaved changes, or a git command running,
// typo refuses, giving the reason the system shows, and asks about them as
// closing its window does: once the command is done typo quits, and the system
// goes on. Else, or once the user (or the update) ends the session anyway, the
// project's state is saved. Elsewhere SDL turns the system's request into a
// QUIT event


// What typo is doing about it (UI thread)
@(private = "file")
session_end: struct {
	refused: bool, // the system has typo's reason, until the flow ended
	asking:  bool, // the unsaved-changes flow starts next frame
}

// How long typo writes what is left once the session ends: Windows shows it as
// blocking after 5 seconds
@(private = "file")
SESSION_END_WAIT :: 4 * time.Second
@(private = "file")
SESSION_END_POLL :: 5 * time.Millisecond


// The system asks whether the session may end: not with unsaved changes or a
// git command running. Can come while a frame is under way (whenever it looks
// at messages), so the flow starts next frame
session_may_end :: proc() -> bool {
	if g.perf != nil || (!panes_unsaved() && !git_command_running()) {
		return true
	}

	// The system may end typo anyway, once it is tired of waiting
	copies_now()

	session_end_refuse(session_end_reason())
	session_end.refused = true
	if !quitting() {
		session_end.asking = true
		wake_main_loop(nil)
	}
	return false
}


// Per frame: asks about the unsaved changes, and takes the reason back once
// the user answered (cancelled, or typo quits)
session_end_frame :: proc() {
	if !session_end.refused do return

	if session_end.asking {
		session_end.asking = false
		raise_window()
		resolve_unsaved(Quit{})
	}
	if !quitting() {
		session_end.refused = false
		session_end_allow()
	}
}


// The session ends, and typo may be ended as soon as this returns: its state is
// saved, text left unsaved is copied, and the writes and a git command under
// way finish now, within SESSION_END_WAIT. Then it quits, as it must for an
// installer that has it closed
session_ends :: proc() {
	if g.perf != nil do return

	session_save(leaving = false)
	copies_session_ends()

	start := time.tick_now()
	for io_writing() || config_busy() || copies_writing() || git_process_running() {
		if time.tick_since(start) > SESSION_END_WAIT do break
		time.sleep(SESSION_END_POLL)
	}

	g.quit = true
	wake_main_loop(nil)
}


// Whether the unsaved-changes flow is about quitting
@(private = "file")
quitting :: proc() -> bool {
	_, is_quit := g.unsaved.then.(Quit)
	return is_quit
}


// What the system shows as typo's reason: short, as the user is on their way out
@(private)
session_end_reason :: proc() -> string {
	name: string
	count := 0
	counted := make([dynamic]^Document, context.temp_allocator)
	for p in g.panes.open {
		// A file and its diff show one document
		e := pane_editor(p)
		if !pane_modified(p) || slice.contains(counted[:], e.doc) {
			continue
		}

		append(&counted, e.doc)
		name = filepath.base(e.path)
		count += 1
	}

	if count == 0 do return fmt.tprintf("git %s is still running.", git_command_name())
	if count == 1 do return fmt.tprintf("%s has unsaved changes.", name)
	return fmt.tprintf("%d files have unsaved changes.", count)
}
