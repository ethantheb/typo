package editor

import "core:hash"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "fuzzy"
import "gfx"

// The sidebar is the window's background at its left edge (or right: its width
// and side are in sidebar_size.odin): the folder's name, a search field over its
// files, the file tree, the recent files (sidebar_recent.odin) and the shelf,
// flat on the window's color and always laid out. The panes sit beside it
// (work_rect). Hiding it moves their near edge over it while it fades into the
// window, and showing it moves them back as it fades in, so it seems to have
// been under them all along. The tree, RECENT and the shelf each scroll on
// their own: RECENT and the shelf as tall as their rows up to a share of the
// column, the tree the rest.
//
// The search field opens a panel in the sidebar's column, drawn as a pane is
// and level with the panes beside it: the field grows into it, the files that
// match listed under it (open and recent ones first, as the finder lists
// them), over the tree, which stays laid out beneath. Closing, it shrinks back
// into the field


FONT_SIZE_SIDEBAR :: 13

@(private)
TREE_ROW_HEIGHT :: 22
@(private = "file")
TREE_INDENT :: 12 // a level deeper in the tree
@(private = "file")
TREE_CHEVRON :: 16 // a folder's chevron, and the space a file leaves for it
@(private = "file")
TREE_ICON :: 16 // a file's or folder's icon
@(private = "file")
TREE_ICON_GAP :: 2 // more after the icon, before the name

// The folder's name, a button whose highlight reaches NAME_PAD past its text
@(private = "file")
NAME_PAD :: 6
@(private = "file")
NAME_HEIGHT :: 22

// The search field, inset from the sidebar's sides, at most FIELD_MAX_WIDTH wide
// from the side away from the panes
@(private = "file")
FIELD_HEIGHT :: 26
@(private = "file")
FIELD_INSET :: 6
@(private = "file")
FIELD_MAX_WIDTH :: 180

// The search's panel: floating with the panes' area, under the panes (see
// Stacking in CLAUDE.md). Its rows are two lines: the file's name, its folder
@(private = "file")
PANEL_LAYER :: 1
@(private = "file")
RESULT_ROW_HEIGHT :: 38
@(private = "file")
RESULT_NAME_LINE :: 18
@(private = "file")
RESULT_FOLDER_LINE :: 15
@(private = "file")
RESULT_PAGE_ROWS :: 10 // what Page Up/Down move by while the panel has no room
@(private = "file")
RESULTS_TOP :: 4 // space above the list's first row

// The search field above the tree, and its panel
Sidebar_Search :: struct {
	field:    Line_Edit,
	open:     bool,       // the panel shows, and the field has the keys
	shown:    bool,       // the panel is laid out: open, or shrinking back into the field
	search:   Search,     // the files matching the field, while open
	selected: int,        // a row of search.results
	reveal:   bool,       // scroll the selected row into view when next laid out
	clicked:  Maybe(int), // a file (in g.finder.files) clicked in the panel, opened next frame
	drag:     Maybe(f32), // the results' scroll bar (see list_scrollbar)
	emptied:  string,     // owned: the query its field had when closing emptied it
}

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

// Before the panes' frames: a file clicked in the panel opens; a press outside
// the panel, or hiding the sidebar, closes it, and once back in the field's
// place it goes; hiding it drops a rename in it; the search takes its next step
sidebar_frame :: proc() {
	s := &g.sidebar_search

	// Clicked in the last frame's panel, whose rows that frame's drawing used
	if file, was_clicked := s.clicked.?; was_clicked {
		s.clicked = nil
		open_file(file)
	}

	// A press on the sidebar's edge isn't outside: it drags the panel's width too
	pressed := g.mouse_pressed || g.right_pressed
	on_panel := pointer_in(clay.ID("SidebarSearchPanel"))
	outside := pressed && !on_panel && !sidebar_edge_at(g.mouse_pos)
	if s.open && (outside || !g.sidebar_visible) {
		s.open = false
	}

	// Shrinking back, the panel covers the field: a press on the field's place
	// opens it again, as a press on the field would
	closing := !s.open && s.shown && g.sidebar_visible
	if closing && g.mouse_pressed && pointer_in(clay.ID("SidebarSearchSlot")) {
		sidebar_search_open()
	}

	if s.open {
		s.shown = true
	} else if s.shown && panel_in_field() {
		s.shown = false
		delete(s.emptied)
		s.emptied = ""
	}

	// Its fields fade with it, so they can't keep the keys
	r := &g.rename
	in_sidebar := r.place == .Tree || r.place == .Shelf
	if r.active && in_sidebar && !g.sidebar_visible {
		rename_end()
	}

	// The finder's search, while it is open, has the frame's time
	if s.open && !g.finder.open {
		finder_ensure_index()
		search_step(&s.search, line_edit_string(&s.field))
	}
}


