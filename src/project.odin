package editor

import "core:path/filepath"
import "core:strings"
import "core:time"

// The project: the folder open as the workspace, with its own data in a .typo
// folder inside it (as Zed's .zed): .typo/settings.toml holds its settings,
// layered over the user's (settings.odin), and its pinned files;
// .typo/session.json holds its last state (session.odin), which the
// .gitignore made with the folder keeps out of git. Opening a folder has both
// read on the config thread (project_open); once they land its settings apply
// and its state is restored (project_read). Until then the pending action
// waits, so files opened at startup or from a terminal go after the restored
// panes. Leaving a project, by quitting or opening another folder, saves its
// state (project_leave). .typo is made only when there is something to write.
//
// A folder opened for a file given alone (typo <file>) is a project only if it
// has a .typo folder: otherwise its state is neither restored nor saved


PROJECT_DIR      :: ".typo"
PROJECT_SETTINGS :: "settings.toml"
PROJECT_SESSION  :: "session.json"

Project :: struct {
	root:           string,          // owned; the workspace folder, "" before one opens
	real_root:      string,          // owned; where it leads (resolved_path), once read
	keeps:          bool,            // its state is restored and saved (see above)
	has_dir:        bool,            // it has a .typo folder, as last read or written
	has_file:       bool,            // it has a .typo/settings.toml, likewise
	pinned:         [dynamic]string, // owned full paths, in the order pinned
	loading:        u64,             // Config_Read_Project.serial under way; 0 once landed
	serial:         u64,
	restored:       bool,            // a session was restored this run: the window keeps its size
	restore_forced: bool,            // restored whatever restore_session says (a restart)
	session_held:   bool,            // its session.json is neither read nor kept: not written over
	marked:         bool,            // state.json says its session is being restored
	settling:       time.Tick,       // since when the restored window runs (restore_mark.odin)
}


// A file in a project's .typo folder (temp); "" names the folder
project_file :: proc(root, name: string) -> string {
	parts := name == "" ? []string{root, PROJECT_DIR} : []string{root, PROJECT_DIR, name}
	return filepath.join(parts, context.temp_allocator) or_else ""
}


// --- Opening and leaving -----------------------------------------------------------

// The workspace opened a folder: its files are read on the config thread, and
// the recent files, pins and its settings start empty until they land (the
// last project's never apply to it, or are written to its file). `as_folder`
// is false for the folder of a file given alone
project_open :: proc(root: string, as_folder: bool) {
	p := &g.project
	if as_folder do state_project_opened(root)
	set_string(&p.root, root)
	set_string(&p.real_root, "")
	p.keeps = as_folder
	p.has_dir = false
	p.has_file = false
	p.session_held = false
	p.marked = false
	p.settling = {}
	pins_clear()
	recent_clear(&g.recent)

	// The last project's settings go
	s := &g.settings
	settings_clear_project(s)
	set_string(&s.project_error, "")
	settings_file_destroy(&s.files[.Project])

	// Its settings file is watched once read
	config_watch(.Project_Settings, "", {})
	p.serial += 1
	p.loading = p.serial
	config_post(Config_Read_Project {
		root       = strings.clone(root),
		serial     = p.serial,
		state_path = strings.clone(state_marks_file()),
	})
}


// Whether the project's files are still being read
project_loading :: proc() -> bool {
	return g.project.loading != 0
}


// The project's files landed: its settings apply, its pinned files and recent
// files are listed, and its last state is restored (the window's size only
// for the first project of the run). An older project's are dropped (false)
project_read :: proc(r: ^Project_Read) -> (taken: bool) {
	p := &g.project
	if r.serial != p.loading do return false
	taken = true

	p.loading = 0
	forced := p.restore_forced
	p.restore_forced = false
	p.has_dir = r.has_dir
	p.has_file = !r.settings.missing
	p.keeps ||= r.has_dir
	p.session_held = r.session_held
	p.marked = r.marked
	set_string(&p.real_root, r.real_root)

	// Its settings, watched from here on
	settings_path := project_file(p.root, PROJECT_SETTINGS)
	config_watch(.Project_Settings, settings_path, r.settings_mtime)
	readable := r.settings.read || r.settings.missing
	project_pins_read(r.settings.pinned[:])
	settings_take_project(&g.settings, &r.settings)
	if readable do project_settings_taken()
	apply_settings()

	// Not a session that ended typo each time it was restored
	if r.skipped {
		restore_skipped_notice(kept = !r.session_held)
		return
	}

	// Its last state, or what an older typo kept for it
	s, has_session := r.session.?
	if !has_session {
		s, has_session = state_take_imported(p.root)
	}
	if has_session do recent_load(&g.recent, session_paths(s.recent_files))

	if !has_session || !p.keeps || !(g.settings.restore_session || forced) {
		restore_over()
		return
	}
	session_restore(s, window = !p.restored)
	p.restored = true
	return
}


// Leaving the project for another folder: its state is saved (with an option
// the settings' list shows), then its panes close (files with unsaved changes
// were asked about first). Local shells end; persistent ones go on in
// herdr-core, and come back when the project opens
project_leave :: proc() {
	save_on_leaving()
	offers_leave()
	panes_close_all()
}


// Before quitting or leaving the project: an option the settings' list shows
// is kept, as closing the list keeps it, then the project's state is saved
save_on_leaving :: proc() {
	settings_picker_keep()
	session_save()
}


