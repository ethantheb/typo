package editor

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "recovery"

// Copies of unsaved text: made as the user types, gone once nothing is unsaved,
// and offered by the next typo when this one ended without a chance to ask.
// The copies' threads run; a crash is a typo that stops where it is, its files
// left with the name of a process that is gone (typo_dies)


@(private = "file")
Copies_Test :: struct {
	dir:      string, // the settings' folder
	root:     string, // the project's
	saved:    Settings_Path,
	bindings: Bindings,
}

@(private = "file")
Settings_Path :: struct {
	path:      string,
	user, now: bool, // keep_unsaved
	restored:  bool,
}


@(private = "file")
test_begin :: proc(ct: ^Copies_Test, name: string) {
	ct.dir = temp_project(fmt.tprintf("%s-settings", name))
	ct.root = temp_project(name)
	ct.saved = {
		g.settings.path,
		g.settings.user.keep_unsaved,
		g.settings.keep_unsaved,
		g.project.restored,
	}
	ct.bindings = g.settings.bindings
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	g.settings.path = strings.clone(in_dir(ct.dir, "settings.toml"))
	keep_unsaved(true)
	typo_starts(ct)
}


@(private = "file")
test_end :: proc(ct: ^Copies_Test) {
	for d in all_documents() do d.given_up = d.text.version
	copies_quitting()
	no_dialogs()
	close_test_project()
	copies_destroy()
	delete(g.settings.path)
	g.settings.path = ct.saved.path
	g.settings.user.keep_unsaved = ct.saved.user
	g.settings.keep_unsaved = ct.saved.now
	g.project.restored = ct.saved.restored
	g.settings.bindings = ct.bindings
	_ = os.remove_all(ct.dir)
	_ = os.remove_all(ct.root)
}


// Takes every dialog away, unanswered
@(private = "file")
no_dialogs :: proc() {
	dialog_destroy()
	g.unsaved = {}
}


@(private = "file")
keep_unsaved :: proc(on: bool) {
	g.settings.user.keep_unsaved = on
	g.settings.keep_unsaved = on
}


@(private = "file")
typo_starts :: proc(ct: ^Copies_Test) {
	g.project.restored = true // the window keeps its size
	open_project(ct.root)
	keep_unsaved(g.settings.user.keep_unsaved)
	copies_init(copies_path(g.settings.path))
}


// typo ends without a chance to do anything: its copies stay as they are, of a
// process that is gone
@(private = "file")
typo_dies :: proc(ct: ^Copies_Test) {
	copies_wait()

	// Out of the way of what a test must end in order
	folder := in_dir(ct.dir, COPIES_FOLDER)
	left := in_dir(ct.dir, "left")
	_ = os.make_directory_all(folder)
	_ = os.rename(folder, left)

	copies.keep = true
	no_dialogs()
	close_test_project()
	copies_destroy()
	_ = os.remove_all(folder)
	_ = os.rename(left, folder)

	@(static) dead := 2147480000
	dead += 1
	for name in copy_names(ct) {
		n, ok := recovery.name_parse(name)
		if !ok || n.owner.pid != os.get_pid() {
			continue
		}
		n.owner = {dead, 1}
		_ = os.rename(in_dir(folder, name), recovery.path_of(folder, n))
	}
}


@(private = "file")
one_frame :: proc() {
	file_load_frame()
	copies_frame()
	dialog_frame()
}


// Runs frames until the threads have nothing left and nothing is being restored
@(private = "file")
copies_wait :: proc() {
	start := time.tick_now()
	for time.tick_since(start) < 20 * time.Second {
		one_frame()
		restoring := false
		for r in copies.offer.restores {
			restoring ||= r.step != .Asked && !unsaved_flow_runs()
		}
		busy := copies_busy(.Writer) || copies_busy(.Looker)
		if !busy && !restoring && len(copies.results) == 0 {
			one_frame()
			return
		}
		time.sleep(time.Millisecond)
	}
}


// As if the edits had rested, or gone on, for a while
@(private = "file")
time_passes :: proc(d: ^Document, passed: time.Duration) {
	copies_frame()
	d.copy.edited = time.tick_add(d.copy.edited, -passed)
	d.copy.since = time.tick_add(d.copy.since, -passed)
	copies_wait()
}


@(private = "file")
copy_names :: proc(ct: ^Copies_Test) -> []string {
	folder := in_dir(ct.dir, COPIES_FOLDER)
	infos, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	names := make([]string, len(infos), context.temp_allocator)
	for info, i in infos do names[i] = info.name
	return names
}


// The only copy there is
@(private = "file")
one_copy :: proc(
	t: ^testing.T,
	ct: ^Copies_Test,
	loc := #caller_location,
) -> (
	facts: recovery.Facts,
	text: string,
) {
	names := copy_names(ct)
	testing.expect_value(t, len(names), 1, loc = loc)
	if len(names) != 1 do return

	bytes: []u8
	state: recovery.State
	path := in_dir(ct.dir, COPIES_FOLDER, names[0])
	facts, bytes, state = recovery.read(path, context.temp_allocator)
	testing.expect_value(t, state, recovery.State.Whole, loc = loc)
	return facts, string(bytes)
}


@(private = "file")
open_and_type :: proc(path, text: string) -> ^Editor {
	e := panes_open_file(path).content.(^Editor)
	editor_wait_loaded(e)
	key_type(text)
	return e
}


// A copy left by a typo that is gone, of a file typed into
@(private = "file")
type_and_die :: proc(ct: ^Copies_Test, path, text: string) {
	e := open_and_type(path, text)
	time_passes(e.doc, COPY_REST)
	typo_dies(ct)
}


@(private = "file")
offered :: proc(t: ^testing.T, loc := #caller_location) -> bool {
	copies_wait()
	_, up := g.dialog.purpose.(Restoring_Unsaved)
	testing.expect(t, g.dialog.open && up, "nothing is offered", loc = loc)
	return up
}


// Answers the question with a key, once it has shown a while
@(private = "file")
answer :: proc(key: sdl.Keycode, times := 1) {
	dialog_seen_a_while()
	for _ in 0 ..< times {
		event := key_event(key)
		handle_key_event(&event)
	}
	copies_wait()
}


@(private = "file")
text_of :: proc(path: string) -> string {
	d := document_with_path(path)
	return d != nil && d.status == .Text ? buffer.text(&d.text) : "(not open)"
}


// Copies stay on this computer: not in the settings' folder, which a company's
// roaming profile takes along, but beside a settings file named by TYPO_SETTINGS,
// so that a test never comes near the user's
@(test)
test_where_copies_are :: proc(t: ^testing.T) {
	beside := in_dir("somewhere", COPIES_FOLDER)
	testing.expect_value(t, copies_path(in_dir("somewhere", "settings.toml")), beside)

	folder := copies_path("")
	testing.expect_value(t, os.base(folder), COPIES_FOLDER)
	when ODIN_OS == .Windows {
		local := os.get_env("LOCALAPPDATA", context.temp_allocator)
		roaming := os.get_env("APPDATA", context.temp_allocator)
		testing.expect_value(t, folder, in_dir(in_dir(local, "typo"), COPIES_FOLDER))
		testing.expect(t, !path_within(folder, roaming), folder)
	}
}


// --- Made and removed --------------------------------------------------------------

