package editor

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "git"
import "owned"
import "term"

// Dialogs: a panel over the dimmed window with a message and up to three
// buttons. Enter presses the focused button (arrows and Tab move the focus), Esc
// the cancel button. A choice, by key or click, is applied at the start of the
// next frame (dialog_frame), since it may free strings this frame's render
// commands use. What a choice does is the dialog's Dialog_Purpose.
//
// One shows at a time and stays until it is answered: others wait in g.dialogs
// for it, and for the unsaved-changes flow to end. Only the flow's own question
// goes before the one up, which comes back after it


Dialog_Role :: enum {
	Normal,
	Primary,
	Danger,
}

Dialog_Button :: struct {
	label: string,
	role:  Dialog_Role,
}

// What a dialog is for
Unsaved_Step :: distinct ^Pane // a file in the unsaved-changes flow
Deleting :: struct {
	path:      string, // owned, a file or folder
	permanent: bool,
}
Reset_Settings :: struct {
	scope: Settings_Scope, // the user's settings, or the project's values
}
Notice :: struct {}
Saves_Cut_Short :: struct {
	records: []string, // owned; told again at the next start until this is answered
}
Removing_Server :: struct {
	name: string, // owned; a server the settings added
}
Applying_Edit :: struct {} // a language server's edit of files that aren't open
Reloading :: struct {
	path: string, // owned; a file changed on disk under unsaved edits (file_sync.odin)
}
Overwriting :: struct {
	path:    string, // owned; a file being saved over a version typo hasn't read
	in_flow: bool,   // asked by the unsaved-changes flow's Save, which the answer goes on with
	exact:   bool,   // saved as it is (see editor_save)
}
Opening_Large :: struct {
	id: u64, // the load of a file larger than the ask_above_mb setting
}
Ending_Programs :: struct {} // the unsaved-changes flow's step for running programs
Waiting_For_Git :: struct {} // its step for a git command under way
Git_Discarding :: struct {
	tracked:   []string,   // owned; files whose changes go back to the staged version
	seen:      []git.Seen, // owned; each tracked file as the status showed it
	untracked: []string,   // owned; files deleted
	notice:    bool,       // asked from outside the Git pane: a failure shows in a dialog
}
Git_Remote_Failed :: struct {
	line: string,             // owned; the git command that failed, as typed (shown)
	run:  term.Shell_Command, // owned; it, to run in a terminal
	cwd:  string,             // owned; the folder it ran in
}
Opening_Link :: struct {
	url: string, // owned; a link whose scheme isn't one typo opens without asking
}
Control_Asking :: struct {} // typo ctl or typo <file> asking (control_permissions.odin)

Dialog_Purpose :: union {
	Unsaved_Step,
	Deleting,
	Reset_Settings,
	Notice,
	Saves_Cut_Short,
	Removing_Server,
	Applying_Edit,
	Reloading,
	Overwriting,
	Opening_Large,
	Ending_Programs,
	Waiting_For_Git,
	Git_Discarding,
	Git_Remote_Failed,
	Opening_Link,
	Restoring_Unsaved,
	Unsaved_Told,
	Copies_Failing,
	Control_Asking,
}

Dialog :: struct {
	open:    bool,
	title:   string, // owned
	message: string, // owned
	icon:    gfx.Icon,
	buttons: [3]Dialog_Button, // labels owned
	count:   int,
	focus:   int, // the button Enter presses
	cancel:  int, // the button Esc presses
	purpose: Dialog_Purpose,
	choice:  int, // pressed, applied next frame; -1 for none
	shown:   time.Tick, // when it was put up
	typed:   time.Tick, // the last key that isn't one for a dialog
	pressed: time.Tick, // the last key but Enter
}


// Shows a dialog, or has it wait for its turn. It keeps its own copies of the
// title, message and labels, which may be temp strings
dialog_show :: proc(
	title, message: string,
	icon: gfx.Icon,
	buttons: []Dialog_Button,
	focus, cancel: int,
	purpose: Dialog_Purpose,
) {
	if notice_unread(purpose, title, message) {
		told, is_told := purpose.(Unsaved_Told)
		if is_told do delete(told.names)
		return
	}

	d := Dialog {
		open    = true,
		title   = strings.clone(title),
		message = strings.clone(message),
		icon    = icon,
		count   = min(len(buttons), len(Dialog{}.buttons)),
		focus   = focus,
		cancel  = cancel,
		purpose = purpose,
		choice  = -1,
	}
	for b, i in buttons[:d.count] {
		d.buttons[i] = {strings.clone(b.label), b.role}
	}

	// The unsaved-changes flow's question goes first: the user started what it
	// is about (quitting) over the dialog up
	if asked_by_flow(purpose) {
		if g.dialog.open do inject_at(&g.dialogs, 0, g.dialog)
		dialog_put_up(d)
		return
	}

	if g.dialog.open || g.unsaved.then != nil {
		append(&g.dialogs, d)
		return
	}
	dialog_put_up(d)
}


