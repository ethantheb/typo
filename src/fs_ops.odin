package editor

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "longpath"

// Creating, renaming and deleting files and folders from the tree, keeping open
// files, the tree and the finder's index in step


// Deleting moves to the system's trash (the trash package) on the writer thread
// (file_io.odin); an item that can't go there is deleted permanently only once
// the user agrees. The trash, as dialogs call it:
TRASH_NAME :: "Recycle Bin" when ODIN_OS == .Windows else "Trash"


// Deletes a file or folder on the writer thread, to the trash or permanently,
// after the saves asked before; delete_landed takes what happened
delete_path :: proc(path: string, permanent: bool) {
	saves_write_trimming(path)
	r, done := io_post_delete(Delete_Job{path = strings.clone(path), permanent = permanent})
	if done {
		delete_landed(r)
		io_result_destroy(r)
	}
}


// What deleting did: the tree and open files forget it, or the user is asked
// to delete it permanently, or told it failed
delete_landed :: proc(r: Delete_Result) {
	switch r.outcome {
	case .Done:
		path_deleted(r.path)

	case .Not_Recyclable:
		ask_delete_file(r.path, permanent = true)

	case .Failed:
		// Some of a folder may be gone
		workspace_refresh(&g.workspace)
		finder_invalidate()
		message := fmt.tprintf("%s could not be deleted.", relative_to_root(r.path))
		show_notice("Couldn't delete", message)
	}
}


// Whether `path` is `dir` or inside it
path_within :: proc(path, dir: string) -> bool {
	if path == dir do return true

	return len(path) > len(dir) &&
	       strings.has_prefix(path, dir) &&
	       is_separator(path[len(dir)])
}


// Why `name` can't name a file or folder, or ""
@(private = "file")
name_problem :: proc(name: string) -> string {
	switch {
	case name == "":                  return "Enter a name."
	case name == "." || name == "..": return "That name is reserved."
	}

	for r in name {
		if r < ' ' {
			return "A name can't contain control characters."
		}
	}

	when ODIN_OS == .Windows {
		if strings.contains_any(name, `<>:"|?*`) {
			return `A name can't contain < > : " | ? or *.`
		}
		if strings.has_suffix(name, ".") || strings.has_suffix(name, " ") {
			return "A name can't end with a dot or a space."
		}

		// Device names, with any extension
		stem := name
		if dot := strings.index_byte(name, '.'); dot >= 0 {
			stem = name[:dot]
		}
		stem = strings.to_upper(strings.trim_right_space(stem), context.temp_allocator)

		RESERVED :: [?]string{
			"CON", "PRN", "AUX", "NUL",
			"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
			"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
		}
		for reserved in RESERVED {
			if stem == reserved {
				return fmt.tprintf("%s is reserved by Windows.", name)
			}
		}
	}

	return ""
}


