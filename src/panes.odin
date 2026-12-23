package editor

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"
import "owned"
import "term"

// Panes: the open files and terminals (g.panes.open). The ones shown are the
// leaves of a split tree (Tile) that fills the work area, beside the sidebar
// when it shows (it is behind them: sidebar.odin);
// terminals that aren't shown wait on the shelf, the list under the file tree.
// A file comes from the tree, and closes when another takes its place unless it
// has unsaved changes. Each pane is a floating Clay element at the rect its leaf
// gets, always a child of "Main" wherever it sits in the tree, so a change to
// the tree only moves and resizes panes, which their transitions animate. Every
// change of place (opening, splitting, swapping, docking, putting on the shelf)
// is a Drop applied by drop_apply


PANE_GAP           :: 6   // between panes, and around them
PANE_RADIUS        :: 8
PANE_HEADER_HEIGHT :: 30
PANE_ICON_SIZE     :: 14  // a pane's icon in its title and on the shelf
PANE_MIN_SIZE      :: 100 // the least a pane is laid out, wide (or more: pane_min_width) and tall
PANE_HEADER_MIN    :: 140 // a narrower pane cuts its header off at its edge
PANE_SPLIT_MIN     :: 260 // a narrower pane's header leaves out the split buttons
PANE_TITLE_GAP     :: 6   // between the parts of a pane's title
DRAG_THRESHOLD     :: 4   // how far a press on a title, shelf row or file moves before it drags
EDGE_ZONE          :: 32  // a drop this close to the work area's edge takes half of the area
CENTER_ZONE        :: 0.3 // a drop at least this far into a pane from each edge takes its place
GIT_WIDTH          :: 300 // the width the Git pane opens at,
GIT_SHARE_MAX      :: 0.4 // at most this share of the work area
DIFF_ROOM          :: 900 // a width that shows a diff's two sides well

Pane_Content :: union {
	^Editor,
	^Terminal,
	^Git_View,  // the Git pane (git_pane.odin), one at most
	^Diff_View, // a file's diff (diff_view.odin)
	^Plugin_View, // a plugin's pane (plugin_view.odin)
}

Pane :: struct {
	id:      u32,          // for Clay element ids; never reused
	content: Pane_Content, // owned
	number:  int,          // terminals: 1, 2, ..., to tell them apart in titles
	name:    string,       // owned; a terminal's name, given by renaming it
	fade_in: bool,         // appears with a fade (not when it takes another pane's place)
	visible: bool,         // declared in the last layout
	rect:    gfx.Rect,     // where the last layout put it
}

Axis :: enum {
	Row,    // children side by side
	Column, // children stacked
}

Side :: enum {
	Left,
	Right,
	Top,
	Bottom,
}

// A node of the layout: a pane, or a split of its rect between two children
Tile :: struct {
	pane:     ^Pane, // a leaf; nil for a split
	axis:     Axis,
	ratio:    f32,   // the first child's share
	children: [2]^Tile,
	parent:   ^Tile,
	rect:     gfx.Rect, // from the last layout
}

// Where a pane goes
Drop :: struct {
	kind:   enum {
		None,
		Shelf, // out of the layout
		Fill,  // the whole work area, which is empty
		Edge,  // one side of the whole work area
		Beside_Git, // one side of what the Git pane's column leaves (beside_git)
		Split, // one side of target
		Swap,  // target's place; target takes the pane's, or goes to the shelf
	},
	target: ^Pane,
	side:   Side,
	share:  f32, // Edge, Beside_Git, Split: the pane's share of the split; 0 for half
}

// A pane that left the layout: an empty frame shrinking and fading out
Leaving :: struct {
	id:   u32,
	rect: gfx.Rect, // where it ends
}

// Where a press that may become a drag began
Drag_Source :: enum {
	Title,
	Shelf,  // a click shows the pane
	Tree,   // a click opens the file
	Recent, // a file under RECENT: a click opens it
}

Panes :: struct {
	open:        [dynamic]^Pane, // every open pane, in opening order
	root:        ^Tile,          // nil when nothing is shown
	focused:     ^Pane,          // gets the keyboard: a shown pane, or nil
	last_editor: ^Pane,          // the editor focused last, where files open
	maximized:   ^Pane,          // fills the work area, over the others
	next_id:     u32,
	leaving:     [dynamic]Leaving,
	drag:        struct {
		pane:    ^Pane,  // &incoming for a file not open yet
		file:    string, // owned; that file
		from:    [2]f32, // where the press was
		source:  Drag_Source,
		active:  bool, // moved past DRAG_THRESHOLD
		drop:    Drop,
		preview: gfx.Rect,
	},
	divider:     struct {
		tile: ^Tile, // the split whose divider is being dragged
		grab: f32,   // pointer offset from the divider when the drag began
	},
}

// Stands for a file dragged from the tree before it is opened
@(private = "file")
incoming: Pane


pane_id :: proc(p: ^Pane) -> clay.ElementId {
	return clay.ID("Pane", p.id)
}

body_id :: proc(p: ^Pane) -> clay.ElementId {
	return clay.ID("PaneBody", p.id)
}


// The element a pane's editor is drawn in (pane_editor): its body, or a
// diff's right side
editor_element :: proc(p: ^Pane) -> clay.ElementId {
	if _, is_diff := p.content.(^Diff_View); is_diff {
		return diff_side_id(p, .Right)
	}
	return body_id(p)
}


// --- Queries -----------------------------------------------------------------------

pane_shown :: proc(p: ^Pane) -> bool {
	return tile_find(g.panes.root, p) != nil
}


// Shown, and not under a maximized pane
pane_live :: proc(p: ^Pane) -> bool {
	m := g.panes.maximized
	return p.visible && (m == nil || m == p)
}


// How a pane takes the work area
Pane_Fill :: enum {
	Shared,    // beside other panes (or under a maximized one)
	Maximized, // over other panes, which wait behind it
	Alone,     // the only pane shown
}


pane_fill :: proc(p: ^Pane) -> Pane_Fill {
	ps := &g.panes
	switch {
	case ps.root != nil && ps.root.pane == p: return .Alone
	case ps.maximized == p:                   return .Maximized
	}
	return .Shared
}


same_path :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	} else {
		return a == b
	}
}


// Whether something covers the editors (the finder, the settings, a dialog, the
// menu): popups at their caret close
editors_covered :: proc() -> bool {
	return g.finder.open || g.settings_window.open || g.dialog.open || g.menu.open
}


// The focused pane's editor: a file's, or a diff's work tree side
focused_editor :: proc() -> ^Editor {
	p := g.panes.focused
	if p == nil do return nil

	return pane_editor(p)
}


focused_terminal :: proc() -> ^Terminal {
	p := g.panes.focused
	if p == nil do return nil

	t, _ := p.content.(^Terminal)
	return t
}


is_terminal :: proc(p: ^Pane) -> bool {
	_, ok := p.content.(^Terminal)
	return ok
}


is_editor :: proc(p: ^Pane) -> bool {
	_, ok := p.content.(^Editor)
	return ok
}


// The pane a file is open in, if any (paths compare without case on Windows).
// A file being renamed has both names until that lands
pane_with_file :: proc(path: string) -> ^Pane {
	if p := pane_with_path(path); p != nil {
		return p
	}

	other := name_while_renaming(path)
	return other != "" ? pane_with_path(other) : nil
}


@(private = "file")
pane_with_path :: proc(path: string) -> ^Pane {
	for p in g.panes.open {
		e, is_file := p.content.(^Editor)
		if is_file && same_path(e.path, path) {
			return p
		}
	}
	return nil
}


// The editor's pane for a path real_path resolved: by its path, or by where
// an editor's path really leads (a project opened through a link, a junction
// or a subst drive)
pane_with_real_file :: proc(real: string) -> ^Pane {
	if p := pane_with_file(real); p != nil {
		return p
	}

	for p in g.panes.open {
		e, is_file := p.content.(^Editor)
		if is_file && e.real != "" && same_path(e.real, real) {
			return p
		}
	}
	return nil
}


