package editor

import "core:hash"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"

// The sidebar is the window's background at its left edge (or right: its width
// and side are in sidebar_size.odin): the folder's name, the file tree, the
// recent files (sidebar_recent.odin) and the shelf, flat on the window's color
// and always laid out. The panes sit beside it (work_rect). Hiding it moves
// their near edge over it while it fades into the window, and showing it moves
// them back as it fades in, so it seems to have been under them all along. The
// tree, RECENT and the shelf each scroll on their own: RECENT and the shelf as
// tall as their rows up to a share of the column, the tree the rest


FONT_SIZE_SIDEBAR :: 13

// The sidebar's lists line up: RECENT's and the shelf's icons (PANE_ICON_SIZE)
// start SIDEBAR_ROW_LEFT into their rows and their names SIDEBAR_ICON_GAP after
// them; the tree's top-level icons are centered on theirs, its names start
// where theirs do. On the left the rows start at the column's edge
// (sidebar_row_insets), PANE_GAP from the window's as the File menu's button
// in typo's caption strip, so their icons center under its icon
SIDEBAR_ROW_LEFT :: 7
SIDEBAR_ICON_GAP :: 7
#assert(SIDEBAR_ROW_LEFT + PANE_ICON_SIZE / 2 == FILE_MENU_W / 2)
#assert(SIDEBAR_ROW_LEFT >= NAME_PAD) // sidebar_header's left doesn't wrap

// Between the File menu's button and the folder's name in the caption strip,
// so their highlights stay apart
@(private = "file")
STRIP_NAME_GAP :: 3

// Between the caption strip, with the File menu's button, and the tree
@(private)
SIDEBAR_TOP_GAP :: 6
@(private = "file")
SIDEBAR_NAME_LEFT :: SIDEBAR_ROW_LEFT + PANE_ICON_SIZE + SIDEBAR_ICON_GAP

@(private)
TREE_ROW_HEIGHT :: 22
@(private = "file")
TREE_INDENT :: 12 // a level deeper in the tree
@(private = "file")
TREE_ICON :: 16 // a file's or folder's icon
@(private = "file")
TREE_GAP :: 2 // between a row's parts
@(private = "file")
TREE_LEFT :: SIDEBAR_ROW_LEFT - (TREE_ICON - PANE_ICON_SIZE) / 2 // before a top-level icon
@(private = "file")
TREE_ICON_GAP :: SIDEBAR_NAME_LEFT - TREE_LEFT - TREE_ICON - 2 * TREE_GAP // more after it

// The folder's name, a button whose highlight reaches NAME_PAD past its text
@(private = "file")
NAME_PAD :: 6
@(private = "file")
NAME_HEIGHT :: 22

// The scroll bars of the sidebar's own lists, and the file being edited, whose
// row the tree scrolls to
Sidebar_Lists :: struct {
	tree, recent, shelf: Maybe(f32), // see list_scrollbar
	revealed:            string,     // owned: the last focused editor's file, scrolled to
	revealing:           int,        // frames left to keep it in view, as the column settles
}

// Frames a newly focused file's row is kept in view: RECENT gaining its row,
// or the panes' first frame, can shorten the tree after
@(private = "file")
REVEAL_FRAMES :: 3


// --- Per frame ---------------------------------------------------------------------

// Before the panes' frames: hiding the sidebar drops a rename in it, as its
// fields fade with it and can't keep the keys
sidebar_frame :: proc() {
	r := &g.rename
	in_sidebar := r.place == .Tree || r.place == .Shelf
	if r.active && in_sidebar && !g.sidebar_visible {
		rename_end()
	}
}


sidebar_destroy :: proc() {
	l := &g.sidebar_lists
	delete(l.revealed)
	l.revealed = ""
}


// Whether the pointer is on the sidebar while it shows, beside the panes' area
// as last laid out (it eases with the panes: work_area)
pointer_on_sidebar :: proc() -> bool {
	return g.sidebar_visible && pointer_in(clay.ID("Sidebar")) && !pointer_in(clay.ID("WorkArea"))
}


