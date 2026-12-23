package editor

// The settings window's page (settings_ui.odin has its state and keys): on the
// left the search field and the categories (the sections of settings.toml); on
// the right the chosen category's settings, or while searching what matches in
// every category, under each category's name, the category scrolled to being
// the one chosen. A language server's page shows in place of the settings, the
// categories staying beside it.
//
// One set of sizes below spaces the whole window: every row has the same
// padding, every control the same height and radius, and a row's control sits
// at its right in a column of one width, so controls line up and descriptions
// wrap at one width. In a narrow window the categories show as icons (the
// search field moving over the settings), and rows put their control under
// their text; so does a keybinding whose chips don't fit beside its name.
//
// `items` lists the rows of what the list shows, laid out or not, for the
// keys. Only the keybindings in view are laid out: they are most of the rows,
// and their heights are known from their text's widths, so where they start
// says which are in view. The other categories are short

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"


// --- Sizes -------------------------------------------------------------------------

SETTINGS_WIDTH  :: 760 // the widest that keeps rows' controls beside their text
SETTINGS_MARGIN :: 48  // above and below the room the panel is centered in
SETTINGS_SIDES  :: 16  // beside it, at the least
SETTINGS_SHARE  :: 0.8 // of that room the panel takes, each way

SETTINGS_PAD    :: 16  // inside the panel, above and below, and beside the categories
CONTENT_PAD     :: 24  // beside the settings
CLOSE_INSET     :: 8   // the close button from the panel's top and right edges
HEADER_HEIGHT   :: 32  // the title, the search field, the scope switch
HEADER_GAP      :: 12  // under the title and the search field
HEADER_FONT     :: 16

// The header's controls end where the rows' controls do, clear of the close
// button in the corner
HEADER_RIGHT :: SCROLLBAR_GUTTER + ROW_PAD_X

NAV_WIDTH       :: 212 // the categories' column
NAV_RAIL_WIDTH  :: 60  // as icons, in a narrow window
NAV_RAIL_BELOW  :: 640 // the panel's width under which the categories are icons
NAV_ROW_HEIGHT  :: 32
NAV_ICON_SIZE   :: 16

ROW_PAD_X       :: 12 // inside a row
ROW_PAD_Y       :: 8
ROW_GAP         :: 2  // between rows
ROW_RADIUS      :: 6
TEXT_GAP        :: 2  // between a row's name, description and detail line
GROUP_GAP       :: 18 // above a heading in the list
HEADING_GAP     :: 6  // under it

CONTROL_WIDTH     :: 232 // the column each row's control is in, at the row's right
CONTROL_HEIGHT    :: 28
CONTROL_GAP       :: 24  // between a row's text and its control
CONTROL_SPACING   :: 6   // between controls side by side
CONTROL_RADIUS    :: 5
CONTROL_FONT_SIZE :: 13
TEXT_MIN_WIDTH    :: 200 // a row's text narrower than this puts its control under it
TEXT_SLACK        :: 2   // a measured width's margin over Clay's (which measures each word)

// The key hints: each its keys in a pill, then what they do
HINT_GAP          :: 16  // between hints
HINT_KEY_GAP      :: 6   // between a hint's pill and its words
HINT_PILL_HEIGHT  :: 22
HINT_PILL_PAD     :: 8   // beside the keys in their pill
HINT_PILL_RADIUS  :: 5

// The least a row is: its control and padding
ROW_MIN_HEIGHT :: CONTROL_HEIGHT + 2 * ROW_PAD_Y

// Keybinding rows laid out past each end of the list's view
@(private = "file")
BINDINGS_OVERSCAN :: 2

// Each category's icon
@(private = "file")
CATEGORY_ICONS := [Section]gfx.Icon {
	.General          = .Settings,
	.Appearance       = .Palette,
	.Editing          = .Pencil,
	.Scrolling        = .Mouse,
	.Markdown         = .File_Text,
	.Terminal         = .Terminal,
	.Completions      = .Text_Cursor,
	.Language_Servers = .Code,
	.Plugins          = .Puzzle,
	.Permissions      = .Shield,
	.Keybindings      = .Keyboard,
	.Advanced         = .Sliders,
}

// Where the keybindings' rows were laid out: the view they were in (see
// view_key) and the list's scroll then. Their element's place in last frame's
// layout says where they start
Bindings_Place :: struct {
	view:   u64,
	scroll: f32,
}


// The panel: centered below the caption strip, a share of the room the window
// leaves, no wider than SETTINGS_WIDTH. A narrow window's panel stays wide
// enough to list the categories by name where the room allows it
settings_rect :: proc() -> gfx.Rect {
	room_w := f32(g.window_w) - 2 * SETTINGS_SIDES
	room_h := f32(g.window_h) - 2 * SETTINGS_MARGIN

	named := min(room_w, NAV_RAIL_BELOW)
	w := min(SETTINGS_WIDTH, max(room_w * SETTINGS_SHARE, named))
	h := max(room_h * SETTINGS_SHARE, 200)

	// modal_at places it on whole pixels
	x := math.floor((f32(g.window_w) - w) / 2)
	y := math.floor(SETTINGS_MARGIN + max(room_h - h, 0) / 2)
	return {x, y, w, h}
}