pane_title :: proc(p: ^Pane) -> string {
	switch c in p.content {
	case ^Editor:
		return filepath.base(c.path)

	case ^Terminal:
		if p.name != "" do return p.name

		name := terminal_title(c)
		if p.number > 1 {
			return fmt.tprintf("%s %d", name, p.number)
		}
		return name

	case ^Git_View:
		return "Git"

	case ^Diff_View:
		return diff_view_title(c)

	case ^Plugin_View:
		return plugin_view_title(c)
	}
	return ""
}


pane_icon :: proc(p: ^Pane) -> gfx.Icon {
	switch c in p.content {
	case ^Editor:    return file_icon(c.path)
	case ^Terminal:  return .Terminal
	case ^Git_View:  return .Git_Branch
	case ^Diff_View: return .Git_Compare
	case ^Plugin_View: return .App_Window
	}
	return .File_Text
}


// A pinned terminal's pin, on its icon: it runs in herdr-core and keeps running
// when typo closes
pane_badge :: proc(p: ^Pane) -> Maybe(gfx.Icon_Badge) {
	t, is_terminal := p.content.(^Terminal)
	if !is_terminal || !t.persistent {
		return nil
	}
	return gfx.Icon_Badge{.Pin, gfx.theme.accent_text}
}


// A pane's icon in its title or on the shelf (`place`), a pinned terminal's
// with its pin and a tooltip saying what it means
pane_icon_ui :: proc(p: ^Pane, color: clay.Color, place: Rename_Place) {
	badge := pane_badge(p)
	if badge == nil {
		icon(pane_icon(p), color, PANE_ICON_SIZE)
		return
	}

	id := clay.ID("PinnedIcon", u32(p.id) << 2 | u32(place))
	square := clay.SizingFixed(PANE_ICON_SIZE)
	if clay.UI(id)({layout = {sizing = {square, square}}}) {
		icon(pane_icon(p), color, PANE_ICON_SIZE, badge)
	}
	tooltip(id, "Pinned: keeps running in herdr-core when typo closes")
}


pane_modified :: proc(p: ^Pane) -> bool {
	e := pane_editor(p)
	return e != nil && editor_is_modified(e)
}


// Whether closing a pane loses unsaved changes: its view is the last of a
// modified document
pane_loses_changes :: proc(p: ^Pane) -> bool {
	e := pane_editor(p)
	return e != nil && editor_is_modified(e) && !document_shared(e)
}


// The editor a pane shows: a file's, or a diff's work tree side; nil for none
pane_editor :: proc(p: ^Pane) -> ^Editor {
	switch c in p.content {
	case ^Editor:    return c
	case ^Diff_View: return c.editor
	case ^Terminal, ^Git_View, ^Plugin_View:
	}
	return nil
}


// The pane showing a view, if any
pane_of_view :: proc(e: ^Editor) -> ^Pane {
	for p in g.panes.open {
		if pane_editor(p) == e do return p
	}
	return nil
}


// Whether every shown editor is ready to be drawn (see Editor.shown): one still
// loading is once it shows "Loading…"
panes_ready :: proc() -> bool {
	for p in g.panes.open {
		e, is_file := p.content.(^Editor)
		if !is_file || !p.visible {
			continue
		}

		text_waiting := e.status == .Text && !e.shown
		load_waiting := e.status == .Loading && !editor_loading_shown(e)
		if text_waiting || load_waiting {
			return false
		}
	}
	return true
}


// --- Opening and closing -----------------------------------------------------------

@(private = "file")
pane_add :: proc(content: Pane_Content) -> ^Pane {
	ps := &g.panes
	ps.next_id += 1

	p := new(Pane)
	p^ = {id = ps.next_id, content = content, fade_in = true}
	if _, ok := content.(^Terminal); ok {
		p.number = next_terminal_number()
	}

	append(&ps.open, p)
	return p
}


// The lowest number no open terminal has
@(private = "file")
next_terminal_number :: proc() -> int {
	n := 1
	outer: for {
		for p in g.panes.open {
			if is_terminal(p) && p.number == n {
				n += 1
				continue outer
			}
		}
		return n
	}
}


// Opens a file, or finds the pane it is open in, shows it and focuses it. A
// file opened in place of another takes its zoom
panes_open_file :: proc(path: string) -> ^Pane {
	opened := pane_with_file(path) == nil
	p := pane_for_file(path)

	if opened && !pane_shown(p) {
		d := place_for(p)
		if step, ok := pane_zoom(d.target); ok && d.kind == .Swap {
			pane_init_zoom(p, step)
		}
	}

	pane_show(p)
	workspace_reveal(&g.workspace, path)
	return p
}


// Opens a file in a new pane, never in place of another (e.g. a log beside the
// code), or focuses the pane it is in if shown. The new pane goes to the right
// (or `side`) of `beside`, else of the editor in use, else above the rest
panes_open_file_beside :: proc(path: string, beside: ^Pane = nil, side := Side.Right) -> ^Pane {
	p := pane_for_file(path)
	if !pane_shown(p) {
		pane_move(p, place_beside(p, beside, side))
	}

	pane_focus(p)
	workspace_reveal(&g.workspace, path)
	return p
}


// Where a file opened in a new pane goes (see panes_open_file_beside)
place_beside :: proc(p, beside: ^Pane, side := Side.Right) -> Drop {
	ps := &g.panes
	if ps.root == nil do return {kind = .Fill}

	for q in ([?]^Pane{beside, ps.last_editor}) {
		if q != nil && q != p && pane_shown(q) {
			return {kind = .Split, target = q, side = side}
		}
	}
	return {kind = .Beside_Git, side = .Top, share = 0.65}
}


// The pane a file is open in, opening it (not shown) if it isn't
pane_for_file :: proc(path: string) -> ^Pane {
	if p := pane_with_file(path); p != nil {
		return p
	}

	e := new(Editor)
	editor_open(e, path)
	return pane_add(e)
}


// The Git pane, not shown yet (taking the view)
panes_add_git :: proc(gv: ^Git_View) -> ^Pane {
	return pane_add(gv)
}


// A diff pane, not shown yet (taking the view)
panes_add_diff :: proc(dv: ^Diff_View) -> ^Pane {
	return pane_add(dv)
}


// A plugin's pane, not shown yet (taking the view)
panes_add_plugin :: proc(v: ^Plugin_View) -> ^Pane {
	return pane_add(v)
}


// Where the Git pane goes: a column as tall as the work area, on the sidebar's
// side, as its lists are long and narrow
place_for_git :: proc() -> Drop {
	if g.panes.root == nil do return {kind = .Fill}
	return {kind = .Edge, side = git_side(), share = git_share()}
}


// The side of the work area the Git pane opens at: the sidebar's
@(private = "file")
git_side :: proc() -> Side {
	return .Right if sidebar_on_right() else .Left
}


// The share of the work area the Git pane opens with
@(private = "file")
git_share :: proc() -> f32 {
	return min(GIT_WIDTH / max(work_rect().w, 1), GIT_SHARE_MAX)
}


// Where a new diff pane goes: beside the Git pane, as wide as it can be, for
// its two sides. In place of the editor in use (which closes unless it has
// unsaved changes) if that is wide enough, else over the rest; or a column next
// to the Git pane where the rest keeps as much room as the diff
place_for_diff :: proc() -> Drop {
	ps := &g.panes
	if ps.root == nil do return {kind = .Fill}

	over := Drop{kind = .Beside_Git, side = .Top, share = 0.6}
	layout_tile(ps.root, work_rect())
	area, side := beside_git(ps.root)
	if area == nil do return over

	if t := tile_find(area, ps.last_editor); t != nil {
		if t.rect.w >= min(area.rect.w, DIFF_ROOM) {
			return {kind = .Swap, target = ps.last_editor}
		}
	}
	if area.rect.w >= 2 * DIFF_ROOM + PANE_GAP {
		return {kind = .Beside_Git, side = side}
	}
	return over
}


