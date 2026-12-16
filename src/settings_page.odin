package editor

// The settings window's page (settings_ui.odin has its state and keys): on the
// left the window's title, the search field and the categories (the sections
// of settings.toml); on the right the chosen category's settings, or while
// searching what matches in every category, under each category's name. A
// language server's page shows in place of the settings, the categories
// staying beside it.
//
// One set of sizes below spaces the whole window: every row has the same
// padding, every control the same height and radius, and a row's control sits
// at its right in a column of one width, so controls line up and descriptions
// wrap at one width. In a narrow window the categories show as icons (the
// search field moving over the settings), and rows put their control under
// their text.
//
// `items` lists the rows of what the list shows, laid out or not, for the
// keys. Only the keybindings in view are laid out: they are most of the rows,
// all of one height, so where they start says which are in view. The other
// categories are short

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"


// --- Sizes -------------------------------------------------------------------------

SETTINGS_WIDTH  :: 920
SETTINGS_MARGIN :: 48 // above and below the panel

SETTINGS_PAD    :: 16  // inside the panel, above and below, and beside the categories
CONTENT_PAD     :: 24  // beside the settings
HEADER_HEIGHT   :: 32  // the title, the search field, the scope switch
HEADER_GAP      :: 12  // under the title and the search field
HEADER_FONT     :: 16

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
	.Language_Servers = .Server,
	.Plugins          = .Puzzle,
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


// The panel: centered, below the caption strip, as wide as the window allows
settings_rect :: proc() -> gfx.Rect {
	w := min(SETTINGS_WIDTH, f32(g.window_w) - 32)
	h := max(f32(g.window_h) - 2 * SETTINGS_MARGIN, 200)
	x := math.floor((f32(g.window_w) - w) / 2) // modal_at places it on whole pixels
	return {x, SETTINGS_MARGIN, w, h}
}


// The categories at the left, then the settings or a server's page
settings_page :: proc(width, height: f32) {
	w := &g.settings_window
	refresh_items()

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
		settings_nav(nav_width, height, rail)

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
		if listed && matches(query, key, title, info.name, info.keywords, info.heading) {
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
			bound := bindings_label(g.settings.bindings[cmd], " ")
			if matches(query, key, info.name, bound) do append(&w.items, cmd)
		}
	}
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

// The title, the search field (here unless the categories are icons) and the
// categories, which scroll in a short window
@(private = "file")
settings_nav :: proc(width, height: f32, rail: bool) {
	w := &g.settings_window
	pad: u16 = rail ? 10 : SETTINGS_PAD

	if clay.UI(clay.ID("SettingsNav"))({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {left = pad, right = pad, top = SETTINGS_PAD, bottom = SETTINGS_PAD},
			childGap = HEADER_GAP,
		},
	}) {
		// The title, beside the category's own; the list starts level with the
		// settings
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(HEADER_HEIGHT)},
				padding = {left = 4},
				childAlignment = {y = .Center},
			},
		}) {
			if !rail do label("Settings", gfx.theme.text_bright, HEADER_FONT, .SemiBold)
		}
		if !rail do search_field()

		// The categories, with room for a scroll bar only when they scroll
		above := 2 * SETTINGS_PAD + (rail ? 1 : 2) * (HEADER_HEIGHT + HEADER_GAP)
		rows := f32(len(Section)) * (NAV_ROW_HEIGHT + ROW_GAP)
		scrolls := rows > height - f32(above)

		list := clay.ID("SettingsNavList")
		if w.nav_reveal {
			w.nav_reveal = false
			scroll_into_view(list, category_row_id(w.category))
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

	if clay.UI(clay.ID("SettingsContent"))({
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {
				left = CONTENT_PAD,
				right = CONTENT_PAD,
				top = SETTINGS_PAD,
				bottom = SETTINGS_PAD,
			},
			childGap = HEADER_GAP,
		},
	}) {
		// The category's name, the scope switch and the close button; with the
		// categories as icons, the search field, and the name under it
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(HEADER_HEIGHT)},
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
			close_button()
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


@(private)
close_button :: proc() {
	id := clay.ID("SettingsClose")
	if icon_button(id, .Close, CONTROL_HEIGHT, 18, "Close", "Esc") {
		settings_window_toggle()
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

	focused := w.recording == nil && w.editing == nil && w.zone == .Search
	look := Field_Look{height = HEADER_HEIGHT}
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
	text_width := width - SCROLLBAR_GUTTER - 2 * ROW_PAD_X - CONTROL_WIDTH - CONTROL_GAP
	w.stacked = text_width < TEXT_MIN_WIDTH

	// Moves asked for, on last frame's layout
	data := clay.GetScrollContainerData(list)
	returning := !data.found
	if !returning && !w.list_top {
		reveal_group(list, data)
		reveal_focused(list, data)
	}

	offset: f32
	switch {
	case w.list_top: offset = 0
	case returning:  offset = w.list_scroll
	case:            offset = data.scrollPosition.y
	}

	if clay.UI(list)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {right = SCROLLBAR_GUTTER},
			childGap = ROW_GAP,
		},
		clip = {vertical = true, childOffset = {0, offset}},
	}) {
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

		// A category's name over its results
		section := item_section(item)
		if searching && (first || section != item_section(w.items[i - 1])) {
			category_heading(section, first)
			group = ""
			first = false
		}

		// A group's name over its first row
		heading := ""
		#partial switch x in item {
		case Setting:     heading = SETTINGS[x].heading
		case Server_Item: heading = servers[x].group
		}
		if heading != "" && heading != group {
			group_heading(heading, first)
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
		}
		i += 1
	}
}