// The sidebar's fade: clear while it shows, the window's color while hidden.
// Its floating parts take it too, as Clay's overlays don't reach them
sidebar_fade :: proc() -> clay.Color {
	return window_overlay(g.sidebar_visible ? 0 : 255)
}


// Eases the sidebar's fade as the panes ease to their places
sidebar_fade_transition :: proc() -> clay.TransitionElementConfig {
	return transition({.OverlayColor})
}


// The file of the tree row or recent file under the pointer, if any, and which
// list it is in
sidebar_file_under_pointer :: proc() -> (path: string, source: Drag_Source, ok: bool) {
	if recent, on_recent := recent_file_under_pointer(); on_recent {
		return recent, .Recent, true
	}

	index := tree_row_under_pointer() or_return
	node := g.workspace.nodes[index]
	if node.is_dir do return
	return node.path, .Tree, true
}


// The node of the tree row under the pointer, if any
tree_row_under_pointer :: proc() -> (index: int, ok: bool) {
	if !pointer_on_sidebar() do return
	if !pointer_in(clay.ID("SidebarFiles")) do return

	for i in g.workspace.visible {
		if pointer_in(tree_row_id(g.workspace.nodes[i].path)) do return i, true
	}
	return
}


// A tree row's element id. It follows the path, not the row's place, so a
// press matched against last frame's layout finds the same file after the tree
// changed (a rename re-sorts it)
tree_row_id :: proc(path: string) -> clay.ElementId {
	return clay.ID("TreeRow", hash.fnv32a(transmute([]u8)path))
}


// The open files with unsaved changes and every folder they are in, below the
// workspace's folder, as path_key_ascii keys: what the tree marks with a dot
unsaved_marks :: proc(
	root: string,
	modified: []string,
	allocator := context.temp_allocator,
) -> map[string]bool {
	marks := make(map[string]bool, allocator = allocator)

	buf: [512]u8
	root_key := strings.clone(path_key_ascii(root, buf[:]), context.temp_allocator)
	root_key = strings.trim_right(root_key, "/\\") // a drive root like "C:\"

	for path in modified {
		key := strings.clone(path_key_ascii(path, buf[:]), allocator)
		marks[key] = true

		// Its folders, up to the workspace's
		dir := key
		for {
			cut := strings.last_index_any(dir, "/\\")
			if cut <= 0 do break

			dir = dir[:cut]
			inside := dir != root_key && path_within(dir, root_key)
			if !inside do break

			marks[dir] = true
		}
	}
	return marks
}


// A file or folder icon's color on a sidebar row: the names' at rest, the
// accent on the selected row (3:1 on what is behind it, gfx/theme_test.odin)
row_icon_color :: proc(selected: bool) -> clay.Color {
	return selected ? gfx.theme.accent_text : gfx.theme.text_dim
}


// The right padding a sidebar list leaves for its scroll bar while it scrolls
// (as last laid out), past its rows' own inset
sidebar_list_gutter :: proc(list: clay.ElementId) -> u16 {
	if !list_scrolls(list) do return 0
	return SCROLLBAR_GUTTER - sidebar_row_insets()[1]
}


// A sidebar row's insets from its list's left and right sides: on the left
// none at the window's side, so the rows' icons center under the File menu's
sidebar_row_insets :: proc() -> [2]u16 {
	if sidebar_on_right() do return {LIST_ROW_INSET, LIST_ROW_INSET}
	return {0, LIST_ROW_INSET}
}


// Where the sidebar's headings start in its column: where its rows' icons do
sidebar_heading_left :: proc() -> u16 {
	return sidebar_row_insets()[0] + SIDEBAR_ROW_LEFT
}


// Whether a list holds more than it shows, as last laid out
@(private = "file")
list_scrolls :: proc(list: clay.ElementId) -> bool {
	data := clay.GetScrollContainerData(list)
	if !data.found do return false
	return data.contentDimensions.height > data.scrollContainerDimensions.height + 0.5
}


// --- UI ----------------------------------------------------------------------------