// Whether a pane closes when it leaves the layout: the Git and diff panes,
// which have no shelf to wait on, and files without unsaved changes
@(private = "file")
closes_when_hidden :: proc(p: ^Pane) -> bool {
	switch _ in p.content {
	case ^Editor:               return !pane_loses_changes(p)
	case ^Git_View, ^Diff_View, ^Plugin_View: return true
	case ^Terminal:                           return false
	}
	return false
}


// Starts a terminal on the shelf; its shell starts once it is shown
panes_add_terminal :: proc() -> ^Pane {
	t := new(Terminal)
	terminal_init(t)
	return pane_add(t)
}


// Starts a terminal, shown beside the one in use or under the other panes
panes_new_terminal :: proc() -> ^Pane {
	p := panes_add_terminal()
	pane_show(p)
	return p
}


// Starts a terminal whose shell runs `command` and stays open, shown and
// focused; in `cwd` if given, else the project's folder
panes_run_in_terminal :: proc(command: string, cwd := "") -> ^Pane {
	p := panes_add_terminal()
	t := p.content.(^Terminal)
	t.command = strings.clone(command)
	t.cwd = strings.clone(cwd)

	pane_show(p)
	pane_focus(p)
	return p
}


// Starts a terminal running a command typo wrote, `run` (shown as `display`),
// in `cwd` as panes_run_in_terminal does. Its program goes by its full path,
// its arguments quoted for the shell, and the shell finds nothing it runs by
// name in its folder (NoDefaultCurrentDirectoryInExePath)
panes_run_program :: proc(display: string, run: term.Shell_Command, cwd: string) -> ^Pane {
	p := panes_run_in_terminal(display, cwd)
	t := p.content.(^Terminal)
	t.run = {
		program = strings.clone(run.program),
		args    = owned.clone_all(run.args),
		words   = strings.clone(run.words),
	}
	t.own_command = true
	return p
}


// Focuses the maximized pane, else the editor focused last if shown, else the
// first shown pane, or nothing
panes_focus_any :: proc() {
	ps := &g.panes
	ps.focused = nil

	if ps.maximized != nil {
		pane_focus(ps.maximized)
		return
	}

	if p := ps.last_editor; p != nil && pane_shown(p) {
		ps.focused = p
		return
	}

	for q in ps.open {
		if pane_shown(q) {
			pane_focus(q)
			return
		}
	}
}


// Shows a pane (where its kind goes, if it is only on the shelf) and focuses it
pane_show :: proc(p: ^Pane) {
	if !pane_shown(p) {
		pane_move(p, place_for(p))
	}
	pane_focus(p)
}


// Where a pane from the shelf goes: a file in place of the editor in use, else
// above the rest; a terminal beside the terminal in use, else under the rest.
// The rest is what the Git pane's column leaves, which stays as tall as it is
place_for :: proc(p: ^Pane) -> Drop {
	ps := &g.panes
	if ps.root == nil do return {kind = .Fill}

	if is_editor(p) {
		for q in ([?]^Pane{ps.focused, ps.last_editor}) {
			if q != nil && is_editor(q) && pane_shown(q) {
				return {kind = .Swap, target = q}
			}
		}
		return {kind = .Beside_Git, side = .Top, share = 0.65}
	}

	if q := ps.focused; q != nil && q != p && is_terminal(q) && pane_shown(q) {
		return {kind = .Split, target = q, side = .Right}
	}
	for q in ps.open {
		if q != p && is_terminal(q) && pane_shown(q) {
			return {kind = .Split, target = q, side = .Right}
		}
	}
	return {kind = .Beside_Git, side = .Bottom, share = 0.35}
}


// Moves a pane where `d` says, in the layout or out of it. A file that loses its
// place to it closes, unless it has unsaved changes; to a file still loading,
// once that one has loaded (so a large file the user then doesn't open can give
// the place back). A Git or diff pane that loses its place closes
pane_move :: proc(p: ^Pane, d: Drop) {
	ps := &g.panes
	if d.kind == .None do return

	if d.kind == .Shelf {
		if p.visible {
			append(&ps.leaving, Leaving{p.id, shrink(p.rect)})
		}
	} else {
		forget_leaving(p.id)
		p.fade_in = d.kind != .Swap
	}

	drop_apply(&ps.root, p, d)
	tree_changed()

	// The pane it swapped out, if that left the layout
	q := d.target
	swapped_out := d.kind == .Swap && q != p && !pane_shown(q)
	if !swapped_out do return

	// A file loading in a file's place gives it back if the user cancels
	e, is_file := p.content.(^Editor)
	if is_file && is_editor(q) && e.status == .Loading && e.load.replaced == nil {
		e.load.replaced = q
		return
	}
	if pane_loses_changes(q) do keep_edits(q)
	if closes_when_hidden(q) do pane_close(q, ask = false)
}


// A diff pane leaving the layout with the only view of unsaved edits hands
// them to an editor of its file, which waits unseen as a file with unsaved
// changes swapped out does: the tree marks it, opening the file shows it, and
// quitting asks about it
keep_edits :: proc(p: ^Pane) {
	dv, is_diff := p.content.(^Diff_View)
	if !is_diff || dv.editor == nil {
		return
	}

	q := pane_for_file(dv.editor.path)
	e, is_file := q.content.(^Editor)
	if !is_file || e.status != .Text {
		return
	}

	// Where the diff's caret was
	clear(&e.sels)
	append(&e.sels, ..dv.editor.sels[:])
	e.primary = dv.editor.primary
}


pane_hide :: proc(p: ^Pane) {
	pane_move(p, {kind = .Shelf})
}


// Focuses a pane; a maximized pane that would cover it is restored
pane_focus :: proc(p: ^Pane) {
	ps := &g.panes
	if p != nil && ps.maximized != nil && ps.maximized != p {
		ps.maximized = nil
	}

	ps.focused = p
	if p == nil do return

	if e, ok := p.content.(^Editor); ok {
		ps.last_editor = p
		recent_touch(e.path)
	}
}


// Closes a pane: a file or a terminal and its shell. Unless `ask` is false, a
// file with unsaved changes is asked about first, and a terminal whose shell
// is alive is closed once the programs running in it were looked for (and
// asked about, if any); returns false then
pane_close :: proc(p: ^Pane, ask := true) -> bool {
	ps := &g.panes
	if ask && (pane_loses_changes(p) || terminal_alive(p)) {
		resolve_unsaved({p}, Closing_Pane(p))
		return false
	}

	if pane_shown(p) do pane_hide(p)
	for q, i in ps.open {
		if q == p {
			ordered_remove(&ps.open, i)
			break
		}
	}

	// Nothing may point at it once it is freed
	if ps.last_editor == p do ps.last_editor = nil
	if ps.maximized == p do ps.maximized = nil
	if ps.focused == p do panes_focus_any()
	if ps.drag.pane == p do drag_clear()
	if ps.drag.drop.target == p do ps.drag.drop = {}
	if g.rename.pane == p do rename_end()
	if g.menu.pane == p do menu_close()
	if g.find.pane == p do find_close()
	if g.goto_line.pane == p do goto_line_close(restore = false)
	finder_pane_closed(p)
	if op, ok := g.pending.(Pane_Op); ok && op.pane == p {
		g.pending = nil
	}
	loads_forget_pane(p)
	unsaved_forget(p)

	switch c in p.content {
	case ^Editor:
		// The file it was loading in place of goes with it
		q := c.load.replaced
		c.load.replaced = nil
		if q != nil && !pane_shown(q) && !pane_modified(q) {
			pane_close(q, ask = false)
		}

		editor_destroy(c)
		free(c)
	case ^Terminal:
		terminal_destroy(c)
		free(c)
	case ^Git_View:
		git_draft_keep(c)
		git_view_destroy(c)
		free(c)
	case ^Diff_View:
		diff_view_close(c)
		free(c)
	case ^Plugin_View:
		plugin_view_destroy(c)
		free(c)
	}
	delete(p.name)
	free(p)
	return true
}


// Closes every pane without asking (quitting, or leaving the project).
// Persistent terminals are let go of first, so their shells keep running
panes_close_all :: proc() {
	ps := &g.panes
	for p in ps.open {
		t, is_terminal := p.content.(^Terminal)
		if is_terminal do terminal_detach(t)
	}
	for len(ps.open) > 0 {
		pane_close(ps.open[len(ps.open) - 1], ask = false)
	}

	// A commit message is its project's, whose state has it by now
	git_draft_clear()
}