@(private = "file")
is_command :: proc(item: Setting_Item) -> bool {
	_, ok := item.(Command)
	return ok
}


// Nothing to list: nothing matches the search, or a project sets nothing in
// this category, which says so with a way to the user's settings
@(private = "file")
empty_list :: proc() {
	w := &g.settings_window
	text := "No settings match your search"
	project := len(w.search.text) == 0 && w.scope == .Project
	if project {
		title := SECTION_TITLES[w.category]
		text = fmt.tprintf("%s apply to every project: they are set in your own settings.", title)
	}

	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			padding = {left = ROW_PAD_X, right = ROW_PAD_X, top = ROW_PAD_Y},
			childGap = HEADER_GAP,
		},
	}) {
		paragraph(text, gfx.theme.text_dim)
		if project {
			if control_button(clay.ID("SettingsShowUser"), "Show your settings") {
				set_scope(.User)
			}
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


// A group's name in a category: the editor font's settings, a language's servers
@(private = "file")
group_heading :: proc(text: string, first: bool) {
	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = ROW_PAD_X, top = first ? 0 : GROUP_GAP, bottom = HEADING_GAP},
		},
	}) {
		upper := strings.to_upper(text, context.temp_allocator)
		label(upper, gfx.theme.text_dim, FONT_SIZE_SMALL, .Bold)
	}
}


// --- Rows --------------------------------------------------------------------------

// How a row looks beyond its name and description: a line under them, dim
// unless given a color, after a dot of `mark`'s color if any; a fixed height;
// and a control as wide as it is rather than the controls' column
Row_Look :: struct {
	detail:       string,
	detail_color: clay.Color,
	mark:         clay.Color,
	clip_detail:  bool, // cut off where the row ends rather than wrapped (a path can't wrap)
	height:       f32,  // 0: as tall as it is
	wide_control: bool,
}


