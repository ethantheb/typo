package editor

import "core:path/filepath"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"

// Renaming in place: a file or folder in the tree, a terminal on the shelf, or
// a pane in its title becomes a text field. Enter keeps the new name (a refused
// one stays in the field with the reason under it), Esc puts the old one back,
// a press elsewhere keeps it if it can. Creating a file or folder is the same
// field, in a new row after the folder's contents, scrolled into view


Rename_Place :: enum {
	Tree,
	Shelf,
	Title,
}

Inline_Rename :: struct {
	active: bool,
	place:  Rename_Place,
	create: enum {
		None,
		File,
		Folder,
	},
	path:   string, // owned; the file or folder, the folder to create in, "" for a terminal
	pane:   ^Pane,  // the pane renamed on the shelf or in its title
	edit:   Line_Edit,
	error:  string, // owned; why the name was refused
	shown:  bool,   // the field was in the last layout
	opened: u64,    // frame
	reveal: bool,   // scroll a new entry's row into view when next laid out

	// A new entry being made on the writer thread, which the field waits for
	creating: u64,    // its id (create_path), or 0
	let_go:   bool,   // the user pressed elsewhere: it has no keys, and goes if refused
	over:     string, // owned; the file being edited then
}


// Starts renaming a file or folder; for a file, the name before its extension
// is selected
rename_start_file :: proc(path: string, place: Rename_Place, pane: ^Pane = nil) {
	rename_end()

	r := &g.rename
	r^ = {
		active = true,
		place  = place,
		path   = strings.clone(path),
		pane   = pane,
		edit   = r.edit,
		opened = g.frame,
	}

	name := filepath.base(path)
	stem := len(name)
	ext := filepath.ext(name)
	if !workspace_is_folder(&g.workspace, path) && ext != "" && len(ext) < len(name) {
		stem -= len(ext)
	}
	line_edit_set(&r.edit, name, 0, stem)
}


// Starts naming a new file or folder in `dir`, which opens in the tree, in a
// row after its contents
create_start :: proc(dir: string, folder: bool) {
	rename_end()

	ws := &g.workspace
	for n, i in ws.nodes {
		if i > 0 && n.is_dir && n.path == dir && !n.expanded {
			workspace_toggle(ws, i)
			break
		}
	}

	r := &g.rename
	r^ = {
		active = true,
		place  = .Tree,
		create = folder ? .Folder : .File,
		path   = strings.clone(dir),
		edit   = r.edit,
		opened = g.frame,
		reveal = true,
	}
}


// Whether a new entry is being named in `dir`
creating_in :: proc(dir: string) -> bool {
	r := &g.rename
	return r.active && r.create != .None && r.path == dir
}


rename_start_terminal :: proc(p: ^Pane, place: Rename_Place) {
	rename_end()

	r := &g.rename
	r^ = {active = true, place = place, pane = p, edit = r.edit, opened = g.frame}

	title := pane_title(p)
	line_edit_set(&r.edit, title, 0, len(title))
}


// Renames the focused pane in its title
rename_focused_pane :: proc() -> bool {
	p := g.panes.focused
	if p == nil do return false

	switch c in p.content {
	case ^Editor:               rename_start_file(c.path, .Title, p)
	case ^Terminal:             rename_start_terminal(p, .Title)
	case ^Git_View, ^Diff_View, ^Plugin_View: return false
	}
	return true
}


rename_end :: proc() {
	r := &g.rename
	delete(r.path)
	delete(r.error)
	delete(r.over)

	// The field is kept for the next rename
	edit := r.edit
	line_edit_clear(&edit)
	r^ = {edit = edit}
}


rename_destroy :: proc() {
	rename_end()
	line_edit_destroy(&g.rename.edit)
}


// Keeps the new name. A refused one stays in the field when `keep_if_refused`,
// else the rename is dropped
@(private = "file")
rename_commit :: proc(keep_if_refused: bool) {
	r := &g.rename
	if !keep_if_refused && !r.let_go {
		r.let_go = true
		r.over = strings.clone(edited_file())
	}
	if r.creating != 0 do return

	name := strings.trim_space(line_edit_string(&r.edit))

	problem: string
	switch {
	case r.create != .None:
		// Nothing typed: nothing to create
		if name == "" && !keep_if_refused {
			break
		}
		r.creating, problem = create_path(r.path, name, r.create == .Folder)
		if r.creating != 0 do return

	case r.path == "":
		delete(r.pane.name)
		r.pane.name = name != "" ? strings.clone(name) : ""

	case:
		problem = rename_path(r.path, name)
	}

	if problem != "" && keep_if_refused {
		delete(r.error)
		r.error = strings.clone(problem)
		return
	}
	rename_end()
}