// Closes every pane as typo quits
panes_destroy :: proc() {
	ps := &g.panes
	panes_close_all()

	drag_clear()
	delete(ps.open)
	delete(ps.leaving)
	ps^ = {}
}


// After any change to the tree: what pointed into it, or relied on a pane being
// shown, is updated
@(private = "file")
tree_changed :: proc() {
	ps := &g.panes
	ps.divider.tile = nil

	// Only a shown pane with others behind it stays maximized
	m := ps.maximized
	if m != nil && (!pane_shown(m) || pane_fill(m) == .Alone) {
		ps.maximized = nil
	}
	if ps.focused != nil && !pane_shown(ps.focused) {
		panes_focus_any()
	}
}


@(private = "file")
forget_leaving :: proc(id: u32) {
	ps := &g.panes
	for i := len(ps.leaving) - 1; i >= 0; i -= 1 {
		if ps.leaving[i].id == id do unordered_remove(&ps.leaving, i)
	}
}


@(private = "file")
shrink :: proc(r: gfx.Rect) -> gfx.Rect {
	dx := math.round(r.w * 0.04)
	dy := math.round(r.h * 0.04)
	return {r.x + dx, r.y + dy, r.w - 2 * dx, r.h - 2 * dy}
}


// --- Commands ----------------------------------------------------------------------

// Focuses a shown terminal; hides the focused one; or shows the newest terminal
// on the shelf, starting one if there is none
terminal_toggle :: proc() {
	ps := &g.panes

	if p := ps.focused; p != nil && is_terminal(p) {
		pane_hide(p)
		return
	}

	for p in ps.open {
		if is_terminal(p) && pane_shown(p) {
			pane_focus(p)
			return
		}
	}

	for i := len(ps.open) - 1; i >= 0; i -= 1 {
		if is_terminal(ps.open[i]) {
			pane_show(ps.open[i])
			return
		}
	}

	panes_new_terminal()
}


// Maximizes the focused pane over the others, or restores it. The only pane
// shown already fills the work area
pane_toggle_maximized :: proc() {
	ps := &g.panes
	p := ps.focused
	if p == nil || !pane_shown(p) {
		return
	}

	switch pane_fill(p) {
	case .Shared:    ps.maximized = p
	case .Maximized: ps.maximized = nil
	case .Alone:
	}
}


// Focuses the next shown pane in layout order (and maximizes it in place of a
// maximized one)
pane_focus_next :: proc() {
	ps := &g.panes
	shown := make([dynamic]^Pane, context.temp_allocator)
	collect_shown(ps.root, &shown)
	if len(shown) == 0 do return

	next := shown[0]
	for p, i in shown {
		if p == ps.focused {
			next = shown[(i + 1) % len(shown)]
		}
	}

	if ps.maximized != nil do ps.maximized = next
	pane_focus(next)
}


// Split right or Split down on the focused pane. A terminal gets a new terminal
// at that side; another pane opens the finder, and the file chosen opens there
// (a file shows in one pane at a time, so the new pane can't repeat it). Esc
// leaves the panes as they were
pane_split :: proc(side: Side) -> bool {
	p := g.panes.focused
	if p == nil || !pane_shown(p) {
		return false
	}

	if is_terminal(p) {
		q := panes_add_terminal()
		pane_move(q, {kind = .Split, target = p, side = side})
		pane_focus(q)
		return true
	}

	finder_open(.Files)
	g.finder.split = Finder_Split{target = p, side = side}
	return true
}


// The panes of a tree, in layout order
@(private = "file")
collect_shown :: proc(t: ^Tile, out: ^[dynamic]^Pane) {
	if t == nil do return

	if t.pane != nil {
		append(out, t.pane)
		return
	}
	collect_shown(t.children[0], out)
	collect_shown(t.children[1], out)
}


// --- The split tree ----------------------------------------------------------------

// The leaf showing p
tile_find :: proc(t: ^Tile, p: ^Pane) -> ^Tile {
	if t == nil do return nil

	if t.pane != nil {
		return t.pane == p ? t : nil
	}
	if found := tile_find(t.children[0], p); found != nil {
		return found
	}
	return tile_find(t.children[1], p)
}


// The leaf whose last rect holds `pos`
@(private = "file")
tile_at :: proc(t: ^Tile, pos: [2]f32) -> ^Tile {
	if t == nil || !gfx.rect_contains(t.rect, pos) {
		return nil
	}

	if t.pane != nil do return t
	if found := tile_at(t.children[0], pos); found != nil {
		return found
	}
	return tile_at(t.children[1], pos)
}


// Sets each tile's rect, splitting `r` down the tree
@(private)
layout_tile :: proc(t: ^Tile, r: gfx.Rect) {
	if t == nil do return

	t.rect = r
	if t.pane != nil do return

	a, b := split_rects(t, r)
	layout_tile(t.children[0], a)
	layout_tile(t.children[1], b)
}


@(private = "file")
split_rects :: proc(t: ^Tile, r: gfx.Rect) -> (a, b: gfx.Rect) {
	horizontal := t.axis == .Row
	span := max((horizontal ? r.w : r.h) - PANE_GAP, 0)
	first := split_first(t, span)

	if horizontal {
		a = {r.x, r.y, first, r.h}
		b = {r.x + first + PANE_GAP, r.y, span - first, r.h}
		return
	}
	a = {r.x, r.y, r.w, first}
	b = {r.x, r.y + first + PANE_GAP, r.w, span - first}
	return
}


// How much of `span` a split's first child gets: its share, each side keeping
// its least size where both fit, else shared in proportion to them
@(private = "file")
split_first :: proc(t: ^Tile, span: f32) -> f32 {
	least_a := tile_min(t.children[0], t.axis)
	least_b := tile_min(t.children[1], t.axis)
	if least_a + least_b > span {
		return math.round(span * least_a / (least_a + least_b))
	}
	return clamp(math.round(span * t.ratio), least_a, span - least_b)
}


// The least a tile takes along `axis`: its panes' least sizes, with the gaps
// between those side by side
@(private)
tile_min :: proc(t: ^Tile, axis: Axis) -> f32 {
	if t == nil do return 0

	if t.pane != nil {
		return axis == .Row ? pane_min_width(t.pane) : PANE_MIN_SIZE
	}
	a := tile_min(t.children[0], axis)
	b := tile_min(t.children[1], axis)
	if t.axis == axis do return a + PANE_GAP + b
	return max(a, b)
}


// The least width the panes in view take, side by side as they are
panes_min_width :: proc() -> f32 {
	return tile_min(g.panes.root, .Row)
}


// The narrowest a pane is laid out beside others: the Git and diff panes'
// controls need room. Only a window too narrow for them all goes below it
@(private = "file")
pane_min_width :: proc(p: ^Pane) -> f32 {
	return max(PANE_MIN_SIZE, pane_body_min(p))
}


// What is beside the Git pane in the tree at `root`, past any panes stacked with
// it, and the side of that the Git pane is on. Everything when it isn't there
// or has nothing beside it; nil when it is the only pane
@(private = "file")
beside_git :: proc(root: ^Tile) -> (area: ^Tile, side: Side) {
	side = git_side()
	leaf := tile_find(root, git_pane())
	if leaf == nil do return root, side
	if leaf == root do return nil, side

	for t := leaf; t.parent != nil; t = t.parent {
		split := t.parent
		if split.axis != .Row do continue

		if split.children[0] == t do return split.children[1], .Left
		return split.children[0], .Right
	}
	return root, side
}


// Puts `with` where `t` is in its parent (or at the root)
@(private = "file")
tile_replace :: proc(root: ^^Tile, t, with: ^Tile) {
	parent := t.parent
	with.parent = parent

	if parent == nil {
		root^ = with
		return
	}
	side := parent.children[0] == t ? 0 : 1
	parent.children[side] = with
}