// A copy is made once typing rests, and while it doesn't within COPY_EVERY; it has
// the text, and what is known of the file
@(test)
test_copy_made_as_the_user_types :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-typed")
	defer test_end(&ct)

	path := write_in(ct.root, "a.txt", "\xef\xbb\xbfone\n")
	e := open_and_type(path, "x")
	copies_wait()
	testing.expect_value(t, len(copy_names(&ct)), 0)

	time_passes(e.doc, COPY_REST)
	facts, text := one_copy(t, &ct)
	testing.expect_value(t, text, "xone\n")
	testing.expect_value(t, facts.path, path)
	testing.expect_value(t, facts.root, ct.root)
	testing.expect(t, facts.bom && !facts.gone)
	testing.expect_value(t, facts.hash, e.disk.hash)

	// Steady typing: never a rest
	key_type("y")
	copies_frame()
	e.copy.since = time.tick_add(e.copy.since, -COPY_EVERY)
	key_type("z")
	copies_wait()
	_, text = one_copy(t, &ct)
	testing.expect_value(t, text, "xyzone\n")

	// Nothing new, nothing written
	name := copy_names(&ct)[0]
	time_passes(e.doc, COPY_EVERY)
	testing.expect_value(t, copy_names(&ct)[0], name)
	testing.expect_value(t, read_in(ct.root, "a.txt"), "\xef\xbb\xbfone\n")

	// Renamed: the next one has its new path
	document_set_path(e.doc, in_dir(ct.root, "b.txt"))
	time_passes(e.doc, COPY_REST)
	facts, _ = one_copy(t, &ct)
	testing.expect_value(t, facts.path, in_dir(ct.root, "b.txt"))
}


// However long the user types without a rest, a frame every 16 ms, no more than
// COPY_EVERY of it waits for a copy (the clock is moved, not waited for)
@(test)
test_steady_typing_is_copied :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-steady")
	defer test_end(&ct)

	e := open_and_type(write_in(ct.root, "a.txt", ""), "x")
	FRAME :: 100 * time.Millisecond
	waited, longest: time.Duration
	copied := e.copy.copied
	for _ in 0 ..< 300 {
		key_type("x")
		one_frame()
		waited += FRAME
		if e.copy.copied != copied {
			copied = e.copy.copied
			longest = max(longest, waited)
			waited = 0
			copies_wait()
		}

		// A frame's time passes
		for tick in ([]^time.Tick{&e.copy.edited, &e.copy.since, &e.copy.asked}) {
			if tick^ != {} do tick^ = time.tick_add(tick^, -FRAME)
		}
	}
	longest = max(longest, waited)
	testing.expectf(t, longest <= COPY_EVERY + 2 * FRAME, "%v without a copy", longest)
	testing.expect_value(t, copy_pace(1 << 20) < COPY_EVERY, true)
}


// A frame comes when a copy is due, though nothing else happens
@(test)
test_copy_wakes_typo :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-wake")
	defer test_end(&ct)

	open_and_type(write_in(ct.root, "a.txt", ""), "x")
	copies_frame()
	wait := time.tick_diff(time.tick_now(), copies.wake)
	testing.expectf(t, wait > 0 && wait <= COPY_REST, "a frame in %v", wait)
}


// The larger a text, the further apart its copies, so they never write all the time
@(test)
test_large_texts_are_copied_less_often :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-large")
	defer test_end(&ct)

	LENGTH :: 2 * COPY_BYTES_A_SECOND
	text := strings.repeat("0123456789abcde\n", LENGTH / 16)
	defer delete(text)
	e := open_and_type(write_in(ct.root, "a.txt", text), "x")
	time_passes(e.doc, COPY_REST)
	first := e.copy.copied
	testing.expect_value(t, first.version, e.buf.version)

	key_type("x")
	time_passes(e.doc, COPY_REST)
	testing.expect(t, e.copy.copied == first, "copied again after a second")

	e.copy.asked = time.tick_add(e.copy.asked, -2 * time.Second)
	time_passes(e.doc, COPY_REST)
	testing.expect_value(t, e.copy.copied.version, e.buf.version)
}


// Every way unsaved text ends takes its copy: saved, undone, reloaded, closed
// without saving, quitting
@(test)
test_copy_goes_with_the_changes :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-goes")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")

	Way :: enum {
		Saved, Undone, Typed_Back, Reloaded, Closed, Quit, Turned_Off,
	}
	for way in Way {
		_ = write_in(ct.root, "a.txt", "one\n")
		e := open_and_type(path, "x")
		time_passes(e.doc, COPY_REST)
		testing.expectf(t, len(copy_names(&ct)) == 1, "%v: no copy to begin with", way)

		switch way {
		case .Saved:      key_press(t, "ctrl+s")
		case .Undone:     key_press(t, "ctrl+z")
		case .Typed_Back:
			key_press(t, "backspace")
			key_press(t, "ctrl+s")
		case .Reloaded:   reload_apply(e, nil, nil)
		case .Closed:
			resolve_unsaved(Closing_Pane(pane_of_editor(e)))
			g.dialog.choice = 1 // Don't save
		case .Quit:
			resolve_unsaved(Quit{})
			g.dialog.choice = 1
			dialog_frame()
			copies_quitting()
			g.quit = false
		case .Turned_Off: keep_unsaved(false)
		}
		copies_wait()
		testing.expectf(t, len(copy_names(&ct)) == 0, "%v: the copy stays", way)

		pane := pane_with_file(path)
		if pane != nil do pane_close(pane, ask = false)
		keep_unsaved(true)
		copies_wait()
	}
	testing.expect(t, !g.dialog.open)
}


// Closed while its save is under way: the copy goes once the text is on disk, and
// stays for the next start when it can't be written there
@(test)
test_closed_while_saving :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-closing")
	defer test_end(&ct)
	io_init()
	defer io_destroy()

	for fails in ([]bool{false, true}) {
		path := write_in(ct.root, "a.txt", "one\n")
		e := open_and_type(path, "x")
		time_passes(e.doc, COPY_REST)

		io_hold_writes(true)
		key_press(t, "ctrl+s")
		if fails {
			// Changed meanwhile: the save is refused
			write_in(ct.root, "a.txt", "another program's\n")
		}
		pane_close(pane_with_file(path), ask = false)
		copies_wait()
		testing.expect_value(t, len(copy_names(&ct)), 1)

		io_hold_writes(false)
		wait_for_saves()
		copies_wait()
		testing.expect_value(t, len(copy_names(&ct)), fails ? 1 : 0)
	}
}


// Closed unasked with a save under way and more typed since: that is nowhere else,
// so its copy stays once the save landed
@(test)
test_closed_with_newer_text_than_saved :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-closing-newer")
	defer test_end(&ct)
	io_init()
	defer io_destroy()

	for given_up in ([]bool{false, true}) {
		path := write_in(ct.root, "a.txt", "one\n")
		e := open_and_type(path, "x")
		io_hold_writes(true)
		key_press(t, "ctrl+s")
		key_type("y")
		time_passes(e.doc, COPY_REST)
		if given_up do e.given_up = e.text.version
		pane_close(pane_with_file(path), ask = false)
		io_hold_writes(false)
		wait_for_saves()
		copies_wait()
		testing.expect_value(t, read_in(ct.root, "a.txt"), "xone\n")

		left := copy_names(&ct)
		testing.expect_value(t, len(left), 1) // the first round's
		_, text := one_copy(t, &ct)
		testing.expect_value(t, text, "xyone\n")
	}
}


// The session ends whatever is unsaved: the text as it is then has a copy before
// the message is answered, and quitting after leaves it
@(test)
test_copy_as_the_session_ends :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	g.ctx = context
	ct: Copies_Test
	test_begin(&ct, "copy-session-end")
	defer test_end(&ct)
	defer {
		session_end_frame() // the refusal settles
		g.unsaved = {}
		g.quit = false
		copies.keep = false
	}

	// Asked whether it may end, which the system needn't wait for an answer to
	path := write_in(ct.root, "a.txt", "one\n")
	open_and_type(path, "y")
	testing.expect(t, !session_may_end())
	copies_wait()
	_, text := one_copy(t, &ct)
	testing.expect_value(t, text, "yone\n")

	key_press(t, "backspace")
	key_type("x")
	session_ends()
	testing.expect(t, g.quit)
	_, text = one_copy(t, &ct)
	testing.expect_value(t, text, "xone\n")

	// As app_quit does
	copies_quitting()
	close_test_project()
	copies_destroy()
	_, text = one_copy(t, &ct)
	testing.expect_value(t, text, "xone\n")
}