// The categories at the left, then the settings or a server's page
settings_page :: proc(width, height: f32) {
	w := &g.settings_window
	if w.show_user {
		w.show_user = false
		set_scope(.User)
	}
	refresh_items()

	// A new size shows the chosen category again
	resized := w.page_size != {width, height}
	if resized {
		w.page_size = {width, height}
		w.nav_reveal = true
	}

	rail := width < NAV_RAIL_BELOW
	nav_width: f32 = rail ? NAV_RAIL_WIDTH : NAV_WIDTH
	content_width := width - nav_width - 1

	if clay.UI(clay.ID("SettingsPage"))({
		backgroundColor = gfx.theme.panel,
		overlayColor = clear_overlay(gfx.theme.panel),
		cornerRadius = clay.CornerRadiusAll(8),
		transition = transition({.OverlayColor}, enter = .Fade),
		layout = {sizing = {clay.SizingFixed(width), clay.SizingFixed(height)}},
	}) {
		settings_nav(nav_width, height, rail, resized)

		// The line between the two
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(1), clay.SizingGrow()}},
			backgroundColor = gfx.theme.border,
		}) {}

		if w.server_page != "" {
			server_page(content_width)
		} else {
			settings_content(content_width, rail)
		}
		close_button()
	}
}


// --- Rows listed -------------------------------------------------------------------

// Lists the rows the list shows: the category's, or while searching those that
// match in every category (counted for each). The focused row stays focused
// where it moves to, or the first row is, if it went
@(private)
refresh_items :: proc() {
	w := &g.settings_window
	query := settings_query()
	servers := server_rows()

	focused: Setting_Item
	if w.zone == .Rows && w.focus >= 0 && w.focus < len(w.items) {
		focused = w.items[w.focus]
	}

	clear(&w.items)
	w.counts = {}
	for section in Section {
		shown := query != "" || section == w.category
		if !shown do continue

		before := len(w.items)
		section_items(section, query, servers)
		w.counts[section] = len(w.items) - before
	}

	// In Project scope, a category with nothing a project sets says so
	if query == "" && w.scope == .Project && len(w.items) == 0 {
		append(&w.items, Show_User_Item{})
	}

	if w.zone != .Rows do return
	w.focus = -1
	for item, i in w.items {
		if item == focused {
			w.focus = i
			break
		}
	}
	switch {
	case w.focus >= 0:     // still listed
	case len(w.items) > 0: focus_row(0)
	case:                  focus_search()
	}
}


// The search in lower case (temp)
@(private)
settings_query :: proc() -> string {
	search := line_edit_string(&g.settings_window.search)
	return strings.to_lower(search, context.temp_allocator)
}


// A section's rows in the scope shown that match a lower-case query: its
// settings, then its servers, plugins or commands
@(private = "file")
section_items :: proc(section: Section, query: string, servers: []Server_Row) {
	w := &g.settings_window
	key := SECTION_KEYS[section]
	title := SECTION_TITLES[section]

	for info, x in SETTINGS {
		listed := info.section == section && info.name != "" && in_scope(x)
		if !listed do continue

		group := setting_group(x)
		if matches(query, key, title, info.name, info.keywords, group) {
			append(&w.items, x)
		}
	}
	if w.scope != .User do return // the rest is the user's only

	#partial switch section {
	case .Language_Servers:
		for row, i in servers {
			if server_row_matches(row, query) do append(&w.items, Server_Item(i))
		}
		if matches(query, ADD_SERVER_TERMS) do append(&w.items, Add_Server_Item{})

	case .Plugins:
		for f, i in plugin_host.catalog {
			if plugin_matches(f, query) do append(&w.items, Plugin_Item(i))
		}

	case .Keybindings:
		for info, cmd in COMMANDS {
			if query == "" {
				append(&w.items, cmd)
				continue
			}

			bound := bindings_label(g.settings.bindings[cmd], " ")
			if matches(query, key, info.name, bound) do append(&w.items, cmd)
		}
	}
}


// The group a setting is in, under its subheading in the window: the heading
// of the nearest setting of its section, before it or it, that has one
@(private)
setting_group :: proc(x: Setting) -> string {
	section := SETTINGS[x].section
	for s := int(x); s >= 0; s -= 1 {
		info := SETTINGS[Setting(s)]
		if info.section == section && info.heading != "" {
			return info.heading
		}
	}
	return ""
}


// Whether a lower-case query is in one of the parts (any case)
@(private)
matches :: proc(query: string, parts: ..string) -> bool {
	if query == "" do return true

	for p in parts {
		if strings.contains(strings.to_lower(p, context.temp_allocator), query) {
			return true
		}
	}
	return false
}


// What the list shows, as a number: the scope, the category or the search,
// and how rows are laid out
@(private = "file")
view_key :: proc() -> u64 {
	w := &g.settings_window
	query := settings_query()
	category := query == "" ? int(w.category) : -1

	text := fmt.tprintf("%v|%d|%v|%s", w.scope, category, w.stacked, query)
	return hash.fnv64a(transmute([]u8)text)
}


// --- Categories --------------------------------------------------------------------

// The search field (here unless the categories are icons) and the categories,
// which scroll in a short window. The first category is level with the first
// row of settings: above it is as much as above the settings (the header's
// rows, beside the search field or the room it leaves). `resized`: last
// frame's layout, which shows whether the chosen category is in view, was at
// another size
@(private = "file")
settings_nav :: proc(width, height: f32, rail, resized: bool) {
	w := &g.settings_window
	pad: u16 = rail ? 10 : SETTINGS_PAD
	header_rows := rail && w.server_page == "" ? 2 : 1
	header := f32(header_rows) * HEADER_HEIGHT + f32(header_rows - 1) * HEADER_GAP

	if clay.UI(clay.ID("SettingsNav"))({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {left = pad, right = pad, top = SETTINGS_PAD, bottom = SETTINGS_PAD},
			childGap = HEADER_GAP,
		},
	}) {
		if rail {
			if clay.UI()({layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(header)}}}) {}
		} else {
			search_field()
		}

		// The categories, with room for a scroll bar only when they scroll
		above := 2 * SETTINGS_PAD + header + HEADER_GAP
		rows := f32(len(Section)) * (NAV_ROW_HEIGHT + ROW_GAP)
		scrolls := rows > height - above

		// The chosen one into view, once it is laid out at this size
		list := clay.ID("SettingsNavList")
		if w.nav_reveal && scroll_into_view(list, category_row_id(w.category)) && !resized {
			w.nav_reveal = false
		}

		if clay.UI(list)({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingGrow()},
				layoutDirection = .TopToBottom,
				padding = {right = scrolls ? SCROLLBAR_GUTTER : 0},
				childGap = ROW_GAP,
			},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			for section in Section do category_row(section, rail, list)
		}
		list_scrollbar(list, &w.nav_drag, POPUP_LAYER)
	}
}


