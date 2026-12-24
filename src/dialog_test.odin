package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "buffer"
import "textedit"

// Dialogs waiting for each other, and the unsaved-changes flow when a pane it
// asks about closes


@(private = "file")
FILES :: [3]string{"a", "b", "c"}


// Panes (not in the layout) with files of these names, each with an unsaved
// edit
@(private = "file")
edited_panes :: proc(names: ..string) -> []^Pane {
	panes := make([]^Pane, len(names), context.temp_allocator)
	for name, i in names {
		e := new(Editor)
		pane := new(Pane)
		pane.content = e
		append(&g.panes.open, pane)

		editor_open(e, flow_file(name))
		editor_wait_loaded(e)
		textedit.insert(e, "edited ")
		panes[i] = pane
	}
	return panes
}


@(private = "file")
flow_file :: proc(name: string) -> string {
	return in_dir(temp_folder(), strings.concatenate({name, ".txt"}, context.temp_allocator))
}


@(private = "file")
temp_folder :: proc() -> string {
	tmp := os.temp_directory(context.temp_allocator) or_else "."
	return in_dir(tmp, fmt.tprintf("typo-dialog-test-%d", os.get_pid()))
}


@(private = "file")
flow_begin :: proc() {
	for name in FILES {
		file := strings.concatenate({name, ".txt"}, context.temp_allocator)
		write_in(temp_folder(), file, "text\n")
	}
	io_init()
}


@(private = "file")
flow_end :: proc() {
	for len(g.panes.open) > 0 do pane_close(g.panes.open[0], ask = false)
	delete(g.panes.open)
	g.panes.open = {}

	dialog_destroy()
	g.unsaved = {}
	g.quit = false
	io_destroy()
	_ = os.remove_all(temp_folder())
}


// The frame steps the flow and dialogs go through
@(private = "file")
flow_step :: proc() {
	dialog_frame()
	file_load_frame()
	unsaved_frame()
}


// Presses a button of the dialog up, then runs a frame
@(private = "file")
answer :: proc(button: int) {
	g.dialog.choice = button
	flow_step()
}


@(private = "file")
flow_asks :: proc(p: ^Pane) -> bool {
	asked, unsaved := g.dialog.purpose.(Unsaved_Step)
	return g.dialog.open && unsaved && (^Pane)(asked) == p
}


// A pane closed while the flow asks about it: neither answer to that question
// is taken for the next file, which is asked about in its turn
@(test)
test_unsaved_flow_pane_closed_while_asked :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	SAVE, DONT_SAVE :: 0, 1

	for button in ([2]int{SAVE, DONT_SAVE}) {
		flow_begin()
		defer flow_end()

		panes := edited_panes("a", "b")
		b := panes[1]
		resolve_unsaved(Quit{})
		testing.expect(t, flow_asks(panes[0]), "asks about the first file")

		// Answered, but its pane closes before the answer is applied
		g.dialog.choice = button
		pane_close(panes[0], ask = false)
		testing.expect(t, !g.dialog.open, "the question goes with its pane")
		flow_step()

		testing.expect(t, !g.quit, "doesn't quit unasked")
		testing.expect(t, flow_asks(b), "asks about the next file")
		testing.expect(t, pane_modified(b), "whose changes are still unsaved")

		// The flow still works: Don't save quits
		answer(DONT_SAVE)
		testing.expect(t, g.quit && !g.dialog.open, "then quits")
	}
}


// Another pane closed meanwhile leaves the question up; a pane being closed
// that goes away takes the whole flow with it
@(test)
test_unsaved_flow_other_pane_closed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	panes := edited_panes("a", "b", "c")
	resolve_unsaved(Quit{})
	pane_close(panes[1], ask = false)
	flow_step()
	testing.expect(t, flow_asks(panes[0]), "the question stays")
	answer(1)
	testing.expect(t, flow_asks(panes[2]), "the closed file is passed over")
	answer(2)
	testing.expect(t, !user_asked() && !g.quit, "Cancel ends the flow")

	resolve_unsaved(Closing_Pane(panes[2]))
	testing.expect(t, flow_asks(panes[2]))
	pane_close(panes[2], ask = false)
	flow_step()
	testing.expect(t, !user_asked(), "nothing is asked once it closed")
	testing.expect_value(t, len(g.panes.open), 1)
}


// A dialog shown while another is up waits: the one up keeps its purpose, and
// each gets its own answer. So the flow goes on behind a notice, and nothing
// stays asked once all are answered
@(test)
test_dialogs_wait_for_each_other :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	panes := edited_panes("a", "b")
	resolve_unsaved(Quit{})

	// A delete that failed, twice
	show_notice("Couldn't delete", "x could not be deleted.")
	show_notice("Couldn't delete", "x could not be deleted.")
	testing.expect(t, flow_asks(panes[0]), "the flow's question stays")
	testing.expect_value(t, len(g.dialogs), 1)

	// The flow goes on first, asking about the next file
	answer(1)
	testing.expect(t, flow_asks(panes[1]), "then the next file")
	answer(2)
	testing.expect(t, g.unsaved.then == nil, "cancelled")
	testing.expect_value(t, g.dialog.title, "Couldn't delete")
	testing.expect(t, g.dialog.open && user_asked(), "the notice shows after it")

	answer(0)
	testing.expect(t, !user_asked(), "nothing is asked anymore")
}