// Takes p's leaf out; its sibling takes the place of their split
@(private = "file")
tree_remove :: proc(root: ^^Tile, p: ^Pane) {
	leaf := tile_find(root^, p)
	if leaf == nil do return

	split := leaf.parent
	if split == nil {
		root^ = nil
	} else {
		sibling := split.children[0] == leaf ? split.children[1] : split.children[0]
		tile_replace(root, split, sibling)
		free(split)
	}
	free(leaf)
}


// Splits `t` (a leaf, or any subtree), putting a new leaf for p at `side` with
// `share` of the space
@(private = "file")
tree_split :: proc(root: ^^Tile, t: ^Tile, p: ^Pane, side: Side, share: f32) {
	leaf := new(Tile)
	leaf.pane = p

	split := new(Tile)
	tile_replace(root, t, split)

	first := side == .Left || side == .Top
	split.axis = side == .Left || side == .Right ? .Row : .Column
	split.ratio = first ? share : 1 - share
	split.children = first ? {leaf, t} : {t, leaf}
	leaf.parent, t.parent = split, split
}


// Applies a drop to the tree at `root`. Allocates and frees tiles with
// context.allocator; a preview runs it on a copy in the temp allocator
@(private)
drop_apply :: proc(root: ^^Tile, p: ^Pane, d: Drop) {
	share := d.share > 0 ? d.share : 0.5

	switch d.kind {
	case .None:

	case .Shelf:
		tree_remove(root, p)

	case .Fill:
		tree_remove(root, p)
		if root^ == nil {
			root^ = new(Tile)
			root^.pane = p
		}

	case .Swap:
		target := tile_find(root^, d.target)
		if target == nil || d.target == p {
			return
		}

		if own := tile_find(root^, p); own != nil {
			own.pane = d.target
		}
		target.pane = p

	case .Edge, .Split:
		target_gone := d.target == p || tile_find(root^, d.target) == nil
		if d.kind == .Split && target_gone {
			return
		}

		tree_remove(root, p)
		t := d.kind == .Split ? tile_find(root^, d.target) : root^
		if t == nil {
			root^ = new(Tile)
			root^.pane = p
			return
		}
		tree_split(root, t, p, d.side, share)

	case .Beside_Git:
		tree_remove(root, p)
		if root^ == nil {
			root^ = new(Tile)
			root^.pane = p
			return
		}

		// Alone, the Git pane becomes the column it is beside others
		area, git_at := beside_git(root^)
		if area == nil {
			side: Side = .Right if git_at == .Left else .Left
			tree_split(root, root^, p, side, 1 - git_share())
			return
		}
		tree_split(root, area, p, d.side, share)
	}
}


@(private = "file")
tree_clone :: proc(t: ^Tile, parent: ^Tile) -> ^Tile {
	if t == nil do return nil

	c := new_clone(t^)
	c.parent = parent
	if t.pane == nil {
		c.children[0] = tree_clone(t.children[0], c)
		c.children[1] = tree_clone(t.children[1], c)
	}
	return c
}


// Where p would be after drop `d`
@(private = "file")
drop_rect :: proc(p: ^Pane, d: Drop) -> gfx.Rect {
	context.allocator = context.temp_allocator

	root := tree_clone(g.panes.root, nil)
	drop_apply(&root, p, d)
	layout_tile(root, work_rect())

	leaf := tile_find(root, p)
	if leaf == nil do return {}
	return leaf.rect
}


// The area panes fill: the window above the status bar, beside the sidebar
// when it shows (the panes cover it otherwise)
work_rect :: proc() -> gfx.Rect {
	left: f32 = PANE_GAP
	right: f32 = PANE_GAP
	if g.sidebar_visible {
		beside := sidebar_width() + PANE_GAP
		if sidebar_on_right() {
			right += beside
		} else {
			left += beside
		}
	}

	top := frame_top()
	w := f32(g.window_w) - left - right
	h := f32(g.window_h) - top - STATUSBAR_HEIGHT - 2 * PANE_GAP
	return {left, top + PANE_GAP, max(w, 0), max(h, 0)}
}


// --- Per frame ---------------------------------------------------------------------

// Before layout: the sidebar's edge, divider and pane drags, then each pane's
// own frame. Terminals on the shelf keep reading their shell's output
panes_frame :: proc() {
	ps := &g.panes
	interactive := ui_interactive()
	wheel_through := ui_interactive(through_cards = true)

	sidebar_edge_frame(interactive)
	resizing := g.sidebar_size.dragging
	divider_mouse(interactive && !resizing)
	drag_mouse(interactive && !resizing)

	busy := ps.divider.tile != nil || ps.drag.active || resizing
	terminals_frame_begin()
	for p in ps.open {
		live := interactive && pane_live(p) && !busy
		wheel := wheel_through && pane_live(p) && !busy
		switch c in p.content {
		case ^Editor:
			if p.visible do editor_frame(c, body_id(p), live, wheel)
		case ^Terminal:
			terminal_frame(c, body_id(p), p.visible, live, wheel)
		case ^Git_View:
			if p.visible do git_view_frame(p, c)
		case ^Diff_View:
			if p.visible {
				left, right := diff_side_id(p, .Left), diff_side_id(p, .Right)
				diff_view_frame(c, left, right, live, wheel)
			}
		case ^Plugin_View:
			if p.visible do plugin_view_frame(p, c)
		}
	}
}


// The element of a diff pane's side
@(private = "file")
diff_side_id :: proc(p: ^Pane, side: Diff_Pane_Side) -> clay.ElementId {
	return clay.ID(side == .Left ? "DiffLeft" : "DiffRight", p.id)
}


panes_busy :: proc() -> bool {
	ps := &g.panes
	if ps.divider.tile != nil || ps.drag.pane != nil {
		return true
	}

	for p in ps.open {
		switch c in p.content {
		case ^Editor:
			if p.visible && editor_busy(c) {
				return true
			}
		case ^Terminal:
			if c.busy do return true

			scrolling := p.visible && c.scroll_to != 0
			if scrolling do return true
		case ^Plugin_View:
			if plugin_selecting(c) do return true
		case ^Git_View, ^Diff_View:
		}
	}
	return false
}


// A press in a pane focuses it, but not one on the sidebar's edge reaching into it
update_focus :: proc() {
	if !g.mouse_pressed || !ui_interactive() {
		return
	}
	if sidebar_edge_at(g.mouse_pos) do return

	p := pane_under_pointer()
	if p != nil do pane_focus(p)
}


// The pane in view under the pointer, if any: the one drawn on top, as panes
// easing to their places may overlap for a moment (later panes are drawn over
// earlier ones on their layer)
pane_under_pointer :: proc() -> ^Pane {
	#reverse for p in g.panes.open {
		if pane_live(p) && pointer_in(pane_id(p)) {
			return p
		}
	}
	return nil
}


// The split whose divider (the gap between its children) is at `pos`
divider_at :: proc(t: ^Tile, pos: [2]f32) -> ^Tile {
	if t == nil || t.pane != nil || g.panes.maximized != nil {
		return nil
	}

	GRAB :: 2 // beyond the gap on each side

	a := t.children[0].rect
	r: gfx.Rect
	if t.axis == .Row {
		r = {a.x + a.w - GRAB, t.rect.y, PANE_GAP + 2 * GRAB, t.rect.h}
	} else {
		r = {t.rect.x, a.y + a.h - GRAB, t.rect.w, PANE_GAP + 2 * GRAB}
	}
	if gfx.rect_contains(r, pos) do return t

	if found := divider_at(t.children[0], pos); found != nil {
		return found
	}
	return divider_at(t.children[1], pos)
}


