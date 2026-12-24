package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "git"

// The Git pane's lines when the status fails (git_state.odin, git_pane.odin): a
// failure that lasts through the worker's quick tries shows on a line of its
// own until a status is read, which the worker's own retries bring; one that
// doesn't last shows nothing; the note of how a command went is apart from it


@(test)
test_git_status_failure_shows_until_one_is_read :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "git-status-line", "a.txt", "a\n")
	if dir == "" do return
	defer os.remove_all(dir)

	open_repo(t, dir)
	defer git_destroy()
	w := &g.git.worker

	// Failing once: tried again, and nothing shows at any point
	git.worker_fail_statuses(w, 1)
	git_workspace_changed()
	seen := false
	for i := 0; i < 1000; i += 1 {
		git_frame()
		shown := git_status_problem_text() != "" || git_note_shown() != ""
		seen ||= shown
		if !git_busy() do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, forced_failures_left(w) == 0, "the status failed")
	testing.expect(t, !seen, "nothing showed")

	// Failing through the quick tries: shown on its own line, not in the note
	git.worker_fail_statuses(w, git.STATUS_TRIES)
	git_workspace_changed()
	git_settle()
	shown := git_status_problem_text()
	testing.expectf(t, strings.contains(shown, "as a test asked"), "the line says %q", shown)
	testing.expect_value(t, git_note_shown(), "")

	// The worker's next try, unasked, reads it
	testing.expect(t, git_until(status_read), "the line goes")
}


// A first status that fails says why in place of "Reading the repository…"
@(test)
test_git_first_status_failing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "git-first-status", "a.txt", "a\n")
	if dir == "" do return
	defer os.remove_all(dir)

	git_init()
	defer git_destroy()
	git.worker_fail_statuses(&g.git.worker, git.STATUS_TRIES)
	git_open_folder(dir)

	failed := git_until(status_failing)
	testing.expect(t, failed && !g.git.loaded, "the first status failed")
	waiting := git_waiting_message()
	testing.expectf(t, strings.contains(waiting, "as a test asked"), "the pane says %q", waiting)

	// Read on the worker's next try
	testing.expect(t, git_until(status_read), "then it is read")
}


// A command's failure stays in the note while the status fails after it, and
// once a status is read again
@(test)
test_git_command_note_outlasts_a_status_failure :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "git-command-note", "a.txt", "a\n")
	if dir == "" do return
	defer os.remove_all(dir)

	open_repo(t, dir)
	defer git_destroy()
	write_in(dir, "a.txt", "changed\n")

	// Another program holds the index's lock, and the statuses after fail
	lock := write_in(dir, ".git/index.lock", "")
	git.worker_fail_statuses(&g.git.worker, git.STATUS_TRIES)
	git_stage({"a.txt"})
	git_settle()
	_ = os.remove(lock)

	note := strings.clone(git_note_shown(), context.temp_allocator)
	staging := note != "" && !strings.contains(note, "as a test asked")
	testing.expectf(t, staging && g.git.note.error, "staging's failure shows, not %q", note)
	testing.expect(t, status_failing(), "the status's shows apart")

	// The worker reads it again on its own: the status's goes, the note stays
	testing.expect(t, git_until(status_read), "the status is read")
	testing.expect_value(t, git_note_shown(), note)
}


// A running command's own note counts its seconds; another note set meanwhile
// (a request's failure) doesn't, and the status failing leaves the note
@(test)
test_git_running_note :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer git_destroy()

	// A push started three seconds ago
	g.git.remote = .Push
	g.git.since = sdl.GetTicksNS() - 3_000_000_000
	git_set_note("Pushing…", false)
	g.git.note.running = true
	testing.expect_value(t, git_note_shown(), "Pushing… 3 s")

	set_string(&g.git.status_problem, "could not read")
	testing.expect_value(t, git_note_shown(), "Pushing… 3 s")

	git_set_note("Staging failed", true)
	testing.expect_value(t, git_note_shown(), "Staging failed")
}


@(private = "file")
status_reading: sync.Sema

@(private = "file")
status_goes_on: sync.Sema


// Holds the worker's next status once it lists files, until status_goes_on
@(private = "file")
hold_next_status :: proc() {
	w := &g.git.worker
	sync.guard(&w.mutex)
	w.files_listed = proc(r: ^git.Repo) {
		sync.post(&status_reading)
		sync.wait(&status_goes_on)
	}
}


// A file staged counts as changing until the status that shows it staged is
// taken, only where it was listed; so does one whose staging fails, and none
// does once another folder is opened
@(test)
test_git_changing_until_the_status_shows_it :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "git-changing", "a.txt", "a\n")
	if dir == "" do return
	defer os.remove_all(dir)

	open_repo(t, dir)
	defer git_destroy()
	write_in(dir, "a.txt", "changed\n")
	write_in(dir, "b.txt", "new\n")
	git_workspace_changed()
	git_settle()

	// Staged already, the status after it not read yet
	hold_next_status()
	git_stage({"a.txt"})
	sync.wait(&status_reading)
	git_frame()
	testing.expect(t, git_is_changing(.Changes, "a.txt"), "forgotten before a status shows it")
	testing.expect(t, !git_is_changing(.Staged, "a.txt"), "changing where it isn't listed yet")
	testing.expect(t, !git_is_changing(.Untracked, "b.txt"), "another file is changing")
	testing.expect(t, !git_is_changing(.Changes, ""), "the whole section is")

	sync.post(&status_goes_on)
	git_settle()
	testing.expect_value(t, g.git.status.counts[.Staged], 1)
	testing.expect_value(t, len(g.git.changing), 0)

	// All of a section
	hold_next_status()
	git_unstage(git.entries_in(&g.git.status, .Staged), whole = .Staged)
	sync.wait(&status_reading)
	git_frame()
	testing.expect(t, git_is_changing(.Staged, ""), "the section isn't changing")
	testing.expect(t, git_is_changing(.Staged, "a.txt"), "nor its file")
	sync.post(&status_goes_on)
	git_settle()
	testing.expect_value(t, len(g.git.changing), 0)

	// Failing, the statuses after it too
	lock := write_in(dir, ".git/index.lock", "")
	git.worker_fail_statuses(&g.git.worker, git.STATUS_TRIES)
	git_stage({"a.txt"})
	testing.expect(t, git_is_changing(.Changes, "a.txt"), "not changing as it is asked for")
	git_settle()
	testing.expect_value(t, len(g.git.changing), 0)
	_ = os.remove(lock)

	// Another folder
	git_stage({"a.txt"})
	git_open_folder("")
	testing.expect_value(t, len(g.git.changing), 0)
}


// Takes the worker's events until `done` (5 s at most); whether it came
@(private = "file")
git_until :: proc(done: proc() -> bool) -> bool {
	for i := 0; i < 1000; i += 1 {
		git_frame()
		if done() do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}


@(private = "file")
status_read :: proc() -> bool {
	return g.git.loaded && g.git.status_problem == ""
}


@(private = "file")
status_failing :: proc() -> bool {
	return g.git.status_problem != ""
}


// How many of the failures a test asked for are still to come
@(private = "file")
forced_failures_left :: proc(w: ^git.Worker) -> int {
	sync.guard(&w.mutex)
	return w.fail_statuses
}