// One row: name, description and detail line on the left, its control (the
// caller's) in the controls' column on the right, or under them in a narrow
// window. A click moves the keys to it. Use as: if setting_row(...) { control }
@(private, deferred_none = end_setting_row)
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

	id := item_row_id(item)
	if clicked(id, list) && index >= 0 {
		focus_row(index)
		w.reveal = 0 // it was in view
	}

	stacked := w.stacked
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
			color = focused ? gfx.theme.accent : {},
			width = focused ? clay.BorderOutside(1) : {},
		},
	})

	// Name, description, and the detail line
	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			childGap = TEXT_GAP,
		},
	}) {
		label(name, gfx.theme.text)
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


@(private = "file")
end_setting_row :: proc() {
	clay._CloseElement()
	clay._CloseElement()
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


// The keybindings, which are together in `items`: all of one height but the
// one showing what adding a binding did
@(private = "file")
Bindings_Run :: struct {
	start, n: int, // items[start:][:n]
	note:     int, // the row with the note, in the run, or -1
	stride:   f32, // from one row to the next, but after the note's
	extra:    f32, // how much taller the note's row is
}


// The run of keybindings that starts at items[start]
@(private = "file")
bindings_run :: proc(start: int) -> Bindings_Run {
	w := &g.settings_window
	r := Bindings_Run{start = start, note = -1}
	for start + r.n < len(w.items) && is_command(w.items[start + r.n]) {
		cmd := w.items[start + r.n].(Command)
		if cmd == w.bind_note_for && w.bind_note != "" {
			r.note = r.n
		}
		r.n += 1
	}

	r.stride = binding_row_height(note = false) + ROW_GAP
	r.extra = binding_row_height(note = true) - binding_row_height(note = false)
	return r
}


// A keybinding's row: its name, and the note's line if it has one, beside its
// chips, or above them in a narrow window
@(private = "file")
binding_row_height :: proc(note: bool) -> f32 {
	text: f32 = UI_LINE_HEIGHT
	if note do text += TEXT_GAP + PARAGRAPH_LINE_HEIGHT

	content := max(text, CONTROL_HEIGHT)
	if g.settings_window.stacked {
		content = text + 2 * TEXT_GAP + CONTROL_HEIGHT
	}
	return content + 2 * ROW_PAD_Y
}


// Where the run's row k starts, from the run's top
@(private = "file")
run_offset :: proc(r: Bindings_Run, k: int) -> f32 {
	y := f32(k) * r.stride
	if r.note >= 0 && r.note < k {
		y += r.extra
	}
	return y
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
		above := int(math.floor((-offset - top) / r.stride))
		below := int(math.ceil((-offset + view - top) / r.stride))
		first = clamp(above - BINDINGS_OVERSCAN, 0, r.n)
		last = clamp(below + BINDINGS_OVERSCAN, first, r.n)
	case offset == 0:
		last = min(int(math.ceil(view / r.stride)) + BINDINGS_OVERSCAN, r.n)
	}
	w.bindings_at = {view = key, scroll = offset}

	if clay.UI(clay.ID("SettingsBindings"))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			childGap = ROW_GAP,
		},
	}) {
		bindings_spacer(run_offset(r, first))
		for k in first ..< last {
			keybinding_row(w.items[start + k].(Command), k == r.note, list)
		}
		bindings_spacer(run_offset(r, r.n) - run_offset(r, last))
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


// A command's row: its name, and what adding its last binding did; its chips
@(private = "file")
keybinding_row :: proc(cmd: Command, note: bool, list: clay.ElementId) {
	w := &g.settings_window

	// The note copied: a click in the row may replace it
	text := note ? strings.clone(w.bind_note, context.temp_allocator) : ""

	look := Row_Look{detail = text, height = binding_row_height(note), wide_control = true}
	if setting_row(cmd, COMMANDS[cmd].name, "", list, look) {
		keybinding_control(cmd, list)
	}
}


// --- Scrolling to a row ------------------------------------------------------------

// A row's place in the list's content, from last frame's layout: a keybinding
// not laid out is where the others say it is
@(private = "file")
row_place :: proc(i: int) -> (y, h: f32, ok: bool) {
	w := &g.settings_window
	l, list_ok := element_rect(clay.ID("SettingsList"))
	if !list_ok || i < 0 || i >= len(w.items) {
		return
	}

	item := w.items[i]
	if r, found := element_rect(item_row_id(item)); found {
		return r.y - l.y - w.list_laid, r.h, true
	}

	// A keybinding between the spacers
	if !is_command(item) do return
	start := i
	for start > 0 && is_command(w.items[start - 1]) {
		start -= 1
	}

	top, known := bindings_top(view_key(), start)
	if !known do return
	run := bindings_run(start)
	k := i - start
	return top + run_offset(run, k), binding_row_height(k == run.note), true
}


// Scrolls the focused row into view, for a few frames: one moved to by keys
// may not have been laid out yet
@(private = "file")
reveal_focused :: proc(list: clay.ElementId, data: clay.ScrollContainerData) {
	w := &g.settings_window
	if w.reveal <= 0 do return
	w.reveal -= 1

	y, h, ok := row_place(w.focus)
	if !ok do return

	top := -data.scrollPosition.y
	view := data.scrollContainerDimensions.height
	switch {
	case y < top:            data.scrollPosition.y = -y
	case y + h > top + view: data.scrollPosition.y = -(y + h - view)
	case:                    w.reveal = 0 // in view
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

	from := clamp(w.focus, 0, len(w.items) - 1)
	y, _, _ := row_place(from)
	target := y + f32(dir) * l.h

	// The row nearest the target
	best, best_d := from, max(f32)
	for _, i in w.items {
		ry, _, found := row_place(i)
		d := abs(ry - target)
		if found && d < best_d {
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
		// The keys
		if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow()}},
			clip = {horizontal = true},
		}) {
			label(footer_hint(), gfx.theme.text_dim, FONT_SIZE_SMALL)
		}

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
footer_hint :: proc() -> string {
	w := &g.settings_window
	if w.editing != nil do return "Enter save  Esc cancel"
	if w.recording != nil do return "Esc cancel"

	switch w.zone {
	case .Search:
		if len(w.search.text) > 0 do return "↓ results  Ctrl+PgUp/PgDn category  Esc clear"
		return "↓ settings  Tab categories  Ctrl+PgUp/PgDn category"
	case .Categories:
		return "↑↓ category  → or Enter its settings  Tab settings"
	case .Rows:
	}
	if w.focus < 0 || w.focus >= len(w.items) {
		return "↑↓ select"
	}

	switch x in w.items[w.focus] {
	case Server_Item:
		return "↑↓ select  ←→ off/on  Enter configure  Del reset"
	case Add_Server_Item:
		return "↑↓ select  Enter add a server"
	case Plugin_Item:
		return "↑↓ select  ←→ off/on  Enter switch  Del turn on"
	case Command:
		if _, _, on_chip := focused_chip(); on_chip {
			return "←→ choose  Del remove  Enter add a binding"
		}
		return "↑↓ select  Enter add a binding  → choose one  Del reset"
	case Setting:
		// In Project scope Delete makes a set value follow the user's
		reset := "  Del reset"
		if w.scope == .Project {
			reset = x in g.settings.project.set ? "  Del use yours" : ""
		}

		info := SETTINGS[x]
		switch _ in setting_value(&g.settings, x) {
		case ^string:
			if info.picker do return fmt.tprintf("↑↓ select  Enter choose%s", reset)
			if info.choices == nil do return fmt.tprintf("↑↓ select  Enter edit%s", reset)
		case ^bool, ^int, ^f64:
		}
		return fmt.tprintf("↑↓ select  ←→ change%s", reset)
	}
	return "↑↓ select"
}