// Whether the panel, closing, is back in the search field's place as last laid
// out (or wasn't laid out at all)
@(private = "file")
panel_in_field :: proc() -> bool {
	slot, _ := element_rect(clay.ID("SidebarSearchSlot"))
	_, laid_out := element_rect(clay.ID("SidebarSearchPanel"))
	return !laid_out || element_at(clay.ID("SidebarSearchPanel"), slot)
}


// Find file: the sidebar's search panel while the sidebar shows, its query
// selected so typing replaces it; else the finder
find_file :: proc() {
	if !g.sidebar_visible {
		finder_toggle()
		return
	}

	if g.finder.open do finder_close()
	sidebar_search_open()
	line_edit_select_all(&g.sidebar_search.field)
}


// Opens the search's panel, giving the field the keys, with the open and
// recent files ranked first
sidebar_search_open :: proc() {
	s := &g.sidebar_search
	if s.open do return

	s.open = true
	s.clicked = nil
	delete(s.emptied)
	s.emptied = ""
	search_rank_files(&s.search)
	sidebar_search_restart()
}


// Whether the search still has files to score, or a row to scroll to
sidebar_search_busy :: proc() -> bool {
	s := &g.sidebar_search
	if !s.open || g.finder.open {
		return false
	}
	return s.reveal || g.finder.indexing || search_busy(&s.search)
}


// Whether the search's panel is over the pointer, as last laid out
search_panel_covers_pointer :: proc() -> bool {
	return search_panel_shown() && pointer_in(clay.ID("SidebarSearchPanel"))
}


@(private = "file")
search_panel_shown :: proc() -> bool {
	s := &g.sidebar_search
	return s.open || s.shown
}


// Scores the files again: the query or the index changed. The first row is
// selected, scrolled to
sidebar_search_restart :: proc() {
	s := &g.sidebar_search
	search_restart(&s.search)
	s.selected = 0
	s.reveal = true
}


sidebar_search_destroy :: proc() {
	s := &g.sidebar_search
	line_edit_destroy(&s.field)
	search_destroy(&s.search)
	delete(s.emptied)
	s.emptied = ""

	l := &g.sidebar_lists
	delete(l.revealed)
	l.revealed = ""
}


