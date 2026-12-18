package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "git"

// The sidebar's Git items (git_menu.odin): which show for which changes, on a
// status of its own; then, on a repository of their own with the worker
// running, that each does what the Git pane does


// The commands of a menu's items, in order (temp)
@(private = "file")
commands_of :: proc(items: []Menu_Item) -> []Menu_Command {
	out := make([]Menu_Command, len(items), context.temp_allocator)
	for item, i in items do out[i] = item.cmd
	return out
}


@(private = "file")
expect_items :: proc(
	t: ^testing.T,
	path: string,
	place: Git_Menu_Place,
	want: []Menu_Command,
	loc := #caller_location,
) {
	got := commands_of(git_menu_items(path, place))
	same := len(got) == len(want)
	for cmd, i in want {
		if !same do break
		same = got[i] == cmd
	}
	testing.expectf(t, same, "%s: got %v, want %v", path, got, want, loc = loc)
}


@(test)
test_git_menu_items_follow_the_status :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer g.git = {}

	// A status of each kind of change, in a work tree named "repo"
	entries := [?]git.Entry {
		{path = "e.txt", area = .Conflicts, kind = .Conflicted},
		{path = "conflicts/j.txt", area = .Conflicts, kind = .Conflicted},
		{path = "c.txt", area = .Staged, kind = .Added},
		{path = "d.txt", area = .Staged, kind = .Modified},
		{path = "src/h.txt", area = .Staged, kind = .Modified},
		{path = "a.txt", area = .Changes, kind = .Modified},
		{path = "d.txt", area = .Changes, kind = .Modified},
		{path = "src/f.txt", area = .Changes, kind = .Modified},
		{path = "srcfile.txt", area = .Changes, kind = .Modified},
		{path = "b.txt", area = .Untracked, kind = .Untracked},
		{path = "src/sub/g.txt", area = .Untracked, kind = .Untracked},
		{path = "new/i.txt", area = .Untracked, kind = .Untracked},
		{path = "group/file.txt", area = .Untracked, kind = .Untracked},
		{path = "group/inner/", area = .Untracked, kind = .Untracked}, // a repository
		{path = "only/repo/", area = .Untracked, kind = .Untracked},
		{path = "moved/r.txt", old_path = "old/r.txt", area = .Staged, kind = .Renamed},
	}
	g.git.info.workdir = "repo"
	g.git.status.entries = entries[:]
	g.git.loaded = true

	// A file's: what fits its changes; an untracked file in the tree has Delete
	// instead of Discard (one under RECENT has none), a conflict is marked
	// resolved
	changed := []Menu_Command{.Git_Open_Changes, .Git_Stage, .Git_Discard}
	expect_items(t, "repo/a.txt", .Tree_File, changed)
	expect_items(t, "repo/b.txt", .Tree_File, {.Git_Open_Changes, .Git_Stage})
	expect_items(t, "repo/b.txt", .Recent_File, changed)
	expect_items(t, "repo/c.txt", .Tree_File, {.Git_Open_Changes, .Git_Unstage})
	both := []Menu_Command{.Git_Open_Changes, .Git_Stage, .Git_Unstage, .Git_Discard}
	expect_items(t, "repo/d.txt", .Tree_File, both)
	expect_items(t, "repo/e.txt", .Tree_File, {.Git_Open_Changes, .Git_Mark_Resolved})
	expect_items(t, "repo/unchanged.txt", .Tree_File, {})
	expect_items(t, "repo\\src\\f.txt", .Tree_File, changed)
	when ODIN_OS == .Windows {
		expect_items(t, "REPO/A.TXT", .Tree_File, changed)
	}

	// A folder's act on the files under it, conflicts left out of Stage all; a
	// rename counts in the folder it came from
	all := []Menu_Command{.Git_Stage, .Git_Unstage, .Git_Discard}
	expect_items(t, "repo/src", .Folder, all)
	expect_items(t, "repo/src/sub", .Folder, {.Git_Stage, .Git_Discard})
	expect_items(t, "repo/new", .Folder, {.Git_Stage, .Git_Discard})
	expect_items(t, "repo/conflicts", .Folder, {})
	expect_items(t, "repo/docs", .Folder, {})
	expect_items(t, "repo/old", .Folder, {.Git_Unstage})
	labels := git_menu_items("repo/src", .Folder)
	testing.expect_value(t, labels[0].label, "Stage all")

	// The project's folder, the work tree's top, has everything under it
	expect_items(t, "repo", .Folder, all)

	// A repository of its own is left out
	expect_items(t, "repo/group", .Folder, {.Git_Stage, .Git_Discard})
	expect_items(t, "repo/group/inner", .Folder, {})
	expect_items(t, "repo/only", .Folder, {})

	// Nothing outside the work tree, before the status or without a repository
	expect_items(t, "elsewhere/a.txt", .Tree_File, {})
	expect_items(t, "repository", .Folder, {})
	g.git.loaded = false
	expect_items(t, "repo/a.txt", .Tree_File, {})
	g.git.loaded = true
	g.git.info.workdir = ""
	expect_items(t, "repo/a.txt", .Tree_File, {})
}