// Quitting over a question asks about the unsaved changes first; cancelled, the
// question is back as it was
@(test)
test_flow_asks_before_the_dialog_up :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	panes := edited_panes("a")
	doomed := flow_file("b")
	ask_delete_file(doomed)
	resolve_unsaved(Quit{})
	testing.expect(t, flow_asks(panes[0]), "the flow's question is in front")
	testing.expect(t, dialog_asks(Deleting), "the other waits")

	answer(2)
	question, deleting := g.dialog.purpose.(Deleting)
	testing.expect(t, g.dialog.open && deleting && question.path == doomed, "and is back")
	answer(1)
	testing.expect(t, !user_asked() && os.exists(doomed), "cancelled: not deleted")
}


// A save that fails while the flow asks stops the flow: its question goes, and
// the reason shows
@(test)
test_flow_question_goes_with_the_flow :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	panes := edited_panes("a")
	resolve_unsaved(Quit{})
	testing.expect(t, unsaved_save_failed(panes[0].content.(^Editor), "disk full"))
	testing.expect_value(t, g.dialog.title, "Couldn't save")
	testing.expect_value(t, len(g.dialogs), 0)
	answer(0)
	testing.expect(t, !user_asked() && !g.quit)
}


// Opening another folder takes the questions about the last one away (a discard
// answered later would be the next repository's); a notice stays to be read
@(test)
test_questions_go_with_the_project :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	ask_delete_file(flow_file("a"))
	show_notice("Couldn't rename", "It is held open.")
	ask_delete_file(flow_file("b"))

	dialogs_drop_questions()
	testing.expect(t, !dialog_asks(Deleting), "no question is left")
	flow_step()
	testing.expect_value(t, g.dialog.title, "Couldn't rename")
}


// A file changed on disk under unsaved edits is asked about once, after the
// flow, however many frames the flow takes
@(test)
test_change_on_disk_asked_once_after_the_flow :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	flow_begin()
	defer flow_end()

	panes := edited_panes("a", "b")
	e := panes[0].content.(^Editor)
	e.disk.pending = Disk_Version{data = nil}

	// Save: nothing is asked while the flow waits for the write
	resolve_unsaved(Closing_Pane(panes[1]))
	testing.expect(t, flow_asks(panes[1]))
	g.dialog.choice = 0
	dialog_frame()
	for _ in 0 ..< 3 do file_sync_frame()
	testing.expect(t, !g.dialog.open && len(g.dialogs) == 0, "asked over the flow")

	wait_for_saves()
	flow_step()
	testing.expect_value(t, len(g.panes.open), 1)
	file_sync_frame()
	testing.expect(t, g.dialog.open && dialog_asks(Reloading), "asked after it")
	answer(1)
	file_sync_frame()
	testing.expect(t, !user_asked(), "once")
	testing.expect(t, buffer.is_modified(e.buf), "the edits kept")
}


// Text that comes while the flow runs (restored, a server's or a plugin's edit) is
// asked about, whatever the flow is for and waits on: it is looked for again right
// before anything closes. Typed after "Don't save", it is asked about anew
@(test)
test_text_coming_under_the_flow :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	SAVE, DONT_SAVE, CANCEL :: 0, 1, 2

	Flow :: enum {
		Quit, Folder, Restart,
	}
	Moment :: enum {
		Asked_Save, Asked_Dont_Save, Programs, Git, Git_Ended,
	}
	for flow in Flow {
		for moment in Moment {
			flow_begin()
			defer flow_end()
			panes := edited_panes("a", "b")
			a, b := panes[0].content.(^Editor), panes[1].content.(^Editor)
			buffer.end_save(b.buf, true)
			textedit.undo(b)
			testing.expect(t, !pane_modified(panes[1]))

			then: After_Unsaved
			switch flow {
			case .Quit:    then = Quit{}
			case .Folder:  then = Open_Folder(strings.clone(temp_folder()))
			case .Restart: then = Restarting(nil)
			}
			resolve_unsaved(then)
			testing.expect(t, flow_asks(panes[0]))

			switch moment {
			case .Asked_Save, .Asked_Dont_Save:
				textedit.insert(b, "came ")
				answer(moment == .Asked_Save ? SAVE : DONT_SAVE)
				wait_for_saves()
			case .Programs, .Git, .Git_Ended:
				// Past the files, at a later step's question
				a.given_up = a.text.version
				dialog_close()
				waits: Dialog_Purpose = Waiting_For_Git{}
				if moment == .Programs {
					g.unsaved.programs = .Asking
					waits = Ending_Programs{}
				}
				buttons := []Dialog_Button{{"Go on", .Danger}, {"Cancel", .Normal}}
				dialog_show("Waiting", "", .Alert, buttons, focus = 1, cancel = 1, purpose = waits)

				textedit.insert(b, "came ")
				if moment == .Git_Ended {
					unsaved_git_ended(failed = false, left = false)
				} else {
					g.dialog.choice = 0
				}
			}
			flow_step()
			flow_step()
			testing.expectf(t, flow_asks(panes[1]), "%v, %v: not asked about", flow, moment)
			testing.expect(t, !g.quit)

			// Given up, then typed into again before the flow went on
			g.dialog.choice = DONT_SAVE
			textedit.insert(a, "more ")
			b.given_up = b.text.version
			flow_step()
			testing.expectf(t, flow_asks(panes[0]), "%v, %v: not asked again", flow, moment)
			answer(CANCEL)
			testing.expect(t, !user_asked() && !g.quit && len(g.panes.open) == 2)
			testing.expect(t, !changes_given_up(b.doc), "cancelled, but given up")
		}
	}
}