// Whether the pointer is on the sidebar while it shows, beside the panes' area
// as last laid out (it eases with the panes: work_area), and not on the
// search's panel over it
pointer_on_sidebar :: proc() -> bool {
	return g.sidebar_visible &&
	       pointer_in(clay.ID("Sidebar")) &&
	       !pointer_in(clay.ID("WorkArea")) &&
	       !search_panel_covers_pointer()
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


// A row of the search's panel, by path as a tree row's
search_row_id :: proc(path: string) -> clay.ElementId {
	return clay.ID("SearchRow", hash.fnv32a(transmute([]u8)path))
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
	return SCROLLBAR_GUTTER - LIST_ROW_INSET
}


// Whether a list holds more than it shows, as last laid out
@(private = "file")
list_scrolls :: proc(list: clay.ElementId) -> bool {
	data := clay.GetScrollContainerData(list)
	if !data.found do return false
	return data.contentDimensions.height > data.scrollContainerDimensions.height + 0.5
}


// --- Keys --------------------------------------------------------------------------

// Keys while the search's panel is open: the field's own, Up/Down and Page
// Up/Down through the files, Enter to open one, Esc to close it. Other
// shortcuts close it and run
sidebar_search_handle_event :: proc(event: ^sdl.Event) -> bool {
	s := &g.sidebar_search
	if !s.open do return false

	if handled, changed := line_edit_event(&s.field, event); handled {
		if changed do sidebar_search_restart()
		return true
	}
	if event.type != .KEY_DOWN do return true

	last := len(s.search.results) - 1
	switch event.key.key {
	case sdl.K_ESCAPE:
		sidebar_search_close()
	case sdl.K_UP:
		select_result(s.selected - 1)
	case sdl.K_DOWN:
		select_result(min(s.selected + 1, last))
	case sdl.K_PAGEUP:
		select_result(s.selected - page_rows())
	case sdl.K_PAGEDOWN:
		select_result(min(s.selected + page_rows(), last))
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		if s.selected < len(s.search.results) {
			open_file(s.search.results[s.selected].index)
		}
	case:
		cmd, is_command := command_for_key(event.key)
		if is_command && field_lets_through(cmd) {
			s.open = false
			run_command(cmd)
		}
	}
	return true
}


// Selects a row of the panel, to be scrolled into view
@(private = "file")
select_result :: proc(row: int) {
	s := &g.sidebar_search
	s.selected = max(row, 0)
	s.reveal = true
}


// The rows the panel's list shows at once
@(private = "file")
page_rows :: proc() -> int {
	rows := int((results_height() - RESULTS_TOP) / RESULT_ROW_HEIGHT)
	return rows > 0 ? rows : RESULT_PAGE_ROWS
}


// How tall the open panel's list is: the panel under its field and the line
// below it, above its bottom padding
@(private = "file")
results_height :: proc() -> f32 {
	h := search_panel_rect().h - PANE_HEADER_HEIGHT - 1 - PANE_RADIUS / 2
	return max(h, 0)
}


// Opens a file of the index as a press on a tree row does (in place of the
// editor in use), and closes the panel
@(private = "file")
open_file :: proc(file: int) {
	if file < 0 || file >= len(g.finder.files) || g.pending != nil {
		return
	}

	defer_action(Open_File(strings.clone(g.finder.files[file])))
	sidebar_search_close()
}


// Empties the search field and closes its panel, giving back the keys (Escape,
// or a file opened). The rows stay as they were while the panel shrinks back
// into the field, drawn with the query they were found with (`emptied`);
// opening it again scores the files afresh
sidebar_search_close :: proc() {
	s := &g.sidebar_search
	delete(s.emptied)
	s.emptied = strings.clone(line_edit_string(&s.field))
	line_edit_clear(&s.field)
	s.open = false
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
		search_field()
		tree()
		recent_section(work_rect().h * 0.3)
		shelf(work_rect().h * 0.45)
	}
}


// The folder's name, laid out like a pane's header, level with the panes'
// titles (or in the caption strip, window_frame.odin), `width` wide. A press on
// it shows the recent projects
sidebar_header :: proc(width: f32, height: f32 = PANE_HEADER_HEIGHT) {
	LEFT :: 12 - NAME_PAD
	RIGHT :: 4

	if clay.UI()({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingFixed(height)},
			padding = {left = LEFT, right = RIGHT},
			childAlignment = {y = .Center},
		},
	}) {
		folder_name_button(width - LEFT - RIGHT - 2 * NAME_PAD)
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
		name := strings.to_upper(folder_name(g.workspace.root), context.temp_allocator)
		name = fitted_text(name, max(room, 1), FONT_SIZE_SMALL, .Bold)
		label(name, lit ? gfx.theme.text : gfx.theme.text_dim, FONT_SIZE_SMALL, .Bold)
	}

	tooltip(id, g.workspace.root, first_chord_label(.Open_Project))
	if clicked(id) do project_picker_toggle()
}


// The search field's place, no wider than a query needs, at the side away from
// the panes. The field is in it while the panel is closed; the panel grows out
// of it and shrinks back into it. A press on it opens the panel
@(private = "file")
search_field :: proc() {
	if clicked(clay.ID("SidebarSearch")) do sidebar_search_open()

	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = FIELD_INSET, right = FIELD_INSET, bottom = 6},
			childAlignment = {x = sidebar_on_right() ? .Right : .Left},
		},
	}) {
		width := clay.SizingGrow({max = FIELD_MAX_WIDTH})
		slot := clay.ElementDeclaration {
			layout = {sizing = {width, clay.SizingFixed(FIELD_HEIGHT)}},
		}
		if clay.UI(clay.ID("SidebarSearchSlot"))(slot) {
			if !search_panel_shown() do sidebar_search_box()
		}
	}
}