// A repository inside the work tree is named by its folder, in the Git pane
// and the discard dialog
@(test)
test_git_names_a_nested_repository :: proc(t: ^testing.T) {
	testing.expect_value(t, git_file_name("group/inner/"), "inner")
	testing.expect_value(t, git_file_folder("group/inner/"), "group")
	testing.expect_value(t, git_file_name("top/"), "top")
	testing.expect_value(t, git_file_folder("top/"), "")
	testing.expect_value(t, git_file_name("src/a.txt"), "a.txt")
	testing.expect_value(t, git_file_folder("src/a.txt"), "src")
}


// A temp repository with files committed, or "" without git
@(private = "file")
menu_repo :: proc(t: ^testing.T) -> string {
	dir := repo_init(t, "git-menu")
	if dir == "" do return ""

	write_in(dir, "a.txt", "a\n")
	write_in(dir, "c.txt", "c\n")
	write_in(in_dir(dir, "dir"), "d.txt", "d\n")
	write_in(in_dir(dir, "dir"), "s.txt", "s\n")
	run_git(t, dir, "add", "-A")
	run_git(t, dir, "commit", "-q", "-m", "first")
	return dir
}


@(private = "file")
listed :: proc(area: git.Area, rel: string) -> bool {
	_, found := git.find_entry(&g.git.status, area, rel)
	return found
}


// Waits until the status lists a file in an area: a status follows the
// worker's requests, not the repository's opening or a change on disk
@(private = "file")
wait_listed :: proc(area: git.Area, rel: string) -> bool {
	for i := 0; i < 2000 && !(g.git.loaded && listed(area, rel)); i += 1 {
		git_frame()
		time.sleep(5 * time.Millisecond)
	}
	return g.git.loaded && listed(area, rel)
}