// A file never saved yet has a copy, and one deleted on disk while it is open
@(test)
test_copies_of_files_not_on_disk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-new")
	defer test_end(&ct)

	path := in_dir(ct.root, "new.txt")
	e := open_and_type(path, "new text")
	testing.expect(t, e.new_file)
	time_passes(e.doc, COPY_REST)
	facts, text := one_copy(t, &ct)
	testing.expect(t, facts.gone)
	testing.expect_value(t, text, "new text")

	e.given_up = e.text.version
	pane_close(pane_with_file(path), ask = false)
	deleted := write_in(ct.root, "b.txt", "text\n")
	e = open_and_type(deleted, "")
	_ = os.remove(deleted)
	e.disk.missing = true
	time_passes(e.doc, COPY_REST)
	facts, text = one_copy(t, &ct)
	testing.expect(t, facts.gone)
	testing.expect_value(t, text, "text\n")
}


// While a copy can't be written the one before stays, and it is tried again. The user
// is told once, after the second time, and again only when it had worked in between
@(test)
test_copy_that_cannot_be_written :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-fails")
	defer test_end(&ct)

	// Something in the folder's place
	blocked := write_in(ct.dir, COPIES_FOLDER, "")
	e := open_and_type(write_in(ct.root, "a.txt", "one\n"), "x")
	time_passes(e.doc, COPY_REST)
	testing.expect(t, e.copy.failed && !g.dialog.open, "said at the first failure")
	copy_tried_again(e.doc)

	_, said := g.dialog.purpose.(Copies_Failing)
	testing.expect(t, said && strings.contains(g.dialog.message, folder_of(&ct)), "not said")
	answer(sdl.K_RETURN)

	time_passes(e.doc, COPY_REST)
	testing.expect_value(t, e.copy.failures, 2) // not tried again at once
	copy_tried_again(e.doc)
	testing.expect_value(t, e.copy.failures, 3)
	testing.expect(t, !g.dialog.open, "said again")

	_ = os.remove(blocked)
	copy_tried_again(e.doc)
	testing.expect(t, !e.copy.failed)
	_, text := one_copy(t, &ct)
	testing.expect_value(t, text, "xone\n")

	// Then for one document of two: said once, whatever the other does
	_ = os.remove_all(folder_of(&ct))
	write_in(ct.dir, COPIES_FOLDER, "")
	key_type("y")
	time_passes(e.doc, COPY_REST)
	testing.expect(t, !g.dialog.open, "failures before it worked count")
	copy_tried_again(e.doc)
	testing.expect(t, g.dialog.open, "not said again after it worked")
	answer(sdl.K_RETURN)
	_ = os.remove(blocked)
	other := open_and_type(write_in(ct.root, "b.txt", ""), "z")
	time_passes(other.doc, COPY_REST)
	testing.expect(t, !other.copy.failed && e.copy.failed && copies.failing)
}


// As once COPY_RETRY passed since a copy failed
@(private = "file")
copy_tried_again :: proc(d: ^Document) {
	copies_frame()
	d.copy.asked = time.tick_add(d.copy.asked, -COPY_RETRY)
	time_passes(d, COPY_REST)
}


// Without a folder for copies the user is told once something isn't copied
@(test)
test_no_folder_for_copies :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-homeless")
	defer test_end(&ct)
	copies_destroy()
	copies_init("")
	defer copies = {}

	one_frame()
	testing.expect(t, !g.dialog.open, "said with nothing unsaved")
	open_and_type(write_in(ct.root, "a.txt", ""), "x")
	one_frame()
	_, said := g.dialog.purpose.(Copies_Failing)
	testing.expect(t, said)
	dialog_close()
	for _ in 0 ..< 3 do one_frame()
	testing.expect(t, !g.dialog.open, "said again")
}


// --- Offered -----------------------------------------------------------------------

// After a crash the text is offered; restored it is one undo step over the file,
// which isn't written, and it has a copy at any time
@(test)
test_crash_and_restore :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-restore")
	defer test_end(&ct)

	a := write_in(ct.root, "a.txt", "one\ntwo\n")
	b := in_dir(ct.root, "new.txt")
	e := open_and_type(a, "x")
	key_press(t, "down")
	key_type("y")
	time_passes(e.doc, COPY_REST)
	time.sleep(20 * time.Millisecond) // its file is the older
	type_and_die(&ct, b, "never saved")

	typo_starts(&ct)
	if !offered(t) do return
	testing.expect(t, strings.contains(g.dialog.message, "\na.txt ("), g.dialog.message)
	testing.expect(t, strings.contains(g.dialog.message, ")\nnew.txt ("), g.dialog.message)
	testing.expect_value(t, text_of(a), "(not open)")

	answer(sdl.K_RETURN)
	testing.expect(t, !g.dialog.open)
	testing.expect_value(t, text_of(a), "xone\ntywo\n")
	testing.expect_value(t, text_of(b), "never saved")
	testing.expect(t, document_unsaved(document_with_path(a)))
	testing.expect_value(t, read_in(ct.root, "a.txt"), "one\ntwo\n")
	testing.expect(t, !os.exists(b))
	testing.expect_value(t, len(copy_names(&ct)), 2)

	// A crash now loses nothing either
	typo_dies(&ct)
	typo_starts(&ct)
	if !offered(t) do return
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(a), "xone\ntywo\n")

	// Undone once it is the file, and nothing is left to keep
	pane_focus(pane_with_file(a))
	key_press(t, "ctrl+z")
	copies_wait()
	testing.expect_value(t, text_of(a), "one\ntwo\n")
	testing.expect(t, !document_unsaved(document_with_path(a)))
	facts, _ := one_copy(t, &ct)
	testing.expect_value(t, facts.path, b)

	// And saved it is written
	pane_focus(pane_with_file(b))
	key_press(t, "ctrl+s")
	copies_wait()
	testing.expect_value(t, read_in(ct.root, "new.txt"), "never saved")
	testing.expect_value(t, len(copy_names(&ct)), 0)
}


// Discarded, the copies go. Not answered, or answered with Not now, they are
// offered when the project opens again
@(test)
test_offer_answers :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-answers")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	// Another project opens under the question
	typo_starts(&ct)
	if !offered(t) do return
	project_leave()
	dialogs_drop_questions()
	copies_wait()
	testing.expect(t, !g.dialog.open)
	typo_starts(&ct)
	if !offered(t) do return

	// Quit under it, twice at once: that isn't its fault
	for _ in 0 ..< COPY_TRIES + 1 {
		no_dialogs()
		close_test_project()
		copies_destroy()
		typo_starts(&ct)
		if !offered(t) do return
	}

	// Not now: asked again as the file opens in the same window
	answer(sdl.K_ESCAPE)
	testing.expect(t, !g.dialog.open)
	testing.expect_value(t, text_of(path), "(not open)")
	testing.expect_value(t, len(copy_names(&ct)), 1)
	editor_wait_loaded(panes_open_file(path).content.(^Editor))
	if !offered(t) do return

	// Discard: a press of typo ctl's, or one as it shows, isn't the user's
	event := key_event(sdl.K_RIGHT)
	handle_key_event(&event)
	testing.expect_value(t, g.dialog.focus, 0)
	dialog_seen_a_while()
	g.control_input = true
	handle_key_event(&event)
	g.control_input = false
	testing.expect_value(t, g.dialog.focus, 0)
	handle_key_event(&event)
	testing.expect_value(t, g.dialog.focus, 1)
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(path), "one\n")

	// Its text is kept for some days, though never offered again
	facts, text := one_copy(t, &ct)
	testing.expect(t, facts.path == path && text == "xone\n", text)
	typo_dies(&ct)
	typo_starts(&ct)
	copies_wait()
	testing.expect(t, !g.dialog.open, g.dialog.message)
	for day in 1 ..= recovery.KEPT_DAYS {
		testing.expect_value(t, len(copy_names(&ct)), 1)
		later := time.time_add(time.now(), time.Duration(day) * 24 * time.Hour)
		recovery.expire(&copies.folder, later)
	}
	testing.expect_value(t, len(copy_names(&ct)), 0)
}