// The field in the sidebar, with a button that empties it over its right end.
// Its tooltip has the key that opens it (Find file's)
@(private = "file")
sidebar_search_box :: proc() {
	s := &g.sidebar_search
	id := clay.ID("SidebarSearch")

	// Rounded as the panes are
	look := Field_Look {
		height  = FIELD_HEIGHT,
		size    = FONT_SIZE_SMALL,
		padding = 8,
		radius  = PANE_RADIUS,
	}

	if clay.UI()({layout = {sizing = {width = clay.SizingGrow()}}}) {
		text_field(id, &s.field, "Search files", false, look)

		// Floating over the field's end, fading with the sidebar on its own
		if len(s.field.text) > 0 {
			if clay.UI(clay.ID("SidebarSearchClearBox"))({
				floating = {
					attachTo = .Parent,
					attachment = {element = .RightCenter, parent = .RightCenter},
					offset = {-3, 0},
				},
				overlayColor = sidebar_fade(),
				transition = sidebar_fade_transition(),
			}) {
				clear_button()
			}
		}
	}

	tooltip(id, "Search files", first_chord_label(.Find_File))
}


// Empties the field, keeping the panel as it is
@(private = "file")
clear_button :: proc() {
	if icon_button(clay.ID("SidebarSearchClear"), .Close, 20, 12, "Clear", "Escape") {
		line_edit_clear(&g.sidebar_search.field)
		sidebar_search_restart()
	}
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
	for p in g.panes.open {
		e, is_file := p.content.(^Editor)
		if is_file && editor_is_modified(e) {
			append(&modified, e.path)
		}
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
	l.revealing = 0 // not in the tree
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

	ws := &g.workspace
	if r.path == ws.root {
		return len(ws.visible), 0, true
	}

	// The folder's row, then the first row not under it
	found := false
	for index, i in ws.visible {
		node := ws.nodes[index]
		if !found {
			found = node.is_dir && node.path == r.path
			depth = node.depth + 1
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


// One explorer row: indent, chevron for folders, the icon, name, and a dot for
// an open file with unsaved changes or a folder holding one. Returns true when
// pressed
@(private = "file")
tree_row :: proc(
	index: int,
	node: Node,
	selected, modified: bool,
	list: clay.ElementId,
	gutter: u16,
) -> bool {
	id := tree_row_id(node.path)
	indent := 2 + node.depth * TREE_INDENT

	if list_row(id, selected, TREE_ROW_HEIGHT, u16(indent)) {
		// A file's icon follows the name typed while it is renamed
		color := row_icon_color(selected)
		being_renamed := renaming(.Tree, node.path)
		if node.is_dir {
			icon(node.expanded ? .Chevron_Down : .Chevron_Right, gfx.theme.text_dim)
			icon(folder_icon(node.expanded), color, TREE_ICON)
		} else {
			name := being_renamed ? line_edit_string(&g.rename.edit) : node.path
			spacer_x(TREE_CHEVRON)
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
	// The row's insets and padding, then the chevron, the icon and the gaps
	// between them (list_row's)
	before := TREE_CHEVRON + 2 + TREE_ICON + 2 + TREE_ICON_GAP + 2
	room := sidebar_width() - 2 * LIST_ROW_INSET - taken - LIST_ROW_RIGHT - f32(before)

	ts := &gfx.text_system
	if modified {
		room -= gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, " •") + 2
	}

	// Measured widths are kept, so a name that fits costs a lookup
	if gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, name) <= room do return name
	return fitted_text(name, max(room, 1), FONT_SIZE_SIDEBAR)
}


// The row a new file or folder is named in, after its folder's contents, its
// icon following the name typed
@(private = "file")
new_entry_row :: proc(depth: int) {
	indent := u16(2 + depth * TREE_INDENT)
	if list_row(clay.ID("NewEntryRow"), false, TREE_ROW_HEIGHT, indent) {
		color := row_icon_color(false)
		if g.rename.create == .Folder {
			icon(.Chevron_Right, gfx.theme.text_dim)
			icon(folder_icon(false), color, TREE_ICON)
		} else {
			spacer_x(TREE_CHEVRON)
			icon(file_icon(line_edit_string(&g.rename.edit)), color, TREE_ICON)
		}
		spacer_x(TREE_ICON_GAP)
		rename_field(FONT_SIZE_SIDEBAR)
	}
}


// --- The search's panel ------------------------------------------------------------

// The search's panel: the sidebar's column from the panes' top to their bottom,
// as far from the window's edge and from the panes as they are from each
// other, drawn as a pane is, its edge a focused pane's while it has the keys.
// The field grows into it from its place in the sidebar, at its top, and the
// files that match are listed under it. Closing, it shrinks back into the
// field's place, its content fading, then the field there takes over.
// Declared after the sidebar, over the tree and its scroll bar
sidebar_search_panel :: proc() {
	s := &g.sidebar_search
	if !search_panel_shown() do return

	g.in_search_panel = true
	defer g.in_search_panel = false

	// Open, where it rests; closing, the field's place
	rest := search_panel_rect()
	slot, _ := element_rect(clay.ID("SidebarSearchSlot"))
	target := s.open ? rest : slot

	// It grows out of the field, follows the sidebar's edge while dragged and
	// fades with the sidebar
	props := clay.TransitionPropertyBoundingBox + {.OverlayColor, .BorderColor}
	grow := transition(props)
	grow.handler = panel_ease
	grow.enter.setInitialState = enter_from_field
	panel_start = slot

	edge := s.open ? pane_focused_border() : gfx.theme.border

	if clay.UI(clay.ID("SidebarSearchPanel"))({
		layout = {
			sizing = {clay.SizingFixed(target.w), clay.SizingFixed(target.h)},
			padding = {left = 1, right = 1, top = 1, bottom = PANE_RADIUS / 2},
		},
		backgroundColor = gfx.theme.bg,
		overlayColor = sidebar_fade(),
		cornerRadius = clay.CornerRadiusAll(PANE_RADIUS),
		border = {color = edge, width = clay.BorderOutside(1)},
		clip = {horizontal = true, vertical = true},
		floating = {
			attachTo = .Root, // in the window's coordinates, as the panes are
			offset = {target.x, target.y},
			zIndex = PANEL_LAYER,
		},
		transition = grow,
	}) {
		panel_content(rest)
	}
}


// What the panel holds, laid out at its size open (`rest`) whatever its box's,
// which clips it as it grows and shrinks: the field at its top, as a pane's
// header, and the files under it. Closing, it fades into the panel
@(private = "file")
panel_content :: proc(rest: gfx.Rect) {
	s := &g.sidebar_search
	inner_w := max(rest.w - 2, 0)

	fade := gfx.theme.bg
	fade.a = s.open ? 0 : 255

	if clay.UI(clay.ID("SidebarSearchContent"))({
		layout = {layoutDirection = .TopToBottom},
		overlayColor = fade,
		transition = transition({.OverlayColor}),
	}) {
		panel_field(inner_w, PANE_HEADER_HEIGHT - 1)
		panel_results(inner_w, results_height())
	}
}


// Where the search's panel rests: the sidebar's content column, level with
// the panes
@(private = "file")
search_panel_rect :: proc() -> gfx.Rect {
	work := work_rect()
	x: f32 = PANE_GAP
	if sidebar_on_right() do x = f32(g.window_w) - PANE_GAP - sidebar_width()
	return {x, work.y, sidebar_width(), work.h}
}


// Where the panel grows from: the field's place, as last laid out
@(private = "file")
panel_start: gfx.Rect


@(private = "file")
enter_from_field :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.boundingBox = {panel_start.x, panel_start.y, panel_start.w, panel_start.h}
	return start
}


// Eases as the panes do, following the sidebar's edge at once while it is
// dragged
@(private = "file")
panel_ease :: proc "c" (args: clay.TransitionCallbackArguments) -> bool {
	if g.sidebar_size.dragging {
		args.current^ = args.target
		return true
	}

	done := clay.EaseOut(args)
	if !done do g.animating = true
	return done
}


// The panel's top: the field, borderless on the panel, with a button that
// empties it, over a line. The field has the keys while the panel is open
@(private = "file")
panel_field :: proc(width, height: f32) {
	s := &g.sidebar_search
	id := clay.ID("SidebarSearch")

	// The panel's border and corners are the field's
	look := Field_Look {
		height  = height,
		size    = FONT_SIZE_SMALL,
		padding = 7,
		radius  = PANE_RADIUS - 1,
		edge    = gfx.theme.bg,
	}

	if clay.UI()({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingFixed(height)},
			padding = {right = 2},
			childAlignment = {y = .Center},
		},
	}) {
		text_field(id, &s.field, "Search files", s.open, look)
		if len(s.field.text) > 0 do clear_button()
	}

	// The line under it, in the accent while the field has the keys
	line := s.open ? gfx.theme.accent : gfx.theme.border
	if clay.UI()({
		layout = {sizing = {clay.SizingFixed(width), clay.SizingFixed(1)}},
		backgroundColor = line,
	}) {}
}


// The files that match, open and recent ones marked, or why none is listed.
// The list fills the panel's rest, scrolling with a scroll bar. Closing, the
// rows stay as they were and take no presses
@(private = "file")
panel_results :: proc(width, height: f32) {
	s := &g.sidebar_search
	if len(s.search.results) == 0 {
		s.reveal = false
		if !s.open do return

		if clay.UI()({
			layout = {
				sizing = {clay.SizingFixed(width), clay.SizingFixed(RESULT_ROW_HEIGHT)},
				padding = {left = 8},
				childAlignment = {y = .Center},
			},
		}) {
			label(results_message(), gfx.theme.text_faint, FONT_SIZE_SIDEBAR)
		}
		return
	}

	list := clay.ID("SidebarResults")
	scroll := clay.GetScrollContainerData(list)
	if s.reveal {
		list_reveal_row(scroll, s.selected, RESULT_ROW_HEIGHT, RESULTS_TOP)
		s.reveal = false
	}

	// Only the rows in view (and one more) are laid out, between spacers
	count := len(s.search.results)
	first := 0
	if scroll.found {
		below_top := max(-scroll.scrollPosition.y - RESULTS_TOP, 0)
		first = clamp(int(below_top / RESULT_ROW_HEIGHT), 0, count)
	}
	last := min(first + int(height / RESULT_ROW_HEIGHT) + 2, count)

	gutter := sidebar_list_gutter(list)
	room := width - f32(gutter)
	if clay.UI(list)({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingFixed(height)},
			layoutDirection = .TopToBottom,
			padding = {top = RESULTS_TOP, right = gutter},
		},
		clip = {horizontal = true, vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		query := rows_query()
		rows_gap(first)
		for i in first ..< last {
			m := s.search.results[i]
			rank, ranked, _ := search_file_rank(&s.search, m.index)
			mark := ""
			if ranked {
				mark = rank.open ? "open" : "recent"
			}

			pressed := result_row(m.index, query, mark, i == s.selected, list, room)
			if pressed && s.open {
				s.clicked = m.index
			}
		}
		rows_gap(count - last)
	}

	if s.open do list_scrollbar(list, &s.drag, PANEL_LAYER, sidebar_fade())
}


// The query the rows are drawn with: the field's, or while the panel shrinks
// after closing emptied the field, the one it had
@(private = "file")
rows_query :: proc() -> string {
	s := &g.sidebar_search
	if !s.open && s.emptied != "" {
		return s.emptied
	}
	return line_edit_string(&s.field)
}


// Room for rows of the panel not laid out
@(private = "file")
rows_gap :: proc(rows: int) {
	if rows <= 0 do return

	height := f32(rows) * RESULT_ROW_HEIGHT
	if clay.UI()({layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(height)}}}) {}
}