@(private)
category_row_id :: proc(section: Section) -> clay.ElementId {
	return clay.ID("SettingsCategory", u32(section))
}


// A category: its icon and name, chosen, hovered or dimmed. While searching it
// says how many of its rows match, and is dimmed with none; in Project scope
// it is dimmed with nothing a project sets
@(private = "file")
category_row :: proc(section: Section, rail: bool, list: clay.ElementId) {
	w := &g.settings_window
	id := category_row_id(section)
	searching := len(w.search.text) > 0
	count := w.counts[section]

	dimmed := searching ? count == 0 : !category_in_scope(section)
	chosen := w.category == section && !(searching && count == 0)
	ring := chosen && w.zone == .Categories && w.nav_ring

	if clicked(id, list) {
		choose_category(section)
		focus_categories(ring = false)
	}

	background: clay.Color
	if chosen {
		background = gfx.theme.selected
	} else if pointer_in(id) && pointer_in(list) && ui_interactive() {
		background = gfx.theme.hover
	}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(NAV_ROW_HEIGHT)},
			padding = {left = rail ? 0 : 10, right = rail ? 0 : 10},
			childGap = 10,
			childAlignment = {x = rail ? .Center : .Left, y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(ROW_RADIUS),
		border = {
			color = ring ? gfx.theme.accent : {},
			width = ring ? clay.BorderOutside(1) : {},
		},
	}) {
		icon_color := gfx.theme.text_dim
		text_color := gfx.theme.text
		switch {
		case chosen:
			icon_color = gfx.theme.accent_text
			text_color = gfx.theme.text_bright
		case dimmed:
			icon_color = gfx.theme.text_faint
			text_color = gfx.theme.text_faint
		}

		icon(CATEGORY_ICONS[section], icon_color, NAV_ICON_SIZE)
		if !rail {
			label(SECTION_TITLES[section], text_color)
			if searching && count > 0 {
				push_right()
				label(fmt.tprintf("%d", count), gfx.theme.text_dim, FONT_SIZE_SMALL)
			}
		}
	}
	if rail do tooltip(id, SECTION_TITLES[section])
}


// Whether a category has rows in the scope shown (a project sets no keybindings
// or plugins)
@(private)
category_in_scope :: proc(section: Section) -> bool {
	if g.settings_window.scope == .User do return true

	for info, x in SETTINGS {
		if info.section == section && info.name != "" && in_scope(x) {
			return true
		}
	}
	return false
}


// --- The settings ------------------------------------------------------------------

// The category's name (or the search field, with the categories as icons) with
// the scope switch, then its rows, then the keys and the scope's buttons
@(private = "file")
settings_content :: proc(width: f32, rail: bool) {
	w := &g.settings_window

	if clay.UI(clay.ID("SettingsContent"))({layout = page_column(width)}) {
		// The category's name and the scope switch; with the categories as
		// icons, the search field, and the name under it
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(HEADER_HEIGHT)},
				padding = {right = HEADER_RIGHT},
				childAlignment = {y = .Center},
				childGap = HEADER_GAP,
			},
		}) {
			if rail {
				search_field()
			} else {
				content_title()
			}
			scope_switch()
		}
		if rail {
			if clay.UI()({
				layout = {
					sizing = {clay.SizingGrow(), clay.SizingFixed(HEADER_HEIGHT)},
					childAlignment = {y = .Center},
				},
			}) {
				content_title()
			}
		}

		problem := w.scope == .User ? g.settings.error : g.settings.project_error
		if problem != "" do error_banner(problem)

		settings_list(width - 2 * CONTENT_PAD)
		settings_footer()
	}
}


// A page's column: the settings beside the categories, or a server's page
@(private)
page_column :: proc(width: f32) -> clay.LayoutConfig {
	return {
		sizing = {clay.SizingFixed(width), clay.SizingGrow()},
		layoutDirection = .TopToBottom,
		padding = {
			left = CONTENT_PAD,
			right = CONTENT_PAD,
			top = SETTINGS_PAD,
			bottom = SETTINGS_PAD,
		},
		childGap = HEADER_GAP,
	}
}


// A page's rows, scrolled to `offset`, with room for the scroll bar
@(private)
page_list :: proc(offset: clay.Vector2) -> clay.ElementDeclaration {
	return {
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {right = SCROLLBAR_GUTTER},
			childGap = ROW_GAP,
		},
		clip = {vertical = true, childOffset = offset},
	}
}


// The category's name, or how many rows the search found
@(private = "file")
content_title :: proc() {
	w := &g.settings_window
	title := SECTION_TITLES[w.category]
	if len(w.search.text) > 0 {
		switch n := len(w.items); n {
		case 0:  title = "No results"
		case 1:  title = "1 result"
		case:    title = fmt.tprintf("%d results", n)
		}
	}

	if clay.UI()({
		layout = {sizing = {width = clay.SizingGrow()}},
		clip = row_clip(),
	}) {
		label(title, gfx.theme.text_bright, HEADER_FONT, .SemiBold)
	}
}