// Puts a dialog on the screen, where none is
@(private = "file")
dialog_put_up :: proc(d: Dialog) {
	menu_close()
	control_log(fmt.tprintf("dialog: %s: %s", d.title, d.message))
	g.dialog = d
	g.dialog.shown = time.tick_now()

	// A frame shows its buttons once they take an answer
	if dialog_is_careful() {
		wake_after(u32(time.duration_milliseconds(ANSWER_SETTLE)) + 20)
	}
}


// Whether a notice saying the same is up, not answered yet, or waits
@(private = "file")
notice_unread :: proc(purpose: Dialog_Purpose, title, message: string) -> bool {
	if !is_notice(purpose) do return false
	if notice_says(g.dialog, title, message) do return true

	for d in g.dialogs {
		if notice_says(d, title, message) do return true
	}
	return false
}


@(private = "file")
notice_says :: proc(d: Dialog, title, message: string) -> bool {
	same := d.title == title && d.message == message
	return same && d.choice < 0 && is_notice(d.purpose)
}


// Whether a dialog has nothing to answer but that it was read
@(private = "file")
is_notice :: proc(purpose: Dialog_Purpose) -> bool {
	#partial switch _ in purpose {
	case Notice, Unsaved_Told, Copies_Failing: return true
	}
	return false
}


// Whether a dialog for `P` is up or waits
dialog_asks :: proc($P: typeid) -> bool {
	_, up := g.dialog.purpose.(P)
	if up do return true

	for d in g.dialogs {
		_, waits := d.purpose.(P)
		if waits do return true
	}
	return false
}


// Takes the dialog up away without answering it. The next one waiting shows
// at the next frame
dialog_close :: proc() {
	dialog_free(&g.dialog)
}


// Takes the dialogs for `P` away without answering them, up or waiting
dialogs_drop :: proc($P: typeid) {
	_, up := g.dialog.purpose.(P)
	if up do dialog_close()

	#reverse for &d, i in g.dialogs {
		_, waits := d.purpose.(P)
		if !waits do continue

		dialog_free(&d)
		ordered_remove(&g.dialogs, i)
	}
}


// Takes every question away without answering it, up or waiting, once what
// they ask about is gone (the project was left). Notices stay
@(private)
dialogs_drop_questions :: proc() {
	if !is_message(g.dialog) do dialog_close()

	#reverse for &d, i in g.dialogs {
		if is_message(d) do continue

		dialog_free(&d)
		ordered_remove(&g.dialogs, i)
	}
}


// Whether a dialog only says something, whatever project is open
@(private = "file")
is_message :: proc(d: Dialog) -> bool {
	#partial switch _ in d.purpose {
	case Notice, Saves_Cut_Short, Unsaved_Told, Copies_Failing: return true
	}
	return false
}


// Frees what a dialog owns
@(private = "file")
dialog_free :: proc(d: ^Dialog) {
	if !d.open do return

	delete(d.title)
	delete(d.message)
	for b in d.buttons[:d.count] do delete(b.label)
	#partial switch p in d.purpose {
	case Deleting:        delete(p.path)
	case Removing_Server: delete(p.name)
	case Reloading:       delete(p.path)
	case Saves_Cut_Short: delete_paths(p.records)
	case Overwriting:     delete(p.path)
	case Git_Remote_Failed:
		delete(p.line)
		shell_command_destroy(p.run)
		delete(p.cwd)
	case Opening_Link:    delete(p.url)
	case Git_Discarding:
		delete_paths(p.tracked)
		delete(p.seen)
		delete_paths(p.untracked)
	case Restoring_Unsaved: offer_dropped(p) // the copies without an answer
	case Unsaved_Told:    delete(p.names)
	case Control_Asking:  control_ask_dropped() // unless it was answered
	}

	d^ = {choice = -1}
}


dialog_destroy :: proc() {
	dialog_close()
	for &d in g.dialogs do dialog_free(&d)
	delete(g.dialogs)
	g.dialogs = nil

	unsaved_reset()
	delete(g.unsaved.asking)
	delete(g.unsaved.ending)
}


// A message with an OK button
show_notice :: proc(title, message: string) {
	dialog_show(title, message, .Alert, {{"OK", .Primary}}, 0, 0, Notice{})
}


// --- Per frame ---------------------------------------------------------------------

// Applies a choice made last frame, then shows the next dialog waiting, unless
// the choice showed one or the unsaved-changes flow goes on
dialog_frame :: proc() {
	for {
		if g.dialog.open {
			if g.dialog.choice < 0 do return

			// Taken off the screen first: a dialog its choice shows goes there
			answered := g.dialog
			g.dialog = {choice = -1}
			dialog_apply(answered)
			dialog_free(&answered)
			continue
		}

		if len(g.dialogs) == 0 || g.unsaved.then != nil {
			return
		}
		next := g.dialogs[0]
		ordered_remove(&g.dialogs, 0)
		dialog_put_up(next)
	}
}


