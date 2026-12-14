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
// been under them all along.
//
// The search field opens a popup as a browser's address bar does: a panel grows
// out of the field, over the panes, with the field at its top and the files
// that match under it (open and recent ones first, and with no query only
// those, as the finder lists them)


FONT_SIZE_SIDEBAR :: 13

@(private)
TREE_ROW_HEIGHT :: 22
@(private = "file")
TREE_INDENT :: 12 // a level deeper in the tree
@(private = "file")
TREE_CHEVRON :: 16 // a folder's chevron, and the space a file leaves for it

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

// The popup: around the field by POPUP_PAD, its rows under it
@(private = "file")
POPUP_WIDTH :: 460
@(private = "file")
POPUP_PAD :: 4
@(private = "file")
POPUP_ROW_HEIGHT :: 24
@(private = "file")
POPUP_ROWS :: 12 // listed before the rows scroll
@(private = "file")
POPUP_SECONDS :: 0.08 // growing out of the field, about as quick as a menu opens

// The search field above the tree, and its popup
Sidebar_Search :: struct {
	field:    Line_Edit,
	open:     bool,       // the popup shows, and the field has the keys
	search:   Search,     // the files matching the field, while open
	selected: int,        // a row of search.results
	reveal:   bool,       // scroll the selected row into view when next laid out
	clicked:  Maybe(int), // a file (in g.finder.files) clicked in the popup, opened next frame
}


// --- Per frame ---------------------------------------------------------------------