// A button among the settings' controls: bordered, as tall as the others.
// `within` is the scroll area it sits in, if any
@(private)
control_button :: proc(
	id: clay.ElementId,
	text: string,
	tip := "",
	shortcut := "",
	within := clay.ElementId{},
) -> bool {
	if clay.UI(id)({
		layout = {
			sizing = {height = clay.SizingFixed(CONTROL_HEIGHT)},
			padding = {left = ROW_PAD_X, right = ROW_PAD_X},
			childAlignment = {y = .Center},
		},
		backgroundColor = clay.Hovered() ? gfx.theme.hover : gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		label(text, gfx.theme.text, CONTROL_FONT_SIZE)
	}

	if tip != "" do tooltip(id, tip, shortcut)
	return clicked(id, within)
}


// The close button, in the panel's top right corner over either page. It
// floats, so the page's fade doesn't reach it: it fades in as the page does
@(private = "file")
close_button :: proc() {
	if clay.UI(clay.ID("SettingsCorner"))({
		floating = {
			attachTo = .Parent,
			attachment = {element = .RightTop, parent = .RightTop},
			offset = {-CLOSE_INSET, CLOSE_INSET},
			zIndex = POPUP_LAYER + 1,
			clipTo = .AttachedParent,
		},
		backgroundColor = gfx.theme.panel,
		overlayColor = clear_overlay(gfx.theme.panel),
		transition = transition({.OverlayColor}, enter = .Fade),
	}) {
		id := clay.ID("SettingsClose")
		if icon_button(id, .Close, CONTROL_HEIGHT, 18, "Close", "Esc") {
			settings_window_toggle()
		}
	}
}


// User or Project: whose settings the window shows. The project's name is in
// the tooltip of its side
@(private = "file")
scope_switch :: proc() {
	w := &g.settings_window
	choice, changed := segmented(SCOPE_SWITCH_ID, {"User", "Project"}, int(w.scope))
	if changed do set_scope(Settings_Scope(choice))

	name := folder_name(g.project.root)
	tooltip(scope_switch_side(.Project), fmt.tprintf("Settings for %s only, over yours", name))
}


@(private = "file")
search_field :: proc() {
	w := &g.settings_window
	id := clay.ID("SettingsSearch")
	if clicked(id) {
		if w.server_page != "" do close_server_page()
		focus_search()
		w.recording = nil
		finish_text_edit(commit = true)
	}

	// A server's page takes every key (server_page_handle_event)
	typing := w.recording == nil && w.editing == nil && w.server_page == ""
	focused := typing && w.zone == .Search
	look := Field_Look{height = HEADER_HEIGHT, holder = .Settings}
	text_field(id, &w.search, "Search settings", focused, look)
}


@(private = "file")
error_banner :: proc(msg: string) {
	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = clay.PaddingAll(10),
		},
		backgroundColor = gfx.theme.hover,
		cornerRadius = clay.CornerRadiusAll(ROW_RADIUS),
		border = {color = gfx.theme.error, width = {left = 3}},
	}) {
		paragraph(msg)
	}
}


// The rows, scrolling. Back from a server's page or a picker's list (Clay
// forgets a scroll container not declared for a frame) the list is laid out
// where it was from its first frame; another category or search shows from
// its top
@(private = "file")
settings_list :: proc(width: f32) {
	w := &g.settings_window
	list := clay.ID("SettingsList")
	w.row_room = width - SCROLLBAR_GUTTER - 2 * ROW_PAD_X
	w.stacked = w.row_room - CONTROL_WIDTH - CONTROL_GAP < TEXT_MIN_WIDTH

	// Moves asked for, on last frame's layout; while searching, a scroll by
	// the user chooses the category scrolled to
	data := clay.GetScrollContainerData(list)
	returning := !data.found
	if !returning && !w.list_top {
		if data.scrollPosition.y != w.list_laid do follow_scroll(list, data)
		reveal_group(list, data)
		reveal_focused(list, data)
	}

	offset: f32
	switch {
	case w.list_top: offset = 0
	case returning:  offset = w.list_scroll
	case:            offset = data.scrollPosition.y
	}

	if clay.UI(list)(page_list({0, offset})) {
		list_rows(list, offset)
	}

	// Where it is, or where it was put
	if scroll := clay.GetScrollContainerData(list); scroll.found {
		if returning || w.list_top {
			scroll.scrollPosition.y = offset
		}
		w.list_scroll = scroll.scrollPosition.y
	}
	w.list_top = false
	w.list_laid = offset
	list_scrollbar(list, &w.scrollbar_drag, POPUP_LAYER)
}


// Each row of `items`, after the headings over them: in the search results
// each category's name, and in a category its settings' and servers' groups
@(private = "file")
list_rows :: proc(list: clay.ElementId, offset: f32) {
	w := &g.settings_window
	if len(w.items) == 0 {
		empty_list()
		return
	}

	searching := len(w.search.text) > 0
	servers := server_rows()
	group := ""
	for i := 0; i < len(w.items); {
		item := w.items[i]
		first := i == 0
		under_heading := first // nothing above it, or a heading

		// A category's name over its results
		section := item_section(item)
		if searching && (first || section != item_section(w.items[i - 1])) {
			category_heading(section, first)
			group = ""
			under_heading = true
		}

		// A group's name over its first row
		heading := ""
		#partial switch x in item {
		case Setting:     heading = setting_group(x)
		case Server_Item: heading = servers[x].group
		}
		if heading != "" && heading != group {
			group_heading(heading, i, under_heading)
		}
		group = heading

		#partial switch x in item {
		case Command:
			// The keybindings, which are together
			i += binding_rows(i, list, offset)
			continue

		case Setting:
			detail, color := setting_detail(x)
			info := SETTINGS[x]
			look := Row_Look{detail = detail, detail_color = color}
			if setting_row(x, info.name, info.description, list, look) {
				setting_control(x)
			}

		case Server_Item:
			server_row(servers[x], int(x), list)

		case Add_Server_Item:
			add_server_row(list)

		case Plugin_Item:
			plugin_row(plugin_host.catalog[x], x, list)

		case Show_User_Item:
			show_user_row(list)
		}
		i += 1
	}
}