// Discarded while another program reads the copy: it is set aside once that lets go,
// and nothing says at the next start that typo couldn't restore it
@(test)
test_discarded_while_read :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		sync.guard(&app_state_lock)
		ct: Copies_Test
		test_begin(&ct, "copy-discard-read")
		defer test_end(&ct)
		type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")

		typo_starts(&ct)
		if !offered(t) do return
		held := hold_file(in_dir(folder_of(&ct), copy_names(&ct)[0]))
		g.dialog.choice = 1
		copies_wait()
		let_go(held)

		// As once COPIES_HELD_RETRY passed
		copies_post(.Looker, Copies_Settle{})
		copies_wait()
		name := only_name(t, &ct)
		testing.expect(t, name.aside && name.told, recovery.name_text(name))

		typo_dies(&ct)
		typo_starts(&ct)
		copies_wait()
		testing.expect(t, !g.dialog.open, g.dialog.message)
	}
}


// Discarded, then typo quits at once: the thread still sets the copy aside
@(test)
test_discarded_as_typo_quits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-discard-quit")
	defer test_end(&ct)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")

	typo_starts(&ct)
	if !offered(t) do return
	DISCARD :: 1
	copies_hold[.Looker] = .Until_Stopped
	defer copies_hold = {}
	copies_post(.Looker, Copies_Settle{}) // busy with another
	g.dialog.choice = DISCARD
	dialog_frame()
	close_test_project()
	copies_destroy()

	name := only_name(t, &ct)
	testing.expect(t, name.aside, recovery.name_text(name))
}


@(private = "file")
only_name :: proc(t: ^testing.T, ct: ^Copies_Test, loc := #caller_location) -> recovery.Name {
	names := copy_names(ct)
	testing.expect_value(t, len(names), 1, loc = loc)
	if len(names) == 0 do return {}

	name, _ := recovery.name_parse(names[0])
	return name
}


// A crash, then the computer isn't used for months: the user was never asked about
// the text, so it is offered. Told of it, it stays its days, over which typo is
// started with another project
@(test)
test_first_start_after_a_long_break :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-break")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "weeks of work ")
	age_copy(&ct, 200 * 24 * time.Hour)

	typo_starts(&ct)
	if !offered(t) do return
	said := fmt.tprintf("kept for %d days", recovery.KEPT_DAYS)
	testing.expect(t, strings.contains(g.dialog.message, said), g.dialog.message)
	answer(sdl.K_ESCAPE)
	name := only_name(t, &ct)
	testing.expect(t, name.told, "the days don't count")

	// Not told while the notice wasn't answered
	other := temp_project("copy-break-other")
	defer os.remove_all(other)
	_ = os.rename(
		recovery.path_of(folder_of(&ct), name),
		recovery.path_of(folder_of(&ct), {owner = name.owner, document = 1, generation = 1}),
	)
	age_copy(&ct, 200 * 24 * time.Hour)
	for told in ([]bool{false, true}) {
		typo_dies(&ct)
		open_project(other)
		copies_init(copies_path(g.settings.path))
		copies_wait()
		said = fmt.tprintf("for %d days", recovery.KEPT_DAYS)
		testing.expect(t, strings.contains(g.dialog.message, said), g.dialog.message)
		if told do answer(sdl.K_RETURN)
		name = only_name(t, &ct)
		testing.expect_value(t, name.told, told)
	}
}


// Makes the only copy there is look as if it was made `ago`
@(private = "file")
age_copy :: proc(ct: ^Copies_Test, ago: time.Duration) {
	path := in_dir(folder_of(ct), copy_names(ct)[0])
	facts, text, _ := recovery.read(path, context.temp_allocator)
	then := time.time_add(time.now(), -ago)
	facts.time = time.to_unix_nanoseconds(then)
	_ = os.remove(path)
	_ = recovery.write(path, facts, {text})
	_ = os.change_times(path, then, then)
}


// The file changed on disk since: the question says so, the text comes back, and
// Undo has the version on disk. One with the copy's text already isn't asked about
@(test)
test_restore_over_a_changed_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-changed")
	defer test_end(&ct)
	changed := write_in(ct.root, "a.txt", "one\ntwo\n")
	gone := write_in(ct.root, "b.txt", "\xef\xbb\xbfthree\n")
	same := write_in(ct.root, "c.txt", "\xef\xbb\xbffour\n")

	for path in ([]string{changed, gone, same}) {
		time_passes(open_and_type(path, "x").doc, COPY_REST)
	}
	typo_dies(&ct)
	write_in(ct.root, "a.txt", "one\ntwo\nadded by another program\n")
	_ = os.remove(gone)
	write_in(ct.root, "c.txt", "\xef\xbb\xbfxfour\n")

	typo_starts(&ct)
	if !offered(t) do return
	said := g.dialog.message
	testing.expect(t, strings.contains(said, ", changed on disk since)\nb.txt"), said)
	testing.expect(t, strings.contains(said, ", no longer on disk)"), said)
	testing.expect(t, !strings.contains(said, "c.txt"), said)
	testing.expect_value(t, len(copy_names(&ct)), 2)

	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(changed), "xone\ntwo\n")
	testing.expect_value(t, text_of(gone), "xthree\n")
	testing.expect(t, document_with_path(gone).bom, "its byte order mark is lost")

	pane_focus(pane_with_file(changed))
	key_press(t, "ctrl+z")
	testing.expect_value(t, text_of(changed), "one\ntwo\nadded by another program\n")
	key_press(t, "ctrl+shift+z")
	testing.expect_value(t, text_of(changed), "xone\ntwo\n")

	// Written back whole, with its mark
	pane_focus(pane_with_file(gone))
	key_press(t, "ctrl+s")
	testing.expect_value(t, read_in(ct.root, "b.txt"), "\xef\xbb\xbfxthree\n")
}


// Two windows had the file open with other edits, or this one after the other ended:
// the newest text is offered, the question saying it isn't the only one, and the
// older stays: aside once the user chose, or with the newest
@(test)
test_two_copies_of_a_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-two")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	typo_dies(&ct)
	_ = os.make_directory_all(folder_of(&ct))

	now := time.to_unix_nanoseconds(time.now())
	TEXTS := [3]string{"oldest one\n", "newest one\n", "older one\n"}
	AGES := [3]i64{3, 1, 2}
	RESTORE, DISCARD, NOT_NOW :: 0, 1, 2
	for choice in ([]int{NOT_NOW, RESTORE, DISCARD}) {
		for text, i in TEXTS {
			owner := recovery.Owner{2147480000 + i, 1}
			name := recovery.Name{owner = owner, document = 1, generation = 1}
			facts := recovery.Facts {
				path = path,
				root = ct.root,
				hash = file_hash(transmute([]u8)string("one\n")),
				time = now - AGES[i] * i64(time.Minute),
			}
			at := recovery.path_of(folder_of(&ct), name)
			testing.expect_value(t, recovery.write(at, facts, {transmute([]u8)text}), "")
		}

		typo_starts(&ct)
		if !offered(t) do return
		said := g.dialog.message
		from := copy_when(now - i64(time.Minute), now)
		line := fmt.tprintf("\na.txt (%s, newest of 3)\n", from)
		testing.expect(t, strings.contains(said, line), said)
		testing.expect_value(t, strings.count(said, "a.txt"), 1)
		g.dialog.choice = choice
		copies_wait()

		asides, told: int
		for file in copy_names(&ct) {
			name, _ := recovery.name_parse(file)
			asides += int(name.aside)
			told += int(name.told)
		}
		testing.expect_value(t, len(copy_names(&ct)), 3)
		testing.expect_value(t, asides, choice == RESTORE ? 2 : choice == DISCARD ? 3 : 0)
		testing.expect_value(t, told, choice == RESTORE ? 2 : 3)

		// Saved, only its own copy goes
		if choice == RESTORE {
			testing.expect_value(t, text_of(path), "newest one\n")
			key_press(t, "ctrl+s")
			copies_wait()
			testing.expect_value(t, len(copy_names(&ct)), 2)
			_ = write_in(ct.root, "a.txt", "one\n")
		}
		typo_dies(&ct)
		_ = os.remove_all(folder_of(&ct))
		_ = os.make_directory_all(folder_of(&ct))
	}
}