// What the choice made in a dialog does
@(private = "file")
dialog_apply :: proc(d: Dialog) {
	choice := d.choice
	confirmed := choice != d.cancel

	switch p in d.purpose {
	case Notice, Copies_Failing:

	case Saves_Cut_Short:
		io_post_told({owned.clone_all(p.records)})

	case Reset_Settings:
		if !confirmed do break

		switch p.scope {
		case .User:
			settings_file_reset_all(&g.settings)
			settings_reset_all(&g.settings)
			settings_changed()
		case .Project:
			settings_clear_project(&g.settings)
			project_settings_changed()
		}

	case Removing_Server:
		if confirmed do settings_remove_server(p.name)

	case Applying_Edit:
		lsp_edit_confirmed(confirmed)

	case Reloading:
		reload_answer(p.path, reload = confirmed)

	case Overwriting:
		if p.in_flow {
			unsaved_overwrite_answer(p.path, confirmed)
		} else {
			overwrite_answer(p.path, confirmed, p.exact)
		}

	case Opening_Large:
		large_file_answer(p.id, open = confirmed)

	case Git_Discarding:
		git_discard_answer(p, confirmed)

	case Git_Remote_Failed:
		git_remote_failed_answer(p, run = confirmed)

	case Opening_Link:
		if confirmed do _ = sdl.OpenURL(strings.clone_to_cstring(p.url, context.temp_allocator))

	case Restoring_Unsaved:
		offer_answer(p, choice)

	case Unsaved_Told:
		offer_told(p)

	case Control_Asking:
		control_ask_answer(allowed = confirmed)

	case Unsaved_Step:
		unsaved_answer((^Pane)(p), choice)

	case Ending_Programs:
		programs_answer(confirmed)

	case Waiting_For_Git:
		git_wait_answer(confirmed)

	case Deleting:
		if confirmed do delete_path(p.path, p.permanent)
	}
}


// How long after a careful dialog came up, or after typing, it takes no answer: one
// that appears as the user types or clicks isn't answered by what they were doing
ANSWER_SETTLE :: 500 * time.Millisecond


// Whether the dialog asks what typo ctl may do, or is about unsaved text: whether to
// restore it, how long it is kept, or that it isn't copied
@(private = "file")
dialog_is_careful :: proc() -> bool {
	#partial switch _ in g.dialog.purpose {
	case Control_Asking, Restoring_Unsaved, Unsaved_Told, Copies_Failing: return true
	}
	return false
}


// Whether the dialog has only just come up, too soon for an answer. Its buttons are
// dimmed meanwhile
@(private)
dialog_settling :: proc() -> bool {
	return dialog_is_careful() && time.tick_since(g.dialog.shown) < ANSWER_SETTLE
}


// Whether a press on a button may answer the dialog. A careful one takes only the
// user's own, never typo ctl's
@(private)
dialog_takes_answer :: proc() -> bool {
	return !dialog_settling() && !(g.control_input && dialog_is_careful())
}


// Whether a key may: a careful dialog takes none as the user goes on typing. Enter
// chooses only a while after any other key, as a Tab and an Enter are typed into a
// text too; pressed again and again it does in the end
@(private = "file")
dialog_takes_key :: proc(event: sdl.KeyboardEvent) -> bool {
	if !dialog_takes_answer() do return false
	if !dialog_is_careful() do return true

	// A key held down since before says nothing
	if event.repeat do return false

	since := is_enter(event.key) ? g.dialog.pressed : g.dialog.typed
	return time.tick_since(since) >= ANSWER_SETTLE
}


// Notes when the user pressed a key other than Enter. A key held down counts once,
// so one that is stuck doesn't keep the dialog from being answered, and typo ctl's
// say nothing of what the user does
@(private = "file")
dialog_note_key :: proc(event: sdl.KeyboardEvent) {
	if g.control_input || event.repeat || is_enter(event.key) {
		return
	}
	g.dialog.pressed = time.tick_now()
	if !is_dialog_key(event.key) do g.dialog.typed = g.dialog.pressed
}


@(private = "file")
is_enter :: proc(key: sdl.Keycode) -> bool {
	return key == sdl.K_RETURN || key == sdl.K_KP_ENTER
}


// Keys while the dialog is open; it takes them all
dialog_handle_event :: proc(event: ^sdl.Event) -> bool {
	d := &g.dialog
	if !d.open do return false
	if event.type != .KEY_DOWN do return true

	dialog_note_key(event.key)
	if !dialog_takes_key(event.key) do return true

	shift := event.key.mod & sdl.KMOD_SHIFT != {}
	step := shift ? d.count - 1 : 1

	switch event.key.key {
	case sdl.K_RETURN, sdl.K_KP_ENTER: d.choice = d.focus
	case sdl.K_ESCAPE:                 d.choice = d.cancel
	case sdl.K_TAB:                    d.focus = (d.focus + step) % d.count
	case sdl.K_LEFT:                   d.focus = max(d.focus - 1, 0)
	case sdl.K_RIGHT:                  d.focus = min(d.focus + 1, d.count - 1)
	}
	return true
}