// A write the config thread finished: one into .typo means the folder is
// there now, and so a project; one asked to open, opens
project_written :: proc(w: Config_Written) {
	p := &g.project
	if !w.ok do return

	in_project := p.root != "" && path_within(w.path, project_file(p.root, ""))
	if w.typo_dir && in_project {
		p.has_dir = true
		p.keeps = true
		if same_path(w.path, project_file(p.root, PROJECT_SETTINGS)) {
			p.has_file = true
		}
	}
	if w.open do panes_open_file(w.path)
}


project_destroy :: proc() {
	p := &g.project
	session_saving_destroy()
	pins_clear()
	delete(p.pinned)
	delete(p.root)
	delete(p.real_root)
	p^ = {}
}


// --- Settings ----------------------------------------------------------------------

// The pinned files, as the project's settings write them: relative to it (temp)
@(private = "file")
pinned_rel :: proc() -> []string {
	pinned := make([]string, len(g.project.pinned), context.temp_allocator)
	for path, i in g.project.pinned do pinned[i] = project_rel(path)
	return pinned
}


// Writes what changed in the project's settings and pinned files to
// .typo/settings.toml, in place (on the config thread; settings_file.odin).
// Never before the file was read, or while it can't be: what is in memory
// then isn't the project's
project_save_settings :: proc() {
	p := &g.project
	if p.root == "" || project_loading() {
		return
	}

	path := project_file(p.root, PROJECT_SETTINGS)
	settings_file_save(&g.settings, .Project, path, pinned_rel())
}


// The project's settings file was read (or there is none): its settings and
// pinned files are what it says, so only later changes are written
project_settings_taken :: proc() {
	settings_file_taken(&g.settings, .Project, pinned_rel())
}


// Opens the project's settings file in an editor next frame, making it first
// if there is none (so its folder gets its .gitignore)
project_edit_settings :: proc() {
	p := &g.project
	if p.root == "" do return

	path := project_file(p.root, PROJECT_SETTINGS)
	if p.has_file {
		defer_action(Open_File(strings.clone(path)))
		return
	}

	settings_file_save(&g.settings, .Project, path, pinned_rel(), open = true)
}


// --- Pinned files ------------------------------------------------------------------

project_pinned :: proc(path: string) -> bool {
	for pin in g.project.pinned {
		if same_path(pin, path) do return true
	}
	return false
}


// Pins a file: it is listed first under RECENT, saved with the project's
// settings
project_pin :: proc(path: string) {
	if project_pinned(path) || g.project.root == "" {
		return
	}
	if !pins_writable() do return

	append(&g.project.pinned, strings.clone(path))
	project_save_settings()
}


project_unpin :: proc(path: string) {
	pins := &g.project.pinned
	for pin, i in pins {
		if !same_path(pin, path) do continue
		if !pins_writable() do return

		delete(pin)
		ordered_remove(pins, i)
		project_save_settings()
		return
	}
}


// The pinned files as the settings file lists them, in place of the current
// ones (each once). The file comes with a repository: a path leading to
// another machine, or to no file, is passed over
project_pins_read :: proc(written: []string) {
	pins_clear()
	for rel in written {
		if foreign_path(rel) do continue

		path := project_abs(rel)
		if !project_pinned(path) {
			append(&g.project.pinned, strings.clone(path))
		}
	}
}


// A file or folder was renamed in typo: the pins in it follow
project_pins_renamed :: proc(from, to: string) {
	changed := false
	for &pin in g.project.pinned {
		if !path_within(pin, from) do continue

		renamed := strings.concatenate({to, pin[len(from):]})
		delete(pin)
		pin = renamed
		changed = true
	}
	if changed do project_save_settings()
}


// A file or folder was deleted in typo: the pins in it go
project_pins_forget :: proc(path: string) {
	pins := &g.project.pinned
	changed := false
	for i := len(pins) - 1; i >= 0; i -= 1 {
		if !path_within(pins[i], path) do continue

		delete(pins[i])
		ordered_remove(pins, i)
		changed = true
	}
	if changed do project_save_settings()
}


// Whether pinning or unpinning can be saved: not while the project's settings
// file can't be read, as the pins in memory then aren't its (says so if not)
@(private = "file")
pins_writable :: proc() -> bool {
	if !g.settings.files[.Project].unreadable do return true

	show_notice("Pins can't be saved", g.settings.project_error)
	return false
}


@(private = "file")
pins_clear :: proc() {
	for pin in g.project.pinned do delete(pin)
	clear(&g.project.pinned)
}


// --- Paths -------------------------------------------------------------------------

// A path as the project's files keep it (temp): relative to the project with
// forward slashes when inside it, else whole
project_rel :: proc(path: string) -> string {
	root := g.project.root
	if root == "" || path == root || !path_within(path, root) {
		return path
	}

	start := len(root)
	if !is_separator(root[len(root) - 1]) do start += 1 // not a drive root like "C:\"
	rel, _ := strings.replace_all(path[start:], "\\", "/", context.temp_allocator)
	return rel
}


// A path the project's files keep, as a full path (temp)
project_abs :: proc(path: string) -> string {
	if path == "" || filepath.is_abs(path) || g.project.root == "" {
		return path
	}

	native, _ := strings.replace_all(path, "/", filepath.SEPARATOR_STRING, context.temp_allocator)
	return filepath.join({g.project.root, native}, context.temp_allocator) or_else path
}


// Paths a project's files keep, as full paths (temp)
session_paths :: proc(paths: []string) -> []string {
	full := make([]string, len(paths), context.temp_allocator)
	for path, i in paths do full[i] = project_abs(path)
	return full
}