// The question says when each text is from: the time today, else the day too
@(test)
test_when_a_copy_was_made :: proc(t: ^testing.T) {
	at :: proc(year, month, day, hour, minute: int) -> i64 {
		d := sdl.DateTime {
			year   = i32(year),
			month  = i32(month),
			day    = i32(day),
			hour   = i32(hour),
			minute = i32(minute),
		}

		// Local time: the offset is that day's
		ns: sdl.Time
		_ = sdl.DateTimeToTime(d, &ns)
		local: sdl.DateTime
		_ = sdl.TimeToDateTime(ns, &local, true)
		return i64(ns) - i64(local.utc_offset) * 1e9
	}

	now := at(2026, 12, 24, 15, 30)
	testing.expect_value(t, copy_when(at(2026, 12, 24, 9, 5), now), "09:05")
	testing.expect_value(t, copy_when(at(2026, 12, 23, 23, 59), now), "23 Dec 23:59")
	testing.expect_value(t, copy_when(at(2026, 11, 24, 9, 5), now), "24 Nov 09:05")
	testing.expect_value(t, copy_when(at(2025, 12, 24, 9, 5), now), "24 Dec 2025")
	_ = copy_when(min(i64), now)
	_ = copy_when(max(i64), now)
}


// A copy of another typo that runs is never offered, nor touched
@(test)
test_running_typos_copies_left_alone :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-running")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	// The test's own process stands for the other one: it runs
	folder := in_dir(ct.dir, COPIES_FOLDER)
	name, _ := recovery.name_parse(copy_names(&ct)[0])
	other := name
	other.owner = recovery.own()
	other.document = 900
	_ = os.rename(recovery.path_of(folder, name), recovery.path_of(folder, other))

	typo_starts(&ct)
	copies_wait()
	testing.expect(t, !g.dialog.open)
	testing.expect_value(t, copy_names(&ct)[0], recovery.name_text(other))
}


// A file open without a project: its copy is offered at any next start. A copy of
// another project's is told of once, and offered when that opens
@(test)
test_copies_of_other_places :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-places")
	defer test_end(&ct)
	other := temp_project("copy-places-other")
	defer os.remove_all(other)

	lone := write_in(other, "lone.txt", "one\n")
	project_leave()
	project_open(other, as_folder = false)
	type_and_die(&ct, lone, "x")

	typo_starts(&ct)
	if !offered(t) do return
	testing.expect(t, strings.contains(g.dialog.message, "lone.txt"), g.dialog.message)
	answer(sdl.K_ESCAPE)

	// The project's now, not open at the next start
	project_leave()
	open_project(other)
	copies_wait()
	testing.expect(t, !g.dialog.open)
	inside := write_in(other, "inside.txt", "two\n")
	type_and_die(&ct, inside, "x")

	typo_starts(&ct)
	copies_wait()
	told := g.dialog.message
	_, asks := g.dialog.purpose.(Restoring_Unsaved)
	testing.expect(t, asks, "the lone file's isn't offered")
	answer(sdl.K_ESCAPE)
	dialog_frame()
	told = g.dialog.message
	_, notice := g.dialog.purpose.(Unsaved_Told)
	testing.expect(t, notice && strings.contains(told, other), told)

	// Read, it isn't said again
	answer(sdl.K_ESCAPE)
	typo_dies(&ct)
	typo_starts(&ct)
	copies_wait()
	answer(sdl.K_ESCAPE)
	dialog_frame()
	testing.expect(t, !g.dialog.open, g.dialog.message)

	project_leave()
	dialogs_drop_questions()
	open_project(other)
	if !offered(t) do return
	testing.expect(t, strings.contains(g.dialog.message, "inside.txt"), g.dialog.message)
}


// --- Copies that are bad -----------------------------------------------------------

// A copy cut short is passed over for the whole one before it. A damaged one, with
// none, is kept aside and said so, once; it is never restored
@(test)
test_damaged_copies :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-damaged")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	folder := in_dir(ct.dir, COPIES_FOLDER)
	name, _ := recovery.name_parse(copy_names(&ct)[0])
	bytes, _ := os.read_entire_file(recovery.path_of(folder, name), context.temp_allocator)
	newer := name
	newer.generation += 1
	write_in(folder, recovery.name_text(newer), string(bytes[:len(bytes) - 2]))

	// And one as long as it should be, its text not what was written
	newer.generation += 1
	changed := strings.clone(string(bytes), context.temp_allocator)
	(transmute([]u8)changed)[len(changed) - 2] = '!'
	write_in(folder, recovery.name_text(newer), changed)

	typo_starts(&ct)
	if !offered(t) do return
	testing.expect_value(t, len(copy_names(&ct)), 1)
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(path), "xone\n")
	key_press(t, "ctrl+z")
	copies_wait()

	// Only the damaged one
	write_in(folder, recovery.name_text(newer), changed)
	typo_dies(&ct)
	typo_starts(&ct)
	copies_wait()
	_, notice := g.dialog.purpose.(Unsaved_Told)
	testing.expect(t, notice, "nothing is said of the damaged copy")
	testing.expect(t, strings.contains(g.dialog.message, "damaged"), g.dialog.message)
	testing.expect(t, strings.contains(g.dialog.message, folder), g.dialog.message)
	names := copy_names(&ct)
	testing.expect_value(t, len(names), 1)
	start := recovery.name_start(only_name(t, &ct))
	testing.expect(t, strings.contains(g.dialog.message, start), g.dialog.message)
	testing.expect(t, strings.has_suffix(names[0], ".aside"), names[0])

	// Said again until it was read, then no more
	for read in ([]bool{false, true}) {
		typo_dies(&ct)
		typo_starts(&ct)
		copies_wait()
		again := strings.contains(g.dialog.message, "damaged")
		testing.expect(t, again && strings.contains(g.dialog.message, "a.txt"), "not said again")
		if read do answer(sdl.K_RETURN)
	}
	typo_dies(&ct)
	typo_starts(&ct)
	copies_wait()
	testing.expect(t, !g.dialog.open, "said again")
	testing.expect_value(t, len(copy_names(&ct)), 1)
}


// One kept aside for a reason its file doesn't tell: the notice doesn't make one up
@(test)
test_aside_for_a_reason_not_known :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-aside")
	defer test_end(&ct)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")

	for tries in 0 ..= COPY_TRIES {
		name := only_name(t, &ct)
		aside := name
		aside.tries, aside.aside = tries, true
		aside.told, aside.day, aside.days = false, 0, 0
		folder := folder_of(&ct)
		_ = os.rename(recovery.path_of(folder, name), recovery.path_of(folder, aside))

		typo_starts(&ct)
		copies_wait()
		ended := strings.contains(g.dialog.message, "typo ended")
		testing.expect(t, g.dialog.open && ended == (tries == COPY_TRIES), g.dialog.message)
		answer(sdl.K_RETURN)
		typo_dies(&ct)
	}
}


// Copies whose head names what no typo would open, or files of other computers:
// none is offered, or looked at. The user is told of a share's, once, by its name
@(test)
test_hostile_paths :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-hostile")
	defer test_end(&ct)
	typo_dies(&ct)

	folder := in_dir(ct.dir, COPIES_FOLDER)
	_ = os.make_directory_all(folder)
	paths := []string {
		`\\127.0.0.1\share\a.txt`, "//127.0.0.1/share/a.txt", `\\.\pipe\x`, `\\?\C:\a.txt`,
		in_dir(ct.root, "NUL"), "relative.txt", "C:relative.txt", "..", "a\nb",
	}
	count: u64
	for path in paths {
		for root in ([]string{ct.root, ""}) {
			count += 1
			name := recovery.Name{owner = {2147480000, 1}, document = count, generation = 1}
			facts := recovery.Facts{path = path, root = root}
			text := "text"
			problem := recovery.write(recovery.path_of(folder, name), facts, {transmute([]u8)text})
			testing.expect_value(t, problem, "")
		}
	}
	when ODIN_OS != .Windows do return // there they are names as any other

	typo_starts(&ct)
	copies_wait()
	said := g.dialog.message
	_, notice := g.dialog.purpose.(Unsaved_Told)
	testing.expect(t, notice, said)
	shares := "in:\n\n\\\\127.0.0.1\\share\\a.txt\n//127.0.0.1/share/a.txt\n\nThey"
	testing.expect(t, strings.contains(said, shares), said)
	testing.expect_value(t, len(copy_names(&ct)), int(count))
}