@(private = "file")
divider_mouse :: proc(interactive: bool) {
	ps := &g.panes
	dv := &ps.divider

	// A press on a divider grabs it
	if g.mouse_pressed && interactive && ps.drag.pane == nil {
		if t := divider_at(ps.root, g.mouse_pos); t != nil {
			a := t.children[0].rect
			dv.tile = t
			if t.axis == .Row {
				dv.grab = g.mouse_pos.x - (a.x + a.w)
			} else {
				dv.grab = g.mouse_pos.y - (a.y + a.h)
			}
		}
	}
	if !g.mouse_down do dv.tile = nil

	t := dv.tile
	if t == nil do return

	// The split's ratio follows the pointer
	r := t.rect
	horizontal := t.axis == .Row
	span := (horizontal ? r.w : r.h) - PANE_GAP
	if span <= 0 do return

	// Each side keeps its least size (split_first)
	least_a := tile_min(t.children[0], t.axis)
	least_b := tile_min(t.children[1], t.axis)
	if least_a + least_b > span do return

	at := (horizontal ? g.mouse_pos.x - r.x : g.mouse_pos.y - r.y) - dv.grab
	t.ratio = clamp(at, least_a, span - least_b) / span
}


// Pressing a pane's title, a shelf row or a file in the tree, and dragging it
// to a drop. A press that doesn't move is a click
@(private)
drag_mouse :: proc(interactive: bool) {
	ps := &g.panes
	d := &ps.drag

	if d.pane == nil && g.mouse_pressed && interactive && ps.divider.tile == nil {
		drag_press()
	}
	if d.pane == nil do return

	// Letting go drops it, or clicks. The drop is last frame's, as it was shown:
	// nothing happens if the pane it was on left the layout since
	if !g.mouse_down {
		target := d.drop.target
		drops := d.drop.kind != .None && (target == nil || pane_shown(target))
		switch {
		case d.active && drops:
			p := d.pane == &incoming ? pane_for_file(d.file) : d.pane
			pane_move(p, d.drop)
			if d.drop.kind != .Shelf do pane_focus(p)

		case d.active:

		case d.source == .Shelf:
			pane_show(d.pane)

		case d.source == .Tree || d.source == .Recent:
			if d.pane == &incoming {
				panes_open_file(d.file)
			} else {
				pane_show(d.pane)
			}
		}
		drag_clear()
		return
	}

	// A drag starts once the press has moved far enough
	if !d.active {
		m := g.mouse_pos - d.from
		if abs(m.x) + abs(m.y) < DRAG_THRESHOLD do return

		d.active = true
		ps.maximized = nil
	}

	d.drop = drop_at(d.pane, g.mouse_pos)
	#partial switch d.drop.kind {
	case .None:
	case .Shelf:
		d.preview, _ = element_rect(clay.ID("Shelf"))
	case:
		d.preview = drop_rect(d.pane, d.drop)
	}
}


@(private = "file")
drag_press :: proc() {
	ps := &g.panes
	d := &ps.drag
	if g.rename.active && pointer_in(clay.ID("RenameField")) {
		return
	}

	// A pane's title, or a terminal on the shelf
	for p in ps.open {
		if pane_live(p) && pointer_in(clay.ID("PaneTitle", p.id)) {
			if g.mouse_clicks == 2 {
				pane_focus(p)
				pane_toggle_maximized()
				return
			}
			d^ = {pane = p, from = g.mouse_pos}
			return
		}

		on_shelf := pointer_on_sidebar() &&
		            pointer_in(clay.ID("ShelfRow", p.id)) &&
		            pointer_in(clay.ID("ShelfList")) &&
		            !pointer_in(clay.ID("ShelfClose", p.id))
		if on_shelf {
			d^ = {pane = p, from = g.mouse_pos, source = .Shelf}
			return
		}
	}

	// A file in the tree or under RECENT
	path, source, on_file := sidebar_file_under_pointer()
	if !on_file do return

	if p := pane_with_file(path); p != nil {
		d^ = {pane = p, from = g.mouse_pos, source = source}
	} else {
		incoming = {}
		d^ = {
			pane   = &incoming,
			file   = strings.clone(path),
			from   = g.mouse_pos,
			source = source,
		}
	}
}


// Ends a drag, or the press that might have started one
drag_clear :: proc() {
	d := &g.panes.drag
	delete(d.file)
	d^ = {}
}


// What dropping p at `pos` does
@(private = "file")
drop_at :: proc(p: ^Pane, pos: [2]f32) -> Drop {
	ps := &g.panes

	// On the sidebar: back to the shelf, for a shown terminal
	if pointer_on_sidebar() {
		if is_terminal(p) && pane_shown(p) {
			return {kind = .Shelf}
		}
		return {}
	}

	work := work_rect()
	if !gfx.rect_contains(work, pos) do return {}
	if ps.root == nil do return {kind = .Fill}
	if ps.root.pane == p do return {} // the only pane

	// Near the work area's edge: half of the whole area
	if edge_distance(work, pos) < EDGE_ZONE {
		return {kind = .Edge, side = nearest_side(work, pos)}
	}

	// On a pane: its place in the middle, a side of it near its edges
	leaf := tile_at(ps.root, pos)
	if leaf == nil || leaf.pane == p {
		return {}
	}

	r := leaf.rect
	inside := min(
		(pos.x - r.x) / r.w,
		(r.x + r.w - pos.x) / r.w,
		(pos.y - r.y) / r.h,
		(r.y + r.h - pos.y) / r.h,
	)
	if inside > CENTER_ZONE {
		return {kind = .Swap, target = leaf.pane}
	}
	return {kind = .Split, target = leaf.pane, side = nearest_side(r, pos)}
}


// How far `pos` is from the nearest edge of `r`
@(private = "file")
edge_distance :: proc(r: gfx.Rect, pos: [2]f32) -> f32 {
	return min(pos.x - r.x, r.x + r.w - pos.x, pos.y - r.y, r.y + r.h - pos.y)
}


// The side of `r` nearest `pos`, relative to r's size
@(private = "file")
nearest_side :: proc(r: gfx.Rect, pos: [2]f32) -> Side {
	d := [Side]f32 {
		.Left   = (pos.x - r.x) / r.w,
		.Right  = (r.x + r.w - pos.x) / r.w,
		.Top    = (pos.y - r.y) / r.h,
		.Bottom = (r.y + r.h - pos.y) / r.h,
	}

	best := Side.Left
	for s in Side {
		if d[s] < d[best] do best = s
	}
	return best
}


// --- UI ----------------------------------------------------------------------------

// The panes, as floating children of the element being declared ("Main")
panes_ui :: proc() {
	ps := &g.panes
	work := work_rect()
	layout_tile(ps.root, work)

	// The maximized pane grows over the others, which go once it covers them
	covered := ps.maximized != nil && element_at(pane_id(ps.maximized), work)

	// Panes that left, until they have shrunk away
	for i := len(ps.leaving) - 1; i >= 0; i -= 1 {
		l := ps.leaving[i]
		if element_at(clay.ID("Pane", l.id), l.rect) {
			unordered_remove(&ps.leaving, i)
		}
	}
	for l in ps.leaving do leaving_pane(l)

	work_area(work)

	for p in ps.open {
		p.visible = false

		leaf := tile_find(ps.root, p)
		if leaf == nil || (covered && p != ps.maximized) {
			continue
		}

		p.rect = p == ps.maximized ? work : leaf.rect
		p.visible = true
		pane_element(p)
	}

	drag_ui()
}


// Panes ease to their places, except while a divider or the sidebar's edge is
// dragged
@(private = "file")
pane_transition :: proc(p: ^Pane) -> clay.TransitionElementConfig {
	props := clay.TransitionPropertyBoundingBox + {.OverlayColor, .BorderColor}
	enter: Enter = p != nil && p.fade_in ? .Fade : .None

	config := transition(props, enter)
	config.handler = pane_ease
	return config
}


@(private = "file")
pane_ease :: proc "c" (args: clay.TransitionCallbackArguments) -> bool {
	if g.panes.divider.tile != nil || g.sidebar_size.dragging {
		args.current^ = args.target
		return true
	}

	return ease_out(args)
}


// A focused pane's outline (beside others): a lighter grey
pane_focused_border :: proc() -> clay.Color {
	return gfx.mix(gfx.theme.border, gfx.theme.text, 0.22)
}


// A pane's floating layer: a maximized pane over the others, with a layer
// between for what floats on a pane's content (a list's scroll bar thumb)
pane_layer :: proc(p: ^Pane) -> i16 {
	return p == g.panes.maximized ? 4 : 2
}