// Why no file is listed
@(private = "file")
results_message :: proc() -> string {
	switch {
	case g.finder.indexing, search_busy(&g.sidebar_search.search):
		return "Searching…"
	case len(g.finder.files) == 0:
		return "No files in this folder"
	case len(g.sidebar_search.field.text) == 0:
		return "No other files"
	}
	return "No matching files"
}


// A file of the index: its icon, its name and, under it, its folder (none for
// the project's own files, whose name is centered), with the matched
// characters highlighted, and "open" or "recent" (`mark`) right of the name.
// A long name is cut in its middle, keeping its extension; a long folder
// loses its start, keeping the deepest folders. `width` is the list's, less
// its gutter. Returns true when clicked
@(private = "file")
result_row :: proc(
	file: int,
	query, mark: string,
	selected: bool,
	list: clay.ElementId,
	width: f32,
) -> bool {
	LEFT :: 1 // past the row's inset, so the icon starts under the field's text

	path := g.finder.files[file]
	shown := finder_display_path(file)
	id := search_row_id(path)

	if list_row(id, selected, RESULT_ROW_HEIGHT, LEFT, 0) {
		icon(file_icon(path), row_icon_color(selected), TREE_ICON)
		spacer_x(8)

		// What the lines have: the row less its insets, padding and the icon
		room := width - 2 * LIST_ROW_INSET - LEFT - LIST_ROW_RIGHT - TREE_ICON - 8
		slash := strings.last_index_any(shown, "/\\")
		matched := fuzzy.positions(query, shown, context.temp_allocator)

		if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow()}, layoutDirection = .TopToBottom},
		}) {
			// The name, and whether it is open or recent
			name_room := room
			if mark != "" {
				name_room -= gfx.text_width(&gfx.text_system, .Body, FONT_SIZE_SMALL, mark) + 8
			}
			if clay.UI()({
				layout = {
					sizing = {clay.SizingGrow(), clay.SizingFixed(RESULT_NAME_LINE)},
					childAlignment = {y = .Center},
				},
			}) {
				color := selected ? gfx.theme.text_bright : gfx.theme.text
				name, end := slash + 1, len(shown)
				size := u16(FONT_SIZE_SIDEBAR)
				highlighted_fit(shown, name, end, matched, color, size, name_room, .Middle)
				if mark != "" {
					push_right()
					label(mark, gfx.theme.text_faint, FONT_SIZE_SMALL)
				}
			}

			// Its folder in the project
			if slash > 0 {
				if clay.UI()({
					layout = {
						sizing = {clay.SizingGrow(), clay.SizingFixed(RESULT_FOLDER_LINE)},
						childAlignment = {y = .Center},
					},
				}) {
					color := selected ? gfx.theme.text : gfx.theme.text_dim
					highlighted_fit(shown, 0, slash, matched, color, FONT_SIZE_SMALL, room, .Start)
				}
			}
		}
	}
	return clicked(id, list)
}