// Whether a dialog has a use for the key, alone or, as Shift, with another
@(private = "file")
is_dialog_key :: proc(key: sdl.Keycode) -> bool {
	switch key {
	case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_ESCAPE, sdl.K_TAB, sdl.K_LEFT, sdl.K_RIGHT,
	     sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL, sdl.K_LALT, sdl.K_RALT:
		return true
	}
	return false
}


// --- UI ----------------------------------------------------------------------------

DIALOG_WIDTH   :: 420
DIALOG_PAD_X   :: 20
DIALOG_MARGIN  :: 16  // at least this between it and the window's edges

// A dialog's height besides its message: the title, the buttons, the padding
@(private = "file")
DIALOG_AROUND :: 125

// What a dialog's message has room for in the window as it is
Message_Room :: struct {
	width: f32, // of a line, 0 while the window's size isn't known
	lines: int,
}


dialog_message_room :: proc() -> Message_Room {
	if g.window_w == 0 || g.window_h == 0 {
		return {lines = max(int)}
	}
	height := f32(g.window_h) - 2 * DIALOG_MARGIN - DIALOG_AROUND
	return {dialog_message_width(), max(int(height / PARAGRAPH_LINE_HEIGHT), 0)}
}


@(private = "file")
dialog_message_width :: proc() -> f32 {
	return max(min(DIALOG_WIDTH, f32(g.window_w) - 2 * DIALOG_MARGIN) - 2 * DIALOG_PAD_X, 1)
}


dialog_ui :: proc() {
	d := &g.dialog
	if !d.open do return

	g.in_popup = true
	defer g.in_popup = false

	window := [2]f32{f32(g.window_w), f32(g.window_h)}

	// The dimmed window, with the panel in its middle
	if clay.UI(clay.ID("DialogBackdrop"))({
		layout = {
			sizing = {clay.SizingFixed(window.x), clay.SizingFixed(window.y)},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = gfx.theme.backdrop,
		floating = {attachTo = .Root, zIndex = 150},
		transition = transition({.BackgroundColor}, .Clear),
	}) {
		if clay.UI(clay.ID("Dialog"))({
			layout = {
				sizing = {width = clay.SizingFixed(dialog_message_width() + 2 * DIALOG_PAD_X)},
				layoutDirection = .TopToBottom,
				padding = {left = DIALOG_PAD_X, right = DIALOG_PAD_X, top = 18, bottom = 18},
				childGap = 12,
			},
			backgroundColor = gfx.theme.panel,
			overlayColor = clear_overlay(gfx.theme.panel),
			cornerRadius = clay.CornerRadiusAll(10),
			border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
			transition = transition({.OverlayColor}, .Fade, 0.15),
		}) {
			// Icon and title
			if clay.UI()({layout = {childGap = 10, childAlignment = {y = .Center}}}) {
				danger := d.buttons[d.focus].role == .Danger
				icon(d.icon, danger ? gfx.theme.error : gfx.theme.accent, 18)
				label(d.title, gfx.theme.text_bright, 15, .SemiBold)
			}

			// The message, a long path or link broken to fit
			if d.message != "" {
				paragraph(d.message, gfx.theme.text_dim, dialog_message_width())
			}

			// Buttons, on the right
			if clay.UI()({
				layout = {sizing = {width = clay.SizingGrow()}, padding = {top = 6}, childGap = 8},
			}) {
				push_right()
				settling := dialog_settling()
				for b, i in d.buttons[:d.count] {
					id := clay.ID("DialogButton", u32(i))
					pressed := dialog_button(id, b, i == d.focus, settling)
					if pressed && dialog_takes_answer() {
						d.choice = i
					}
				}
			}
		}
	}
}


// How much of the panel's color covers a button that takes no answer yet
@(private = "file")
DIALOG_DIM :: 150


// `dimmed`: it takes no answer yet
@(private = "file")
dialog_button :: proc(id: clay.ElementId, b: Dialog_Button, focused, dimmed: bool) -> bool {
	// A plain button lightens under the pointer; a filled one steps away from its label
	bg, fg := gfx.theme.hover, gfx.theme.text
	hover_bg := bg
	overlay := clay.Color{255, 255, 255, 30}
	switch b.role {
	case .Normal:
	case .Primary:
		bg, fg, hover_bg = gfx.theme.accent, gfx.theme.on_accent, gfx.theme.accent_hover
		overlay = {}
	case .Danger:
		bg, fg, hover_bg = gfx.theme.error, gfx.theme.on_error, gfx.theme.error_hover
		overlay = {}
	}

	border: clay.BorderElementConfig
	if focused {
		border = {color = gfx.theme.text_bright, width = clay.BorderOutside(1)}
	}

	resting: clay.Color
	if dimmed {
		resting = gfx.theme.panel
		resting.a = DIALOG_DIM
		hover_bg, overlay = bg, resting
	}

	if clay.UI(id)({
		layout = {
			padding = {left = 14, right = 14, top = 6, bottom = 6},
			childAlignment = {y = .Center},
		},
		backgroundColor = clay.Hovered() ? hover_bg : bg,
		overlayColor = clay.Hovered() ? overlay : resting,
		cornerRadius = clay.CornerRadiusAll(6),
		border = border,
	}) {
		label(b.label, fg, 13, .SemiBold)
	}
	return clicked(id)
}


// --- Unsaved changes ---------------------------------------------------------------

// Closing a pane, opening a folder or quitting first asks about each file with
// unsaved changes, one dialog at a time, then, if programs run in terminals it
// would end, about those (terminal_programs.odin); then does what was asked,
// unless cancelled. Before each question, and before doing it, the flow waits
// for every write under way to land (the writer thread saves): a file a write
// saved isn't asked about, and a failed write stops the flow. It looks for
// unsaved changes anew each time, so it never ends text that came while it
// waited; "Don't save" is for the text as it was then (Document.given_up). Last, a git
// command quitting would end (a commit with its hooks, a push) is waited for,
// a dialog saying so with a way to go on without it: a hook can run forever.
// One that fails stops the flow, so its reason is seen

Closing_Pane :: distinct ^Pane
Quit :: struct {}
Repinning :: struct {
	pane:   ^Pane, // a terminal, restarted pinned (in herdr-core) or here
	pinned: bool,
}

// typo restarting (control.odin): for a control request, which the flow
// answers, or nil for the Restart typo command
Restarting :: distinct ^Control_Job

After_Unsaved :: union {
	Closing_Pane,
	Open_Folder, // owned
	Quit,
	Repinning,
	Restarting,  // owned
}

Unsaved_Flow :: struct {
	asking:   [dynamic]^Pane, // files with unsaved changes still to ask about
	then:     After_Unsaved,
	waiting:  bool, // for writes under way to land (unsaved_frame)

	// The terminals `then` ends, and what runs in them
	programs: Programs_Step,
	ending:   [dynamic]^Pane, // checked terminals; nil for one closed meanwhile
	check:    ^Programs_Check,

	git_let_go: bool, // the user goes on without waiting for git
}

Programs_Step :: enum {
	Unchecked,
	Checking,  // the check's thread lists them (unsaved_frame)
	Asking,    // the dialog asks whether to end them
	Confirmed, // none run, or ending them was confirmed
}


// Whether a dialog is a question of the flow's
@(private = "file")
asked_by_flow :: proc(purpose: Dialog_Purpose) -> bool {
	#partial switch p in purpose {
	case Unsaved_Step, Ending_Programs, Waiting_For_Git: return true
	case Overwriting: return p.in_flow
	}
	return false
}