// The sidebar, at the window's left (or right) edge beside the panes, faded
// into the window while they cover it
sidebar :: proc() {
	g.in_sidebar = true
	defer g.in_sidebar = false

	// Its margin is at the window's edge
	padding := clay.Padding{left = PANE_GAP, top = PANE_GAP, bottom = PANE_GAP + 4}
	if sidebar_on_right() {
		padding.left = 0
		padding.right = PANE_GAP
	}
	if window_frame.on {
		padding.top += SIDEBAR_TOP_GAP
	}

	if clay.UI(clay.ID("Sidebar"))({
		layout = {
			sizing = {clay.SizingFixed(PANE_GAP + sidebar_width()), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = padding,
		},
		overlayColor = sidebar_fade(),
		transition = sidebar_fade_transition(),
	}) {
		// With typo's own frame the folder's name is in its caption strip
		if !window_frame.on do sidebar_header(sidebar_width())
		tree()
		recent_section(work_rect().h * 0.3)
		shelf(work_rect().h * 0.45)
	}
}


// The folder's name, laid out like a pane's header, level with the panes'
// titles (or in the caption strip, window_frame.odin), `width` wide. A press on
// it shows the recent projects
sidebar_header :: proc(width: f32, height: f32 = PANE_HEADER_HEIGHT) {
	RIGHT :: 4

	// The name where the headings start, its highlight reaching past it; in
	// the caption strip on the left it follows the File menu's button
	left := sidebar_heading_left() - NAME_PAD
	if window_frame.on && !sidebar_on_right() {
		left = STRIP_NAME_GAP
	}

	if clay.UI()({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingFixed(height)},
			padding = {left = left, right = RIGHT},
			childAlignment = {y = .Center},
		},
	}) {
		folder_name_button(width - f32(left) - RIGHT - 2 * NAME_PAD)
	}
}


