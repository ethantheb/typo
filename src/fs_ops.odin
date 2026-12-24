package editor

import "core:fmt"
import "core:path/filepath"
import "core:strings"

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
	return strings.has_prefix(path, dir) && ends_a_folder(path, len(dir))
}


// Whether the first `at` bytes of a path name it or a folder it is in, rather
// than end inside a name. A drive's root ("D:\") ends in its separator
@(private)
ends_a_folder :: proc(path: string, at: int) -> bool {
	if len(path) == at do return true
	return is_separator(path[at]) || (at > 0 && is_separator(path[at - 1]))
}


// As path_within, for telling what a rename moves: compared as the system does
// (same_path), as a file may be open by another case of its name
@(private)
path_names :: proc(path, dir: string) -> bool {
	if len(path) < len(dir) || !same_path(path[:len(dir)], dir) {
		return false
	}
	return ends_a_folder(path, len(dir))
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
// asked before it (so none brings the old name back). Open files keep their path
// until rename_landed takes the outcome: the writer has a save asked meanwhile
// follow the file. What is being renamed can't be again
rename_path :: proc(path, name: string) -> (problem: string) {
	if strings.contains_any(name, `/\`) {
		return "A name can't contain slashes."
	}
	if problem := name_problem(name); problem != "" {
		return problem
	}
	if name == filepath.base(path) do return ""

	to, _ := filepath.join({filepath.dir(path), name}, context.temp_allocator)
	if rename_in_the_way(path) || rename_in_the_way(to) {
		return "It is still being renamed."
	}

	// What the tree shows there or is open, or else the writer finds as it renames. Only the
	// case differs: the same file on Windows, so no clash
	same_file := ODIN_OS == .Windows && strings.equal_fold(to, path)
	taken := workspace_has(&g.workspace, to) || open_under(to, except = path)
	if !same_file && taken {
		return fmt.tprintf("%s already exists.", name)
	}

	r, done := io_post_rename(Rename_Job{from = strings.clone(path), to = strings.clone(to)})
	if done {
		rename_landed(r)
		io_result_destroy(r)
	}
	return ""
}


// Whether a file or folder's rename is on its way, or that of a folder it is in
@(private)
rename_under_way :: proc(path: string) -> bool {
	for n in io_renaming() {
		if path_names(path, n.from) do return true
	}
	return false
}


// Whether a rename on its way is of `path`, or to it, or of something in it or
// around it
@(private = "file")
rename_in_the_way :: proc(path: string) -> bool {
	for n in io_renaming() {
		for name in ([]string{n.from, n.to}) {
			if path_names(path, name) || path_names(name, path) {
				return true
			}
		}
	}
	return false
}


// The other name of a file whose rename is on its way (temp): the new one for
// the old, the old for the new; "" for another
@(private)
name_while_renaming :: proc(path: string) -> string {
	for n in io_renaming() {
		if path_names(path, n.from) {
			return strings.concatenate({n.to, path[len(n.from):]}, context.temp_allocator)
		}
		if path_names(path, n.to) {
			return strings.concatenate({n.from, path[len(n.to):]}, context.temp_allocator)
		}
	}
	return ""
}


// Whether a file is open at `path` or in it, but for those in `except`
@(private = "file")
open_under :: proc(path, except: string) -> bool {
	for d in all_documents() {
		inside := path_names(d.file, path)
		if inside && !path_names(d.file, except) {
			return true
		}
	}
	return false
}


// A rename made on the writer thread: open files and the rest follow it. Or
// refused there: nothing moved
rename_landed :: proc(r: Rename_Result) {
	io_rename_landed(r.serial)
	if r.problem == "" do workspace_renamed(&g.workspace, r.from, r.to)
	defer {
		workspace_refresh(&g.workspace)
		finder_invalidate()
	}

	if r.problem != "" {
		show_notice("Couldn't rename", r.problem)
		return
	}

	// Open files take in their new path (language, highlighter, the watcher)
	editors_moved(r.from, r.to)
	for d in all_documents() {
		if path_names(d.file, r.to) do editor_path_changed(d.views[0])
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
		if !path_names(d.file, from) do continue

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


@(private = "file")
create_serial: u64


// Creates a file or folder `name` in `dir`; slashes in it make the folders
// between. A new file opens. Made on the writer thread: create_landed takes
// what came of it, naming it by `id`. Without the threads it is made at once
// (`id` 0). Returns why it can't be, or ""
create_path :: proc(dir, name: string, folder: bool) -> (id: u64, problem: string) {
	if name == "" do return 0, "Enter a name."

	for part in strings.split_multi(name, {"/", `\`}, context.temp_allocator) {
		if part == "" do return 0, "That name isn't allowed."

		if problem := name_problem(part); problem != "" {
			return 0, problem
		}
	}

	path, _ := filepath.join({dir, name}, context.temp_allocator)
	create_serial += 1
	job := Create_Job {
		id     = create_serial,
		opened = g.workspace.opened,
		dir    = strings.clone(dir),
		path   = strings.clone(path),
		folder = folder,
	}
	r, done := io_post_create(job)
	if !done do return create_serial, ""

	defer io_result_destroy(r)
	if r.problem != "" {
		return 0, strings.clone(r.problem, context.temp_allocator)
	}
	created(r, open = true)
	return 0, ""
}


// What came of a file or folder made on the writer thread: its row takes the
// place of the field it was named in, or the field says why it couldn't be
create_landed :: proc(r: Create_Result) {
	open, named := rename_created(r.id, r.problem)
	if r.problem != "" || r.opened != g.workspace.opened {
		return
	}
	created(r, open)
	if named do rename_end()
}


// Shows a new file or folder in the tree, and opens the file
@(private = "file")
created :: proc(r: Create_Result, open: bool) {
	workspace_apply_listings(&g.workspace, r.listings, asked = true)
	workspace_reveal(&g.workspace, r.path)
	finder_invalidate()
	if open && !r.folder {
		panes_open_file(r.path)
	}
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
			if path_within(c.path, path) {
				c.given_up = c.text.version // deleted, what wasn't saved with it
				pane_close(pane, ask = false)
			}
		case ^Diff_View:
			if diff_of_work_tree(c, path) do pane_close(pane, ask = false)
		case ^Terminal, ^Git_View, ^Plugin_View:
		}
	}
	staged_diffs_let_go(path, deleted = true)

	workspace_removed(&g.workspace, path)
	workspace_refresh(&g.workspace)
	finder_invalidate()
}