// Takes the flow's question away, if one is up. None waits: they go before
// every other dialog
@(private = "file")
flow_question_withdraw :: proc() {
	if asked_by_flow(g.dialog.purpose) do dialog_close()
}


// Asks about the unsaved changes in the panes `then` closes, then does it
resolve_unsaved :: proc(then: After_Unsaved) {
	unsaved_reset()
	g.unsaved.then = then
	unsaved_next()
}


// Whether the flow runs, or typo is about to quit: no text is restored meanwhile
unsaved_flow_runs :: proc() -> bool {
	return g.unsaved.then != nil || g.quit
}


// The panes `then` closes
@(private = "file")
panes_closed_by :: proc(then: After_Unsaved) -> []^Pane {
	switch t in then {
	case Closing_Pane:
		panes := make([]^Pane, 1, context.temp_allocator)
		panes[0] = (^Pane)(t)
		return panes
	case Open_Folder, Quit, Restarting:
		return g.panes.open[:]
	case Repinning: // a terminal, which it doesn't close
	}
	return nil
}


// Whether the user chose to lose the document's changes, as they are
@(private)
changes_given_up :: proc(d: ^Document) -> bool {
	version, given_up := d.given_up.?
	return given_up && version == d.text.version
}


// Whether a pane among `panes` closing is asked about: its document is
// modified, isn't given up or asked about through another of them, and no view
// outside them keeps it
@(private = "file")
asks_about :: proc(p: ^Pane, panes: []^Pane) -> bool {
	e := pane_editor(p)
	if e == nil || !editor_is_modified(e) || changes_given_up(e.doc) {
		return false
	}

	for asked in g.unsaved.asking {
		if pane_editor(asked).doc == e.doc do return false
	}
	for v in e.views {
		q := pane_of_view(v)
		if q == nil || !slice.contains(panes, q) {
			return false
		}
	}
	return true
}