// Each item posts what the Git pane's buttons post: staging, unstaging, and
// discarding after asking (a folder's changes, the dialog naming the one file
// it discards)
@(test)
test_git_menu_items_run :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := menu_repo(t)
	if dir == "" do return
	defer os.remove_all(dir)

	// a.txt and dir/d.txt changed, c.txt and dir/s.txt staged, b.txt untracked
	write_in(dir, "a.txt", "a changed\n")
	write_in(dir, "dir/d.txt", "d changed\n")
	write_in(dir, "c.txt", "c changed\n")
	write_in(dir, "dir/s.txt", "s changed\n")
	run_git(t, dir, "add", "c.txt", "dir/s.txt")
	write_in(dir, "b.txt", "b\n")

	git_init()
	defer git_destroy()
	git_open_folder(dir)
	if !wait_listed(.Untracked, "b.txt") {
		testing.fail_now(t, "the status arrives")
	}

	// Stage, then Unstage
	git_menu_run(.Git_Stage, git_full_path("a.txt"))
	git_menu_run(.Git_Unstage, git_full_path("c.txt"))
	git_settle()
	testing.expect(t, listed(.Staged, "a.txt") && !listed(.Changes, "a.txt"), "a.txt staged")
	testing.expect(t, listed(.Changes, "c.txt") && !listed(.Staged, "c.txt"), "c.txt unstaged")

	// A folder's Discard all asks about its one changed file, not the staged one
	git_menu_run(.Git_Discard, git_full_path("dir"))
	testing.expect(t, g.dialog.open, "discarding asks first")
	purpose, asking := g.dialog.purpose.(Git_Discarding)
	testing.expect(t, asking && len(purpose.tracked) == 1 && len(purpose.untracked) == 0)
	testing.expect_value(t, g.dialog.title, "Discard d.txt?")

	// Discard, as the dialog's first button
	g.dialog.choice = 0
	dialog_frame()
	git_settle()
	testing.expect_value(t, read_in(dir, "dir/d.txt"), "d\n")
	testing.expect_value(t, read_in(dir, "dir/s.txt"), "s changed\n")
	testing.expect(t, listed(.Staged, "dir/s.txt"), "the staged file stays staged")

	// A folder's Stage all takes its untracked files too
	write_in(dir, "dir/new.txt", "new\n")
	git_workspace_changed()
	testing.expect(t, wait_listed(.Untracked, "dir/new.txt"), "the new file is listed")
	git_menu_run(.Git_Stage, git_full_path("dir"))
	git_settle()
	testing.expect(t, listed(.Staged, "dir/new.txt"), "the folder's untracked file staged")
	dialog_close()
}


// A discard goes with the files as the dialog asked about them: a file removed
// from the index (which a checkout would delete), staged again in a terminal
// or written again while it asks stays as it is on disk, and the failure names
// it
@(test)
test_discard_keeps_files_changed_while_asking :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := menu_repo(t)
	if dir == "" do return
	defer os.remove_all(dir)

	write_in(dir, "a.txt", "a changed\n")
	write_in(dir, "c.txt", "c changed\n")

	git_init()
	defer git_destroy()
	git_open_folder(dir)
	if !wait_listed(.Changes, "c.txt") || !listed(.Changes, "a.txt") {
		testing.fail_now(t, "the status arrives")
	}

	// a.txt removed from the index while the dialog asks
	git_menu_run(.Git_Discard, git_full_path("a.txt"))
	testing.expect_value(t, g.dialog.title, "Discard a.txt?")
	run_git(t, dir, "rm", "-q", "--cached", "a.txt")
	g.dialog.choice = 0
	dialog_frame()
	git_settle()
	testing.expect_value(t, read_in(dir, "a.txt"), "a changed\n")
	testing.expect_value(t, g.dialog.title, "Discarding failed")
	want := "a.txt can't be discarded (it was removed from the index meanwhile)"
	testing.expect(t, strings.contains(g.dialog.message, want), g.dialog.message)
	dialog_close()

	// c.txt's change staged while the dialog asks
	git_menu_run(.Git_Discard, git_full_path("c.txt"))
	testing.expect_value(t, g.dialog.title, "Discard c.txt?")
	run_git(t, dir, "add", "c.txt")
	g.dialog.choice = 0
	dialog_frame()
	git_settle()
	testing.expect_value(t, read_in(dir, "c.txt"), "c changed\n")
	testing.expect_value(t, run_git(t, dir, "show", ":c.txt"), "c changed")
	testing.expect_value(t, g.dialog.title, "Discarding failed")
	want = "c.txt can't be discarded (its staged version changed meanwhile)"
	testing.expect(t, strings.contains(g.dialog.message, want), g.dialog.message)
	dialog_close()

	// dir/s.txt written again while the dialog asks about both of dir's files:
	// dir/d.txt is discarded, and the title says not all were
	write_in(dir, "dir/d.txt", "d changed\n")
	write_in(dir, "dir/s.txt", "s changed\n")
	git_workspace_changed()
	if !wait_listed(.Changes, "dir/s.txt") || !listed(.Changes, "dir/d.txt") {
		testing.fail_now(t, "the changes are listed")
	}
	git_menu_run(.Git_Discard, git_full_path("dir"))
	testing.expect_value(t, g.dialog.title, "Discard 2 files?")
	write_in(dir, "dir/s.txt", "s written meanwhile\n")
	g.dialog.choice = 0
	dialog_frame()
	git_settle()
	testing.expect_value(t, read_in(dir, "dir/d.txt"), "d\n")
	testing.expect_value(t, read_in(dir, "dir/s.txt"), "s written meanwhile\n")
	testing.expect_value(t, g.dialog.title, "Some changes were kept")
	want = "dir/s.txt can't be discarded (it changed on disk meanwhile)"
	testing.expect_value(t, g.dialog.message, want)
	dialog_close()
}