@(private = "file")
pane_element :: proc(p: ^Pane) {
	ps := &g.panes
	r := p.rect
	dragged := ps.drag.active && ps.drag.pane == p

	focused := p == ps.focused

	// The focused pane's outline is a lighter grey, unless it is the only one in view
	border := gfx.theme.border
	if focused && pane_fill(p) == .Shared {
		border = pane_focused_border()
	}

	// The pane clips what it holds: header and body are laid out at least their
	// minimum width, at most the pane's (a clipping element's children grow to
	// their content), and a narrower pane cuts them off at its edge
	inside_w := r.w - 2
	body_h := max(r.h - 1 - PANE_RADIUS / 2 - PANE_HEADER_HEIGHT, 0)
	body_min := pane_body_min(p)

	if clay.UI(pane_id(p))({
		layout = {
			sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)},
			layoutDirection = .TopToBottom,
			padding = {left = 1, right = 1, top = 1, bottom = PANE_RADIUS / 2},
		},
		backgroundColor = gfx.theme.bg,
		overlayColor = window_overlay(dragged ? 150 : 0),
		cornerRadius = clay.CornerRadiusAll(PANE_RADIUS),
		border = {color = border, width = clay.BorderOutside(1)},
		clip = {horizontal = true, vertical = true},
		floating = {
			attachTo = .Root, // work_rect is in the window's coordinates
			offset = {r.x, r.y},
			zIndex = pane_layer(p),
			pointerCaptureMode = pane_captures(p),
		},
		transition = pane_transition(p),
	}) {
		g.in_pane = p
		pane_header(p, focused, pane_part_width(PANE_HEADER_MIN, inside_w))

		if clay.UI()({
			layout = {
				sizing = {pane_part_width(body_min, inside_w), clay.SizingGrow({max = body_h})},
				layoutDirection = .TopToBottom,
			},
		}) {
			pane_body(p)
		}
		g.in_pane = nil

		find_bar_ui(p)
		goto_line_ui(p)
	}
}


// How far below a pane's top the bars over its text go (find, go to line):
// below its header, and a diff's toolbar
@(private)
pane_bar_top :: proc(p: ^Pane) -> f32 {
	BAR_GAP :: 6
	_, is_diff := p.content.(^Diff_View)
	toolbar: f32 = is_diff ? DIFF_TOOLBAR : 0
	return PANE_HEADER_HEIGHT + toolbar + BAR_GAP
}


// Whether a pane keeps the pointer from what is under it. Clay's hit test looks
// at an element's nearest clip only, so the text of a row that clips itself is
// found where the pane cut the row off too: there the pointer goes on to what
// shows, such as the status bar
@(private = "file")
pane_captures :: proc(p: ^Pane) -> clay.PointerCaptureMode {
	return pointer_in(pane_id(p)) ? .Capture : .Passthrough
}


// A pane's header or body: at least `least` wide, else as wide as the pane
@(private = "file")
pane_part_width :: proc(least, inside_w: f32) -> clay.SizingAxis {
	return clay.SizingGrow({min = least, max = max(inside_w, least)})
}


// The narrowest a pane's body is laid out: editors and terminals follow the
// pane, the Git and diff panes' controls need room
@(private = "file")
pane_body_min :: proc(p: ^Pane) -> f32 {
	switch _ in p.content {
	case ^Editor, ^Terminal: return 0
	case ^Git_View:          return GIT_MIN_WIDTH
	case ^Diff_View:         return DIFF_MIN_WIDTH
	case ^Plugin_View:       return PLUGIN_MIN_WIDTH
	}
	return 0
}


@(private = "file")
pane_body :: proc(p: ^Pane) {
	switch c in p.content {
	case ^Editor:
		switch c.status {
		case .Text:
			custom_element(body_id(p), c)
			inline_buttons(p, c)
		case .Error:  centered_message("Could not read file")
		case .Binary: centered_message("Binary file not shown")
		case .Loading:
			if editor_loading_shown(c) do centered_message(loading_message(c))
		case .None:
		}
	case ^Terminal:
		custom_element(body_id(p), c)
	case ^Git_View:
		git_view_ui(p, c)
	case ^Diff_View:
		diff_view_ui(p, c, diff_side_id(p, .Left), diff_side_id(p, .Right))
	case ^Plugin_View:
		plugin_view_ui(p, c)
	}
}


// Whether the pointer is over the pane where it shows: in its rect, not under
// the maximized pane, nor under a pane drawn over it (panes easing to their
// places may overlap for a moment; later panes are drawn over earlier ones)
pointer_over_pane :: proc(p: ^Pane) -> bool {
	if !pointer_in(pane_id(p)) do return false

	top := g.panes.maximized
	if top == p do return true
	if top != nil && pointer_in(pane_id(top)) {
		return false
	}

	// Panes drawn after it, on its layer
	#reverse for q in g.panes.open {
		if q == p do return true

		over := q.visible && q != top && pointer_in(pane_id(q))
		if over do return false
	}
	return true
}


// Icon and title (the handle to drag the pane by), then the pane's buttons
@(private = "file")
pane_header :: proc(p: ^Pane, focused: bool, width: clay.SizingAxis) {
	if clay.UI()({
		layout = {
			sizing = {width, clay.SizingFixed(PANE_HEADER_HEIGHT)},
			padding = {left = 10, right = 4},
			childGap = 2,
			childAlignment = {y = .Center},
		},
	}) {
		// Icon and title
		title := clay.ID("PaneTitle", p.id)
		if clay.UI(title)({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingGrow()},
				childGap = PANE_TITLE_GAP,
				childAlignment = {y = .Center},
			},
			clip = row_clip(),
		}) {
			pane_icon_ui(p, focused ? gfx.theme.accent : gfx.theme.text_dim, .Title)

			if renaming(.Title, pane = p) {
				rename_field(FONT_SIZE_SMALL)
			} else {
				room := pane_title_room(p, title)
				if pane_modified(p) {
					room -= clay_text_width("•", .Body, FONT_SIZE_SMALL) + PANE_TITLE_GAP
				}
				color := focused ? gfx.theme.text : gfx.theme.text_dim
				title_label(pane_title(p), color, &room)
				if pane_modified(p) do label("•", gfx.theme.text_dim, FONT_SIZE_SMALL)

				_, is_git := p.content.(^Git_View)
				if is_git do git_title_note(&room)
				persist_title_note(p, &room)
			}
		}
		switch c in p.content {
		case ^Editor:    tooltip(title, relative_to_root(c.path))
		case ^Diff_View: tooltip(title, c.rel)
		case ^Terminal, ^Git_View, ^Plugin_View:
		}

		// Buttons
		if v, ok := p.content.(^Plugin_View); ok {
			plugin_actions_ui(v)
		}
		if t, ok := p.content.(^Terminal); ok {
			if icon_button(clay.ID("PaneRestart", p.id), .Restart, 22, 14, "Restart shell") {
				terminal_restart(t)
				pane_focus(p)
			}
		}

		split_buttons(p, focused)
		maximize_button(p)

		if is_terminal(p) {
			if icon_button(clay.ID("PaneHide", p.id), .Minus, 22, 14, "Put on the shelf") {
				defer_action(Pane_Op{p, .Hide})
			}
		}

		close_id := clay.ID("PaneClose", p.id)
		if icon_button(close_id, .Close, 22, 14, "Close", first_chord_label(.Close_Pane)) {
			defer_action(Pane_Op{p, .Close})
		}
	}
}


// The room a pane's title has beside its icon, as last laid out (its whole
// width before that)
@(private = "file")
pane_title_room :: proc(p: ^Pane, title: clay.ElementId) -> f32 {
	r, laid_out := element_rect(title)
	if !laid_out do return max(f32)
	return r.w - PANE_ICON_SIZE - PANE_TITLE_GAP
}