panes_unsaved :: proc() -> bool {
	for p in g.panes.open {
		if pane_modified(p) do return true
	}
	return false
}


// Ends the flow, its question with it. What waited for it goes on: dialogs, and
// text being restored. Unless it is `done`, nothing the user gave up is lost
@(private = "file")
unsaved_reset :: proc(done := false) {
	u := &g.unsaved
	if !done {
		for d in all_documents() do d.given_up = nil
	}
	flow_question_withdraw()
	if u.then != nil do wake_main_loop(nil)
	if len(g.dialogs) > 0 do wake_main_loop(nil)

	#partial switch t in u.then {
	case Open_Folder:
		delete(string(t))
	case Restarting:
		restart_declined((^Control_Job)(t))
	}
	u.then = nil
	u.waiting = false
	clear(&u.asking)

	programs_check_release(u.check)
	u.check = nil
	u.programs = .Unchecked
	clear(&u.ending)
	u.git_let_go = false
}


// Per frame: goes on once the writes the flow waits for have landed, or the
// programs in the terminals were listed
unsaved_frame :: proc() {
	u := &g.unsaved
	listed := u.programs == .Checking && programs_check_done(u.check)
	if (u.waiting && !saves_pending()) || listed {
		unsaved_next()
	}
}


// A write failed while the flow runs: it stops, and says so. False if no flow
// runs
unsaved_save_failed :: proc(e: ^Editor, problem: string) -> bool {
	if g.unsaved.then == nil do return false

	unsaved_reset()
	message := fmt.tprintf(
		"%s could not be saved (%s), so nothing was closed.",
		relative_to_root(e.path),
		problem,
	)
	show_notice("Couldn't save", message)
	return true
}


// A pane closed while the flow runs: it isn't asked about, or closed, anymore.
// A question about it is withdrawn, and the flow goes on with what is left
unsaved_forget :: proc(p: ^Pane) {
	u := &g.unsaved
	moot := false

	if i, found := slice.linear_search(u.asking[:], p); found {
		ordered_remove(&u.asking, i)
		moot = i == 0 // the file asked about is the first
	}
	if i, found := slice.linear_search(u.ending[:], p); found {
		u.ending[i] = nil // still the check's i-th shell
	}
	if closing, ok := u.then.(Closing_Pane); ok && (^Pane)(closing) == p {
		u.then = nil
		moot = true
	}
	if repin, ok := u.then.(Repinning); ok && repin.pane == p {
		u.then = nil
		moot = true
	}
	if !moot do return

	// Not from here, in the middle of closing the pane: at the next unsaved_frame
	flow_question_withdraw()
	u.waiting = true
	wake_main_loop(nil)
}


// Asks about the next file, or, with none left, does what was asked. Waits
// for writes under way first. The files are looked for anew: one saved meanwhile
// isn't asked about, one changed or restored meanwhile is
@(private = "file")
unsaved_next :: proc() {
	u := &g.unsaved
	clear(&u.asking)
	panes := panes_closed_by(u.then)
	for p in panes {
		if asks_about(p, panes) do append(&u.asking, p)
	}

	u.waiting = saves_pending()
	if u.waiting do return


	if len(u.asking) > 0 {
		e := pane_editor(u.asking[0])
		name := relative_to_root(e.path)
		dialog_show(
			"Unsaved changes",
			fmt.tprintf("Save the changes to %s? They are lost if you don't.", name),
			.Alert,
			{{"Save", .Primary}, {"Don't save", .Normal}, {"Cancel", .Normal}},
			focus = 0,
			cancel = 2,
			purpose = Unsaved_Step(u.asking[0]),
		)
		return
	}

	// Nothing left to do: its pane closed meanwhile (a check under way is let go)
	if u.then == nil {
		unsaved_reset()
		return
	}

	// Programs running in terminals it ends are asked about
	if u.programs != .Confirmed {
		check_programs()
		if u.programs != .Confirmed do return
	}

	// So is a git command
	if !u.git_let_go && flow_waits_for_git() {
		ask_git_wait()
		return
	}

	switch t in u.then {
	case Closing_Pane:
		pane_close((^Pane)(t), ask = false)

	case Open_Folder:
		project_leave()
		dialogs_drop_questions()
		open_folder(string(t))

	case Quit:
		// Seen at the start of a frame: the loop may be about to sleep
		g.quit = true
		wake_main_loop(nil)

	case Repinning:
		terminal_repin(t.pane, t.pinned)

	case Restarting:
		u.then = nil // answered here, not declined by the reset
		restart_go((^Control_Job)(t))
	}

	unsaved_reset(done = true)
}