// Renames a file or folder to `name` in the same folder. Returns why it
// can't, or "". The rename itself is made on the writer thread, after the saves
// asked before it (so none brings the old name back); open files take the new
// path at once, so saves asked after it go there. rename_landed takes the
// outcome
rename_path :: proc(path, name: string) -> (problem: string) {
	if strings.contains_any(name, `/\`) {
		return "A name can't contain slashes."
	}
	if problem := name_problem(name); problem != "" {
		return problem
	}
	if name == filepath.base(path) do return ""

	to, _ := filepath.join({filepath.dir(path), name}, context.temp_allocator)

	// Only the case differs: the same file on Windows, so no clash. (The
	// writer's rename refuses a file this misses, one that can't be looked at)
	same_file := ODIN_OS == .Windows && strings.equal_fold(to, path)
	if os.exists(longpath.utf8(to)) && !same_file {
		return fmt.tprintf("%s already exists.", name)
	}

	editors_moved(path, to)
	r, done := io_post_rename(Rename_Job{strings.clone(path), strings.clone(to)})
	if done {
		rename_landed(r)
		io_result_destroy(r)
	}
	return ""
}


// A rename made on the writer thread, or refused there: open files go back to
// the old path if it failed; else the rest follows the new one
rename_landed :: proc(r: Rename_Result) {
	defer {
		workspace_refresh(&g.workspace)
		finder_invalidate()
	}

	if r.problem != "" {
		editors_moved(r.to, r.from)
		show_notice("Couldn't rename", r.problem)
		return
	}

	// Open files take in their new path (language, highlighter, the watcher)
	for d in all_documents() {
		if path_within(d.file, r.to) do editor_path_changed(d.views[0])
	}

	// So do the Markdown modes chosen this session
	moved := make([dynamic]string, context.temp_allocator)
	for key in g.md_modes {
		if path_within(key, r.from) do append(&moved, key)
	}
	for key in moved {
		mode := g.md_modes[key]
		renamed := strings.concatenate({r.to, key[len(r.from):]})
		delete_key(&g.md_modes, key)
		delete(key)
		g.md_modes[renamed] = mode
	}

	// And the recent and pinned files
	recent_renamed(&g.recent, r.from, r.to)
	project_pins_renamed(r.from, r.to)
}


// Open files inside `from` take the path they have inside `to`, and so do the
// diffs of their work tree versions
@(private = "file")
editors_moved :: proc(from, to: string) {
	for d in all_documents() {
		if !path_within(d.file, from) do continue

		rest := d.file[len(from):]
		renamed := strings.concatenate({to, rest}, context.temp_allocator)
		real := moved_real(d.real, from, to, rest)
		document_set_path(d, renamed)
		delete(d.real)
		d.real = real
	}
	diff_views_moved(from, to)
}


// Where a file inside `from` really leads once `from` is renamed `to` in its
// folder (owned): the new name in the old one's place when `real` ends with
// that name and what follows it (`rest`); through a link renamed, where it led.
// "" when that can't be told: matched by its path until loaded again
@(private = "file")
moved_real :: proc(real, from, to, rest: string) -> string {
	cut := len(real) - len(rest)
	if real == "" || cut <= 0 || !same_path(real[cut:], rest) {
		return ""
	}

	// Where `from` really leads, and whether it is `from` itself (not a link)
	head := real[:cut]
	if !same_path(filepath.base(head), filepath.base(from)) {
		return strings.clone(real)
	}
	moved, _ := filepath.join({filepath.dir(head), filepath.base(to)}, context.temp_allocator)
	return strings.concatenate({moved, rest})
}


// Creates a file or folder `name` in `dir`; slashes in it make the folders
// between. A new file opens. Returns why it couldn't, or ""
create_path :: proc(dir, name: string, folder: bool) -> (problem: string) {
	if name == "" do return "Enter a name."

	for part in strings.split_multi(name, {"/", `\`}, context.temp_allocator) {
		if part == "" do return "That name isn't allowed."

		if problem := name_problem(part); problem != "" {
			return problem
		}
	}

	path, _ := filepath.join({dir, name}, context.temp_allocator)
	if os.exists(longpath.utf8(path)) {
		return fmt.tprintf("%s already exists.", name)
	}

	// A file is created only if none is there, so one the check missed (a
	// network error) is never emptied
	err: os.Error
	if folder {
		err = os.make_directory_all(longpath.utf8(path))
	} else {
		parent := filepath.dir(path)
		if parent != dir {
			err = os.make_directory_all(longpath.utf8(parent))
		}
		if err == nil {
			err = create_empty(path)
		}
	}
	if err == .Exist {
		return fmt.tprintf("%s already exists.", name)
	}
	if err != nil {
		return fmt.tprintf("Couldn't create it: %v", err)
	}

	workspace_refresh(&g.workspace)
	workspace_reveal(&g.workspace, path)
	finder_invalidate()

	if !folder do panes_open_file(path)
	return ""
}


// Creates an empty file; .Exist if one is there
@(private = "file")
create_empty :: proc(path: string) -> os.Error {
	flags := os.File_Flags{.Write, .Create, .Excl}
	f := os.open(longpath.utf8(path), flags, os.Permissions_Default_File) or_return
	return os.close(f)
}


// After deleting a file or folder: its open files close (it was confirmed, so
// unsaved changes go too) and the tree, the finder and the recent and pinned
// files forget it
path_deleted :: proc(path: string) {
	recent_forget(&g.recent, path)
	project_pins_forget(path)

	// Close the files that were inside it, and the diffs of their work tree
	// versions, whose editors would write them again
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		if i >= len(g.panes.open) do continue

		pane := g.panes.open[i]
		switch c in pane.content {
		case ^Editor:
			if path_within(c.path, path) do pane_close(pane, ask = false)
		case ^Diff_View:
			if diff_of_work_tree(c, path) do pane_close(pane, ask = false)
		case ^Terminal, ^Git_View, ^Plugin_View:
		}
	}
	staged_diffs_let_go(path, deleted = true)

	workspace_refresh(&g.workspace)
	finder_invalidate()
}