// Before the panes' frames: a file clicked in the popup opens; a press outside
// the popup, or hiding the sidebar, closes it; hiding it drops a rename in it;
// the search takes its next step
sidebar_frame :: proc() {
	s := &g.sidebar_search

	// Clicked in the last frame's popup, whose rows that frame's drawing used
	if file, was_clicked := s.clicked.?; was_clicked {
		s.clicked = nil
		open_file(file)
	}

	pressed := g.mouse_pressed || g.right_pressed
	on_popup := pointer_in(clay.ID("SidebarSearchPopup"))
	if s.open && ((pressed && !on_popup) || !g.sidebar_visible) {
		s.open = false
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


// Find file: the sidebar's search popup while the sidebar shows, its query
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


// Opens the search's popup, giving the field the keys, with the open and
// recent files ranked first
sidebar_search_open :: proc() {
	s := &g.sidebar_search
	if s.open do return

	s.open = true
	s.clicked = nil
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


// Whether the search's popup is over the pointer, as last laid out
search_popup_covers_pointer :: proc() -> bool {
	return search_popup_shown() && pointer_in(clay.ID("SidebarSearchPopup"))
}


@(private = "file")
search_popup_shown :: proc() -> bool {
	return g.sidebar_search.open && g.sidebar_visible
}


// Scores the files again: the query or the index changed
sidebar_search_restart :: proc() {
	s := &g.sidebar_search
	search_restart(&s.search)
	s.selected = 0
}


sidebar_search_destroy :: proc() {
	s := &g.sidebar_search
	line_edit_destroy(&s.field)
	search_destroy(&s.search)
}


// Whether the pointer is on the sidebar while it shows, beside the panes' area
// as last laid out (it eases with the panes: work_area), and not on the
// search's popup over it
pointer_on_sidebar :: proc() -> bool {
	return g.sidebar_visible &&
	       pointer_in(clay.ID("Sidebar")) &&
	       !pointer_in(clay.ID("WorkArea")) &&
	       !search_popup_covers_pointer()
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


// A row of the search's popup, by path as a tree row's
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


// --- Keys --------------------------------------------------------------------------

// Keys while the search's popup is open: the field's own, Up/Down and Page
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
		select_result(s.selected - POPUP_ROWS)
	case sdl.K_PAGEDOWN:
		select_result(min(s.selected + POPUP_ROWS, last))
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


// Selects a row of the popup, to be scrolled into view
@(private = "file")
select_result :: proc(row: int) {
	s := &g.sidebar_search
	s.selected = max(row, 0)
	s.reveal = true
}


// Opens a file of the index as a press on a tree row does (in place of the
// editor in use), and closes the popup
@(private = "file")
open_file :: proc(file: int) {
	if file < 0 || file >= len(g.finder.files) || g.pending != nil {
		return
	}

	defer_action(Open_File(strings.clone(g.finder.files[file])))
	sidebar_search_close()
}


// Empties the search field and closes its popup, giving back the keys (Escape,
// or a file opened)
sidebar_search_close :: proc() {
	s := &g.sidebar_search
	line_edit_clear(&s.field)
	sidebar_search_restart()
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
// the panes. The field is in it while the popup is closed, and at the popup's
// top, over it, while open. A press on it opens the popup
@(private = "file")
search_field :: proc() {
	s := &g.sidebar_search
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
			if !s.open do search_box(in_popup = false)
		}
	}
}


// The field, with a button that empties it over its right end. In the sidebar
// its tooltip has the key that opens it (Find file's)
@(private = "file")
search_box :: proc(in_popup: bool) {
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
		text_field(id, &s.field, "Search files", s.open, look)
		if len(s.field.text) > 0 do clear_button(in_popup)
	}

	if !in_popup do tooltip(id, "Search files", first_chord_label(.Find_File))
}


// Floating over the field: in the sidebar it fades with it on its own, and in
// the popup it is drawn over the popup and clipped to the field
@(private = "file")
clear_button :: proc(in_popup: bool) {
	s := &g.sidebar_search
	box := clay.ElementDeclaration {
		floating = {
			attachTo = .Parent,
			attachment = {element = .RightCenter, parent = .RightCenter},
			offset = {-3, 0},
		},
	}
	if in_popup {
		box.floating.zIndex = POPUP_LAYER + 1
		box.floating.clipTo = .AttachedParent
	} else {
		box.overlayColor = sidebar_fade()
		box.transition = sidebar_fade_transition()
	}

	if clay.UI(clay.ID("SidebarSearchClearBox"))(box) {
		id := clay.ID("SidebarSearchClear")
		if icon_button(id, .Close, 20, 12, "Clear", "Escape") {
			line_edit_clear(&s.field)
			sidebar_search_restart()
		}
	}
}


// The file whose tree row is selected: the focused file's, none while a
// terminal (or nothing) has the keys
tree_selected_file :: proc() -> string {
	e := focused_editor()
	return e != nil ? e.path : ""
}


// The file tree, with dots on files with unsaved changes and the folders they
// are in
@(private = "file")
tree :: proc() {
	files_id := clay.ID("SidebarFiles")
	wheel_scroll_list(files_id)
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
	// it starts
	new_at, new_depth, creating := new_entry_place()
	if creating && g.rename.reveal {
		g.rename.reveal = false
		list_reveal_row(clay.GetScrollContainerData(files_id), new_at, TREE_ROW_HEIGHT)
	}

	// Only the rows in view (and one more) are laid out, with spacers for the
	// rest. Rows count a new entry's, all TREE_ROW_HEIGHT. A row being renamed
	// or a new entry is laid out wherever it is, as its field ends once it
	// isn't declared
	first, last := tree_rows_in_view(files_id, creating)

	if clay.UI(files_id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {bottom = 4},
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
				pressed := tree_row(index, node, selected, changed, files_id)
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


// One explorer row: indent, chevron for directories, name, and a dot for an
// open file with unsaved changes or a folder holding one. Returns true when
// pressed
@(private = "file")
tree_row :: proc(
	index: int,
	node: Node,
	selected, modified: bool,
	list: clay.ElementId,
) -> bool {
	id := tree_row_id(node.path)
	indent := 2 + node.depth * TREE_INDENT

	if list_row(id, selected, TREE_ROW_HEIGHT, u16(indent)) {
		if node.is_dir {
			icon(node.expanded ? .Chevron_Down : .Chevron_Right, gfx.theme.text_dim)
		} else {
			spacer_x(TREE_CHEVRON)
		}

		if renaming(.Tree, node.path) {
			rename_field(FONT_SIZE_SIDEBAR)
		} else {
			name := tree_name(node.name, f32(indent), modified)
			label(name, selected ? gfx.theme.text : gfx.theme.text_dim, FONT_SIZE_SIDEBAR)
			if modified do label(" •", gfx.theme.text_dim, FONT_SIZE_SIDEBAR)
		}
	}

	return clicked(id, list)
}


// A tree row's name, cut with "…" where the sidebar's width ends it (and its
// dot after it)
@(private = "file")
tree_name :: proc(name: string, indent: f32, modified: bool) -> string {
	// The row's inset (list_row) and padding, the chevron and the gap after it
	room := sidebar_width() - 12 - indent - 4 - TREE_CHEVRON - 2

	ts := &gfx.text_system
	if modified {
		room -= gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, " •") + 2
	}

	// Measured widths are kept, so a name that fits costs a lookup
	if gfx.text_width(ts, .Body, FONT_SIZE_SIDEBAR, name) <= room do return name
	return fitted_text(name, max(room, 1), FONT_SIZE_SIDEBAR)
}


// The row a new file or folder is named in, after its folder's contents
@(private = "file")
new_entry_row :: proc(depth: int) {
	indent := u16(2 + depth * TREE_INDENT)
	if list_row(clay.ID("NewEntryRow"), false, TREE_ROW_HEIGHT, indent) {
		if g.rename.create == .Folder {
			icon(.Chevron_Right, gfx.theme.text_dim)
		} else {
			spacer_x(TREE_CHEVRON)
		}
		rename_field(FONT_SIZE_SIDEBAR)
	}
}


// --- The search's popup ------------------------------------------------------------


// The search's popup: a panel grown out of the search field's place in the
// sidebar, over the panes, with the field at its top (its end away from the
// panes where it was) and the files that match under it. Declared after the
// sidebar, as popups are
sidebar_search_popup :: proc() {
	if !search_popup_shown() do return

	g.in_search_popup = true
	defer g.in_search_popup = false

	// As wide as the window leaves room for toward the panes, at least the
	// field's place
	slot_id := clay.ID("SidebarSearchSlot")
	slot, _ := element_rect(slot_id)
	right := sidebar_on_right()
	room := f32(g.window_w) - PANE_GAP - slot.x + POPUP_PAD
	if right do room = slot.x + slot.w + POPUP_PAD - PANE_GAP
	width := max(min(POPUP_WIDTH, room), slot.w + 2 * POPUP_PAD)

	// Its field's corner rests on the field's, the rest over the panes
	floating := clay.FloatingElementConfig {
		attachTo = .ElementWithId,
		parentId = slot_id.id,
		offset   = {-POPUP_PAD, -POPUP_PAD},
		zIndex   = POPUP_LAYER,
	}
	if right {
		floating.attachment = {element = .RightTop, parent = .RightTop}
		floating.offset.x = POPUP_PAD
	}

	// It grows out of the field, and eases as its rows come and go
	grow := transition(clay.TransitionPropertyBoundingBox, duration = POPUP_SECONDS)
	grow.enter.setInitialState = enter_from_field
	popup_start = {slot.w + 2 * POPUP_PAD, FIELD_HEIGHT + 2 * POPUP_PAD}
	popup_from_right = right

	if clay.UI(clay.ID("SidebarSearchPopup"))({
		layout = {
			sizing = {width = clay.SizingFixed(width)},
			padding = clay.PaddingAll(POPUP_PAD),
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(PANE_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		clip = {horizontal = true, vertical = true},
		floating = floating,
		transition = grow,
	}) {
		// Sized to the panel: Clay grows a clipping element's children to their
		// content, so a long path would widen the field past the panel's edge
		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingFixed(width - 2 * POPUP_PAD)},
				layoutDirection = .TopToBottom,
				childGap = POPUP_PAD,
			},
		}) {
			search_box(in_popup = true)
			popup_results()
		}
	}
}


// Where the popup grows from: the field's place, around which it rests
// (popup_start), growing away from the field's corner it shares
@(private = "file")
popup_start: [2]f32
@(private = "file")
popup_from_right: bool


@(private = "file")
enter_from_field :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.boundingBox.width = popup_start.x
	start.boundingBox.height = popup_start.y
	if popup_from_right {
		start.boundingBox.x = target.boundingBox.x + target.boundingBox.width - popup_start.x
	}
	return start
}