// A folder holding a repository of its own: Stage all and Discard all leave it
// and act on the rest, the Git pane's discard of it says why nothing happens,
// and a change the worker can't make shows in a dialog
@(test)
test_git_menu_items_around_a_nested_repository :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := menu_repo(t)
	if dir == "" do return
	defer os.remove_all(dir)

	// group/file.txt untracked, group/inner a repository
	_ = os.make_directory_all(fmt.tprintf("%s/group/inner", dir))
	write_in(dir, "group/file.txt", "file\n")
	write_in(dir, "group/inner/x.txt", "x\n")
	run_git(t, fmt.tprintf("%s/group/inner", dir), "init", "-q")

	git_init()
	defer git_destroy()
	defer dialog_close()
	git_open_folder(dir)
	if !wait_listed(.Untracked, "group/inner/") {
		testing.fail_now(t, "the status arrives")
	}

	// Stage all stages the file alone, without a failure, on disk too
	git_menu_run(.Git_Stage, git_full_path("group"))
	git_settle()
	testing.expect(t, listed(.Staged, "group/file.txt"), "the file is staged")
	testing.expect(t, listed(.Untracked, "group/inner/"), "the repository is left")
	testing.expect(t, !g.dialog.open, "nothing failed")
	on_disk := run_git(t, dir, "status", "--porcelain", "-uall")
	testing.expect(t, strings.contains(on_disk, "A  group/file.txt"), "staged on disk")

	// Discard all asks about the file alone
	git_menu_run(.Git_Unstage, git_full_path("group"))
	git_settle()
	git_menu_run(.Git_Discard, git_full_path("group"))
	purpose, asking := g.dialog.purpose.(Git_Discarding)
	testing.expect(t, g.dialog.open && asking, "discarding asks first")
	testing.expect(t, len(purpose.untracked) == 1 && len(purpose.tracked) == 0)
	testing.expect_value(t, g.dialog.title, "Discard file.txt?")
	dialog_close()

	// The repository's folder has no Git items; the Git pane's discard of it
	// says it is left
	testing.expect_value(t, len(git_menu_items(git_full_path("group/inner"), .Folder)), 0)
	inner, _ := git.find_entry(&g.git.status, .Untracked, "group/inner/")
	git_discard_ask({inner})
	testing.expect_value(t, g.dialog.title, "Nothing to discard")
	dialog_close()

	// Another program holds the index's lock: the failure shows in a dialog
	lock := write_in(dir, ".git/index.lock", "")
	git_menu_run(.Git_Stage, git_full_path("group"))
	git_settle()
	_ = os.remove(lock)
	testing.expect(t, g.dialog.open, "a failure shows")
	testing.expect_value(t, g.dialog.title, "Staging failed")
	testing.expect(t, listed(.Untracked, "group/file.txt"), "and nothing is staged")
}