// A part of a pane's title, cut ("…") to the room left, which it takes its own
// from
@(private)
title_label :: proc(s: string, color: clay.Color, room: ^f32, font := gfx.Font_Id.Body) {
	text := fit_label(s, max(room^, 0), FONT_SIZE_SMALL, font)
	if text == "" do return

	label(text, color, FONT_SIZE_SMALL, font)
	room^ -= clay_text_width(text, font, FONT_SIZE_SMALL) + PANE_TITLE_GAP
}


// Split right and Split down, on the focused pane while its header has room
// (VS Code and Zed show a pane's actions on the active one). Their slot eases
// open and shut, so the buttons beside it slide
@(private = "file")
split_buttons :: proc(p: ^Pane, focused: bool) {
	shown := focused && p.rect.w >= PANE_SPLIT_MIN

	if clay.UI(clay.ID("PaneSplitSlot", p.id))({
		layout = {sizing = {height = clay.SizingFixed(22)}, childGap = 2},
		clip = {horizontal = true},
		transition = transition({.Width}),
	}) {
		if shown {
			right := clay.ID("PaneSplitRight", p.id)
			right_key := first_chord_label(.Split_Right)
			if icon_button(right, .Columns, 22, 14, "Split right", right_key) {
				defer_action(Pane_Op{p, .Split_Right})
			}

			down := clay.ID("PaneSplitDown", p.id)
			down_key := first_chord_label(.Split_Down)
			if icon_button(down, .Rows, 22, 14, "Split down", down_key) {
				defer_action(Pane_Op{p, .Split_Down})
			}
		}
	}
}


// Maximize beside other panes, Restore over them, nothing for the only pane
// shown. Its slot eases open and shut, so the buttons beside it slide
@(private = "file")
maximize_button :: proc(p: ^Pane) {
	fill := pane_fill(p)

	// The slot fits the button, or nothing
	if clay.UI(clay.ID("PaneMaximizeSlot", p.id))({
		layout = {sizing = {height = clay.SizingFixed(22)}},
		clip = {horizontal = true},
		transition = transition({.Width}),
	}) {
		if fill != .Alone {
			maximized := fill == .Maximized
			pressed := icon_button(
				clay.ID("PaneMaximize", p.id),
				maximized ? .Restore : .Maximize,
				22,
				14,
				maximized ? "Restore" : "Maximize",
				first_chord_label(.Maximize_Pane),
			)
			if pressed do defer_action(Pane_Op{p, .Maximize})
		}
	}
}


// A line of text in the middle of a pane's body
centered_message :: proc(s: string) {
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			childAlignment = {x = .Center, y = .Center},
		},
	}) {
		label(s, gfx.theme.text_dim)
	}
}


// The work area under the panes, easing with them: where it is, the sidebar is
// covered (pointer_on_sidebar)
@(private = "file")
work_area :: proc(r: gfx.Rect) {
	if clay.UI(clay.ID("WorkArea"))({
		layout = {sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)}},
		floating = {
			attachTo = .Root,
			offset = {r.x, r.y},
			zIndex = 1,
			pointerCaptureMode = .Passthrough,
		},
		transition = pane_transition(nil),
	}) {}
}


// A pane that left: its frame, empty, shrinking and fading into the window
@(private = "file")
leaving_pane :: proc(l: Leaving) {
	r := l.rect
	if clay.UI(clay.ID("Pane", l.id))({
		layout = {sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)}},
		backgroundColor = gfx.theme.bg,
		overlayColor = window_overlay(255),
		cornerRadius = clay.CornerRadiusAll(PANE_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		floating = {
			attachTo = .Root,
			offset = {r.x, r.y},
			zIndex = 1,
			pointerCaptureMode = .Passthrough,
		},
		transition = pane_transition(nil),
	}) {}
}


// While dragging: where the pane would go, easing between places, and its title
// under the pointer
@(private = "file")
drag_ui :: proc() {
	d := &g.panes.drag
	if !d.active do return

	// Where it would go
	if d.drop.kind != .None {
		r := d.preview
		fill, edge := gfx.theme.accent, gfx.theme.accent
		fill.a, edge.a = 40, 200

		if clay.UI(clay.ID("DropPreview"))({
			layout = {sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)}},
			backgroundColor = fill,
			cornerRadius = clay.CornerRadiusAll(PANE_RADIUS),
			border = {color = edge, width = clay.BorderOutside(2)},
			floating = {
				attachTo = .Root,
				offset = {r.x, r.y},
				zIndex = 40,
				pointerCaptureMode = .Passthrough,
			},
			transition = transition(clay.TransitionPropertyBoundingBox),
		}) {}
	}

	// Its icon and title, under the pointer
	if clay.UI(clay.ID("DragChip"))({
		layout = {
			padding = {left = 8, right = 10, top = 4, bottom = 4},
			childGap = 6,
			childAlignment = {y = .Center},
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(5),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		floating = {
			attachTo = .Root,
			offset = g.mouse_pos + {14, 12},
			zIndex = 50,
			pointerCaptureMode = .Passthrough,
		},
	}) {
		if d.pane == &incoming {
			icon(file_icon(d.file), gfx.theme.accent, 14)
			label(filepath.base(d.file), gfx.theme.text, FONT_SIZE_SMALL)
		} else {
			icon(pane_icon(d.pane), gfx.theme.accent, 14, pane_badge(d.pane))
			label(pane_title(d.pane), gfx.theme.text, FONT_SIZE_SMALL)
		}
	}
}


// --- Shelf -------------------------------------------------------------------------

SHELF_ROW_HEIGHT :: 24 // the shelf's rows, and RECENT's above it

// The terminals, under the file tree. A click shows one; a drag places it
shelf :: proc(max_height: f32) {
	if clay.UI(clay.ID("Shelf"))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {top = 4},
		},
		border = {color = gfx.theme.border, width = {top = 1}},
	}) {
		// Heading, and the new terminal button
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(26)},
				padding = {left = sidebar_heading_left(), right = 6},
				childAlignment = {y = .Center},
			},
		}) {
			label("TERMINALS", gfx.theme.text_dim, FONT_SIZE_SMALL, .Bold)
			push_right()

			// Right-click: what new terminals are (context_menu.odin)
			chord := first_chord_label(.New_Terminal)
			tip := persist_new() ? "New pinned terminal" : "New terminal"
			if icon_button(clay.ID("NewTerminal"), .Plus, 20, 14, tip, chord) {
				defer_action(Run_Command(.New_Terminal))
			}
		}

		// The terminals
		list := clay.ID("ShelfList")
		if clay.UI(list)({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFit({max = max_height})},
				layoutDirection = .TopToBottom,
				padding = {right = sidebar_list_gutter(list)},
			},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			any := false
			for p in g.panes.open {
				if !is_terminal(p) do continue
				shelf_row(p, list)
				any = true
			}

			if !any {
				if clay.UI()({
					layout = {
						sizing = {width = clay.SizingGrow()},
						padding = {left = sidebar_heading_left(), right = 12, top = 2, bottom = 6},
					},
				}) {
					paragraph("No terminals open", gfx.theme.text_faint)
				}
			}
		}
		list_scrollbar(list, &g.sidebar_lists.shelf, 0, sidebar_fade())
	}
}


@(private = "file")
shelf_row :: proc(p: ^Pane, list: clay.ElementId) {
	id := clay.ID("ShelfRow", p.id)
	shown := pane_shown(p)

	focused := p == g.panes.focused
	insets := sidebar_row_insets()
	if list_row(id, focused, SHELF_ROW_HEIGHT, SIDEBAR_ROW_LEFT, SIDEBAR_ICON_GAP, insets) {
		hovered := clay.Hovered()
		pane_icon_ui(p, shown ? gfx.theme.accent_text : gfx.theme.text_faint, .Shelf)

		if renaming(.Shelf, pane = p) {
			rename_field(FONT_SIZE_SIDEBAR)
		} else if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow()}},
			clip = row_clip(),
		}) {
			label(pane_title(p), shown ? gfx.theme.text : gfx.theme.text_dim, FONT_SIZE_SIDEBAR)
		}

		if hovered {
			if icon_button(clay.ID("ShelfClose", p.id), .Close, 18, 13, "Close") {
				defer_action(Pane_Op{p, .Close})
			}
		}
	}
}
