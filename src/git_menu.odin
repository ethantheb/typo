package editor

// Git items in the sidebar's right-click menus, for the changes the status
// lists: on a file in the tree or under RECENT, Open changes (its diff, where
// the Git pane opens diffs), Mark resolved, Stage, Unstage and Discard changes;
// on a folder in the tree or the space under it (the project's folder), Stage
// all, Unstage all and Discard all changes, acting on the changed files under
// it (a rename counts where it came from too). Only items that apply show, and
// none outside a repository or before its status arrived. A repository of its
// own inside the work tree is left out: it can't be staged, and discarding
// leaves it, as git clean does. Discarding asks first, as the Git pane's does
// (untracked files go to the trash); an untracked file in the tree has Delete
// instead, one under RECENT (which has no Delete) Discard changes. The items
// read the status the app has (g.git.status) when the menu opens and again
// when one is chosen, and post the worker's requests the Git pane posts, a
// failure shown in a dialog

import "git"
import "uitime"


// Where a menu with Git items is
Git_Menu_Place :: enum {
	Tree_File,   // a file in the tree, whose menu has Delete
	Recent_File, // a file under RECENT
	Folder,      // a folder in the tree, or the project's folder
}


// A file's Git items, the order they show in
@(private = "file")
FILE_GIT_ITEMS := [?]Menu_Item {
	{label = "Open changes",    icon = .Git_Compare, cmd = .Git_Open_Changes},
	{label = "Mark resolved",   icon = .Check,       cmd = .Git_Mark_Resolved},
	{label = "Stage",           icon = .Plus,        cmd = .Git_Stage},
	{label = "Unstage",         icon = .Minus,       cmd = .Git_Unstage},
	{label = "Discard changes", icon = .Undo,        cmd = .Git_Discard, danger = true},
}

// A folder's
@(private = "file")
FOLDER_GIT_ITEMS := [?]Menu_Item {
	{label = "Stage all",           icon = .Plus,  cmd = .Git_Stage},
	{label = "Unstage all",         icon = .Minus, cmd = .Git_Unstage},
	{label = "Discard all changes", icon = .Undo,  cmd = .Git_Discard, danger = true},
}


// The Git items that apply to a file or folder (a full path), in the temp
// allocator: none outside the repository or without changes
git_menu_items :: proc(path: string, place: Git_Menu_Place) -> []Menu_Item {
	uitime.timed(&git_ui)
	areas: bit_set[git.Area]
	for e in git_entries_under(path) do areas += {e.area}

	items := make([dynamic]Menu_Item, context.temp_allocator)
	all := place == .Folder ? FOLDER_GIT_ITEMS[:] : FILE_GIT_ITEMS[:]
	for item in all {
		if git_item_applies(item.cmd, areas, place) do append(&items, item)
	}
	return items[:]
}


// Whether an item applies to changes in `areas`. A folder's Stage all leaves
// conflicts out: each is marked resolved on its own
@(private = "file")
git_item_applies :: proc(
	cmd: Menu_Command,
	areas: bit_set[git.Area],
	place: Git_Menu_Place,
) -> bool {
	#partial switch cmd {
	case .Git_Open_Changes:  return areas != {}
	case .Git_Mark_Resolved: return .Conflicts in areas
	case .Git_Stage:         return areas & {.Changes, .Untracked} != {}
	case .Git_Unstage:       return .Staged in areas
	case .Git_Discard:
		// An untracked file in the tree has Delete, which does the same
		if place == .Tree_File do return .Changes in areas
		return areas & {.Changes, .Untracked} != {}
	}
	return false
}


// Runs a Git item on a file or folder, on the changes the status lists now
git_menu_run :: proc(cmd: Menu_Command, path: string) {
	uitime.timed(&git_ui)
	entries := git_entries_under(path)

	#partial switch cmd {
	case .Git_Open_Changes:
		if e, ok := change_to_open(entries); ok {
			git_open_diff(e.path, e.area, focus = true)
		}
	case .Git_Mark_Resolved:
		git_stage(entry_paths(entries, {.Conflicts}), notice = true)
	case .Git_Stage:
		git_stage(entry_paths(entries, {.Changes, .Untracked}), notice = true)
	case .Git_Unstage:
		git_unstage(entries_of(entries, {.Staged}), notice = true)
	case .Git_Discard:
		git_discard_ask(entries_of(entries, {.Changes, .Untracked}), notice = true)
	}
}


// The status's entries for a file, or for the files in a folder, a rename's
// where it came from too (temp list of the status's entries); none outside the
// repository or before its status, and no repository of its own
@(private = "file")
git_entries_under :: proc(path: string) -> []git.Entry {
	if !git_available() || !g.git.loaded {
		return nil
	}

	// The work tree itself is "", under which everything is
	workdir := g.git.info.workdir
	rel, in_repo := git.relative_path(workdir, path)
	if !in_repo && !git.same_path(path, workdir) {
		return nil
	}

	out := make([dynamic]git.Entry, context.temp_allocator)
	for e in g.git.status.entries {
		if git_is_nested_repo(e) do continue

		moved_from := e.old_path != "" && git.path_under(e.old_path, rel)
		if git.path_under(e.path, rel) || moved_from {
			append(&out, e)
		}
	}
	return out[:]
}


// The change Open changes shows: a conflict, else the work tree's changes, an
// untracked file, else the staged changes
@(private = "file")
change_to_open :: proc(entries: []git.Entry) -> (git.Entry, bool) {
	order := [?]git.Area{.Conflicts, .Changes, .Untracked, .Staged}
	for area in order {
		for e in entries {
			if e.area == area do return e, true
		}
	}
	return {}, false
}


// The entries in some areas (temp)
@(private = "file")
entries_of :: proc(entries: []git.Entry, areas: bit_set[git.Area]) -> []git.Entry {
	out := make([dynamic]git.Entry, context.temp_allocator)
	for e in entries {
		if e.area in areas do append(&out, e)
	}
	return out[:]
}


// The paths of the entries in some areas (temp)
@(private = "file")
entry_paths :: proc(entries: []git.Entry, areas: bit_set[git.Area]) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for e in entries {
		if e.area in areas do append(&out, e.path)
	}
	return out[:]
}
