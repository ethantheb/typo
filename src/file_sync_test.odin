package editor

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"

// Saving through the keys over a file on disk typo hasn't read asks first,
// a file opened as new that is there by now included, and so does the
// unsaved-changes flow's Save. A file opened as new stops being new once it
// is the editor's text on disk (kept over, made empty, saved)


// An editor focused in a pane, with the default bindings, for keys pressed
// through handle_key_event (key_focus); key_unfocus puts back what was there
@(private)
Key_Focus :: struct {
	pane:     Pane,
	bindings: Bindings,
	focused:  ^Pane,
}


@(private)
key_focus :: proc(f: ^Key_Focus, e: ^Editor) {
	f.bindings = g.settings.bindings
	f.focused = g.panes.focused
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	f.pane = Pane{content = e}
	g.panes.focused = &f.pane
}


@(private)
key_unfocus :: proc(f: ^Key_Focus) {
	g.settings.bindings = f.bindings
	g.panes.focused = f.focused
}


// Types text through the app's key handling, a character at a time
@(private)
key_type :: proc(text: string) {
	for i in 0 ..< len(text) {
		event := text_event(text[i:][:1])
		handle_key_event(&event)
	}
}


// Presses a chord through the app's key handling
@(private)
key_press :: proc(t: ^testing.T, chord: string) {
	pressed, parsed := parse_chord(chord)
	testing.expectf(t, parsed, "%s doesn't parse", chord)

	event := chord_event(pressed)
	handle_key_event(&event)
}


// A path opened as a new file that another program wrote meanwhile (or that
// couldn't be told from a missing one when opened) isn't written over by
// Ctrl+S unasked
@(test)
test_file_there_now_asks_before_saving :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer dialog_close()

	dir := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s%ctypo-there-now-%d.txt", dir, os.Path_Separator, os.get_pid())
	_ = os.remove(path)
	defer os.remove(path)

	e := new(Editor)
	defer {
		editor_destroy(e)
		free(e)
	}
	editor_open(e, path)
	editor_wait_loaded(e)
	testing.expect(t, e.status == .Text && e.new_file, "it didn't open as a new file")

	// Written by another program, then typed over and saved
	_ = os.write_entire_file(path, "theirs\n")
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("mine")
	key_press(t, "Ctrl+S")
	wait_for_saves()

	_, asking := g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking, "Ctrl+S didn't ask")
	data, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(data), "theirs\n")
	testing.expect_value(t, buffer.text(e.buf), "mine")
}


// --- Files opened as new -------------------------------------------------------------

// A path for a test's file, nothing there (temp)
@(private = "file")
fresh_path :: proc(name: string) -> string {
	dir := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s%ctypo-%s-%d.txt", dir, os.Path_Separator, name, os.get_pid())
	_ = os.remove(path)
	return path
}


// Opens `path` in an editor in a pane of the app's, where the watcher's
// answers find it; close_panes closes them all
@(private = "file")
open_in_pane :: proc(path: string) -> (^Editor, ^Pane) {
	e := new(Editor)
	pane := new(Pane)
	pane.content = e
	append(&g.panes.open, pane)

	editor_open(e, path)
	editor_wait_loaded(e)
	return e, pane
}


@(private = "file")
close_panes :: proc() {
	for len(g.panes.open) > 0 do pane_close(g.panes.open[0], ask = false)
	delete(g.panes.open)
	g.panes.open = {}
}


@(private = "file")
read_back :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}


// Another program writes a file opened as new while it has unsaved edits:
// after Keep my version, Ctrl+S saves without asking again
@(test)
test_keep_mine_then_save :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	watch_init()
	defer watch_destroy()
	defer dialog_close()

	path := fresh_path("keep-mine")
	defer os.remove(path)
	e, _ := open_in_pane(path)
	defer close_panes()
	testing.expect(t, e.new_file, "it didn't open as a new file")

	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("mine")

	// The watcher hands the version over, and the dialog asks
	_ = os.write_entire_file(path, "theirs\n")
	for _ in 0 ..< 3000 {
		file_sync_frame()
		if g.dialog.open do break
		time.sleep(time.Millisecond)
	}
	_, reloading := g.dialog.purpose.(Reloading)
	testing.expect(t, g.dialog.open && reloading, "no reload question")

	// Keep my version (the focused button), then Ctrl+S
	key_press(t, "Return")
	dialog_frame()
	testing.expect(t, !g.dialog.open, "the reload question stayed")
	key_press(t, "Ctrl+S")
	wait_for_saves()

	testing.expect(t, !g.dialog.open, "Ctrl+S asked again")
	testing.expect_value(t, read_back(path), "mine")
}


// An empty file made where a new file's editor is (touch, another window's
// New file) is the editor's text: Ctrl+S has nothing to ask
@(test)
test_empty_file_appearing_isnt_asked :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	watch_init()
	defer watch_destroy()
	defer dialog_close()

	path := fresh_path("empty-appears")
	defer os.remove(path)
	e, _ := open_in_pane(path)
	defer close_panes()

	// Made empty; the watcher's look lands
	_ = os.write_entire_file(path, "")
	for _ in 0 ..< 3000 {
		file_sync_frame()
		if !e.new_file do break
		time.sleep(time.Millisecond)
	}
	testing.expect(t, !e.new_file, "still a new file")

	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("mine")
	key_press(t, "Ctrl+S")
	wait_for_saves()

	testing.expect(t, !g.dialog.open, "Ctrl+S asked")
	testing.expect_value(t, read_back(path), "mine")
}