@(private = "file")
is_command :: proc(item: Setting_Item) -> bool {
	_, ok := item.(Command)
	return ok
}


// Nothing matches the search
@(private = "file")
empty_list :: proc() {
	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = ROW_PAD_X, right = ROW_PAD_X, top = ROW_PAD_Y},
		},
	}) {
		paragraph("No settings match your search", gfx.theme.text_dim)
	}
}


// In Project scope, a category with nothing a project sets: it says so, with
// a button to the user's settings (applied next frame, as it replaces the rows)
@(private = "file")
show_user_row :: proc(list: clay.ElementId) {
	w := &g.settings_window
	title := SECTION_TITLES[w.category]
	note := fmt.tprintf("%s apply to every project: they are set in your own settings.", title)

	if setting_row(Show_User_Item{}, "", note, list) {
		id := clay.ID("SettingsShowUser")
		if control_button(id, "Show your settings", within = list) {
			w.show_user = true
		}
	}
}


// A category's name over its search results, which a chosen category's
// results scroll to
@(private = "file")
category_heading :: proc(section: Section, first: bool) {
	if clay.UI(clay.ID("SettingsGroup", u32(section)))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = ROW_PAD_X, top = first ? 0 : GROUP_GAP, bottom = HEADING_GAP},
			childGap = 8,
			childAlignment = {y = .Center},
		},
	}) {
		icon(CATEGORY_ICONS[section], gfx.theme.text_dim, NAV_ICON_SIZE)
		label(SECTION_TITLES[section], gfx.theme.text_bright, FONT_SIZE_UI, .SemiBold)
	}
}


// A group's name in a category, over items[i]: the editor font's settings, a
// language's servers. No gap above it right under another heading
@(private = "file")
group_heading :: proc(text: string, i: int, under_heading: bool) {
	top: u16 = under_heading ? 0 : GROUP_GAP
	if clay.UI(clay.ID("SettingsSubheading", u32(i)))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = ROW_PAD_X, top = top, bottom = HEADING_GAP},
		},
	}) {
		upper := strings.to_upper(text, context.temp_allocator)
		label(upper, gfx.theme.text_dim, FONT_SIZE_SMALL, .Bold)
	}
}


// --- Rows --------------------------------------------------------------------------

// How a row looks beyond its name and description: a line under them, dim
// unless given a color, after a dot of `mark`'s color if any; a fixed height;
// a control as wide as it is rather than the controls' column, or under the
// text however wide the row is; a chevron after the name, for a row whose
// text opens a page
Row_Look :: struct {
	detail:       string,
	detail_color: clay.Color,
	mark:         clay.Color,
	clip_detail:  bool, // cut off where the row ends rather than wrapped (a path can't wrap)
	height:       f32,  // 0: as tall as it is
	wide_control: bool,
	stack:        bool,
	chevron:      bool,
}


// One row: name, description and detail line on the left, its control (the
// caller's) in the controls' column on the right, or under them in a narrow
// window. A click moves the keys to it; the focus ring shows only when the
// keys did. Use as: if setting_row(...) { control }
@(private, deferred_none = close_row)
setting_row :: proc(
	item: Setting_Item,
	name, description: string,
	list: clay.ElementId,
	look := Row_Look{},
) -> bool {
	w := &g.settings_window
	index := w.focus
	if index < 0 || index >= len(w.items) || w.items[index] != item {
		index = item_listed(item)
	}
	focused := w.zone == .Rows && index >= 0 && index == w.focus
	ring := focused && w.row_ring

	id := item_row_id(item)
	if clicked(id, list) && index >= 0 {
		focus_row(index, ring = false)
		w.reveal = 0 // it was in view
	}

	stacked := w.stacked || look.stack
	height := clay.SizingFit({min = ROW_MIN_HEIGHT})
	if look.height > 0 do height = clay.SizingFixed(look.height)

	clay._OpenElementWithId(id)
	clay.ConfigureOpenElement({
		layout = {
			sizing = {clay.SizingGrow(), height},
			padding = {left = ROW_PAD_X, right = ROW_PAD_X, top = ROW_PAD_Y, bottom = ROW_PAD_Y},
			layoutDirection = stacked ? .TopToBottom : .LeftToRight,
			childAlignment = {y = .Center},
			childGap = stacked ? 2 * TEXT_GAP : CONTROL_GAP,
		},
		backgroundColor = focused || clay.Hovered() ? gfx.theme.hover : {},
		cornerRadius = clay.CornerRadiusAll(ROW_RADIUS),
		border = {
			color = ring ? gfx.theme.accent : {},
			width = ring ? clay.BorderOutside(1) : {},
		},
	})

	// Name, description, and the detail line
	if clay.UI(item_text_id(item))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			childGap = TEXT_GAP,
		},
	}) {
		if name != "" do row_name(name, look.chevron)
		if description != "" do paragraph(description, gfx.theme.text_dim)
		if look.detail != "" {
			color := look.detail_color.a > 0 ? look.detail_color : gfx.theme.text_dim
			detail_line(look.detail, color, look.mark, look.clip_detail)
		}
	}

	// The control's column, which the caller fills
	control_width := clay.SizingFixed(CONTROL_WIDTH)
	if look.wide_control do control_width = clay.SizingFit()
	if stacked do control_width = clay.SizingGrow()

	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {
			sizing = {width = control_width},
			childGap = CONTROL_SPACING,
			childAlignment = {x = stacked ? .Left : .Right, y = .Center},
		},
	})
	return true
}