// The folder's name as a button, lit while hovered or while the recent projects
// it opened show, cut with "…" past `room`
@(private = "file")
folder_name_button :: proc(room: f32) {
	id := clay.ID("FolderName")
	hovered := ui_interactive() && pointer_in(id)
	lit := hovered || g.project_picker.open

	background: clay.Color
	switch {
	case g.project_picker.open: background = gfx.theme.selected
	case hovered:               background = gfx.theme.hover
	}

	if clay.UI(id)({
		layout = {
			sizing = {height = clay.SizingFixed(NAME_HEIGHT)},
			padding = {left = NAME_PAD, right = NAME_PAD},
			childAlignment = {y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(5),
	}) {
		name := strings.to_upper(project_label(), context.temp_allocator)
		name = fitted_text(name, max(room, 1), FONT_SIZE_SMALL, .Bold)
		label(name, lit ? gfx.theme.text : gfx.theme.text_dim, FONT_SIZE_SMALL, .Bold)
	}

	tip := g.workspace.root != "" ? g.workspace.root : project_label()
	tooltip(id, tip, first_chord_label(.Open_Project))
	if clicked(id) do project_picker_toggle()
}


// The file whose tree row is selected: the focused file's, none while a
// terminal (or nothing) has the keys
tree_selected_file :: proc() -> string {
	e := focused_editor()
	return e != nil ? e.path : ""
}


// The file tree, with icons, and dots on files with unsaved changes and the
// folders they are in. It scrolls on its own, with a scroll bar while it holds
// more than it shows
@(private = "file")
tree :: proc() {
	files_id := clay.ID("SidebarFiles")
	selected_file := tree_selected_file()

	// Open files with unsaved changes, and their folders
	modified := make([dynamic]string, context.temp_allocator)
	for d in all_documents() {
		if editor_is_modified(d.views[0]) do append(&modified, d.file)
	}
	marks := unsaved_marks(g.workspace.root, modified[:])

	// A new entry's row, after what its folder shows, scrolled into view once
	// it starts; else the focused file's, once focused
	new_at, new_depth, creating := new_entry_place()
	scroll := clay.GetScrollContainerData(files_id)
	if creating && g.rename.reveal {
		g.rename.reveal = false
		list_reveal_row(scroll, new_at, TREE_ROW_HEIGHT)
	}
	reveal_focused(scroll, last_editor_file(), moves = !creating)

	// Only the rows in view (and one more) are laid out, with spacers for the
	// rest. Rows count a new entry's, all TREE_ROW_HEIGHT. A row being renamed
	// or a new entry is laid out wherever it is, as its field ends once it
	// isn't declared
	first, last := tree_rows_in_view(files_id, creating)
	gutter := sidebar_list_gutter(files_id)

	if clay.UI(files_id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {right = gutter, bottom = 4},
		},
		clip = {horizontal = true, vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		row := 0
		gap := 0 // rows passed over since the last one laid out

		buf: [512]u8
		for index, i in g.workspace.visible {
			if creating && i == new_at {
				tree_spacer(&gap)
				new_entry_row(new_depth)
				row += 1
			}

			node := g.workspace.nodes[index]
			in_view := row >= first && row < last
			if in_view || renaming(.Tree, node.path) {
				tree_spacer(&gap)
				selected := selected_file != "" && node.path == selected_file
				changed := len(marks) > 0 && path_key_ascii(node.path, buf[:]) in marks

				// Files open on release, or drag into a pane (see drag_mouse)
				pressed := tree_row(index, node, selected, changed, files_id, gutter)
				if pressed && node.is_dir && !renaming(.Tree, node.path) {
					defer_action(Toggle_Node(index))
				}
			} else {
				gap += 1
			}
			row += 1
		}

		// After the last row
		if creating && new_at == len(g.workspace.visible) {
			tree_spacer(&gap)
			new_entry_row(new_depth)
		}
		tree_spacer(&gap)
	}

	list_scrollbar(files_id, &g.sidebar_lists.tree, 0, sidebar_fade())
}


// Scrolls the row of the file being edited into view when another editor is
// focused (a file was opened, or its pane focused), as VS Code and Zed reveal
// the active file, for a few frames while the column settles. A terminal or
// another pane taking the keys and giving them back changes nothing, so the
// tree stays where it was scrolled. While a new entry is named (`moves`
// false) its row has the tree: a change is only noted
@(private = "file")
reveal_focused :: proc(scroll: clay.ScrollContainerData, file: string, moves: bool) {
	l := &g.sidebar_lists
	if file != l.revealed {
		delete(l.revealed)
		l.revealed = strings.clone(file)
		l.revealing = REVEAL_FRAMES
	}
	if !moves {
		l.revealing = 0
	}
	if l.revealing <= 0 || file == "" {
		return
	}
	l.revealing -= 1

	for index, i in g.workspace.visible {
		if g.workspace.nodes[index].path == file {
			list_reveal_row(scroll, i, TREE_ROW_HEIGHT)
			return
		}
	}

	// Not in the tree, or its folder's entries are on their way
	l.revealing = workspace_listing(&g.workspace) ? REVEAL_FRAMES : 0
}


// The file of the editor focused last, whatever has the keys now
@(private = "file")
last_editor_file :: proc() -> string {
	p := g.panes.last_editor
	if p == nil do return ""

	e, is_file := p.content.(^Editor)
	return is_file ? e.path : ""
}


// Where the row naming a new file or folder goes: among the tree's rows at
// `at`, after the folder's own and every row under it, `depth` deep
@(private = "file")
new_entry_place :: proc() -> (at, depth: int, ok: bool) {
	r := &g.rename
	if !r.active || r.create == .None {
		return
	}

	// Not before the folder's own rows, which would push it down
	ws := &g.workspace
	if r.path == ws.root {
		if !ws.nodes[0].loaded do return
		return len(ws.visible), 0, true
	}

	// The folder's row, then the first row not under it
	found := false
	for index, i in ws.visible {
		node := ws.nodes[index]
		if !found {
			found = node.is_dir && node.path == r.path
			depth = node.depth + 1
			if found && !node.loaded {
				return
			}
			continue
		}

		if node.depth < depth do return i, depth, true
	}

	if !found do return
	return len(ws.visible), depth, true
}


// The tree's rows in view, [first, last): one more than the window's height
// holds, from where the list is scrolled to, clamped to the rows there are
// (with a new entry's when `creating`). The list's own height is last frame's,
// too short on the frame it grows (RECENT or the shelf leaving, a bigger
// window), with nothing to bring another frame
@(private = "file")
tree_rows_in_view :: proc(list: clay.ElementId, creating: bool) -> (first, last: int) {
	total := len(g.workspace.visible)
	if creating do total += 1

	height := f32(g.window_h)
	if scroll := clay.GetScrollContainerData(list); scroll.found {
		first = int(-scroll.scrollPosition.y / TREE_ROW_HEIGHT)
		height = max(height, scroll.scrollContainerDimensions.height)
	}

	first = clamp(first, 0, total)
	last = min(first + int(height / TREE_ROW_HEIGHT) + 2, total)
	return
}


// Room for the tree rows passed over, which it counts back to none
@(private = "file")
tree_spacer :: proc(gap: ^int) {
	if gap^ <= 0 do return

	height := f32(gap^) * TREE_ROW_HEIGHT
	gap^ = 0
	if clay.UI()({layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(height)}}}) {}
}