// Where a highlighted text too long for its room loses characters to "…"
Text_Cut :: enum {
	End,    // its start kept
	Start,  // its end kept: a folder's deepest folders
	Middle, // its start and its extension kept: a file's name
}

// What highlighted_fit draws of s[lo:hi]: s[lo:head], then "…" and
// s[tail:hi] when it is cut
Text_Fit :: struct {
	head, tail: int,
	cut:        bool,
}


// s[lo:hi] as highlighted_text draws it (matched characters bold, in the
// accent), cut with "…" as `cut` says where it would pass `room`
@(private = "file")
highlighted_fit :: proc(
	s: string,
	lo, hi: int,
	matched: []bool,
	color: clay.Color,
	size: u16,
	room: f32,
	cut: Text_Cut,
) {
	fit := fit_highlighted(s, lo, hi, matched, size, room, cut)
	highlighted_text(s, lo, fit.head, matched, color, .Body, size)
	if fit.cut {
		label("…", color, size)
		highlighted_text(s, fit.tail, hi, matched, color, .Body, size)
	}
}


// Where highlighted_fit cuts s[lo:hi] to fit `room`, measured as
// highlighted_text draws it
@(private)
fit_highlighted :: proc(
	s: string,
	lo, hi: int,
	matched: []bool,
	size: u16,
	room: f32,
	cut: Text_Cut,
) -> Text_Fit {
	if highlighted_width(s, lo, hi, matched, size) <= room {
		return {hi, hi, false}
	}
	left := room - gfx.text_width(&gfx.text_system, .Body, size, "…")

	// A name keeps its extension when that takes at most half the room
	if cut == .Middle {
		dot := strings.last_index_byte(s[lo:hi], '.')
		ext := lo + dot
		ext_w := dot > 0 ? highlighted_width(s, ext, hi, matched, size) : 0
		if dot > 0 && ext_w <= left / 2 {
			return {head_end(s, lo, ext, matched, size, left - ext_w), ext, true}
		}
	}

	if cut == .Start {
		return {lo, tail_start(s, lo, hi, matched, size, left), true}
	}
	return {head_end(s, lo, hi, matched, size, left), hi, true}
}