// A file on another computer's share, open without a project or in one of this
// computer: its copy is named, the file not looked at, until it is opened. This
// computer stands in for the other
@(test)
test_copy_of_a_file_on_a_share :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-share")
	defer test_end(&ct)
	typo_dies(&ct)

	path := write_in(ct.root, "a.txt", "one\n")
	if len(path) < 3 || path[1] != ':' {
		return
	}
	shared := fmt.tprintf(`\\127.0.0.1\%c$%s`, path[0], path[2:])
	if !os.exists(shared) {
		log.info("no administrative share here: not tested")
		return
	}
	for root, i in ([]string{"", ct.root}) {
		name := recovery.Name{owner = {2147480000, 1}, document = u64(i + 1), generation = 1}
		text := "xone\n"
		copy_path := recovery.path_of(folder_of(&ct), name)
		problem := recovery.write(copy_path, {path = shared, root = root}, {transmute([]u8)text})
		testing.expect_value(t, problem, "")

		typo_starts(&ct)
		copies_wait()
		_, notice := g.dialog.purpose.(Unsaved_Told)
		testing.expect(t, notice, "it isn't named, or asked about")
		testing.expect(t, strings.contains(g.dialog.message, "a.txt"), g.dialog.message)
		answer(sdl.K_ESCAPE)

		editor_wait_loaded(panes_open_file(shared).content.(^Editor))
		if !offered(t) do return
		answer(sdl.K_RETURN)
		testing.expect_value(t, text_of(shared), text)
		key_press(t, "ctrl+z")
		typo_dies(&ct)
	}
}


// A project opened later has its files on other computers named too
@(test)
test_share_file_of_a_project :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-share-project")
	defer test_end(&ct)
	typo_dies(&ct)

	other := temp_project("copy-share-other")
	defer os.remove_all(other)
	project_leave()
	open_project(other)
	copies_init(copies_path(g.settings.path))
	copies_wait()

	SHARED :: `\\127.0.0.1\share\notes.txt`
	name := recovery.Name{owner = {2147480000, 1}, document = 1, generation = 1}
	text := "typed and never saved"
	_ = os.make_directory_all(folder_of(&ct))
	facts := recovery.Facts{path = SHARED, root = ct.root}
	_ = recovery.write(recovery.path_of(folder_of(&ct), name), facts, {transmute([]u8)text})

	project_leave()
	open_project(ct.root)
	copies_wait()
	testing.expect(t, strings.contains(g.dialog.message, SHARED), g.dialog.message)
}


// A copy that ends typo each time it is offered or restored is left out of the
// third start, kept aside, and the user is told where
@(test)
test_copy_that_ends_typo :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-loop")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	// Ended as it was offered, then once offered a while, which starts the count
	// again, then as it was restored
	typo_starts(&ct)
	if !offered(t) do return
	typo_dies(&ct)

	typo_starts(&ct)
	if !offered(t) do return
	for &s in copies.offer.settling do s.at = time.tick_now()
	copies_wait()
	typo_dies(&ct)
	name, _ := recovery.name_parse(copy_names(&ct)[0])
	testing.expect_value(t, name.tries, 0)

	for _ in 0 ..< COPY_TRIES {
		typo_starts(&ct)
		if !offered(t) do return

		// Restored once the question ran a while, it counts again
		for &s in copies.offer.settling do s.at = time.tick_now()
		copies_wait()
		answer(sdl.K_RETURN)
		testing.expect_value(t, text_of(path), "xone\n")
		typo_dies(&ct)
	}

	typo_starts(&ct)
	copies_wait()
	_, notice := g.dialog.purpose.(Unsaved_Told)
	testing.expect(t, notice, "it is offered a third time")
	testing.expect(t, strings.contains(g.dialog.message, "a.txt"), g.dialog.message)
	testing.expect(t, strings.contains(g.dialog.message, folder_of(&ct)), g.dialog.message)
	testing.expect(t, strings.has_suffix(copy_names(&ct)[0], ".aside"))
	testing.expect_value(t, text_of(path), "(not open)")
}


@(private = "file")
folder_of :: proc(ct: ^Copies_Test) -> string {
	return in_dir(ct.dir, COPIES_FOLDER)
}


// While a session is being restored its mark is what is counted, so a session that
// ends typo doesn't cost the copies
@(test)
test_session_that_ends_typo_spares_copies :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-session")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	for _ in 0 ..< COPY_TRIES + 1 {
		typo_starts(&ct)
		g.project.marked = true
		if !offered(t) do return
		typo_dies(&ct)
	}
}


// Typed into while the copy is compared with it: compared again, so nothing is
// mixed up. What was typed is an undo away
@(test)
test_typing_while_restoring :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-typing")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\ntwo\n")
	e := open_and_type(path, "")
	key_press(t, "down")
	key_type("x")
	time_passes(e.doc, COPY_REST)
	typo_dies(&ct)

	typo_starts(&ct)
	if !offered(t) do return
	testing.expect(t, strings.contains(g.dialog.message, "Undo brings back what was there"))
	if !restore_until_compared(t) do return
	key_type("typed ")
	copies_wait()
	testing.expect_value(t, text_of(path), "one\nxtwo\n")
	key_press(t, "ctrl+z")
	testing.expect_value(t, text_of(path), "typed one\ntwo\n")
}


// Another project opens while a copy is looked for, or restored: it is given back,
// and asked about when its own opens again
@(test)
test_leaving_while_restoring :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-leaving")
	defer test_end(&ct)
	other := temp_project("copy-leaving-other")
	defer os.remove_all(other)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")

	// Found, its result not taken yet
	typo_starts(&ct)
	copies_frame()
	for copies_busy(.Looker) do time.sleep(time.Millisecond)
	project_leave()
	open_project(other)
	copies_wait()
	testing.expect(t, !g.dialog.open, "asked about in another project")

	project_leave()
	open_project(ct.root)
	if !offered(t) do return
	if !restore_until_compared(t) do return
	project_leave()
	open_project(other)
	copies_wait()

	project_leave()
	open_project(ct.root)
	_ = offered(t)
}


// Chooses Restore, up to where the copy is being compared with its file
@(private = "file")
restore_until_compared :: proc(t: ^testing.T, loc := #caller_location) -> bool {
	dialog_seen_a_while()
	event := key_event(sdl.K_RETURN)
	handle_key_event(&event)
	for _ in 0 ..< 5000 {
		dialog_frame()
		file_load_frame()
		copies_frame()
		restores := copies.offer.restores
		if len(restores) == 1 && restores[0].step == .Comparing {
			return true
		}
		time.sleep(time.Millisecond)
	}
	testing.fail_now(t, "it isn't restored", loc = loc)
}


// Copies are compared with files as they will be, and asked about over what the
// project opens with: not while its session is read, or saves a crash cut short
// are being finished
@(test)
test_copies_wait_for_the_start :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-start")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	typo_starts(&ct)
	g.project.loading = 1
	copies_wait()
	testing.expect(t, !g.dialog.open, "asked before the session was there")
	g.project.loading = 0

	sync.atomic_store(&recovering, true)
	test_recovering = still_recovering
	defer test_recovering = nil
	io_init()
	defer io_destroy()
	io_post_recover()
	copies_wait()
	testing.expect(t, !g.dialog.open, "asked before the saves were finished")

	sync.atomic_store(&recovering, false)
	for _ in 0 ..< 5000 {
		if !io_recovering() do break
		time.sleep(time.Millisecond)
	}
	_ = offered(t)
}

@(private = "file")
recovering: bool


