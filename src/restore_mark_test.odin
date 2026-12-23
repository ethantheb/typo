package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "safejson"

// The mark in state.json while a session is restored, and sessions and
// state.json files that can't be read, kept aside. Tests don't start the
// config thread, so its jobs run at once


// The app's settings on a state.json in `dir`, sessions restored
@(private = "file")
marks_begin :: proc(dir: string) -> (saved_path: string, saved_restore: bool) {
	saved_path, saved_restore = g.settings.path, g.settings.user.restore_session
	g.settings.path = strings.clone(in_dir(dir, "settings.toml"))
	g.settings.user.restore_session = true
	g.project.restored = true // the window keeps its size
	return
}


@(private = "file")
marks_end :: proc(saved_path: string, saved_restore: bool) {
	close_test_project()
	dialog_close()
	delete(g.settings.path)
	g.settings.path = saved_path
	g.settings.user.restore_session = saved_restore
	settings_resolve(&g.settings)
}


@(private = "file")
marks_of :: proc(dir: string) -> []Restoring {
	saved: App_State
	_, _ = safejson.unmarshal_fields(read_in(dir, "state.json"), &saved)
	return saved.restoring
}


// Opens the project as a typo that is then ended while restoring it: its mark
// stays, by a process that is gone (this one's id, started at another time)
@(private = "file")
open_and_die :: proc(dir, root: string) {
	g.project.restored = true
	open_project(root)
	left := read_in(dir, "state.json")
	started := fmt.tprintf(`"started":%d`, marks_of(dir)[0].started)
	left, _ = strings.replace_all(left, started, `"started":1`, context.temp_allocator)

	close_test_project()
	dialog_close()
	write_in(dir, "state.json", left)
}


@(private = "file")
SESSION_WITH_A :: `{"panes": [{"file": "a.txt"}], "layout": [{"pane": 0}]}`


// A session that ends typo each time it is restored is left out of the third
// start, kept aside. Ended once (the user's doing), it is restored again; a
// restore that settles, or a quit during it, leaves no mark
@(test)
test_restore_that_ends_typo :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("marks-state")
	root := temp_project("marks")
	defer os.remove_all(dir)
	defer os.remove_all(root)
	saved_path, saved_restore := marks_begin(dir)
	defer marks_end(saved_path, saved_restore)

	a := write_in(root, "a.txt", "a\n")
	typo_dir := project_file(root, "")
	write_in(typo_dir, PROJECT_SESSION, SESSION_WITH_A)

	// Quitting while it is restored: the mark goes
	open_project(root)
	testing.expect_value(t, len(marks_of(dir)), 1)
	testing.expect_value(t, marks_of(dir)[0].times, 1)
	close_test_project()
	testing.expect_value(t, len(marks_of(dir)), 0)

	// Ended once: restored, and the mark goes once it has settled
	open_and_die(dir, root)
	g.project.restored = true
	open_project(root)
	testing.expect(t, pane_with_file(a) != nil, "not restored after one end")
	testing.expect_value(t, marks_of(dir)[0].times, 2)

	was_shown := g.window_shown
	g.window_shown = true
	g.project.settling = time.tick_add(time.tick_now(), -RESTORE_SETTLE)
	restore_settle_frame()
	g.window_shown = was_shown
	testing.expect_value(t, len(marks_of(dir)), 0)
	close_test_project()

	// Ended twice in a row: opened without it, which is kept
	open_and_die(dir, root)
	open_and_die(dir, root)
	testing.expect_value(t, marks_of(dir)[0].times, 2)
	open_project(root)
	testing.expect(t, pane_with_file(a) == nil, "restored a third time")
	testing.expect(t, g.dialog.open, "it doesn't say so")
	testing.expect_value(t, read_in(typo_dir, PROJECT_SESSION + KEPT_ASIDE), SESSION_WITH_A)
	testing.expect(t, !os.exists(project_file(root, PROJECT_SESSION)), "it is still there")
	testing.expect_value(t, len(marks_of(dir)), 0)

	// Sessions aren't restored: no mark is left waiting
	write_in(typo_dir, PROJECT_SESSION, SESSION_WITH_A)
	g.settings.user.restore_session = false
	open_project(root)
	testing.expect_value(t, len(marks_of(dir)), 0)
	close_test_project()
	g.settings.user.restore_session = true
	open_project(root)

	// What this window saves is restored next time, the one kept left alone
	panes_open_file(a)
	session_save(leaving = false)
	close_test_project()
	g.project.restored = true
	open_project(root)
	testing.expect(t, pane_with_file(a) != nil, "the next session isn't restored")
	testing.expect_value(t, read_in(typo_dir, PROJECT_SESSION + KEPT_ASIDE), SESSION_WITH_A)
}