// Where the start of s[lo:hi] that fits in `room` ends: the runs that fit,
// then as much of the next one as fits, without spaces at its end
@(private = "file")
head_end :: proc(s: string, lo, hi: int, matched: []bool, size: u16, room: f32) -> int {
	ts := &gfx.text_system
	left := room
	i := lo
	for i < hi {
		j, hl := run_end(hi, i, matched)
		font := hl ? gfx.Font_Id.Bold : .Body

		w := gfx.text_width(ts, font, size, s[i:j])
		if w > left {
			// text_fit gives at least one character, which may not fit
			n := left > 0 ? gfx.text_fit(ts, font, size, s[i:j], left) : 0
			if gfx.text_width(ts, font, size, s[i:i + n]) > left {
				n = 0
			}
			return i + len(strings.trim_right_space(s[i:i + n]))
		}
		left -= w
		i = j
	}
	return hi
}


// Where the end of s[lo:hi] that fits in `room` starts: the runs that fit
// from the end, then as much of the next one's end as fits
@(private = "file")
tail_start :: proc(s: string, lo, hi: int, matched: []bool, size: u16, room: f32) -> int {
	ts := &gfx.text_system
	left := room
	j := hi
	for j > lo {
		i, hl := run_start(lo, j, matched)
		font := hl ? gfx.Font_Id.Bold : .Body

		w := gfx.text_width(ts, font, size, s[i:j])
		if w > left {
			return i + end_fit(s[i:j], font, size, left)
		}
		left -= w
		j = i
	}
	return lo
}