@(private = "file")
still_recovering :: proc() {
	for sync.atomic_load(&recovering) do time.sleep(time.Millisecond)
}


// A file too large to be copied says so as it is opened, unless nothing is
@(test)
test_too_large_to_copy_is_said :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	before := g.settings.keep_unsaved
	defer g.settings.keep_unsaved = before

	g.settings.keep_unsaved = true
	testing.expect(t, !says_not_copied(recovery.TEXT_MAX))
	testing.expect(t, says_not_copied(recovery.TEXT_MAX + 1))
	g.settings.keep_unsaved = false
	testing.expect(t, !says_not_copied(recovery.TEXT_MAX + 1))
}


@(private = "file")
says_not_copied :: proc(size: i64) -> bool {
	return strings.contains(large_file_message("a.log", size), "after a crash")
}


// Turned off, no copy is made; one a crash left before is still offered, and once
// restored stays until the text is saved
@(test)
test_copies_turned_off :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-off")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	keep_unsaved(false)
	typo_starts(&ct)
	if !offered(t) do return
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(path), "xone\n")
	testing.expect_value(t, len(copy_names(&ct)), 1)

	e := open_and_type(write_in(ct.root, "b.txt", ""), "y")
	time_passes(e.doc, COPY_EVERY)
	testing.expect_value(t, len(copy_names(&ct)), 1)

	pane_focus(pane_with_file(path))
	key_press(t, "ctrl+s")
	copies_wait()
	testing.expect_value(t, len(copy_names(&ct)), 0)
}


// The window is closed while the second of two files is still being restored: it
// waits, and once the user cancels goes on. Quitting leaves its copy, though the
// first file's changes are given up
@(test)
test_quit_while_restoring :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-quit")
	defer test_end(&ct)
	defer g.quit = false
	a := write_in(ct.root, "a.txt", "one\n")
	b := write_in(ct.root, "b.txt", "two\n")
	time_passes(open_and_type(a, "x").doc, COPY_REST)
	time.sleep(20 * time.Millisecond)
	type_and_die(&ct, b, "only here ")

	typo_starts(&ct)
	if !offered(t) do return
	dialog_seen_a_while()
	event := key_event(sdl.K_RETURN)
	handle_key_event(&event)
	for _ in 0 ..< 5000 {
		one_frame()
		if len(copies.offer.restores) == 1 do break
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, text_of(a), "xone\n")
	testing.expect_value(t, len(copies.offer.restores), 1)

	// Under the question nothing goes on: b isn't looked at, nor, once it was
	// compared, given the text
	CANCEL :: 2
	resolve_unsaved(Quit{})
	copies_wait()
	unsaved_frame()
	testing.expect(t, strings.contains(g.dialog.message, "a.txt"), g.dialog.message)
	for _ in 0 ..< 3 do one_frame()
	testing.expect_value(t, copies.offer.restores[0].step, Restore_Step.Loading)
	g.dialog.choice = CANCEL
	for _ in 0 ..< 5000 {
		one_frame()
		restores := copies.offer.restores
		compared := len(restores) == 1 && restores[0].step == .Comparing
		if compared do break
		time.sleep(time.Millisecond)
	}
	resolve_unsaved(Quit{})
	copies_wait()
	testing.expect_value(t, text_of(b), "two\n")
	g.dialog.choice = CANCEL
	copies_wait()
	testing.expect_value(t, text_of(b), "only here two\n")

	// Both restored: only the first's changes are given up
	time_passes(document_with_path(b), COPY_REST)
	resolve_unsaved(Quit{})
	g.dialog.choice = 1 // Don't save a.txt
	dialog_frame()
	testing.expect(t, strings.contains(g.dialog.message, "b.txt"), g.dialog.message)

	// As app_quit does, whatever ended the flow
	dialog_close()
	copies_quitting()
	close_test_project()
	copies_wait()
	facts, text := one_copy(t, &ct)
	testing.expect_value(t, facts.path, b)
	testing.expect_value(t, text, "only here two\n")
}


// The user types on as the question comes up: no key of theirs answers it until
// they rested, and a Tab and an Enter right after each other never do
@(test)
test_typing_answers_nothing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-typing")
	defer test_end(&ct)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")

	typo_starts(&ct)
	if !offered(t) do return
	dialog_seen_a_while()
	first := g.dialog.focus
	keys_pressed(sdl.K_X, sdl.K_TAB, sdl.K_EQUALS, sdl.K_1, sdl.K_RETURN, sdl.K_ESCAPE)
	testing.expect_value(t, g.dialog.focus, first)
	testing.expect_value(t, g.dialog.choice, -1)

	// Rested, then a line of a tab only
	dialog_seen_a_while()
	keys_pressed(sdl.K_TAB, sdl.K_RETURN)
	testing.expect_value(t, g.dialog.focus, first + 1)
	testing.expect_value(t, g.dialog.choice, -1)

	// Meant
	dialog_seen_a_while()
	keys_pressed(sdl.K_RETURN)
	testing.expect_value(t, g.dialog.choice, first + 1)
}


@(private = "file")
keys_pressed :: proc(keys: ..sdl.Keycode) {
	for key in keys {
		event := key_event(key)
		handle_key_event(&event)
	}
}


// A document's newest copy can't be read, held by another program or of a newer
// typo's format: nothing of the document is offered or deleted, and once it can be
// it is offered, without a start
@(test)
test_newest_copy_unread :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-unread")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")

	name, _ := recovery.name_parse(copy_names(&ct)[0])
	older := recovery.path_of(folder_of(&ct), name)
	facts, _, _ := recovery.read(older, context.temp_allocator)
	name.generation += 1
	newest := recovery.path_of(folder_of(&ct), name)

	NEWER :: "typo unsaved 2\x00what a newer typo writes"
	write_in(folder_of(&ct), recovery.name_text(name), NEWER)
	typo_starts(&ct)
	copies_wait()
	testing.expect(t, !g.dialog.open, "an older text is offered")
	testing.expect_value(t, len(copy_names(&ct)), 2)
	typo_dies(&ct)

	text := "x and all typed since one\n"
	_ = os.remove(newest)
	testing.expect_value(t, recovery.write(newest, facts, {transmute([]u8)text}), "")
	when ODIN_OS == .Windows {
		held := hold_file(newest)
		typo_starts(&ct)
		copies_wait()
		testing.expect(t, !g.dialog.open, "an older text is offered")
		testing.expect_value(t, len(copy_names(&ct)), 2)

		// Still held, then not
		copies.offer.again = time.tick_now()
		copies_wait()
		testing.expect(t, !g.dialog.open)
		let_go(held)
		testing.expect(t, copies.offer.again != {})
		copies.offer.again = time.tick_now()
	} else {
		typo_starts(&ct)
	}
	if !offered(t) do return
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(path), text)
	testing.expect_value(t, len(copy_names(&ct)), 1)
	testing.expect(t, copies.offer.again == {})
}


// typo ended while a document's first copy was written: the user is told once
@(test)
test_only_copy_cut_short :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-cut")
	defer test_end(&ct)
	typo_dies(&ct)
	_ = os.make_directory_all(folder_of(&ct))
	name := recovery.Name{owner = {2147480000, 1}, document = 1, generation = 1}
	write_in(folder_of(&ct), recovery.name_text(name), "typo unsaved 1\x00")

	typo_starts(&ct)
	copies_wait()
	testing.expect(t, strings.contains(g.dialog.message, "damaged"), g.dialog.message)
	testing.expect_value(t, len(copy_names(&ct)), 1)
}