// A row's name, and its chevron if it has one
@(private = "file")
row_name :: proc(name: string, chevron: bool) {
	if !chevron {
		label(name, gfx.theme.text)
		return
	}

	if clay.UI()({layout = {childGap = 4, childAlignment = {y = .Center}}}) {
		label(name, gfx.theme.text)
		icon(.Chevron_Right, gfx.theme.text_dim, 14)
	}
}


// Small text under a row's name, after a dot of `mark`'s color if any:
// wrapped, or `clipped` where the row ends (its width doesn't widen what
// holds it)
@(private = "file")
detail_line :: proc(text: string, color, mark: clay.Color, clipped: bool) {
	if clay.UI()({
		layout = {sizing = {width = clay.SizingGrow()}, childGap = 6},
		clip = clipped ? row_clip() : {},
	}) {
		state_mark(mark)

		config := text_config(color, FONT_SIZE_SMALL)
		config.lineHeight = PARAGRAPH_LINE_HEIGHT
		config.wrapMode = clipped ? .None : .Words
		clay.TextDynamic(text, config)
	}
}


// A line under a setting, or "" (temp): where the project sets it, else how
// things stand for it. No color is the row's default
@(private = "file")
setting_detail :: proc(x: Setting) -> (detail: string, color: clay.Color) {
	if note, note_color := scope_note(x); note != "" {
		return note, note_color
	}

	#partial switch x {
	case .Terminal_Backend: return persist_status_note(), {}
	}
	return "", {}
}


// The keybindings, which are together in `items`, and where each row starts
@(private = "file")
Bindings_Run :: struct {
	start, n: int,   // items[start:][:n]
	tops:     []f32, // from the run's top, each row's and then the run's end (temp)
}


// The run of keybindings that starts at items[start]
@(private = "file")
bindings_run :: proc(start: int) -> Bindings_Run {
	w := &g.settings_window
	r := Bindings_Run{start = start}
	for start + r.n < len(w.items) && is_command(w.items[start + r.n]) {
		r.n += 1
	}

	r.tops = make([]f32, r.n + 1, context.temp_allocator)
	for k in 0 ..< r.n {
		cmd := w.items[start + k].(Command)
		r.tops[k + 1] = r.tops[k] + binding_row_height(cmd) + ROW_GAP
	}
	return r
}


// The rows of a run between two places in it, as k in first ..< last
@(private = "file")
run_rows_between :: proc(r: Bindings_Run, from, to: f32) -> (first, last: int) {
	first = r.n
	for k in 0 ..< r.n {
		if r.tops[k + 1] > from {
			first = k
			break
		}
	}

	last = first
	for last < r.n && r.tops[last] < to {
		last += 1
	}
	return
}


// A keybinding's row: its name, and the note's line if it has one, beside its
// controls, or above their lines
@(private = "file")
binding_row_height :: proc(cmd: Command) -> f32 {
	text: f32 = UI_LINE_HEIGHT
	if row_note(cmd) != "" do text += TEXT_GAP + PARAGRAPH_LINE_HEIGHT

	content := max(text, CONTROL_HEIGHT)
	if binding_stacked(cmd) {
		lines := f32(binding_line_count(cmd))
		controls := lines * CONTROL_HEIGHT + (lines - 1) * CONTROL_SPACING
		content = text + 2 * TEXT_GAP + controls
	}
	return content + 2 * ROW_PAD_Y
}


// Whether a keybinding's controls go under its name: in a narrow window, or
// when they don't fit beside its name (or its note), whose text they would
// cover
@(private)
binding_stacked :: proc(cmd: Command) -> bool {
	w := &g.settings_window
	if w.stacked do return true

	ts := &gfx.text_system
	text := gfx.text_width(ts, .Body, FONT_SIZE_UI, COMMANDS[cmd].name)
	if note := row_note(cmd); note != "" {
		text = max(text, gfx.text_width(ts, .Body, FONT_SIZE_SMALL, note))
	}

	beside := text + TEXT_SLACK + CONTROL_GAP + binding_controls_width(cmd)
	return beside > w.row_room
}


// What adding a binding did, if this keybinding's row says it, or ""
@(private = "file")
row_note :: proc(cmd: Command) -> string {
	w := &g.settings_window
	return cmd == w.bind_note_for ? w.bind_note : ""
}


// The keybindings from items[start]: only those in view, from where they
// started last frame (all of them when that isn't known), between spacers as
// tall as the rest. Returns how many there are
@(private = "file")
binding_rows :: proc(start: int, list: clay.ElementId, offset: f32) -> int {
	w := &g.settings_window
	r := bindings_run(start)
	key := view_key()

	// The rows in view. Where they start is known from last frame's layout of
	// this view; a new view shows from the list's top, where at most a
	// screenful of them can show
	l, _ := element_rect(list)
	view := l.h > 0 ? l.h : f32(g.window_h)
	first, last := 0, r.n
	top, known := bindings_top(key, start)
	switch {
	case known:
		first, last = run_rows_between(r, -offset - top, -offset - top + view)
	case offset == 0:
		first, last = run_rows_between(r, 0, view)
	}
	first = max(first - BINDINGS_OVERSCAN, 0)
	last = min(last + BINDINGS_OVERSCAN, r.n)
	w.bindings_at = {view = key, scroll = offset}

	if clay.UI(clay.ID("SettingsBindings"))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			childGap = ROW_GAP,
		},
	}) {
		bindings_spacer(r.tops[first])
		for k in first ..< last {
			keybinding_row(w.items[start + k].(Command), list)
		}
		bindings_spacer(r.tops[r.n] - r.tops[last])
	}
	return r.n
}


