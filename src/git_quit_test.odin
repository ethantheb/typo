package editor

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import sdl "../vendor/sdl3"
import "git"

// Leaving while a git command runs, here a commit whose hook waits for the
// test: typo waits for it, and the user can always go on without


// A hook that waits for the file "go" (15 s at most), then fails if "refuse"
// is there
@(private = "file")
HOOK :: `#!/bin/sh
i=0
while [ ! -f go ] && [ $i -lt 150 ]; do sleep 0.1; i=$((i+1)); done
if [ -f refuse ]; then echo "the hook refused" >&2; exit 1; fi
`


// A repository with a commit under way, its hook waiting; "" without git
@(private = "file")
commit_begin :: proc(t: ^testing.T, name: string) -> (dir: string) {
	dir = temp_repo(t, name, "a.txt", "a\n")
	if dir == "" do return

	g.ctx = context
	open_repo(t, dir)
	write_in(dir, ".git/hooks/pre-commit", HOOK)
	write_in(dir, "a.txt", "changed\n")
	git_stage({"a.txt"})
	git_settle()

	testing.expect(t, git_commit("Second\n"), "the commit starts")
	return dir
}


@(private = "file")
commit_end :: proc(dir: string) {
	dialog_destroy()
	g.unsaved = {}
	g.quit = false
	git_destroy()
	_ = os.remove_all(dir)
}


// A frame's steps the flow goes through
@(private = "file")
step :: proc() {
	dialog_frame()
	session_end_frame()
	unsaved_frame()
	git_frame()
}


// Runs frames until the command ended and what waited for it was done
@(private = "file")
wait_ended :: proc() {
	for _ in 0 ..< 3000 {
		step()
		if !git_command_running() do break
		time.sleep(5 * time.Millisecond)
	}
	step()
	step()
}


@(private = "file")
waiting_shown :: proc() -> bool {
	_, waits := g.dialog.purpose.(Waiting_For_Git)
	return g.dialog.open && waits
}


@(private = "file")
close_window :: proc() -> sdl.AppResult {
	event: sdl.Event
	event.type = .QUIT
	return app_event(nil, &event)
}


@(private = "file")
last_subject :: proc(dir: string) -> string {
	args := []string{"git", "log", "-1", "--format=%s"}
	_, output := git.run(args, dir, nil, context.temp_allocator)
	return output
}


// Closing the window during a commit waits for it, hooks included, then quits
@(test)
test_quit_waits_for_a_commit :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-quit-waits")
	if dir == "" do return
	defer commit_end(dir)

	testing.expect_value(t, close_window(), sdl.AppResult.CONTINUE)
	for _ in 0 ..< 5 do step()
	testing.expect(t, waiting_shown(), "typo says it waits")
	testing.expect(t, !g.quit, "typo quit during the commit")

	write_in(dir, "go", "")
	wait_ended()
	testing.expect(t, g.quit && !user_asked(), "then it quits")
	testing.expect_value(t, last_subject(dir), "Second")
}


// Cancel keeps typo and the commit; Quit now goes on without waiting, for
// quitting, restarting and opening another folder
@(test)
test_leaving_without_waiting_for_git :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-quit-now")
	if dir == "" do return
	defer commit_end(dir)

	resolve_unsaved({}, Open_Folder(strings.clone(dir)))
	testing.expect(t, waiting_shown(), "opening a folder waits")
	g.dialog.choice = 1
	step()
	testing.expect(t, !user_asked() && git_command_running(), "Cancel keeps both")

	resolve_unsaved({}, Restarting(nil))
	testing.expect(t, waiting_shown(), "restarting waits")
	g.dialog.choice = 1
	step()

	resolve_unsaved({}, Quit{})
	testing.expect(t, waiting_shown() && !g.quit, "quitting waits")
	g.dialog.choice = 0
	step()
	testing.expect(t, g.quit, "Quit now quits, the hook still running")
}


// A commit that fails while typo waits to quit stops the quit, and says why
@(test)
test_failed_commit_stops_quitting :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-quit-fails")
	if dir == "" do return
	defer commit_end(dir)

	resolve_unsaved({}, Quit{})
	write_in(dir, "refuse", "")
	write_in(dir, "go", "")
	wait_ended()
	testing.expect(t, !g.quit, "typo quit, its failure unseen")
	testing.expect_value(t, g.dialog.title, "Commit failed")
	testing.expect(t, strings.contains(g.dialog.message, "the hook refused"), g.dialog.message)
}


// A command left behind in another repository still counts: quitting waits
// for it, and its failure shows with the folder it was in
@(test)
test_command_of_the_repository_left :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-left")
	if dir == "" do return
	defer commit_end(dir)

	git_open_folder("")
	testing.expect(t, g.git.remote == nil && git_command_running())
	resolve_unsaved({}, Quit{})
	testing.expect(t, waiting_shown() && !g.quit, "quitting waits")
	g.dialog.choice = 1
	step()

	write_in(dir, "refuse", "")
	write_in(dir, "go", "")
	wait_ended()
	testing.expect(t, strings.has_prefix(g.dialog.title, "Commit failed in "), g.dialog.title)
}


// A hook that never ends in the repository left holds up the new one's commands:
// the pane says so, and Cancel ends it
@(test)
test_cancel_the_command_left :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-left-hung")
	if dir == "" do return
	defer commit_end(dir)

	next := temp_repo(t, "git-left-next", "b.txt", "b\n")
	defer os.remove_all(next)
	git_open_folder(next)
	says := git_left_running()
	named := strings.has_prefix(says, "Commit still runs in ") && strings.contains(says, "hung")
	testing.expect(t, named, says)

	git_remote_cancel() // not this repository's to cancel
	testing.expect(t, git_command_running())
	git_left_cancel()
	wait_ended()
	testing.expect(t, !git_command_running(), "it still runs")
	testing.expect_value(t, git_left_running(), "")
	testing.expect(t, !g.dialog.open, "cancelling it was told as a failure")

	// The new repository's commands start
	git_settle()
	write_in(next, "b.txt", "changed\n")
	git_stage({"b.txt"})
	git_settle()
	testing.expect(t, git_commit("Next\n"), "the commit doesn't start")
	wait_ended()
	testing.expect_value(t, last_subject(next), "Next")
}


// Once the session ends whatever typo said, it waits for the command, as long
// as the system gives it
@(test)
test_session_ends_after_git :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-session-ends")
	if dir == "" do return
	defer commit_end(dir)

	go := thread.create_and_start_with_poly_data(in_dir(dir, "go"), proc(path: string) {
		time.sleep(300 * time.Millisecond)
		_ = os.write_entire_file(path, "")
	})
	defer thread.destroy(go)

	session_ends()
	testing.expect(t, !git_process_running(), "typo ended during the commit")
	testing.expect(t, g.quit)
	testing.expect_value(t, last_subject(dir), "Second")
}


// The system ending the session is refused meanwhile, with the reason; typo
// quits once the command is done, and the session goes on ending
@(test)
test_session_end_waits_for_git :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := commit_begin(t, "git-session-end")
	if dir == "" do return
	defer commit_end(dir)

	testing.expect_value(t, session_end_reason(), "git commit is still running.")
	testing.expect(t, !session_may_end(), "the session may end")
	step()
	testing.expect(t, waiting_shown() && !g.quit)

	write_in(dir, "go", "")
	wait_ended()
	testing.expect(t, g.quit, "then typo quits")
	step()
	testing.expect(t, session_may_end())
}