// Another window restoring the same project isn't one that ended, and its mark
// stays whatever this one writes; so does what a newer typo keeps in the file
@(test)
test_marks_of_other_windows :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("others-state")
	root := temp_project("others")
	defer os.remove_all(dir)
	defer os.remove_all(root)
	saved_path, saved_restore := marks_begin(dir)
	defer marks_end(saved_path, saved_restore)

	a := write_in(root, "a.txt", "a\n")
	write_in(project_file(root, ""), PROJECT_SESSION, SESSION_WITH_A)

	// A process always there that can't be asked when it started
	other := ODIN_OS == .Windows ? 4 : 1
	quoted, _ := strings.replace_all(root, `\`, `\\`, context.temp_allocator)
	write_in(dir, "state.json", fmt.tprintf(
		`{{"newer": {{"x": [1, 2]}}, "restoring": ` +
		`[{{"root": "%s", "pid": %d, "started": 0, "times": 9}}]}}`,
		quoted,
		other,
	))

	open_project(root)
	testing.expect(t, pane_with_file(a) != nil, "taken for one that ended")
	testing.expect_value(t, len(marks_of(dir)), 2)
	state_project_opened(root)
	testing.expect_value(t, len(marks_of(dir)), 2)

	close_test_project()
	marks := marks_of(dir)
	testing.expect(t, len(marks) == 1 && marks[0].pid == other, "the other's mark is gone")
	newer, _ := safejson.member(read_in(dir, "state.json"), "newer")
	testing.expect_value(t, newer, `{"x": [1, 2]}`)
}


// A session that can't be read is kept aside, one copy, out of git where the
// session is; what can be read of one with a newer typo's fields is restored
@(test)
test_unreadable_session_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("unreadable")
	defer os.remove_all(root)
	saved_path, saved_restore := marks_begin(root)
	defer marks_end(saved_path, saved_restore)

	a := write_in(root, "a.txt", "a\n")
	typo_dir := project_file(root, "")
	write_in(typo_dir, ".gitignore", "session.json\r\n")

	for text in ([]string{"<<<<<<< HEAD\n{}", `{"panes": [`}) {
		write_in(typo_dir, PROJECT_SESSION, text)
		g.project.restored = true
		open_project(root)
		panes_open_file(a)
		session_save(leaving = false)
		testing.expect_value(t, read_in(typo_dir, PROJECT_SESSION + KEPT_ASIDE), text)
		saved := read_in(typo_dir, PROJECT_SESSION)
		testing.expect(t, strings.contains(saved, "a.txt"), "the window's own isn't saved")
		close_test_project()
	}
	ignored := read_in(typo_dir, ".gitignore")
	testing.expect_value(t, ignored, "session.json\nsession.json.bad\n")

	// A pane and a field of other types: the rest restored, the file kept
	newer := `{"sidebar": {"side": "left"}, ` +
	         `"panes": [{"file": {"path": "b"}}, {"file": "a.txt"}], ` +
	         `"layout": [{"pane": -1, "children": [{"pane": 0}, {"pane": 1}]}]}`
	write_in(typo_dir, PROJECT_SESSION, newer)
	g.project.restored = true
	open_project(root)
	p := pane_with_file(a)
	testing.expect(t, p != nil && pane_shown(p), "the pane that can be read isn't restored")
	testing.expect_value(t, len(g.panes.open), 1)
	testing.expect_value(t, read_in(typo_dir, PROJECT_SESSION + KEPT_ASIDE), newer)
	close_test_project()

	// Where it can't be kept, it isn't written over
	_ = os.remove(in_dir(typo_dir, PROJECT_SESSION + KEPT_ASIDE))
	write_in(in_dir(typo_dir, PROJECT_SESSION + KEPT_ASIDE), "x", "in the way")
	write_in(typo_dir, PROJECT_SESSION, "not a session")
	open_project(root)
	panes_open_file(a)
	session_save(leaving = false)
	testing.expect_value(t, read_in(typo_dir, PROJECT_SESSION), "not a session")
}


// A process that runs as long as the system does, not this one
@(private = "file")
RUNNING_PID :: 4 when ODIN_OS == .Windows else 1


// Puts a session in place a moment later, as another typo's save does
@(private = "file")
finish_save :: proc(typo_dir: string) {
	time.sleep(400 * time.Millisecond)
	write_in(typo_dir, PROJECT_SESSION, SESSION_WITH_A)
	free_all(context.temp_allocator)
}


// A project opened while another typo still saves its session (not there, or
// empty, meanwhile) restores that session. One that never comes isn't written
// over, and what a typo that is gone left behind is no save under way
@(test)
test_session_saved_as_it_opens :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("being-saved")
	defer os.remove_all(root)
	saved_path, saved_restore := marks_begin(root)
	defer marks_end(saved_path, saved_restore)
	defer session_save_wait = SESSION_SAVE_WAIT

	a := write_in(root, "a.txt", "a\n")
	typo_dir := project_file(root, "")
	session := in_dir(typo_dir, PROJECT_SESSION)
	temporary := fmt.tprintf("%s.%d-ab-1.typo.tmp", PROJECT_SESSION, RUNNING_PID)
	write_in(typo_dir, temporary, SESSION_WITH_A)

	// There a moment later
	for empty in ([]bool{false, true}) {
		_ = os.remove(session)
		if empty do write_in(typo_dir, PROJECT_SESSION, "")

		saver := thread.create_and_start_with_poly_data(typo_dir, finish_save, context)
		g.project.restored = true
		open_project(root)
		thread.join(saver)
		thread.destroy(saver)
		testing.expectf(t, pane_with_file(a) != nil, "not restored (empty: %v)", empty)
		close_test_project()
	}

	// Never there
	_ = os.remove(session)
	session_save_wait = 100 * time.Millisecond
	open_project(root)
	panes_open_file(a)
	session_save(leaving = false)
	testing.expect(t, !os.exists(session), "written over a session being saved")
	close_test_project()

	// Left by a typo that is gone
	_ = os.remove(in_dir(typo_dir, temporary))
	write_in(typo_dir, PROJECT_SESSION + ".2147483644-ab-1.typo.tmp", SESSION_WITH_A)
	open_project(root)
	panes_open_file(a)
	session_save(leaving = false)
	testing.expect(t, os.exists(session), "its own session isn't saved")
}


// Quitting typo while a project's opening waits for another typo's save doesn't
// wait for it too, and writes nothing over the session
@(test)
test_quit_while_session_is_saved :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("quit-being-saved")
	defer os.remove_all(root)
	saved_path, saved_restore := marks_begin(root)
	defer marks_end(saved_path, saved_restore)

	typo_dir := project_file(root, "")
	temporary := fmt.tprintf("%s.%d-ab-1.typo.tmp", PROJECT_SESSION, RUNNING_PID)
	write_in(typo_dir, temporary, SESSION_WITH_A)

	config_init()
	open_project(root)
	time.sleep(300 * time.Millisecond)
	config_frame()
	testing.expect(t, project_loading(), "it doesn't wait for the save")

	started := time.tick_now()
	session_save()
	close_test_project()
	took := time.tick_since(started)
	testing.expectf(t, took < SESSION_SAVE_WAIT / 3, "quitting took %v", took)
	session := in_dir(typo_dir, PROJECT_SESSION)
	testing.expect(t, !os.exists(session), "written over a session being saved")
}


// state.json with a field of another type keeps its others, and one that can't
// be read at all is kept aside
@(test)
test_unreadable_state_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("state")
	defer os.remove_all(dir)
	saved_path, saved_restore := marks_begin(dir)
	defer marks_end(saved_path, saved_restore)

	newer := `{"project": "C:/w", "commands": {"recent": []}, "plugin_commands": ["p/x"]}`
	write_in(dir, "state.json", newer)
	state_init()
	testing.expect_value(t, state_last_project(), "C:/w")
	testing.expect_value(t, len(state_recent_plugin_commands()), 1)
	testing.expect_value(t, read_in(dir, "state.json" + KEPT_ASIDE), newer)
	state_destroy()

	deep := strings.repeat("[", 100_000, context.temp_allocator)
	write_in(dir, "state.json", deep)
	state_init()
	testing.expect_value(t, state_last_project(), "")
	testing.expect_value(t, read_in(dir, "state.json" + KEPT_ASIDE), deep)
	state_project_opened(dir)
	testing.expect(t, strings.contains(read_in(dir, "state.json"), "recent"))
}