// The flow's step for running programs: starts listing what runs in the
// terminals it ends, then, once listed, asks if any runs a program
@(private = "file")
check_programs :: proc() {
	u := &g.unsaved

	switch u.programs {
	case .Unchecked:
		append(&u.ending, ..terminals_ended_by(u.then))
		if len(u.ending) == 0 {
			u.programs = .Confirmed
			return
		}
		u.check = programs_check_start(u.ending[:])
		u.programs = .Checking

	case .Checking:
		if !programs_check_done(u.check) do return

		// The terminals that run one, each with the first it runs
		running := make([dynamic]^Pane, context.temp_allocator)
		names := make([dynamic]string, context.temp_allocator)
		for p, i in u.ending {
			name := programs_check_first(u.check, i)
			if p == nil || name == "" {
				continue
			}

			append(&running, p)
			append(&names, strings.clone(name, context.temp_allocator))
		}
		programs_check_release(u.check)
		u.check = nil

		if len(running) == 0 {
			u.programs = .Confirmed
			return
		}
		u.programs = .Asking
		ask_ending_programs(running[:], names[:])

	case .Asking, .Confirmed:
	}
}


// Asks whether to end the programs running in terminals, naming them
@(private = "file")
ask_ending_programs :: proc(running: []^Pane, names: []string) {
	u := &g.unsaved

	// What ends them
	title, button, doing: string
	switch t in u.then {
	case Closing_Pane:
		title, button, doing = "Close the terminal?", "Close terminal", "Closing the terminal"
	case Open_Folder:
		title, button, doing = "Open another folder?", "Open folder", "Opening another folder"
	case Quit:
		title, button, doing = "Quit typo?", "Quit", "Quitting"
	case Restarting:
		title, button, doing = "Restart typo?", "Restart", "Restarting typo"
	case Repinning:
		if t.pinned {
			title, button = "Pin the terminal?", "Pin"
			doing = "Pinning restarts the terminal in herdr-core, which"
		} else {
			title, button = "Unpin the terminal?", "Unpin"
			doing = "Unpinning restarts the terminal here, which"
		}
	}

	message: string
	if len(running) == 1 {
		place := pane_title(running[0])
		message = fmt.tprintf("%s is still running in %s. %s ends it.", names[0], place, doing)
	} else {
		list := strings.join(names, ", ", context.temp_allocator)
		message = fmt.tprintf(
			"Programs are still running in %d terminals (%s). %s ends them.",
			len(running),
			list,
			doing,
		)
	}

	dialog_show(
		title,
		message,
		.Terminal,
		{{button, .Danger}, {"Cancel", .Normal}},
		focus = 1,
		cancel = 1,
		purpose = Ending_Programs{},
	)
}


// End them, or Cancel
@(private = "file")
programs_answer :: proc(confirmed: bool) {
	u := &g.unsaved
	if !confirmed || u.programs != .Asking {
		unsaved_reset()
		return
	}

	u.programs = .Confirmed
	unsaved_next()
}


// Whether a git command runs that what the flow ends with would end, or, when
// it opens another folder, leave out of sight
@(private = "file")
flow_waits_for_git :: proc() -> bool {
	#partial switch _ in g.unsaved.then {
	case Quit, Restarting: return git_command_running()
	case Open_Folder:      return g.git.remote != nil
	}
	return false
}


// Says the flow waits for the git command under way, and offers to go on
// without it. The dialog goes once the command ended (unsaved_git_ended)
@(private = "file")
ask_git_wait :: proc() {
	name := git_command_name()

	title := fmt.tprintf("Waiting for the %s", name)
	then, button, now: string
	#partial switch _ in g.unsaved.then {
	case Quit:
		then, button, now = "typo quits", "Quit now", "Quitting now ends it"
	case Restarting:
		then, button, now = "typo restarts", "Restart now", "Restarting now ends it"
	case Open_Folder:
		then, button = "The other folder opens", "Open now"
		now = "Opened now, it goes on, and typo says if it fails"
	}

	// Ended in its middle, a commit can leave the index locked
	_, leaves := g.unsaved.then.(Open_Folder)
	locks := !leaves && name == "commit"
	after := locks ? ", which can leave the repository locked" : ""

	dialog_show(
		title,
		fmt.tprintf("git %s is still running. %s once it is done. %s%s.", name, then, now, after),
		.Git_Branch,
		{{button, .Danger}, {"Cancel", .Normal}},
		focus = 1,
		cancel = 1,
		purpose = Waiting_For_Git{},
	)
}


// Go on without waiting for git, or Cancel
@(private = "file")
git_wait_answer :: proc(confirmed: bool) {
	if !confirmed {
		unsaved_reset()
		return
	}

	g.unsaved.git_let_go = true
	unsaved_next()
}


// A git command ended: a flow waiting for it goes on, one it failed under
// stops, so the failure isn't missed. `left`: it ran in the repository before,
// which opening a folder doesn't wait for
unsaved_git_ended :: proc(failed, left: bool) {
	#partial switch _ in g.unsaved.then {
	case Quit, Restarting:
	case Open_Folder:
		if left do return
	case:
		return
	}

	if failed {
		unsaved_reset()
		return
	}

	_, waits := g.dialog.purpose.(Waiting_For_Git)
	if !waits do return

	// At the next unsaved_frame, once this result was taken in
	dialog_close()
	g.unsaved.waiting = true
	wake_main_loop(nil)
}