// One explorer row: indent, the icon (a folder's open or closed), name, and a
// dot for an open file with unsaved changes or a folder holding one. Returns
// true when pressed
@(private = "file")
tree_row :: proc(
	index: int,
	node: Node,
	selected, modified: bool,
	list: clay.ElementId,
	gutter: u16,
) -> bool {
	id := tree_row_id(node.path)
	indent := TREE_LEFT + node.depth * TREE_INDENT

	row_left := u16(indent)
	if list_row(id, selected, TREE_ROW_HEIGHT, row_left, TREE_GAP, sidebar_row_insets()) {
		// A file's icon follows the name typed while it is renamed
		color := row_icon_color(selected)
		being_renamed := renaming(.Tree, node.path)
		if node.is_dir {
			icon(folder_icon(node_open(&g.workspace, node)), color, TREE_ICON)
		} else {
			name := being_renamed ? line_edit_string(&g.rename.edit) : node.path
			icon(file_icon(name), color, TREE_ICON)
		}
		spacer_x(TREE_ICON_GAP)

		if being_renamed {
			rename_field(FONT_SIZE_SIDEBAR)
		} else {
			name := tree_name(node.name, f32(indent + int(gutter)), modified)
			label(name, selected ? gfx.theme.text : gfx.theme.text_dim, FONT_SIZE_SIDEBAR)
			if modified do label(" •", gfx.theme.text_dim, FONT_SIZE_SIDEBAR)
		}
	}

	return clicked(id, list)
}


// A tree row's name, cut with "…" where the sidebar's width ends it (and its
// dot after it). `taken` is the row's indent and the list's gutter
@(private = "file")
tree_name :: proc(name: string, taken: f32, modified: bool) -> string {
	// The row's insets and padding, then the icon and the gaps after it
	insets := sidebar_row_insets()
	before := SIDEBAR_NAME_LEFT - TREE_LEFT
	room := sidebar_width() - f32(insets[0] + insets[1]) - taken - LIST_ROW_RIGHT - f32(before)

	ts := &gfx.text_system
	if modified {
		room -= gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, " •") + TREE_GAP
	}

	// Measured widths are kept, so a name that fits costs a lookup
	if gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, name) <= room do return name
	return fitted_text(name, max(room, 1), FONT_SIZE_SIDEBAR)
}


// The row a new file or folder is named in, after its folder's contents, its
// icon following the name typed
@(private = "file")
new_entry_row :: proc(depth: int) {
	indent := u16(TREE_LEFT + depth * TREE_INDENT)
	id := clay.ID("NewEntryRow")
	if list_row(id, false, TREE_ROW_HEIGHT, indent, TREE_GAP, sidebar_row_insets()) {
		color := row_icon_color(false)
		if g.rename.create == .Folder {
			icon(folder_icon(false), color, TREE_ICON)
		} else {
			icon(file_icon(line_edit_string(&g.rename.edit)), color, TREE_ICON)
		}
		spacer_x(TREE_ICON_GAP)
		rename_field(FONT_SIZE_SIDEBAR)
	}
}