// typo's own saves of a new file never ask: the first, one right after it,
// and the next, with trimming and a final line break on
@(test)
test_new_file_saves_dont_ask :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	watch_init()
	defer watch_destroy()
	defer dialog_close()

	trim, newline := g.settings.trim_whitespace, g.settings.final_newline
	g.settings.trim_whitespace = true
	g.settings.final_newline = true
	defer {
		g.settings.trim_whitespace = trim
		g.settings.final_newline = newline
	}

	path := fresh_path("own-saves")
	defer os.remove(path)
	e, _ := open_in_pane(path)
	defer close_panes()

	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)

	// Two saves, the second before the first landed
	key_type("a")
	key_press(t, "Ctrl+S")
	key_type("b")
	key_press(t, "Ctrl+S")
	for _ in 0 ..< 500 {
		file_load_frame()
		file_sync_frame()
		time.sleep(time.Millisecond)
	}
	wait_for_saves()
	testing.expect(t, !g.dialog.open, "the first saves asked")

	key_type("c")
	key_press(t, "Ctrl+S")
	wait_for_saves()
	for _ in 0 ..< 300 {
		file_load_frame()
		file_sync_frame()
		time.sleep(time.Millisecond)
	}
	testing.expect(t, !g.dialog.open, "the third save asked")
	testing.expect_value(t, read_back(path), "abc\n")
	testing.expect(t, !e.new_file, "still a new file")
}


// The writer thread looks at the file, not Ctrl+S; Save over it then writes.
// A file with another time and the bytes typo read has nothing to ask
@(test)
test_doubt_found_as_it_is_written :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer dialog_close()

	path := fresh_path("doubt")
	defer os.remove(path)
	_ = os.write_entire_file(path, "read\n")
	e, _ := open_in_pane(path)
	defer close_panes()
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)

	// Only its time moved
	key_type("a")
	later := time.time_add(time.now(), time.Hour)
	testing.expect_value(t, os.change_times(path, later, later), nil)
	key_press(t, "Ctrl+S")
	wait_for_saves()
	testing.expect(t, !g.dialog.open, "the same bytes were asked about")
	testing.expect_value(t, read_back(path), "aread\n")

	// Another program's text
	_ = os.write_entire_file(path, "theirs, longer\n")
	key_type("b")
	key_press(t, "Ctrl+S")
	testing.expect(t, !g.dialog.open, "Ctrl+S looked at the disk itself")
	wait_for_saves()
	_, asking := g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking, "Ctrl+S didn't ask")
	testing.expect_value(t, read_back(path), "theirs, longer\n")
	testing.expect(t, editor_is_modified(e), "it isn't unsaved")

	// Save over it
	key_press(t, "Left")
	key_press(t, "Return")
	dialog_frame()
	wait_for_saves()
	testing.expect_value(t, read_back(path), "abread\n")
	testing.expect(t, !g.dialog.open && !editor_is_modified(e), "it wasn't saved")
}


// Ctrl+S over another program's version, then closing at once: the flow, which
// waits for the save, asks about the file, and not the save too
@(test)
test_doubt_under_the_flow :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer {
		dialog_close()
		delete(g.unsaved.asking)
		g.unsaved.asking = nil
	}

	path := fresh_path("doubt-flow")
	defer os.remove(path)
	_ = os.write_entire_file(path, "read\n")
	e, pane := open_in_pane(path)
	defer close_panes()
	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)

	key_type("mine ")
	_ = os.write_entire_file(path, "theirs, longer\n")
	key_press(t, "Ctrl+S")
	resolve_unsaved({pane}, Closing_Pane(pane))
	testing.expect(t, !g.dialog.open, "asked before the save landed")
	wait_for_saves()
	unsaved_frame()
	_, unsaved := g.dialog.purpose.(Unsaved_Step)
	testing.expect(t, g.dialog.open && unsaved, "the flow didn't ask")
	testing.expect_value(t, len(g.dialogs), 0)

	key_press(t, "Escape")
	dialog_frame()
	testing.expect_value(t, read_back(path), "theirs, longer\n")
}


// Closing a file opened as new that another program wrote meanwhile: the
// unsaved-changes flow's Save asks before saving over it, and Cancel stops
// the flow, nothing written or closed
@(test)
test_unsaved_flow_asks_before_saving_over :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer {
		dialog_close()
		delete(g.unsaved.asking)
		g.unsaved.asking = nil
	}

	path := fresh_path("flow-over")
	defer os.remove(path)
	e, pane := open_in_pane(path)
	defer close_panes()

	focus: Key_Focus
	key_focus(&focus, e)
	defer key_unfocus(&focus)
	key_type("mine")
	_ = os.write_entire_file(path, "theirs\n")

	// Closing asks about the unsaved changes; Save (the focused button) asks
	// about the file on disk
	resolve_unsaved({pane}, Closing_Pane(pane))
	_, unsaved := g.dialog.purpose.(Unsaved_Step)
	testing.expect(t, g.dialog.open && unsaved, "closing didn't ask")
	key_press(t, "Return")
	dialog_frame()
	wait_for_saves()

	question, asking := g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking && question.in_flow, "Save didn't ask")
	testing.expect_value(t, read_back(path), "theirs\n")

	// Asked once: the flow waits for the answer
	unsaved_frame()
	_, asking = g.dialog.purpose.(Overwriting)
	testing.expect(t, g.dialog.open && asking, "the question went")

	// Cancel
	key_press(t, "Escape")
	dialog_frame()
	testing.expect(t, !g.dialog.open, "a dialog stayed")
	testing.expect(t, g.unsaved.then == nil, "the flow goes on")
	testing.expect_value(t, len(g.panes.open), 1)
	testing.expect_value(t, read_back(path), "theirs\n")
}
