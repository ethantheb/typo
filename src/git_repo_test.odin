package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "buffer"
import "git"
import "process"

// Temp repositories for the app's Git tests (the diff view, change marks, the
// sidebar's Git items), the Git worker on them and panes over their files


// An empty temp repository, `typo-<tag>-<pid>`, or "" without git
@(private)
repo_init :: proc(t: ^testing.T, tag: string) -> string {
	if process.find_executable("git", context.temp_allocator) == "" do return ""

	tmp := os.temp_directory(context.temp_allocator) or_else "."
	dir := fmt.tprintf("%s%ctypo-%s-%d", tmp, os.Path_Separator, tag, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)

	run_git(t, dir, "init", "-q", "-b", "main")
	run_git(t, dir, "config", "user.name", "Typo Test")
	run_git(t, dir, "config", "user.email", "test@example.com")
	run_git(t, dir, "config", "core.autocrlf", "false")
	return dir
}


// A temp repository with `name` committed holding `text`, or "" without git
@(private)
temp_repo :: proc(t: ^testing.T, tag, name, text: string) -> string {
	dir := repo_init(t, tag)
	if dir == "" do return ""

	write_in(dir, name, text)
	run_git(t, dir, "add", name)
	run_git(t, dir, "commit", "-q", "-m", "first")
	return dir
}


// Runs git in a folder, expecting it to succeed; its output (temp)
@(private)
run_git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "git")
	append(&all, ..args)

	code, output := git.run(all[:], dir, nil, context.temp_allocator)
	testing.expectf(t, code == 0, "git %v: %s", args, output, loc = loc)
	return output
}


// Starts the Git worker on a folder and waits for its repository
@(private)
open_repo :: proc(t: ^testing.T, dir: string) {
	git_init()
	git_open_folder(dir)
	for i := 0; i < 1000 && !(git_available() && g.git.loaded); i += 1 {
		git_frame()
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, git_available(), "the repository opens")
}


// Waits for the worker to finish what it was asked, taking its events
@(private)
git_settle :: proc() {
	for i := 0; i < 1000; i += 1 {
		git_frame()
		if !git_busy() do break
		time.sleep(5 * time.Millisecond)
	}
	git_frame()
}


// An editor pane on a file with its text, as if opened
@(private)
open_repo_editor :: proc(pane: ^Pane, path, text: string) -> ^Editor {
	e := new(Editor)
	buffer.buffer_init(&e.buf, transmute([]u8)strings.clone(text))
	e.status = .Text
	e.kind = &TEXT_KIND
	e.path = strings.clone(path)
	append(&e.sels, Selection{0, 0, -1})

	pane^ = {id = 901, content = e}
	append(&g.panes.open, pane)
	return e
}


// Closes the editors and diff panes a test opened, and the Git worker
@(private)
close_repo_panes :: proc() {
	close_test_panes()
	delete(g.panes.open)
	g.panes = {}
	git_destroy()
}


// Closes the editors and diff panes a test opened, leaving the Git worker
@(private)
close_test_panes :: proc() {
	for p in g.panes.open {
		#partial switch c in p.content {
		case ^Diff_View:
			diff_view_close(c)
			free(c)
		case ^Editor:
			editor_destroy(c)
			free(c)
		}
	}
	clear(&g.panes.open)
}