// Where the keybindings, from items[start], start in the list's content: at
// its top when they are first in a category, else from last frame's layout of
// the same view
@(private = "file")
bindings_top :: proc(key: u64, start: int) -> (top: f32, known: bool) {
	w := &g.settings_window
	if start == 0 && len(w.search.text) == 0 {
		return 0, true
	}

	r, run_ok := element_rect(clay.ID("SettingsBindings"))
	l, list_ok := element_rect(clay.ID("SettingsList"))
	if !run_ok || !list_ok || w.bindings_at.view != key {
		return
	}
	return r.y - l.y - w.bindings_at.scroll, true
}


// Room for keybinding rows not laid out, `height` with the gap after them, which
// the run puts after the spacer
@(private = "file")
bindings_spacer :: proc(height: f32) {
	if height <= 0 do return

	sizing := clay.Sizing{clay.SizingGrow(), clay.SizingFixed(height - ROW_GAP)}
	if clay.UI()({layout = {sizing = sizing}}) {}
}


// A command's row: its name, and what adding its last binding did; its chips,
// under them if they don't fit beside them. The note's line is cut off where
// the row ends, so the row's height stays what its run says
@(private = "file")
keybinding_row :: proc(cmd: Command, list: clay.ElementId) {
	// The note copied: a click in the row may replace it
	note := strings.clone(row_note(cmd), context.temp_allocator)
	stacked := binding_stacked(cmd)

	look := Row_Look {
		detail       = note,
		clip_detail  = true,
		height       = binding_row_height(cmd),
		wide_control = true,
		stack        = stacked,
	}
	if setting_row(cmd, COMMANDS[cmd].name, "", list, look) {
		keybinding_control(cmd, list, stacked)
	}
}


// --- Scrolling to a row ------------------------------------------------------------

// A row's place in the list's content
@(private = "file")
Row_Place :: struct {
	y, h:  f32,
	known: bool,
}


// Every row's place in the list's content, from last frame's layout: a
// keybinding not laid out is where its run says (temp)
@(private = "file")
row_places :: proc() -> []Row_Place {
	w := &g.settings_window
	places := make([]Row_Place, len(w.items), context.temp_allocator)
	l, list_ok := element_rect(clay.ID("SettingsList"))
	if !list_ok do return places

	key := view_key()
	run: Bindings_Run
	run_top: f32
	run_known: bool
	for item, i in w.items {
		// Where a run of keybindings starts
		command := is_command(item)
		if command && (i == 0 || !is_command(w.items[i - 1])) {
			run = bindings_run(i)
			run_top, run_known = bindings_top(key, i)
		}

		if r, found := element_rect(item_row_id(item)); found {
			places[i] = {r.y - l.y - w.list_laid, r.h, true}
		} else if command && run_known {
			k := i - run.start
			h := run.tops[k + 1] - run.tops[k] - ROW_GAP
			places[i] = {run_top + run.tops[k], h, true}
		}
	}
	return places
}


// Scrolls the focused row into view, for a few frames: one moved to by keys
// may not have been laid out yet
@(private = "file")
reveal_focused :: proc(list: clay.ElementId, data: clay.ScrollContainerData) {
	w := &g.settings_window
	if w.reveal <= 0 do return
	w.reveal -= 1

	if w.focus < 0 || w.focus >= len(w.items) {
		return
	}
	place := row_places()[w.focus]
	if !place.known do return

	y, h := place.y, place.h
	top := -data.scrollPosition.y
	view := data.scrollContainerDimensions.height
	switch {
	case y < top:            data.scrollPosition.y = -y
	case y + h > top + view: data.scrollPosition.y = -(y + h - view)
	case:                    w.reveal = 0 // in view
	}
}


// While searching, a scroll by the user chooses the category whose results
// are at the list's top, or the last at its end (`data` is where it is now,
// last frame's layout where it was)
@(private = "file")
follow_scroll :: proc(list: clay.ElementId, data: clay.ScrollContainerData) {
	w := &g.settings_window
	if len(w.search.text) == 0 do return
	l, ok := element_rect(list)
	if !ok do return

	top := -data.scrollPosition.y
	lowest := data.contentDimensions.height - data.scrollContainerDimensions.height
	at_end := lowest > 0 && top >= lowest - 1
	shown: Section
	found: bool
	for section in Section {
		if w.counts[section] == 0 do continue
		r, laid := element_rect(clay.ID("SettingsGroup", u32(section)))
		if !laid do continue

		// Headings are in order: the last one at or above the top
		y := r.y - l.y - w.list_laid
		if found && y > top + 1 && !at_end {
			break
		}
		shown, found = section, true
	}

	if found && shown != w.category {
		w.category = shown
		w.nav_reveal = true
	}
}


// While searching, a chosen category's results go to the top of the list
@(private = "file")
reveal_group :: proc(list: clay.ElementId, data: clay.ScrollContainerData) {
	w := &g.settings_window
	if !w.group_reveal do return
	w.group_reveal = false

	r, found := element_rect(clay.ID("SettingsGroup", u32(w.category)))
	l, list_ok := element_rect(list)
	if !found || !list_ok {
		return
	}

	lowest := max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
	y := r.y - l.y - w.list_laid
	data.scrollPosition.y = -clamp(y, 0, lowest)
}


// Page Up/Down: moves focus to the row about one list height away (rows differ
// in height), using last frame's layout
@(private)
page_focus :: proc(dir: int) {
	w := &g.settings_window
	l, ok := element_rect(clay.ID("SettingsList"))
	if !ok || len(w.items) == 0 {
		return
	}

	places := row_places()
	from := clamp(w.focus, 0, len(w.items) - 1)
	target := places[from].y + f32(dir) * l.h

	// The row nearest the target
	best, best_d := from, max(f32)
	for place, i in places {
		d := abs(place.y - target)
		if place.known && d < best_d {
			best = i
			best_d = d
		}
	}
	focus_row(best)
}


// --- Footer ------------------------------------------------------------------------