// The file changed on disk between the crash and the restore, or a file the text was
// new for is there: saving asks before it goes over that, also after another crash.
// Saved over, or once it is the file's text again, it asks no more
@(test)
test_saving_restored_text_asks :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-save-asks")
	defer test_end(&ct)
	io_init()
	defer io_destroy()

	THEIRS :: "one\nby another program\n"
	for is_new in ([]bool{false, true}) {
		path := in_dir(ct.root, is_new ? "new.txt" : "a.txt")
		if !is_new do _ = write_in(ct.root, "a.txt", "one\n")
		type_and_die(&ct, path, "x")
		_ = write_in(ct.root, os.base(path), THEIRS)

		// Restored, and typo ends again after more typing
		for again in ([]bool{false, true}) {
			typo_starts(&ct)
			if !offered(t) do return
			said := g.dialog.message
			testing.expect(t, strings.contains(said, "changed on disk since"), said)
			answer(sdl.K_RETURN)
			key_type("y")
			time_passes(document_with_path(path), COPY_REST)
			if !again do typo_dies(&ct)
		}

		key_press(t, "ctrl+s")
		wait_for_saves()
		_, asks := g.dialog.purpose.(Overwriting)
		testing.expect(t, asks, "saved over what another program wrote")
		testing.expect_value(t, read_in(ct.root, os.base(path)), THEIRS)
		if !asks do return

		SAVE_OVER :: 0
		g.dialog.choice = SAVE_OVER
		dialog_frame()
		wait_for_saves()
		testing.expect_value(t, read_in(ct.root, os.base(path)), text_of(path))
		key_type("z")
		key_press(t, "ctrl+s")
		wait_for_saves()
		testing.expect(t, !g.dialog.open, "asked again")
		testing.expect_value(t, read_in(ct.root, os.base(path)), text_of(path))
		copies_wait()
		typo_dies(&ct)
		typo_starts(&ct)
	}
}


// A thread is in a call that doesn't return, its folder on a computer that is gone:
// quitting waits a while only, and what the thread uses stays
@(test)
test_quit_with_copies_stuck :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-stuck")
	defer test_end(&ct)
	path := write_in(ct.root, "a.txt", "one\n")
	e := open_and_type(path, "x")

	copies_hold = {.Writer = .Stuck, .Looker = .Stuck}
	copies_now()
	copies_post(.Looker, Copies_Settle{})
	start := time.tick_now()
	copies_destroy()
	took := time.tick_since(start)
	testing.expectf(t, took < 8 * time.Second, "typo quit after %v", took)
	testing.expect(t, !copies.running && copies.folder.path != "")

	// Not started over it, nor asked for more
	copies_init(copies_path(g.settings.path))
	testing.expect(t, !copies.running)
	copies_frame()
	copies_closing_file(e)

	// It ends after all
	copies_hold = {}
	copies_destroy()
	testing.expect(t, copies.lanes[.Writer].thread == nil)
	_, text := one_copy(t, &ct)
	testing.expect_value(t, text, "xone\n")
}


@(private = "file")
copies_closing_file :: proc(e: ^Editor) {
	e.given_up = e.text.version
	pane_close(pane_of_editor(e), ask = false)
}


// --- After the second review ------------------------------------------------------

// As if the question had been up, and its last keys pressed, for a while longer
@(private = "file")
question_waits :: proc(passed: time.Duration) {
	d := &g.dialog
	for tick in ([]^time.Tick{&d.shown, &d.typed, &d.pressed}) {
		if tick^ != {} do tick^ = time.tick_add(tick^, -passed)
	}
}


@(private = "file")
question_key :: proc(key: sdl.Keycode, repeat := false) {
	event := key_event(key)
	event.key.repeat = repeat
	handle_key_event(&event)
}


// A key held down, or stuck, repeats: that neither puts answering off nor answers,
// and the mouse answers whatever was typed
@(test)
test_question_with_a_key_held :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "question-held")
	defer test_end(&ct)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")
	typo_starts(&ct)
	if !offered(t) do return

	testing.expect(t, dialog_settling() && !dialog_takes_answer(), "answered as it comes up")
	question_waits(ANSWER_SETTLE)
	question_key(sdl.K_A)
	testing.expect(t, dialog_takes_answer(), "the mouse waits for keys to rest")
	question_key(sdl.K_ESCAPE)
	testing.expect_value(t, g.dialog.choice, -1)

	// Enter held down since before the question
	question_waits(ANSWER_SETTLE)
	question_key(sdl.K_RETURN, repeat = true)
	testing.expect_value(t, g.dialog.choice, -1)

	question_key(sdl.K_A, repeat = true)
	question_key(sdl.K_ESCAPE)
	testing.expect_value(t, g.dialog.choice, g.dialog.cancel)
}


// Enter pressed again and again, as nothing seems to happen, answers once other
// keys have rested
@(test)
test_question_enter_again :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "question-enter")
	defer test_end(&ct)
	type_and_die(&ct, write_in(ct.root, "a.txt", "one\n"), "x")
	typo_starts(&ct)
	if !offered(t) do return

	question_waits(ANSWER_SETTLE)
	question_key(sdl.K_TAB)
	question_key(sdl.K_RETURN)
	testing.expect_value(t, g.dialog.choice, -1)
	question_waits(300 * time.Millisecond)
	question_key(sdl.K_RETURN)
	testing.expect_value(t, g.dialog.choice, -1)
	question_waits(300 * time.Millisecond)
	question_key(sdl.K_RETURN)
	testing.expect_value(t, g.dialog.choice, 1)
}

// A copy that can't be read at any look (another user's, a newer typo's): each typo
// says so once, naming its file, and it stays
@(test)
test_copy_never_readable :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-never")
	defer test_end(&ct)
	typo_dies(&ct)

	folder := folder_of(&ct)
	_ = os.make_directory_all(folder)
	name := recovery.Name{owner = {2147480000, 1}, document = 1, generation = 1}
	file := recovery.name_text(name)
	write_in(folder, file, "typo unsaved 2\x00a newer typo's")
	for _ in 0 ..< 2 {
		typo_starts(&ct)
		copies_wait()
		looks := 0
		for copies.offer.again != {} && looks < 10 {
			testing.expect(t, !g.dialog.open, "said before the last look")
			copies.offer.again = time.tick_now()
			copies_wait()
			looks += 1
		}
		said := g.dialog.message
		named := strings.contains(said, file) && strings.contains(said, folder)
		testing.expect(t, g.dialog.open && named, said)
		answer(sdl.K_RETURN)

		// Another file is opened: looked for again, but not said again
		editor_wait_loaded(panes_open_file(write_in(ct.root, "b.txt", "two\n")).content.(^Editor))
		copies_wait()
		for _ in 0 ..< looks {
			copies.offer.again = time.tick_now()
			copies_wait()
		}
		testing.expect(t, !g.dialog.open, "said again")
		testing.expect_value(t, only_name(t, &ct), name)
		typo_dies(&ct)
	}
}


// Restored over a changed file, undone to what is on disk, then other text typed:
// that comes from the version on disk, so saving asks nothing
@(test)
test_saving_after_restoring_is_undone :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-base")
	defer test_end(&ct)
	io_init()
	defer io_destroy()

	path := write_in(ct.root, "a.txt", "one\n")
	type_and_die(&ct, path, "x")
	_ = write_in(ct.root, "a.txt", "one\ntheirs\n")
	typo_starts(&ct)
	if !offered(t) do return
	answer(sdl.K_RETURN)
	testing.expect_value(t, text_of(path), "xone\n")

	key_press(t, "ctrl+z")
	testing.expect_value(t, text_of(path), "one\ntheirs\n")
	key_type("new ")
	key_press(t, "ctrl+s")
	wait_for_saves()
	testing.expect(t, !g.dialog.open, g.dialog.message)
	testing.expect_value(t, read_in(ct.root, "a.txt"), "new one\ntheirs\n")
}


// "Don't save", then the new typo a restart was to start didn't: the window goes on
// with its text and its copy, and closing it asks again
@(test)
test_restart_that_failed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	ct: Copies_Test
	test_begin(&ct, "copy-restart")
	defer test_end(&ct)
	defer g.quit = false
	e := open_and_type(write_in(ct.root, "a.txt", "one\n"), "x")
	time_passes(e.doc, COPY_REST)

	e.given_up = e.text.version
	g.unsaved.then = nil
	time_passes(e.doc, COPY_REST)
	testing.expect_value(t, len(copy_names(&ct)), 1)
	resolve_unsaved(Quit{})
	testing.expect(t, g.dialog.open && !g.quit, "closes without asking")
}