// A new entry was made, or refused with a problem, which the field then says.
// Whether the field names it, and whether a file should open: not once the user
// left the field with Esc, or for another file
@(private)
rename_created :: proc(id: u64, problem: string) -> (open, named: bool) {
	r := &g.rename
	if !r.active || r.creating != id {
		return
	}
	r.creating = 0

	if problem == "" {
		return !r.let_go || r.over == edited_file(), true
	}
	if r.let_go {
		rename_end()
		return
	}
	delete(r.error)
	r.error = strings.clone(problem)
	return
}


@(private = "file")
edited_file :: proc() -> string {
	e := focused_editor()
	return e != nil ? e.path : ""
}


// Whether the field for `place` and the given file or pane is showing
renaming :: proc(place: Rename_Place, path: string = "", pane: ^Pane = nil) -> bool {
	r := &g.rename
	if !r.active || r.place != place || r.create != .None {
		return false
	}

	if pane != nil do return r.pane == pane
	return r.path == path
}


// A press outside the field: the name is kept, and the keys go elsewhere
@(private)
rename_leave :: proc() {
	rename_commit(keep_if_refused = false)
}


// Whether the field has the keys. One the user left, waiting for its new entry to
// be made, only shows
rename_has_keys :: proc() -> bool {
	return g.rename.active && !g.rename.let_go
}


// At the start of a frame: a press outside the field keeps the name (and still
// does what it does), unless it is on the dialog or the context menu; a field
// no longer shown is dropped
rename_frame :: proc() {
	r := &g.rename
	if !r.active do return

	on_popup := g.dialog.open || (g.menu.open && pointer_in(clay.ID("ContextMenu")))
	pressed_outside := clicked_outside(clay.ID("RenameField"), r.opened) && !on_popup

	// A new entry's row comes with its folder's, and goes once it is made
	waits := r.create != .None && workspace_listing(&g.workspace)
	waits ||= r.creating != 0

	if !r.shown && g.frame > r.opened + 1 && !waits {
		rename_end()
	} else if pressed_outside {
		rename_leave()
	}

	g.rename.shown = false
}


// Keys while renaming; it takes them all, until a press elsewhere
rename_handle_event :: proc(event: ^sdl.Event) -> bool {
	r := &g.rename
	if !rename_has_keys() do return false

	if event.type == .KEY_DOWN {
		switch event.key.key {
		case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_TAB:
			rename_commit(keep_if_refused = true)
			return true
		case sdl.K_ESCAPE:
			rename_end()
			return true
		}
	}
	if r.creating != 0 do return true

	// A changed name clears the reason the last one was refused
	if _, changed := line_edit_event(&r.edit, event); changed {
		delete(r.error)
		r.error = ""
	}
	return true
}


// The field, in place of a name
rename_field :: proc(size: u16) {
	r := &g.rename
	r.shown = true

	id := clay.ID("RenameField")
	look := Field_Look{
		height  = f32(size) + 7,
		size    = size,
		padding = 4,
		radius  = 4,
		edge    = r.error != "" ? gfx.theme.error : gfx.theme.accent,
		holder  = .Rename,
	}
	text_field(id, &r.edit, "", rename_has_keys(), look)

	if r.error == "" do return

	// Why the name was refused, in a bubble under the field
	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingFit({max = 260})},
			padding = {left = 8, right = 8, top = 4, bottom = 4},
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(5),
		border = {color = gfx.theme.error, width = clay.BorderOutside(1)},
		floating = {
			attachTo = .ElementWithId,
			parentId = id.id,
			attachment = {element = .LeftTop, parent = .LeftBottom},
			offset = {0, 3},
			zIndex = 130,
			pointerCaptureMode = .Passthrough,
		},
	}) {
		paragraph(r.error, gfx.theme.error)
	}
}