// The keys for what has the focus, and the scope's buttons: Reset all and
// its file
@(private = "file")
settings_footer :: proc() {
	w := &g.settings_window

	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {top = HEADER_GAP},
			childAlignment = {y = .Center},
			childGap = CONTROL_SPACING,
		},
		border = {color = gfx.theme.border, width = {top = 1}},
	}) {
		footer_hints(clay.ID("SettingsHints"))

		reset_id := clay.ID("SettingsResetAll")
		edit_id := clay.ID("SettingsEditFile")
		switch w.scope {
		case .User:
			if control_button(reset_id, "Reset all", "Reset every setting to its default") {
				confirm_reset_all()
			}
			if g.settings.path != "" {
				if control_button(edit_id, "Edit settings.toml", g.settings.path) {
					defer_action(Open_File(strings.clone(g.settings.path)))
					settings_window_toggle()
				}
			}

		case .Project:
			if control_button(reset_id, "Reset all", "Have every setting follow yours") {
				confirm_reset_all()
			}
			path := project_file(g.project.root, PROJECT_SETTINGS)
			if control_button(edit_id, "Edit .typo/settings.toml", path) {
				project_edit_settings()
				settings_window_toggle()
			}
		}
	}
}


// The keys that do something where the focus is
@(private = "file")
footer_hints :: proc(id: clay.ElementId) {
	w := &g.settings_window
	switch {
	case w.editing != nil:
		key_hints(id, "Enter save", "Esc cancel")
		return
	case w.recording != nil:
		key_hints(id, "Esc cancel")
		return
	}

	switch w.zone {
	case .Search:
		if len(w.search.text) > 0 {
			key_hints(id, "↓ results", "Ctrl+↑↓ category", "Esc clear")
		} else {
			key_hints(id, "↓ settings", "Tab categories", "Ctrl+↑↓ category")
		}
		return
	case .Categories:
		key_hints(id, "↑↓ category", "→/Enter its settings", "Tab settings")
		return
	case .Rows:
	}
	if w.focus < 0 || w.focus >= len(w.items) {
		key_hints(id, "↑↓ select")
		return
	}

	switch x in w.items[w.focus] {
	case Server_Item:
		key_hints(id, "↑↓ select", "←→ off/on", "Enter configure", "Del reset")
	case Add_Server_Item:
		key_hints(id, "↑↓ select", "Enter add a server")
	case Plugin_Item:
		key_hints(id, "↑↓ select", "←→ off/on", "Enter switch", "Del turn on")
	case Show_User_Item:
		key_hints(id, "Enter show your settings", "↑ search")
	case Command:
		if _, _, on_chip := focused_chip(); on_chip {
			key_hints(id, "←→ choose", "Del remove", "Enter add a binding")
		} else {
			key_hints(id, "↑↓ select", "Enter add a binding", "→ choose one", "Del reset")
		}
	case Setting:
		key_hints(id, "↑↓ select", setting_keys(x), setting_reset_keys(x))
	}
}


// What changes a setting from the keys
@(private = "file")
setting_keys :: proc(x: Setting) -> string {
	info := SETTINGS[x]
	if _, is_text := setting_value(&g.settings, x).(^string); is_text {
		if info.picker do return "Enter choose"
		if info.choices == nil do return "Enter edit"
	}
	return "←→ change"
}


// What Delete does to a setting: puts its default back, or in Project scope
// has a value the project sets follow the user's (nothing for one it doesn't)
@(private = "file")
setting_reset_keys :: proc(x: Setting) -> string {
	if g.settings_window.scope == .User do return "Del reset"
	return x in g.settings.project.set ? "Del use yours" : ""
}


// Key hints, each its keys ("Ctrl+↑↓", keys that do the same joined
// with "/") and after the first space what they do: the keys in a pill, the
// words beside it. Hints that don't fit the room the hints had last frame are
// left out, from the last; an empty one is skipped
@(private)
key_hints :: proc(id: clay.ElementId, hints: ..string) {
	room := max(f32)
	r, laid := element_rect(id)
	if laid do room = r.w

	if clay.UI(id)({
		layout = {
			sizing = {width = clay.SizingGrow()},
			childGap = HINT_GAP,
			childAlignment = {y = .Center},
		},
		clip = {horizontal = true},
	}) {
		used: f32
		for hint in hints {
			if hint == "" do continue

			keys, _, words := strings.partition(hint, " ")
			width := hint_width(keys, words)
			if used > 0 do width += HINT_GAP
			if used + width > room do break
			used += width

			key_hint(keys, words)
		}
	}
}


// A hint's width as laid out: its pill, the gap and its words
@(private = "file")
hint_width :: proc(keys, words: string) -> f32 {
	width := clay_text_width(keys, .Body, FONT_SIZE_SMALL) + 2 * HINT_PILL_PAD
	if words != "" {
		width += HINT_KEY_GAP + clay_text_width(words, .Body, FONT_SIZE_SMALL)
	}
	return width
}


// A hint: its keys in a pill drawn as a binding chip is, then what they do
@(private = "file")
key_hint :: proc(keys, words: string) {
	if clay.UI()({layout = {childGap = HINT_KEY_GAP, childAlignment = {y = .Center}}}) {
		if clay.UI()({
			layout = {
				sizing = {height = clay.SizingFixed(HINT_PILL_HEIGHT)},
				padding = {left = HINT_PILL_PAD, right = HINT_PILL_PAD},
				childAlignment = {y = .Center},
			},
			backgroundColor = gfx.theme.bg,
			cornerRadius = clay.CornerRadiusAll(HINT_PILL_RADIUS),
			border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		}) {
			label(keys, gfx.theme.text, FONT_SIZE_SMALL)
		}

		if words != "" do label(words, gfx.theme.text_dim, FONT_SIZE_SMALL)
	}
}