// Where the longest end of `run` no wider than `room` starts, on a
// character's start (len(run) if none fits)
@(private = "file")
end_fit :: proc(run: string, font: gfx.Font_Id, size: u16, room: f32) -> int {
	starts := make([dynamic]int, 0, len(run), context.temp_allocator)
	for _, i in run {
		append(&starts, i)
	}

	// The first start whose end fits: ends get narrower further in
	ts := &gfx.text_system
	lo, hi := 0, len(starts)
	for lo < hi {
		mid := (lo + hi) / 2
		if gfx.text_width(ts, font, size, run[starts[mid]:]) <= room {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return lo < len(starts) ? starts[lo] : len(run)
}


// How wide highlighted_text draws s[lo:hi]
@(private = "file")
highlighted_width :: proc(s: string, lo, hi: int, matched: []bool, size: u16) -> f32 {
	ts := &gfx.text_system
	w: f32
	for i := lo; i < hi; {
		j, hl := run_end(hi, i, matched)
		w += gfx.text_width(ts, hl ? .Bold : .Body, size, s[i:j])
		i = j
	}
	return w
}


// The end of the run of matched (or unmatched) characters from `i`, and which
@(private = "file")
run_end :: proc(hi, i: int, matched: []bool) -> (end: int, hl: bool) {
	hl = i < len(matched) && matched[i]
	end = i + 1
	for end < hi && (end < len(matched) && matched[end]) == hl {
		end += 1
	}
	return
}


// The start of the run of matched (or unmatched) characters ending at `j`,
// and which
@(private = "file")
run_start :: proc(lo, j: int, matched: []bool) -> (start: int, hl: bool) {
	hl = j - 1 < len(matched) && matched[j - 1]
	start = j - 1
	for start > lo && (start - 1 < len(matched) && matched[start - 1]) == hl {
		start -= 1
	}
	return
}