// The files that match, open and recent ones marked, or why none is listed
@(private = "file")
popup_results :: proc() {
	s := &g.sidebar_search
	if len(s.search.results) == 0 {
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(POPUP_ROW_HEIGHT)},
				padding = {left = 8},
				childAlignment = {y = .Center},
			},
		}) {
			label(results_message(), gfx.theme.text_faint, FONT_SIZE_SIDEBAR)
		}
		return
	}

	list := clay.ID("SidebarResults")
	wheel_scroll_list(list)
	if s.reveal {
		scroll := clay.GetScrollContainerData(list)
		list_reveal_row(scroll, s.selected, POPUP_ROW_HEIGHT)
		s.reveal = false
	}

	// Only the rows in view (and one more) are laid out, between spacers
	count := len(s.search.results)
	first := 0
	if scroll := clay.GetScrollContainerData(list); scroll.found {
		first = clamp(int(-scroll.scrollPosition.y / POPUP_ROW_HEIGHT), 0, count)
	}
	last := min(first + POPUP_ROWS + 1, count)

	rows := min(count, POPUP_ROWS)
	if clay.UI(list)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(f32(rows) * POPUP_ROW_HEIGHT)},
			layoutDirection = .TopToBottom,
		},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		query := line_edit_string(&s.field)
		rows_gap(first)
		for i in first ..< last {
			m := s.search.results[i]
			rank, ranked, _ := search_file_rank(&s.search, m.index)
			mark := ""
			if ranked {
				mark = rank.open ? "open" : "recent"
			}

			path := g.finder.files[m.index]
			shown := finder_display_path(m.index)
			if popup_row(path, shown, query, mark, i == s.selected, list) {
				s.clicked = m.index
			}
		}
		rows_gap(count - last)
	}
}