// Save, Don't save or Cancel for the file in `p`, the pane asked about. One
// not among those to ask about has closed since: only Cancel means anything
@(private = "file")
unsaved_answer :: proc(p: ^Pane, choice: int) {
	u := &g.unsaved
	asked := slice.contains(u.asking[:], p)

	switch choice {
	case 0: // Save, asking first if the file on disk isn't what typo read
		if !asked {
			unsaved_next()
			return
		}

		e := pane_editor(p)
		if e.disk.pending != nil {
			ask_overwrite(e, .Changed, in_flow = true)
		} else {
			unsaved_save(e, .Ask_In_Flow)
		}

	case 1: // Don't save
		if asked {
			d := pane_editor(p).doc
			d.given_up = d.text.version
		}
		unsaved_next()

	case: // Cancel
		unsaved_reset()
	}
}


// Whether the flow has yet to settle a file's changes
unsaved_asks_about :: proc(e: ^Editor) -> bool {
	for p in g.unsaved.asking {
		if pane_editor(p).doc == e.doc do return true
	}
	return false
}


// The flow waits for its question's answer, no longer for the write
unsaved_hold :: proc() {
	g.unsaved.waiting = false
}


// Saves a file the flow asked about, then goes on (asking again if it is
// edited before the write landed)
@(private = "file")
unsaved_save :: proc(e: ^Editor, over := Save_Over.Replace) {
	saved := editor_save(e, over = over)
	if asked_by_flow(g.dialog.purpose) do return // written at once, and asked about

	if !saved {
		name := strings.clone(relative_to_root(e.path), context.temp_allocator)
		unsaved_reset()
		message := fmt.tprintf("%s could not be saved, so nothing was closed.", name)
		show_notice("Couldn't save", message)
		return
	}
	unsaved_next()
}


// Save over the version on disk, or Cancel, which stops the flow
@(private = "file")
unsaved_overwrite_answer :: proc(path: string, confirmed: bool) {
	u := &g.unsaved
	if !confirmed {
		unsaved_reset()
		return
	}

	// The file asked about, unless it closed meanwhile
	if len(u.asking) > 0 {
		e := pane_editor(u.asking[0])
		if e != nil && e.disk.path == path {
			unsaved_save(e)
			return
		}
	}
	unsaved_next()
}


// --- Files -------------------------------------------------------------------------

// Asks before deleting a file or folder: to the trash, or, when the item
// can't go there, permanently
ask_delete_file :: proc(path: string, permanent := false) {
	name := filepath.base(path)
	what := workspace_is_folder(&g.workspace, path) ? "The folder and everything in it" : "The file"

	message, button: string
	if permanent {
		message = fmt.tprintf(
			"%s can't be moved to the %s, so it would be deleted permanently. %s",
			what,
			TRASH_NAME,
			"This can't be undone.",
		)
		button = "Delete permanently"
	} else {
		message = fmt.tprintf("%s will be moved to the %s.", what, TRASH_NAME)
		button = fmt.tprintf("Move to %s", TRASH_NAME)
	}

	// Unsaved changes in it go too
	for d in all_documents() {
		e := d.views[0]
		if editor_is_modified(e) && path_within(e.path, path) {
			lost := filepath.base(e.path)
			message = fmt.tprintf("%s Unsaved changes in %s are lost.", message, lost)
			break
		}
	}

	title := permanent ? "Delete \"%s\" permanently?" : "Delete \"%s\"?"
	buttons := []Dialog_Button{{button, .Danger}, {"Cancel", .Normal}}
	dialog_show(
		fmt.tprintf(title, name),
		message,
		.Trash,
		buttons,
		focus = permanent ? 1 : 0,
		cancel = 1,
		purpose = Deleting{strings.clone(path), permanent},
	)
}


// Asks before resetting the user's settings, or removing the project's values
ask_reset_settings :: proc(scope := Settings_Scope.User) {
	message := "Reset all settings to their defaults? Keybindings, language servers' " +
	           "settings and plugins' settings are reset too."
	if scope == .Project {
		message = "Remove every setting this project sets, so yours apply? Its pinned " +
		          "files stay."
	}

	dialog_show(
		"Reset settings",
		message,
		.Alert,
		{{"Reset all", .Danger}, {"Cancel", .Normal}},
		focus = 1,
		cancel = 1,
		purpose = Reset_Settings{scope},
	)
}


// Asks before removing a server the settings added
ask_remove_server :: proc(name: string) {
	dialog_show(
		"Remove server",
		fmt.tprintf("Remove the language server \"%s\" from the settings?", name),
		.Trash,
		{{"Remove", .Danger}, {"Cancel", .Normal}},
		focus = 1,
		cancel = 1,
		purpose = Removing_Server{strings.clone(name)},
	)
}