// Room for rows of the popup not laid out
@(private = "file")
rows_gap :: proc(rows: int) {
	if rows <= 0 do return

	height := f32(rows) * POPUP_ROW_HEIGHT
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


// A file: its name, then its folder, with the matched characters highlighted,
// and "open" or "recent" (`mark`) at the right. Its text lines up with the
// field's. Returns true when clicked
@(private = "file")
popup_row :: proc(
	path, shown, query, mark: string,
	selected: bool,
	list: clay.ElementId,
) -> bool {
	id := search_row_id(path)
	background: clay.Color
	if selected {
		background = gfx.theme.selected
	} else if pointer_in(id) && ui_interactive() {
		background = gfx.theme.hover
	}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(POPUP_ROW_HEIGHT)},
			padding = {left = 8, right = 8},
			childAlignment = {y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(5),
	}) {
		// Cut off before the mark
		if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow()}, childAlignment = {y = .Center}},
			clip = row_clip(),
		}) {
			slash := strings.last_index_any(shown, "/\\")
			matched := fuzzy.positions(query, shown, context.temp_allocator)

			name := selected ? gfx.theme.text_bright : gfx.theme.text
			end := len(shown)
			highlighted_text(shown, slash + 1, end, matched, name, .Body, FONT_SIZE_SIDEBAR)

			if slash > 0 {
				folder := gfx.theme.text_dim
				spacer_x(8)
				highlighted_text(shown, 0, slash, matched, folder, .Body, FONT_SIZE_SMALL)
			}
		}

		if mark != "" {
			spacer_x(8)
			label(mark, gfx.theme.text_faint, FONT_SIZE_SMALL)
		}
	}
	return clicked(id, list)
}
