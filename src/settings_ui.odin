package editor

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import "syntax"
import "term"
import sdl "../vendor/sdl3"
import "gfx"
import "langs"

// The settings window: a modal with the categories (the sections) on the left
// and the chosen one's settings on the right (settings_page.odin). A search
// shows what matches in every category. Every change is applied immediately
// and written to settings.toml.
//
// A switch by the title shows the user's settings or the project's (scope).
// In Project scope a change is written to the project's .typo/settings.toml,
// a setting it doesn't set shows the user's value it follows, Delete makes a
// set one follow the user's again, and what is the user's only (keybindings,
// language servers, settings whose project_policy is .Never) isn't listed. In
// User scope a setting the project sets says so.
//
// A setting chosen from a list (theme, font) opens the list in the same panel,
// which moves to the right edge so the editor shows (a Clay transition) while
// the list fades in. Each option is applied as the selection moves onto it,
// and the one shown is kept however the list closes: Enter closes the window,
// Esc returns to the settings


PICKER_WIDTH      :: 320
PICKER_MARGIN     :: 12
PICKER_ROW_HEIGHT :: NAV_ROW_HEIGHT // an option, as tall as a category
EXTRA_ROW_HEIGHT  :: CONTROL_HEIGHT + 8 // a setting below the options

Settings_Window :: struct {
	open:            bool,
	opened_at:       u64, // frame it was opened on
	scope:           Settings_Scope, // the settings shown and changed
	search:          Line_Edit,
	category:        Section, // the category shown, kept while the window is closed

	// Keybindings: each binding is a chip. A focused keybinding row's chips
	// take the focus with ←→ (the row itself is chip -1)
	recording:       Maybe(Command), // waiting for a key press to add as a binding
	drop_text:       bool,           // the text the key just recorded types isn't typed
	chip:            int,            // the focused row's focused chip, or -1
	chip_command:    Command,        // the row `chip` is in
	bind_note:       string,         // owned; what the last binding added did, or ""
	bind_note_for:   Command,        // the row it shows under

	// Keyboard focus: the search field, the categories or a row, `focus`, an
	// index into `items`. `items` lists the rows of what the list shows (laid
	// out or not), in order
	zone:            Settings_Zone,
	focus:           int,  // the focused row while `zone` is .Rows, else -1
	nav_ring:        bool, // the categories have the keys from the keyboard (not a click)
	row_ring:        bool, // the focused row has them from the keyboard (not a click)
	items:           [dynamic]Setting_Item,
	counts:          [Section]int, // each category's rows in `items`
	reveal:          int,  // frames left to scroll the focused row (or server field) into view
	nav_reveal:      bool, // scroll the chosen category into view (once it is laid out)
	group_reveal:    bool, // scroll the search results to the chosen category's
	list_scroll:     f32,  // the list's scroll position, kept while another page shows
	list_top:        bool, // the list starts from its top next frame (another category)
	list_laid:       f32,  // the list's scroll position its last layout used
	bindings_at:     Bindings_Place, // where the keybindings' rows were laid out
	stacked:         bool, // rows put their controls under their text (a narrow window)
	row_room:        f32,  // the width of a row's name and control, from the list's
	page_size:       [2]f32, // the page's size last frame
	show_user:       bool, // the Project scope note's button: User scope next frame
	nav_drag:        Maybe(f32), // the categories' scroll bar (see list_scrollbar)

	editing:         Maybe(Setting), // text setting being typed into
	edit:            Line_Edit, // the text setting or server field being typed into
	slider_drag:     Maybe(Setting), // a slider held: in effect as it moves, saved when let go
	slider_moved:    bool,           // the slider held changed its value

	// The option list of a picker setting, and the settings shown below it
	picking:         bool,
	picker:          Setting,      // the list shown
	previewed:       bool,         // it applied an option or extra setting, not saved yet
	before:          Setting_Values,   // owned; the list's settings as shown when it opened
	before_set:      bit_set[Setting], // what the project set then
	filter:          Line_Edit,
	picker_reveal:   bool,         // scroll the current option into view
	extra_focus:     int,          // keyboard focus: -1 = the list, else a picker_extras index
	scrollbar_drag:  Maybe(f32),   // of the list shown (see list_scrollbar)
	dark_themes:     bool,         // the theme list shows dark themes, else light ones
	picker_click:    Picker_Click, // applied before the next frame's layout

	// A language server's page, shown in place of the list (settings_servers.odin)
	server_page:     string, // owned; the server's name, or ""
	server_focus:    langs.Server_Field,
	server_editing:  Maybe(langs.Server_Field), // being typed into, in edit
	server_ops:      [dynamic]Server_Op,  // applied next frame
}

// What has the settings window's keys
Settings_Zone :: enum {
	Search,
	Categories,
	Rows,
}

// A click in a picker's page. It is applied at the start of the next frame
// (settings_window_frame): applying an option replaces a settings string and
// may reopen fonts, which this frame's layout and drawing still use
Picker_Click :: union {
	Picker_Option_Click, // an option: apply it, or close the window if it was applied
	Picker_Themes,       // the dark or light themes
	Picker_Back,         // back to the settings, the value kept
}

Picker_Option_Click :: struct {
	value: string, // owned
	keep:  bool,   // a second click on the applied option: close the window
}

Picker_Themes :: struct {
	dark: bool,
}

Picker_Back :: struct {}

// A row in the settings list
Setting_Item :: union {
	Setting,
	Command,
	Server_Item,
	Add_Server_Item,
	Plugin_Item,
	Show_User_Item,
}

// In Project scope, a category with nothing a project sets: it says so, with a
// button to the user's settings
Show_User_Item :: struct {}

// Settings adjusted in a picker's panel along with its list, shown below it, so
// the editor can be watched while changing them
FONT_EXTRAS := [?]Setting{.Font_Size, .Font_Weight, .Line_Height, .Letter_Spacing}
MARKDOWN_FONT_EXTRAS := [?]Setting {
	.Markdown_Font_Size,
	.Markdown_Line_Height,
	.Markdown_Max_Width,
}

// An entry in a picker's list
Picker_Option :: struct {
	value:    string, // stored in the setting
	label:    string,
	keywords: string, // extra filter terms
}

// What a picker button's tooltip says when the chosen font isn't installed
@(private = "file")
MISSING_FONT_TIP :: "Not installed; showing " + gfx.BUNDLED_FAMILY
@(private = "file")
MISSING_SANS_FONT_TIP :: "Not installed; showing " + gfx.BUNDLED_MD_FAMILY

// segmented's ids for the scope switch: past the settings', before the servers'
@(private)
SCOPE_SWITCH_ID :: 4000


// The element id of a side of the scope switch
scope_switch_side :: proc(scope: Settings_Scope) -> clay.ElementId {
	return clay.ID("SettingOption", SCOPE_SWITCH_ID * 64 + u32(scope))
}


// --- Scope -------------------------------------------------------------------------

// The values the window shows for a setting: the scope's, or the user's for
// one the project doesn't set (it follows them)
@(private)
shown_values :: proc(x: Setting) -> ^Setting_Values {
	s := &g.settings
	if g.settings_window.scope == .Project && x in s.project.set {
		return &s.project.values
	}
	return &s.user
}


// The values a change to a setting goes to: the user's, or the project's,
// which then sets it, starting from the value it followed. Called only for a
// change
@(private)
edit_values :: proc(x: Setting) -> ^Setting_Values {
	s := &g.settings
	if g.settings_window.scope == .User do return &s.user

	if x not_in s.project.set {
		setting_copy(&s.project.values, &s.user, x)
		s.project.set += {x}
	}
	return &s.project.values
}


// A change made in the window: the values in effect are worked out again, the
// scope's file saved, and the change applied
@(private)
scope_changed :: proc() {
	if g.settings_window.scope == .Project {
		project_settings_changed()
	} else {
		settings_changed()
	}
}


// A change shown but not saved yet (a picker's preview)
@(private = "file")
scope_previewed :: proc() {
	settings_resolve(&g.settings)
	apply_settings()
}


// Shows the user's settings or the project's
@(private)
set_scope :: proc(scope: Settings_Scope) {
	w := &g.settings_window
	if w.scope == scope do return

	finish_text_edit(commit = true)
	w.scope = scope
	w.recording = nil
	focus_search()
	w.list_top = true
	set_string(&w.bind_note, "")
	refresh_items()
}


// Whether a row is listed in the scope shown
@(private)
in_scope :: proc(x: Setting) -> bool {
	return g.settings_window.scope == .User || project_policy(x) != .Never
}


// The line under a setting's name, and its color, that says how the layers
// stand where the project sets a value: in Project scope, the user's value it
// replaces (in the accent); in User scope, the project's in its place. A
// setting it doesn't set has none, but for one the user has off that a project
// can't turn on
@(private)
scope_note :: proc(x: Setting) -> (note: string, color: clay.Color) {
	s := &g.settings
	if x not_in s.project.set {
		on, is_bool := setting_value(&s.user, x).(^bool)
		in_project := g.settings_window.scope == .Project
		if in_project && is_bool && !on^ && project_policy(x) == .Only_Off {
			return "Off in your settings · a project can't turn it on", gfx.theme.text_dim
		}
		return "", {}
	}

	switch g.settings_window.scope {
	case .Project:
		yours := setting_display(&s.user, x)
		return fmt.tprintf("Set for this project · yours is %s", yours), gfx.theme.accent_text

	case .User:
		theirs := setting_display(&s.project.values, x)
		return fmt.tprintf("This project uses %s", theirs), gfx.theme.text_dim
	}
	return "", {}
}


// A setting's value as the window says it in a sentence (temp)
@(private = "file")
setting_display :: proc(s: ^Setting_Values, x: Setting) -> string {
	switch v in setting_value(s, x) {
	case ^bool:
		return v^ ? "On" : "Off"
	case ^int:
		return fmt.tprintf("%d", v^)
	case ^f64:
		return number_text(x, v^)
	case ^string:
		i, is_theme := gfx.theme_index(v^)
		if x == .Theme && is_theme {
			return gfx.THEMES[i].name
		}
		if v^ == "" do return "the default"
		return v^
	}
	return ""
}


settings_window_toggle :: proc() {
	w := &g.settings_window
	if w.picking do close_picker()
	if w.server_page != "" do close_server_page()

	w.open = !w.open
	w.opened_at = g.frame
	w.recording = nil
	w.drop_text = false
	w.show_user = false
	w.chip = -1
	set_string(&w.bind_note, "")
	w.editing = nil
	focus_search()
	w.list_scroll = 0
	w.list_top = true
	w.nav_reveal = true
	w.bindings_at = {}
	line_edit_clear(&w.search)

	if w.open {
		g.finder.open = false
		langs.recheck_programs() // servers and installers may have been installed since
		persist_look_again()
	}
}


settings_window_destroy :: proc() {
	w := &g.settings_window
	line_edit_destroy(&w.search)
	delete(w.items)
	line_edit_destroy(&w.edit)
	line_edit_destroy(&w.filter)
	setting_values_destroy(&w.before)
	delete(w.bind_note)
	delete(w.server_page)
	settings_plugins_destroy()
	for op in w.server_ops {
		delete(op.name)
		delete(op.value)
	}
	delete(w.server_ops)
}


// Returns true if the event was consumed by the settings window
settings_window_handle_event :: proc(event: ^sdl.Event) -> bool {
	w := &g.settings_window
	if !w.open do return false
	if w.picking do return picker_handle_event(event)
	if w.server_page != "" do return server_page_handle_event(event)

	// Typing into a text setting
	if _, editing := w.editing.?; editing {
		if event.type == .KEY_DOWN {
			if cmd, ok := command_for_key(event.key); ok && cmd == .Find {
				finish_text_edit(commit = true)
				focus_search()
				return true
			}

			switch event.key.key {
			case sdl.K_RETURN, sdl.K_KP_ENTER:
				finish_text_edit(commit = true)
				return true
			case sdl.K_ESCAPE:
				finish_text_edit(commit = false)
				return true
			}
		}

		line_edit_event(&w.edit, event)
		return true
	}

	// Waiting for a keybinding
	if w.recording != nil {
		if event.type == .KEY_DOWN {
			switch {
			case event.key.key == sdl.K_ESCAPE:
				w.recording = nil
			case is_modifier_key(event.key.key):
				// Wait for the actual key
			case:
				settings_window_record(chord_from_event(event.key))
				w.drop_text = true
			}
		}
		return true
	}

	// The text the key recorded types comes after it (a key that types none is
	// followed by the next key press)
	if event.type == .KEY_DOWN do w.drop_text = false
	if event.type == .TEXT_INPUT && w.drop_text {
		w.drop_text = false
		return true
	}

	// Backspace on a focused binding removes it
	backspace := event.type == .KEY_DOWN && event.key.key == sdl.K_BACKSPACE
	if backspace {
		if cmd, i, on_chip := focused_chip(); on_chip {
			remove_binding(cmd, i)
			return true
		}
	}

	// Typing or Backspace goes to the search field, which has the keys while
	// neither the categories nor a row do
	if event.type == .TEXT_INPUT || backspace {
		focus_search()
	}
	if w.zone == .Search {
		handled, changed := line_edit_event(&w.search, event)
		if changed do search_changed()
		if handled do return true
	}
	if event.type != .KEY_DOWN do return event.type == .TEXT_INPUT

	// Keys anywhere in the window
	key := event.key
	ctrl := key.mod & sdl.KMOD_CTRL != {}
	switch {
	case key.key == sdl.K_ESCAPE:
		// A search is cleared first, then the window closes
		if len(w.search.text) > 0 {
			line_edit_clear(&w.search)
			search_changed()
			focus_search()
		} else {
			settings_window_toggle()
		}
		return true

	case ctrl && (key.key == sdl.K_UP || key.key == sdl.K_PAGEUP):
		step_category(-1)
		return true

	case ctrl && (key.key == sdl.K_DOWN || key.key == sdl.K_PAGEDOWN):
		step_category(+1)
		return true

	case key.key == sdl.K_TAB:
		cycle_zone(key.mod & sdl.KMOD_SHIFT != {} ? -1 : +1)
		return true
	}

	// Then those of what has the focus
	handled: bool
	switch w.zone {
	case .Search:     handled = search_key(key)
	case .Categories: handled = categories_key(key)
	case .Rows:       handled = rows_key(key)
	}
	if handled do return true

	// Find goes to the search field. Let the "open settings" shortcut close the
	// window; swallow the rest
	if cmd, ok := command_for_key(key); ok {
		#partial switch cmd {
		case .Find:
			focus_search()
			line_edit_select_all(&w.search)
		case .Open_Settings:
			return false
		}
	}
	return true
}


// A key in the search field: Down or Enter goes to the first row
@(private = "file")
search_key :: proc(key: sdl.KeyboardEvent) -> bool {
	w := &g.settings_window
	switch key.key {
	case sdl.K_DOWN, sdl.K_PAGEDOWN, sdl.K_RETURN, sdl.K_KP_ENTER:
		if len(w.items) > 0 do focus_row(0)
		return true
	}
	return false
}


// A key on the categories: Up and Down show the one before or after, Home and
// End the first and last; Right or Enter goes to its first row
@(private = "file")
categories_key :: proc(key: sdl.KeyboardEvent) -> bool {
	w := &g.settings_window
	switch key.key {
	case sdl.K_UP:
		step_category(-1)
	case sdl.K_DOWN:
		step_category(+1)
	case sdl.K_HOME:
		step_category(-len(Section))
	case sdl.K_END:
		step_category(+len(Section))
	case sdl.K_RIGHT, sdl.K_RETURN, sdl.K_KP_ENTER:
		first := first_row_in(w.category)
		if first >= 0 do focus_row(first)
	case:
		return false
	}
	return true
}


// Where `items` lists a category's first row, or -1
@(private = "file")
first_row_in :: proc(section: Section) -> int {
	for item, i in g.settings_window.items {
		if item_section(item) == section do return i
	}
	return -1
}


// A key on the focused row
@(private = "file")
rows_key :: proc(key: sdl.KeyboardEvent) -> bool {
	w := &g.settings_window
	focused: Setting_Item
	if w.focus >= 0 && w.focus < len(w.items) {
		focused = w.items[w.focus]
	}

	switch key.key {
	case sdl.K_DOWN:
		focus_row(min(w.focus + 1, len(w.items) - 1))

	case sdl.K_UP:
		// Above the first row is the search field
		if w.focus <= 0 {
			focus_search()
		} else {
			focus_row(w.focus - 1)
		}

	case sdl.K_HOME, sdl.K_END:
		// A slider's ends, else the first or last row
		x, is_setting := focused.(Setting)
		switch {
		case is_setting && SETTINGS[x].slider:
			info := SETTINGS[x]
			end := key.key == sdl.K_HOME ? info.min : info.max
			if setting_value(shown_values(x), x).(^f64)^ != end {
				setting_value(edit_values(x), x).(^f64)^ = end
				scope_changed()
			}
		case key.key == sdl.K_HOME:
			focus_row(0)
		case:
			focus_row(len(w.items) - 1)
		}

	case sdl.K_PAGEDOWN:
		page_focus(+1)

	case sdl.K_PAGEUP:
		page_focus(-1)

	case sdl.K_LEFT, sdl.K_RIGHT:
		// A picker setting is only changed in its list (Enter)
		dir := key.key == sdl.K_LEFT ? -1 : +1
		#partial switch x in focused {
		case Setting:
			if !SETTINGS[x].picker do step_setting(x, dir)
		case Server_Item:
			server_item_step(x, dir)
		case Plugin_Item:
			plugin_item_toggle(x, dir > 0)
		case Command:
			move_chip(x, dir)
		}

	case sdl.K_RETURN, sdl.K_KP_ENTER:
		if focused != nil do activate_item(focused)

	case sdl.K_DELETE:
		if cmd, i, on_chip := focused_chip(); on_chip {
			remove_binding(cmd, i)
		} else if focused != nil {
			reset_item(focused)
		}

	case:
		return false
	}
	return true
}


// Left or Right on a setting's row: the step goes to the scope's layer only if
// it changes the value shown (a project would set it otherwise)
@(private = "file")
step_setting :: proc(x: Setting, dir: int) {
	shown := shown_values(x)
	stepped: Setting_Values
	setting_copy(&stepped, shown, x)
	setting_step(&stepped, x, dir)
	defer if text, is_text := setting_value(&stepped, x).(^string); is_text {
		delete(text^)
	}
	if setting_same(&stepped, shown, x) do return

	setting_copy(edit_values(x), &stepped, x)
	scope_changed()
}


// Starts typing into a text setting, with the caret at the end
@(private = "file")
start_text_edit :: proc(x: Setting) {
	w := &g.settings_window
	w.editing = x

	value := setting_value(shown_values(x), x).(^string)^
	line_edit_set(&w.edit, value, len(value), len(value))
}


@(private)
finish_text_edit :: proc(commit: bool) {
	w := &g.settings_window
	x, editing := w.editing.?
	if !editing do return

	w.editing = nil
	if !commit do return

	value := strings.trim_space(line_edit_string(&w.edit))
	if x == .Terminal_Shell && relative_shell(value) {
		show_notice("Shell not changed", SHELL_PATH_PROBLEM)
		return
	}
	if value != setting_value(shown_values(x), x).(^string)^ {
		set_string(setting_value(edit_values(x), x).(^string), value)
		scope_changed()
	}
}


// --- Focus -------------------------------------------------------------------------

// How many frames a row is scrolled into view for: one it moved to may not be
// laid out yet (only the keybindings in view are)
@(private = "file")
REVEAL_FRAMES :: 3


// The search field takes the keys
@(private)
focus_search :: proc() {
	w := &g.settings_window
	w.zone = .Search
	w.focus = -1
	w.nav_ring = false
}


// The categories take the keys: `ring` shows it (from the keyboard), a click
// doesn't. While searching, the one chosen has matches
@(private)
focus_categories :: proc(ring: bool) {
	w := &g.settings_window
	w.zone = .Categories
	w.focus = -1
	w.nav_ring = ring
	w.nav_reveal = true

	searching := len(w.search.text) > 0
	if searching && w.counts[w.category] == 0 {
		if first, found := first_with_matches(); found {
			choose_category(first)
		}
	}
}


// A row takes the keys, and is scrolled into view; `ring` shows it (from the
// keyboard), a click doesn't. In the search results its category is the one
// chosen
@(private)
focus_row :: proc(i: int, ring := true) {
	w := &g.settings_window
	if i < 0 || i >= len(w.items) {
		return
	}

	w.zone = .Rows
	w.focus = i
	w.nav_ring = false
	w.row_ring = ring
	w.reveal = REVEAL_FRAMES

	section := item_section(w.items[i])
	if len(w.search.text) > 0 && section != w.category {
		w.category = section
		w.nav_reveal = true
	}
}


// Gives a row the keys, showing its category unless the search lists it.
// Returns false if the scope shown has no such row
settings_focus_item :: proc(item: Setting_Item) -> bool {
	w := &g.settings_window
	refresh_items()
	if item_listed(item) < 0 {
		line_edit_clear(&w.search)
		w.category = item_section(item)
		w.list_top = true
		w.nav_reveal = true
		refresh_items()
	}

	i := item_listed(item)
	if i < 0 do return false
	focus_row(i)
	return true
}


// Where `items` lists a row, or -1
@(private)
item_listed :: proc(item: Setting_Item) -> int {
	for x, i in g.settings_window.items {
		if x == item do return i
	}
	return -1
}


// Tab and Shift+Tab: the search field, the categories, then the rows (if any)
@(private = "file")
cycle_zone :: proc(dir: int) {
	w := &g.settings_window
	zones := len(w.items) > 0 ? 3 : 2
	next := Settings_Zone((int(w.zone) + dir + zones) % zones)

	switch next {
	case .Search:     focus_search()
	case .Categories: focus_categories(ring = true)
	case .Rows:       focus_row(0)
	}
}


// Shows the category `dir` from the one shown, or the first or last past the
// ends; at an end, nothing changes. While searching, it skips those without
// matches
@(private)
step_category :: proc(dir: int) {
	w := &g.settings_window
	searching := len(w.search.text) > 0

	at := int(w.category)
	step := dir > 0 ? 1 : -1
	for _ in 0 ..< abs(dir) {
		// The next one with something to show
		next := at + step
		for next >= 0 && next < len(Section) && searching && w.counts[Section(next)] == 0 {
			next += step
		}
		if next < 0 || next >= len(Section) {
			break
		}
		at = next
	}

	if w.zone == .Categories do w.nav_ring = true
	if at == int(w.category) do return
	choose_category(Section(at))
}


// The first category with matches for the search, if any has
@(private = "file")
first_with_matches :: proc() -> (section: Section, found: bool) {
	for n, s in g.settings_window.counts {
		if n > 0 do return s, true
	}
	return
}


// Shows a category. While searching, one with matches scrolls the results to
// them; one without leaves the search
@(private)
choose_category :: proc(section: Section) {
	w := &g.settings_window
	if w.server_page != "" do close_server_page()
	finish_text_edit(commit = true)
	w.recording = nil
	w.category = section
	w.nav_reveal = true
	w.chip = -1

	if len(w.search.text) > 0 && w.counts[section] > 0 {
		w.group_reveal = true
		return
	}
	if len(w.search.text) > 0 {
		line_edit_clear(&w.search)
	}
	w.list_top = true
	refresh_items() // for the keys still to come this frame
}


// The search changed: its results show from their top, where the first
// category with matches is the one chosen
@(private)
search_changed :: proc() {
	w := &g.settings_window
	w.list_top = true
	w.chip = -1
	refresh_items()

	if len(w.search.text) == 0 do return
	if first, found := first_with_matches(); found && first != w.category {
		w.category = first
		w.nav_reveal = true
	}
}


// Enter on a row: flip a choice, edit text, open a list, or record a keybinding
@(private = "file")
activate_item :: proc(item: Setting_Item) {
	switch x in item {
	case Setting:
		info := SETTINGS[x]
		switch v in setting_value(shown_values(x), x) {
		case ^bool:
			on := !v^
			setting_value(edit_values(x), x).(^bool)^ = on

		case ^int, ^f64:
			return

		case ^string:
			if info.picker {
				open_picker(x)
				return
			}
			if info.choices == nil {
				start_text_edit(x)
				return
			}

			// The next choice
			i := 0
			for c, j in info.choices {
				if c == v^ do i = j
			}
			next := info.choices[(i + 1) % len(info.choices)]
			set_string(setting_value(edit_values(x), x).(^string), next)
		}
		scope_changed()

	case Command:
		start_recording(x)

	case Server_Item, Add_Server_Item:
		server_item_activate(item)

	case Plugin_Item:
		plugin_item_toggle(x)

	case Show_User_Item:
		set_scope(.User)
	}
}


// Delete on a row: put it back to its default, or in Project scope have it
// follow the user's setting again
@(private)
reset_item :: proc(item: Setting_Item) {
	switch x in item {
	case Setting:
		s := &g.settings
		if g.settings_window.scope == .User {
			setting_reset(&s.user, x)
			settings_changed()
		} else if x in s.project.set {
			s.project.set -= {x}
			project_settings_changed()
		}
	case Command:
		settings_reset_bindings(x)
	case Server_Item:
		server_item_reset(x)
	case Plugin_Item:
		plugin_item_toggle(x, true)
	case Add_Server_Item, Show_User_Item:
	}
}


@(private)
confirm_reset_all :: proc() {
	ask_reset_settings(g.settings_window.scope)
}


// --- Keybindings -------------------------------------------------------------------

// A command's bindings, and whether it works in terminals, back to the defaults
settings_reset_bindings :: proc(cmd: Command) {
	g.settings.bindings[cmd] = default_bindings(cmd)
	g.settings.terminal_commands -= {cmd}
	g.settings.terminal_commands += DEFAULT_TERMINAL_COMMANDS & {cmd}
	settings_changed()
	set_bind_note(cmd, "")
}


// Whether a command's bindings, or whether it works in terminals, aren't the
// defaults
bindings_changed :: proc(cmd: Command) -> bool {
	in_terminals := cmd in g.settings.terminal_commands
	return g.settings.bindings[cmd] != default_bindings(cmd) ||
	       in_terminals != (cmd in DEFAULT_TERMINAL_COMMANDS)
}


// Records one more binding for a command (the keybinding menu's Add binding)
settings_add_binding :: proc(cmd: Command) {
	if !g.settings_window.open do return
	start_recording(cmd)
}


// A right-click in the settings list (from context_menu_frame, on last frame's
// layout): a keybinding's or a language server's row takes the focus and opens
// its menu
settings_context_menu :: proc() {
	w := &g.settings_window
	on_list := pointer_in(clay.ID("SettingsList"))
	if w.picking || w.server_page != "" || !on_list {
		return
	}

	for item, i in w.items {
		if !pointer_in(item_row_id(item)) do continue

		#partial switch x in item {
		case Command:
			focus_row(i, ring = false)
			full := bindings_count(g.settings.bindings[x]) >= MAX_CHORDS
			open_binding_menu(x, bindings_changed(x), full)

		case Server_Item:
			rows := server_rows()
			if int(x) >= len(rows) do return

			focus_row(i, ring = false)
			row := rows[x]
			_, builtin := langs.builtin_server(row.name)
			open_server_menu(row.name, builtin, row.override != nil)
		}
		return
	}
}


// Waits for a chord to add to a command's bindings, unless it has all it can
@(private = "file")
start_recording :: proc(cmd: Command) {
	w := &g.settings_window
	if bindings_count(g.settings.bindings[cmd]) >= MAX_CHORDS {
		set_bind_note(cmd, full_note())
		return
	}

	set_bind_note(cmd, "")
	w.recording = cmd
}


// While a keybinding waits for keys, adds the chord pressed (a key, or a mouse
// button) to its command's bindings, taking it from the command that had it,
// which the row then says. Returns whether it was waiting
settings_window_record :: proc(chord: Chord) -> bool {
	w := &g.settings_window
	cmd, recording := w.recording.?
	if !w.open || !recording {
		return false
	}
	w.recording = nil

	result, from, taken := bindings_add(&g.settings.bindings, cmd, chord)
	if result == .Added do settings_changed()
	set_bind_note(cmd, binding_note(&g.settings.bindings, cmd, chord, result, from, taken))
	return true
}


@(private = "file")
full_note :: proc() -> string {
	return fmt.tprintf("At most %d bindings: remove one first", MAX_CHORDS)
}


// What a keybinding's row says after adding `chord` to cmd's bindings (see
// bindings_add): where it was taken from, or which command it shares the
// chord with, Markdown files having their own
binding_note :: proc(
	b: ^Bindings,
	cmd: Command,
	chord: Chord,
	result: Binding_Added,
	from: Command,
	taken: bool,
) -> string {
	name := format_chord(chord)
	switch result {
	case .Already_Bound: return fmt.tprintf("%s is bound to this already", name)
	case .Full:          return full_note()
	case .Added:
	}
	if taken do return fmt.tprintf("%s was taken from %s", name, COMMANDS[from].name)

	// A command of the other kind keeps it
	markdown := cmd in MARKDOWN_COMMANDS
	for &chords, other in b {
		same_kind := (other in MARKDOWN_COMMANDS) == markdown
		if same_kind do continue
		if !slice.contains(chords[:], chord) do continue

		if markdown {
			return fmt.tprintf("In Markdown files %s runs this, not %s", name, COMMANDS[other].name)
		}
		return fmt.tprintf("In Markdown files %s runs %s instead", name, COMMANDS[other].name)
	}
	return ""
}


@(private = "file")
set_bind_note :: proc(cmd: Command, note: string) {
	w := &g.settings_window
	set_string(&w.bind_note, note)
	w.bind_note_for = cmd
}


// The focused binding chip, if the focused row has one focused
@(private)
focused_chip :: proc() -> (cmd: Command, i: int, ok: bool) {
	w := &g.settings_window
	row, is_command := focused_row_command()
	if !is_command || row != w.chip_command {
		return
	}
	if w.chip < 0 || w.chip >= bindings_count(g.settings.bindings[row]) {
		return
	}
	return row, w.chip, true
}


// ←→ on a keybinding row: the focus moves between its chips and the row
@(private = "file")
move_chip :: proc(cmd: Command, dir: int) {
	w := &g.settings_window
	current := w.chip_command == cmd ? w.chip : -1
	last := bindings_count(g.settings.bindings[cmd]) - 1

	w.chip = clamp(current + dir, -1, last)
	w.chip_command = cmd
}


// Removes a command's binding i; the focus goes to the chip now in its place,
// else the one before
@(private = "file")
remove_binding :: proc(cmd: Command, i: int) {
	w := &g.settings_window
	bindings_remove(&g.settings.bindings, cmd, i)
	settings_changed()
	set_bind_note(cmd, "")

	if w.chip_command == cmd {
		w.chip = min(w.chip, bindings_count(g.settings.bindings[cmd]) - 1)
	}
}


// Scrolls a list so a row in it is visible, using last frame's layout. Returns
// true if the row was already in view
@(private)
scroll_into_view :: proc(list, row: clay.ElementId) -> bool {
	scroll := clay.GetScrollContainerData(list)
	r, row_ok := element_rect(row)
	l, list_ok := element_rect(list)
	if !scroll.found || !row_ok || !list_ok {
		return false
	}

	if r.y < l.y {
		scroll.scrollPosition.y += l.y - r.y
	} else if r.y + r.h > l.y + l.h {
		scroll.scrollPosition.y -= r.y + r.h - (l.y + l.h)
	} else {
		return true
	}
	return false
}


@(private)
item_row_id :: proc(item: Setting_Item) -> clay.ElementId {
	switch x in item {
	case Setting:         return clay.ID("SettingRow", u32(x))
	case Command:         return clay.ID("BindingRow", u32(x))
	case Server_Item:     return clay.ID("ServerRow", u32(x))
	case Add_Server_Item: return clay.ID("AddServerRow")
	case Plugin_Item:     return clay.ID("PluginRow", u32(x))
	case Show_User_Item:  return clay.ID("ShowUserRow")
	}
	return {}
}


// The id of a row's name and description, beside its control
@(private)
item_text_id :: proc(item: Setting_Item) -> clay.ElementId {
	return clay.ID("SettingRowText", item_row_id(item).id)
}


// The section, and the window's category, a row is in
@(private)
item_section :: proc(item: Setting_Item) -> Section {
	switch x in item {
	case Setting:                      return SETTINGS[x].section
	case Command:                      return .Keybindings
	case Server_Item, Add_Server_Item: return .Language_Servers
	case Plugin_Item:                  return .Plugins
	case Show_User_Item:               return g.settings_window.category
	}
	return .General
}


// --- Picker ------------------------------------------------------------------------

@(private = "file")
open_picker :: proc(x: Setting) {
	w := &g.settings_window
	finish_text_edit(commit = true)
	w.recording = nil

	w.picking = true
	w.picker = x
	w.previewed = false

	// What it can change, as it is: leaving tells a change from a round trip
	w.before_set = g.settings.project.set
	for y in picker_settings(x) {
		setting_copy(&w.before, shown_values(y), y)
	}

	line_edit_clear(&w.filter)
	w.picker_reveal = true
	w.extra_focus = -1

	if i, ok := gfx.theme_index(current_value(.Theme)); ok {
		w.dark_themes = gfx.THEMES[i].dark
	}
	if is_font_setting(x) do gfx.fonts_scan(&g.fonts, again = true)
}


// Whether a picker chooses a font family (listing the installed fonts)
@(private = "file")
is_font_setting :: proc(x: Setting) -> bool {
	return x == .Font_Family || x == .Markdown_Font || x == .Ui_Font
}


// Leaves the list, keeping what it applied: saved to the scope's file, however
// the list closes (Enter, Esc, its back button, the window closing). The
// change was seen as it was made, so leaving never undoes it
@(private = "file")
close_picker :: proc() {
	w := &g.settings_window
	if !w.picking do return

	w.picking = false
	drop_picker_click()
	if w.previewed do keep_previewed()
	w.previewed = false
}


// Saves what the list changed. A setting shown again as it was when the list
// opened is no change: the project doesn't set it unless it did then, and
// with nothing changed no file is written
@(private = "file")
keep_previewed :: proc() {
	w := &g.settings_window
	project := &g.settings.project

	changed := false
	for y in picker_settings(w.picker) {
		if !setting_same(shown_values(y), &w.before, y) {
			changed = true
		} else if w.scope == .Project && y not_in w.before_set {
			project.set -= {y}
		}
	}

	if changed {
		scope_changed()
	} else {
		scope_previewed()
	}
}


// The settings a picker changes: its own and those shown below its list
@(private = "file")
picker_settings :: proc(x: Setting) -> []Setting {
	settings := make([dynamic]Setting, context.temp_allocator)
	append(&settings, x)
	append(&settings, ..picker_extras(x))
	return settings[:]
}


// Before quitting or leaving the project: an option the picker shows is kept
settings_picker_keep :: proc() {
	close_picker()
}


// Before the layout: applies the picker's click from the last frame
settings_window_frame :: proc() {
	w := &g.settings_window
	slider_frame()

	click := w.picker_click
	w.picker_click = nil
	if !w.open || !w.picking {
		free_picker_click(click)
		return
	}

	switch c in click {
	case Picker_Option_Click:
		if c.keep {
			close_picker()
			settings_window_toggle()
		} else {
			preview_option(c.value)
		}
		delete(c.value)

	case Picker_Themes:
		show_dark_themes(c.dark)

	case Picker_Back:
		close_picker()
	}
}


// Queues a click in the picker's page for the next frame, in place of any queued
@(private = "file")
queue_picker_click :: proc(click: Picker_Click) {
	w := &g.settings_window
	free_picker_click(w.picker_click)
	w.picker_click = click
}


@(private = "file")
drop_picker_click :: proc() {
	w := &g.settings_window
	free_picker_click(w.picker_click)
	w.picker_click = nil
}


@(private = "file")
free_picker_click :: proc(click: Picker_Click) {
	if c, is_option := click.(Picker_Option_Click); is_option {
		delete(c.value)
	}
}


@(private = "file")
picker_extras :: proc(x: Setting) -> []Setting {
	#partial switch x {
	case .Font_Family:   return FONT_EXTRAS[:]
	case .Markdown_Font: return MARKDOWN_FONT_EXTRAS[:]
	}
	return nil
}


// Steps one of the picker's extra settings, applied and saved when the list closes
@(private = "file")
step_extra :: proc(x: Setting, dir: int) {
	setting_step(edit_values(x), x, dir)
	g.settings_window.previewed = true
	scope_previewed()
}


// Switches the theme list between dark and light, applying the current family's
// theme of that kind (or the first one)
@(private = "file")
show_dark_themes :: proc(dark: bool) {
	w := &g.settings_window
	if w.dark_themes == dark do return

	w.dark_themes = dark
	i, _ := gfx.theme_index(current_value(.Theme))

	next := -1
	for spec, j in gfx.THEMES {
		if spec.dark != dark do continue

		same_family := spec.family == gfx.THEMES[i].family
		if next < 0 || same_family {
			next = j
		}
		if same_family do break
	}

	line_edit_clear(&w.filter)
	preview_option(gfx.THEMES[next].key)
	w.picker_reveal = true
}


@(private = "file")
picker_handle_event :: proc(event: ^sdl.Event) -> bool {
	w := &g.settings_window

	// The filter has the keys while the list is focused, but for Left and Right
	// in an empty filter (they switch between dark and light themes). Typing or
	// Backspace on an extra setting goes back to the list
	is_key := event.type == .KEY_DOWN
	if event.type == .TEXT_INPUT || (is_key && event.key.key == sdl.K_BACKSPACE) {
		w.extra_focus = -1
	}
	arrow := is_key && (event.key.key == sdl.K_LEFT || event.key.key == sdl.K_RIGHT)
	if w.extra_focus < 0 && !(arrow && len(w.filter.text) == 0) {
		handled, changed := line_edit_event(&w.filter, event)
		if changed do filter_changed()
		if handled do return true
	}
	if event.type != .KEY_DOWN do return event.type == .TEXT_INPUT

	key := event.key
	extras := picker_extras(w.picker)

	switch key.key {
	case sdl.K_ESCAPE:
		close_picker()

	case sdl.K_RETURN, sdl.K_KP_ENTER:
		close_picker()
		settings_window_toggle()

	case sdl.K_TAB:
		// Cycle the list -> each extra setting -> the list
		n := len(extras) + 1
		dir := key.mod & sdl.KMOD_SHIFT != {} ? -1 : +1
		w.extra_focus = (w.extra_focus + 1 + dir + n) % n - 1

	case sdl.K_UP, sdl.K_DOWN:
		dir := key.key == sdl.K_UP ? -1 : +1
		if w.extra_focus >= 0 {
			w.extra_focus = clamp(w.extra_focus + dir, -1, len(extras) - 1)
		} else {
			move_option(dir)
		}

	case sdl.K_LEFT, sdl.K_RIGHT:
		dir := key.key == sdl.K_LEFT ? -1 : +1
		if w.extra_focus >= 0 && w.extra_focus < len(extras) {
			step_extra(extras[w.extra_focus], dir)
		} else if w.picker == .Theme {
			show_dark_themes(dir < 0)
		}

	case sdl.K_PAGEUP:
		move_option(-picker_page_rows())

	case sdl.K_PAGEDOWN:
		move_option(+picker_page_rows())

	case:
		// Find goes to the filter field. The "open settings" shortcut closes the
		// window, the option shown kept
		if cmd, ok := command_for_key(key); ok {
			#partial switch cmd {
			case .Find:
				w.extra_focus = -1
				line_edit_select_all(&w.filter)
			case .Open_Settings:
				return false
			}
		}
	}
	return true
}


// The filter changed: the current option stays while it still matches, else
// the first match shows
@(private = "file")
filter_changed :: proc() {
	w := &g.settings_window
	options := picker_options(w.picker, line_edit_string(&w.filter))
	if len(options) > 0 && option_index(options, current_value(w.picker)) < 0 {
		preview_option(options[0].value)
	}
	w.picker_reveal = true
}


// The options of a picker setting that match `filter`
@(private = "file")
picker_options :: proc(x: Setting, filter: string) -> []Picker_Option {
	all := make([dynamic]Picker_Option, context.temp_allocator)

	#partial switch x {
	case .Theme:
		// Dark and light themes are listed apart, so moving through the list
		// doesn't flash between them
		for spec in gfx.THEMES {
			if spec.dark == g.settings_window.dark_themes {
				append(&all, Picker_Option{spec.key, spec.name, ""})
			}
		}

	case .Font_Family:
		for name in gfx.font_family_names(&g.fonts) {
			append(&all, Picker_Option{name, name, ""})
		}

	case .Markdown_Font, .Ui_Font:
		for name in gfx.all_family_names(&g.fonts) {
			append(&all, Picker_Option{name, name, ""})
		}
	}
	if filter == "" do return all[:]

	query := strings.to_lower(filter, context.temp_allocator)
	shown := make([dynamic]Picker_Option, context.temp_allocator)
	for o in all {
		if matches(query, o.label, o.keywords) do append(&shown, o)
	}
	return shown[:]
}


// A string setting's value as shown
@(private = "file")
current_value :: proc(x: Setting) -> string {
	return setting_value(shown_values(x), x).(^string)^
}


@(private = "file")
option_index :: proc(options: []Picker_Option, value: string) -> int {
	for o, i in options {
		if o.value == value do return i
	}
	return -1
}


// Applies an option, saved when the list closes
@(private = "file")
preview_option :: proc(value: string) {
	x := g.settings_window.picker
	set_string(setting_value(edit_values(x), x).(^string), value)
	g.settings_window.previewed = true
	scope_previewed()
}


// How many options Page Up/Down moves: one fewer than fit in the list
@(private = "file")
picker_page_rows :: proc() -> int {
	l, ok := element_rect(clay.ID("PickerList"))
	if !ok do return 1

	return max(int(l.h / (PICKER_ROW_HEIGHT + 2)) - 1, 1)
}


@(private = "file")
move_option :: proc(dir: int) {
	w := &g.settings_window
	options := picker_options(w.picker, line_edit_string(&w.filter))
	if len(options) == 0 do return

	// From the current option, or from an end if none is shown
	i := option_index(options, current_value(w.picker))
	last := len(options) - 1
	next: int
	if i < 0 {
		next = dir > 0 ? 0 : last
	} else {
		next = clamp(i + dir, 0, last)
	}

	preview_option(options[next].value)
	w.picker_reveal = true
}


// --- UI ----------------------------------------------------------------------------

settings_window_ui :: proc() {
	w := &g.settings_window
	if !w.open do return

	r := w.picking ? picker_rect() : settings_rect()
	backdrop := gfx.theme.backdrop
	if w.picking do backdrop.a = 0 // leave the editor undimmed for previewing

	// The panel moves and resizes to the new page, which fades in. Pages are laid
	// out at the panel's final size, which it clips them to while it moves.
	// The list leaves the rest of the window usable: files can be opened and the
	// editor scrolled to see the change on other text (see ui_interactive)
	panel := clay.ID("Settings")
	if modal_at(panel, r, backdrop, modal = !w.picking) {
		if w.picking {
			picker_page(r.w, r.h)
		} else {
			settings_page(r.w, r.h)
		}
	}

	// A press on a context menu over it, where it may stick out, isn't outside
	if !w.picking && !g.menu.open && clicked_outside(panel, w.opened_at) {
		settings_window_toggle()
	}
}


// The settings window is showing an option list at the side, not covering the window
settings_window_docked :: proc() -> bool {
	return g.settings_window.open && g.settings_window.picking
}


// At the right edge, between the caption strip and the status bar
@(private)
picker_rect :: proc() -> gfx.Rect {
	top := frame_top() + PICKER_MARGIN
	w := min(PICKER_WIDTH, f32(g.window_w) - 2 * PICKER_MARGIN)
	h := max(f32(g.window_h) - top - STATUSBAR_HEIGHT - PICKER_MARGIN, 200)
	return {f32(g.window_w) - w - PICKER_MARGIN, top, w, h}
}


// A list row's fill: selected, else hovered (call it inside the row's config)
@(private = "file")
row_fill :: proc(selected: bool) -> clay.Color {
	if selected do return gfx.theme.selected
	if clay.Hovered() do return gfx.theme.hover
	return {}
}


// --- Controls ----------------------------------------------------------------------

// A setting's control, showing its value in the scope; a change goes to the
// scope's values
@(private)
setting_control :: proc(x: Setting) {
	info := SETTINGS[x]
	list := clay.ID("SettingsList")

	switch v in setting_value(shown_values(x), x) {
	case ^bool:
		choice, changed := segmented(u32(x), {"Off", "On"}, int(v^), list)
		if changed {
			setting_value(edit_values(x), x).(^bool)^ = choice == 1
			scope_changed()
		}

	case ^int, ^f64:
		if info.slider {
			slider(x, list)
			break
		}

		dir := stepper(x, list)
		if dir != 0 {
			setting_step(edit_values(x), x, dir)
			scope_changed()
		}

	case ^string:
		if info.picker {
			picker_button(x, v^)
		} else if info.choices != nil {
			// The choices, capitalized
			names := make([]string, len(info.choices), context.temp_allocator)
			current := 0
			for c, i in info.choices {
				first := strings.to_upper(c[:1], context.temp_allocator)
				names[i] = strings.concatenate({first, c[1:]}, context.temp_allocator)
				if c == v^ do current = i
			}

			choice, changed := segmented(u32(x), names, current, list)
			if changed {
				set_string(setting_value(edit_values(x), x).(^string), info.choices[choice])
				scope_changed()
			}
		} else {
			text_setting_field(x)
		}
	}
}


// A row of mutually exclusive options; `id_base` tells its options' ids apart
// from other rows' (a Setting, or past them). Returns the clicked option if it
// changed
@(private)
segmented :: proc(
	id_base: u32,
	options: []string,
	selected: int,
	within := clay.ElementId{},
) -> (
	choice: int,
	changed: bool,
) {
	if clay.UI()({
		layout = {
			sizing = {height = clay.SizingFixed(CONTROL_HEIGHT)},
			padding = clay.PaddingAll(2),
			childGap = 2,
		},
		backgroundColor = gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		for option, i in options {
			id := clay.ID("SettingOption", id_base * 64 + u32(i))
			is_selected := i == selected

			if clay.UI(id)({
				layout = {
					sizing = {
						width = clay.SizingFit({min = SEGMENT_MIN_WIDTH}),
						height = clay.SizingGrow(),
					},
					padding = {left = 10, right = 10},
					childAlignment = {x = .Center, y = .Center},
				},
				backgroundColor = row_fill(is_selected),
				cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS - 2),
			}) {
				color := is_selected ? gfx.theme.text_bright : gfx.theme.text_dim
				label(option, color, CONTROL_FONT_SIZE)
			}

			if clicked(id, within) && !is_selected {
				choice = i
				changed = true
			}
		}
	}
	return
}


// The narrowest option of a segmented control, and a stepper's value
@(private = "file")
SEGMENT_MIN_WIDTH :: 56
@(private = "file")
STEPPER_VALUE_WIDTH :: 56


// One box of "-" value "+" for a number setting. Returns the direction
// clicked, or 0. `within` is the scroll area it sits in, if any
@(private = "file")
stepper :: proc(x: Setting, within: clay.ElementId) -> (dir: int) {
	value: string
	#partial switch v in setting_value(shown_values(x), x) {
	case ^int: value = fmt.tprintf("%d", v^)
	case ^f64: value = format_decimal(v^)
	}

	if clay.UI()({
		layout = {
			sizing = {height = clay.SizingFixed(CONTROL_HEIGHT)},
			childAlignment = {y = .Center},
		},
		backgroundColor = gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderAll(1)},
	}) {
		if stepper_button(clay.ID("Decrease", u32(x)), "-", within, left = true) do dir = -1

		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingFixed(STEPPER_VALUE_WIDTH)},
				childAlignment = {x = .Center},
			},
		}) {
			label(value, gfx.theme.text_bright, CONTROL_FONT_SIZE)
		}

		if stepper_button(clay.ID("Increase", u32(x)), "+", within, left = false) do dir = +1
	}
	return
}


// A stepper's end, rounded on its outer side
@(private = "file")
stepper_button :: proc(
	id: clay.ElementId,
	text: string,
	within: clay.ElementId,
	left: bool,
) -> bool {
	r: f32 = CONTROL_RADIUS
	corners := clay.CornerRadius{topRight = r, bottomRight = r}
	if left do corners = {topLeft = r, bottomLeft = r}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFixed(CONTROL_HEIGHT), clay.SizingGrow()},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = clay.Hovered() ? gfx.theme.hover : {},
		cornerRadius = corners,
	}) {
		label(text, gfx.theme.text)
	}
	return clicked(id, within)
}


// A slider's value's room, right of its track, and its thumb's radius
SLIDER_VALUE_WIDTH :: 44
SLIDER_THUMB       :: 7
SLIDER_TRACK       :: 4 // the track's thickness


// What the renderer draws for a slider: its track, filled to the value, and
// the thumb there
Slider_Draw :: struct {
	value: f32, // 0..1 along the track
	hot:   bool, // under the pointer or held
}


// A number setting as a track with a thumb, and its value as a percentage. A
// press on the track holds it (slider_frame takes the thumb there), outside
// the row too, until let go. Left and Right step it, Home and End go to its
// ends (rows_key)
@(private = "file")
slider :: proc(x: Setting, within: clay.ElementId) {
	w := &g.settings_window
	info := SETTINGS[x]
	id := slider_id(x)
	if clicked(id, within) {
		w.slider_drag = x
		w.slider_moved = false
	}

	value := setting_value(shown_values(x), x).(^f64)^
	span := info.max - info.min
	along := span > 0 ? f32((value - info.min) / span) : 0
	hot := w.slider_drag == x || (ui_interactive() && pointer_in(id))

	if clay.UI()({
		layout = {
			sizing = {clay.SizingFixed(CONTROL_WIDTH), clay.SizingFixed(CONTROL_HEIGHT)},
			childGap = 8,
			childAlignment = {y = .Center},
		},
	}) {
		draw := Slider_Draw{value = clamp(along, 0, 1), hot = hot}
		if clay.UI(id)({
			layout = {sizing = {clay.SizingGrow(), clay.SizingGrow()}},
			custom = {customData = new_clone(Custom_Data(draw), context.temp_allocator)},
		}) {}

		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingFixed(SLIDER_VALUE_WIDTH)},
				childAlignment = {x = .Right},
			},
		}) {
			label(number_text(x, value), gfx.theme.text_bright, CONTROL_FONT_SIZE)
		}
	}
}


slider_id :: proc(x: Setting) -> clay.ElementId {
	return clay.ID("SettingSlider", u32(x))
}


// Before the layout: a held slider's value follows the pointer along its
// track, in effect at once (the layout may use what a change replaces, so not
// while it is declared); let go, or its window closed, a value it changed is
// applied in full and saved
@(private = "file")
slider_frame :: proc() {
	w := &g.settings_window
	x, held := w.slider_drag.?
	if !held do return

	// Where the pointer is, a click's release too
	r, laid_out := element_rect(slider_id(x))
	if w.open && laid_out {
		slider_drag_to(x, r)
	}

	if !g.mouse_down || !w.open {
		w.slider_drag = nil
		if w.slider_moved do scope_changed()
		w.slider_moved = false
	}
}


// A held slider's value where the pointer is over its track `r` (logical
// pixels): only a new value goes to the scope's layer (a project then sets
// it), in effect but not saved
@(private = "file")
slider_drag_to :: proc(x: Setting, r: gfx.Rect) {
	info := SETTINGS[x]
	inner := max(r.w - 2 * SLIDER_THUMB, 1)
	along := clamp((g.mouse_pos.x - r.x - SLIDER_THUMB) / inner, 0, 1)

	// Whole percents of its range
	span := info.max - info.min
	value := info.min + math.round(f64(along) * 100) / 100 * span
	if setting_value(shown_values(x), x).(^f64)^ == value do return

	setting_value(edit_values(x), x).(^f64)^ = value
	g.settings_window.slider_moved = true
	preview_setting(x)
}


// One setting's value in effect at once, as settings_resolve would make it,
// without applying every setting again (which goes to every terminal, server
// and plugin): a slider while it is dragged, applied in full when let go
@(private = "file")
preview_setting :: proc(x: Setting) {
	s := &g.settings
	from := x in s.project.set ? &s.project.values : &s.user
	setting_copy(&s.values, from, x)
}


// Draws a slider in its box (pixels): the track, accent up to the value, and
// the thumb, larger under the pointer
draw_slider :: proc(d: Slider_Draw, b: clay.BoundingBox, scale: f32) {
	thumb := math.round(SLIDER_THUMB * scale)
	track := math.round(SLIDER_TRACK * scale)
	left := b.x + thumb
	width := max(b.width - 2 * thumb, 0)
	mid := math.round(b.y + b.height / 2)
	at := math.round(left + width * d.value)

	// The track, then its part up to the value
	r := track / 2
	corners := clay.CornerRadius{r, r, r, r}
	top := mid - math.round(track / 2)
	gfx.fill_rounded_rect({left, top, width, track}, corners, gfx.theme.border)
	gfx.fill_rounded_rect({left, top, at - left, track}, corners, gfx.theme.accent)

	// The thumb
	radius := d.hot ? thumb + math.round(scale) : thumb
	color := d.hot ? gfx.theme.accent_hover : gfx.theme.accent
	disc := clay.BoundingBox{at - radius, mid - radius, 2 * radius, 2 * radius}
	gfx.fill_rounded_rect(disc, {radius, radius, radius, radius}, color)
}


// A number setting's value as the window shows it: a slider's as a percentage
// of its range
@(private = "file")
number_text :: proc(x: Setting, v: f64) -> string {
	info := SETTINGS[x]
	if !info.slider do return format_decimal(v)

	span := info.max - info.min
	percent := span > 0 ? (v - info.min) / span * 100 : 0
	return fmt.tprintf("%d%%", int(math.round(percent)))
}


// Shows a picker setting's value; click or Enter to open its list
@(private = "file")
picker_button :: proc(x: Setting, value: string) {
	id := clay.ID("PickerButton", u32(x))

	// The value's name, and whether its font is missing
	text := value
	missing := false
	#partial switch x {
	case .Theme:
		if i, ok := gfx.theme_index(value); ok {
			text = gfx.THEMES[i].name
		}
	case .Font_Family, .Markdown_Font, .Ui_Font:
		missing = gfx.font_family_missing(&g.fonts, value)
	}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFixed(CONTROL_WIDTH), clay.SizingFixed(CONTROL_HEIGHT)},
			padding = {left = 10, right = 6},
			childGap = 6,
			childAlignment = {y = .Center},
		},
		backgroundColor = clay.Hovered() ? gfx.theme.hover : gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow()}},
			clip = row_clip(),
		}) {
			label(text, missing ? gfx.theme.error : gfx.theme.text_bright, CONTROL_FONT_SIZE)
		}
		icon(.Chevron_Right, gfx.theme.text_dim, 15)
	}

	if clicked(id, clay.ID("SettingsList")) do open_picker(x)

	tip := "Choose"
	if missing {
		tip = x == .Font_Family ? MISSING_FONT_TIP : MISSING_SANS_FONT_TIP
	}
	tooltip(id, tip, "Enter")
}


// A one-line text field; click or Enter to edit. Shows the default, dimmed, when empty
@(private = "file")
text_setting_field :: proc(x: Setting) {
	w := &g.settings_window
	id := clay.ID("SettingField", u32(x))
	editing := w.editing == x

	list := clay.ID("SettingsList")
	if clicked(id, list) {
		if !editing do start_text_edit(x)
	} else if editing && g.mouse_pressed && !pointer_in(id) {
		finish_text_edit(commit = true) // clicking elsewhere keeps what was typed
	}
	editing = w.editing == x

	// The value read after keeping what was typed, which replaced it
	value := setting_value(shown_values(x), x).(^string)^
	default := x == .Terminal_Shell ? fmt.tprintf("%s (default)", term.default_shell()) : ""
	look := Field_Look {
		width = CONTROL_WIDTH,
		height = CONTROL_HEIGHT,
		size = CONTROL_FONT_SIZE,
		radius = CONTROL_RADIUS,
		within = list,
		holder = .Settings,
	}
	text_field(id, editing ? &w.edit : nil, default, editing, look, value)
	if !editing do tooltip(id, "Edit", "Enter")
}


// A keybinding may be a key or a mouse side button (MOUSE_BUTTONS)
@(private = "file")
RECORDING_PROMPT :: "Press a key or side button…  (Esc cancels)"


// A command's bindings, each a chip with an x on hover that removes it, then
// Add (the prompt while recording), whether it works in terminals and, when
// any of it isn't the default, Reset. Under the row's name (`stacked`) the
// terminal toggle keeps to the right, so the rows' toggles stay in a column,
// and what doesn't fit the row goes on more lines (binding_lines)
@(private)
keybinding_control :: proc(cmd: Command, list: clay.ElementId, stacked: bool) {
	w := &g.settings_window
	chords := g.settings.bindings[cmd] // a copy: a click below may change them
	in_terminals := cmd in g.settings.terminal_commands
	parts := binding_parts(cmd)
	starts := stacked ? binding_lines(parts, w.row_room) : []int{0}

	if clay.UI()({
		layout = {
			sizing = {width = stacked ? clay.SizingGrow() : clay.SizingFit()},
			layoutDirection = .TopToBottom,
			childGap = CONTROL_SPACING,
		},
	}) {
		for start, line in starts {
			end := line + 1 < len(starts) ? starts[line + 1] : len(parts)
			if clay.UI()({
				layout = {
					sizing = {
						width = stacked ? clay.SizingGrow() : clay.SizingFit(),
						height = clay.SizingFixed(CONTROL_HEIGHT),
					},
					childGap = CONTROL_SPACING,
					childAlignment = {y = .Center},
				},
			}) {
				for part in parts[start:end] {
					binding_part(cmd, part, chords, list)
				}

				// The toggle ends the first line
				if line > 0 do continue
				if stacked do push_right()
				terminal_toggle(cmd, in_terminals, list)
			}
		}
	}
}


// What a keybinding's controls show before its terminal toggle, with its width
@(private = "file")
Binding_Part :: struct {
	kind:  enum {Reset, Chip, Add},
	chord: int, // a chip's, in the command's chords
	width: f32,
}


// The parts of a keybinding's controls before its terminal toggle, in order
// (temp). Their widths are as Clay lays them out, but for Clay measuring text
// by words, to a fraction of a pixel
@(private = "file")
binding_parts :: proc(cmd: Command) -> []Binding_Part {
	w := &g.settings_window
	recording := w.recording == cmd
	chords := g.settings.bindings[cmd]
	count := bindings_count(chords)
	parts := make([dynamic]Binding_Part, 0, MAX_CHORDS + 2, context.temp_allocator)

	// Reset, when changed
	if !recording && bindings_changed(cmd) {
		width := 2 * ROW_PAD_X + control_text_width("Reset")
		append(&parts, Binding_Part{kind = .Reset, width = width})
	}

	// The chips: the chord between two slots for the x
	for chord, i in chords {
		if !chord_bound(chord) do continue

		chip: f32 = 2 * BINDING_CHIP_PAD + 2 * BINDING_X_SLOT + 2 * BINDING_CHIP_GAP
		width := chip + control_text_width(format_chord(chord))
		append(&parts, Binding_Part{kind = .Chip, chord = i, width = width})
	}

	// Add, or the prompt
	add: f32
	switch {
	case recording:
		add = 2 * BINDING_ADD_PAD + control_text_width(RECORDING_PROMPT)
	case count == 0:
		add = 2 * BINDING_ADD_PAD + BINDING_PLUS_SIZE + 4 + control_text_width("Add binding")
	case count < MAX_CHORDS:
		add = BINDING_CHIP_HEIGHT
	}
	if add > 0 do append(&parts, Binding_Part{kind = .Add, width = add})
	return parts[:]
}


@(private = "file")
binding_part :: proc(
	cmd: Command,
	part: Binding_Part,
	chords: [MAX_CHORDS]Chord,
	list: clay.ElementId,
) {
	switch part.kind {
	case .Reset:
		reset_id := clay.ID("BindingReset", u32(cmd))
		if control_button(reset_id, "Reset", "Reset to default", "Del", list) {
			reset_item(cmd)
		}
	case .Chip:
		binding_chip(cmd, part.chord, chords[part.chord], list)
	case .Add:
		recording := g.settings_window.recording == cmd
		add_binding_button(cmd, bindings_count(chords), recording, list)
	}
}


// Where each line of a keybinding's controls starts, in `parts`, when they
// are under its name in `room` (temp): as many as fit on each, the first
// line ending with the terminal toggle
@(private = "file")
binding_lines :: proc(parts: []Binding_Part, room: f32) -> []int {
	starts := make([dynamic]int, 0, 2, context.temp_allocator)
	append(&starts, 0)

	used: f32 = BINDING_CHIP_HEIGHT // the toggle, or its slot
	for part, i in parts {
		width := part.width + CONTROL_SPACING
		start := starts[len(starts) - 1]
		if i > start && used + width + TEXT_SLACK > room {
			append(&starts, i)
			used = 0
			width = part.width
		}
		used += width
	}
	return starts[:]
}


// The width of a keybinding's controls on one line, as keybinding_control
// lays them out
@(private)
binding_controls_width :: proc(cmd: Command) -> f32 {
	width: f32 = BINDING_CHIP_HEIGHT // the terminal toggle, or its slot
	for part in binding_parts(cmd) {
		width += CONTROL_SPACING + part.width
	}
	return width
}


// How many lines a keybinding's controls take under its name
@(private)
binding_line_count :: proc(cmd: Command) -> int {
	return len(binding_lines(binding_parts(cmd), g.settings_window.row_room))
}


// A control's text width
@(private = "file")
control_text_width :: proc(s: string) -> f32 {
	return gfx.text_width(&gfx.text_system, .Body, CONTROL_FONT_SIZE, s)
}


// Whether the command works while a terminal has focus: a terminal icon, lit
// while it does. Editor commands always go to the shell: an empty slot keeps
// the other rows' toggles in a column
@(private = "file")
terminal_toggle :: proc(cmd: Command, on: bool, list: clay.ElementId) {
	slot := clay.SizingFixed(BINDING_CHIP_HEIGHT)
	if cmd in EDITOR_COMMANDS {
		if clay.UI()({layout = {sizing = {slot, slot}}}) {}
		return
	}

	id := clay.ID("BindingTerminal", u32(cmd))
	hovered := pointer_in(id) && pointer_in(list)
	color := gfx.theme.text_faint
	switch {
	case on:      color = gfx.theme.accent
	case hovered: color = gfx.theme.text_dim
	}

	if clay.UI(id)({
		layout = {sizing = {slot, slot}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = hovered ? gfx.theme.hover : {},
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
	}) {
		icon(.Terminal, color, 14)
	}

	tip := on ? "Works while a terminal has focus" : "Goes to the shell while a terminal has focus"
	tooltip(id, tip)
	if clicked(id, list) {
		set_terminal_command(cmd, !on)
	}
}


// Makes a command work while a terminal has focus, or go to the shell
set_terminal_command :: proc(cmd: Command, on: bool) {
	if on {
		g.settings.terminal_commands += {cmd}
	} else {
		g.settings.terminal_commands -= {cmd}
	}
	settings_changed()
}


// A binding chip's and the add button's sizes: the slot for a chip's x, its
// padding and the gap beside its chord; the add button's padding with words
// and its +
@(private = "file")
BINDING_CHIP_HEIGHT :: CONTROL_HEIGHT
@(private = "file")
BINDING_X_SLOT      :: 16
@(private = "file")
BINDING_CHIP_PAD    :: 4
@(private = "file")
BINDING_CHIP_GAP    :: 2
@(private = "file")
BINDING_ADD_PAD     :: 8
@(private = "file")
BINDING_PLUS_SIZE   :: 13


// A binding: the chord, centered between the x shown while the pointer is on
// it and a slot as wide on the other side. A press on the chip focuses it, on
// the x removes the binding
@(private = "file")
binding_chip :: proc(cmd: Command, i: int, chord: Chord, list: clay.ElementId) {
	w := &g.settings_window
	n := u32(cmd) * MAX_CHORDS + u32(i)
	id := clay.ID("BindingChip", n)
	remove := clay.ID("BindingRemove", n)

	_, row_focused := focused_row_command()
	focused := row_focused && w.chip_command == cmd && w.chip == i
	hovered := pointer_in(id) && pointer_in(list)

	if clay.UI(id)({
		layout = {
			sizing = {height = clay.SizingFixed(BINDING_CHIP_HEIGHT)},
			padding = {left = BINDING_CHIP_PAD, right = BINDING_CHIP_PAD},
			childGap = BINDING_CHIP_GAP,
			childAlignment = {y = .Center},
		},
		backgroundColor = hovered ? gfx.theme.hover : gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {
			color = focused ? gfx.theme.accent : gfx.theme.border,
			width = clay.BorderOutside(1),
		},
	}) {
		// The chord between two slots of the same width, so it is centered
		x_slot := clay.SizingFixed(BINDING_X_SLOT)
		if clay.UI(clay.ID("BindingBalance", n))({layout = {sizing = {x_slot, x_slot}}}) {}
		label(format_chord(chord), gfx.theme.text, CONTROL_FONT_SIZE)

		// The x, in a slot that is there either way so chips don't move
		if clay.UI(remove)({
			layout = {
				sizing = {x_slot, x_slot},
				childAlignment = {x = .Center, y = .Center},
			},
			cornerRadius = clay.CornerRadiusAll(3),
			backgroundColor = hovered && clay.Hovered() ? gfx.theme.selected : {},
		}) {
			if hovered do icon(.Close, gfx.theme.text_dim, 12)
		}
	}
	if hovered do tooltip(remove, "Remove", "Del")

	switch {
	case clicked(remove, list):
		remove_binding(cmd, i)
	case clicked(id, list):
		w.chip = i
		w.chip_command = cmd
	}
}


// Adds a binding: records the next chord pressed. Says what it does while
// none is bound, the prompt while recording
@(private = "file")
add_binding_button :: proc(cmd: Command, count: int, recording: bool, list: clay.ElementId) {
	w := &g.settings_window
	id := clay.ID("BindingAdd", u32(cmd))

	// Just the + is a square, centered; with words, padded alike on both sides
	icon_only := !recording && count > 0
	height := clay.SizingFixed(BINDING_CHIP_HEIGHT)
	width := icon_only ? height : clay.SizingFit()
	padding: u16 = icon_only ? 0 : BINDING_ADD_PAD

	if clay.UI(id)({
		layout = {
			sizing = {width, height},
			padding = {left = padding, right = padding},
			childGap = 4,
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = clay.Hovered() || recording ? gfx.theme.hover : gfx.theme.bg,
		cornerRadius = clay.CornerRadiusAll(CONTROL_RADIUS),
		border = {
			color = recording ? gfx.theme.accent : gfx.theme.border,
			width = clay.BorderOutside(1),
		},
	}) {
		switch {
		case recording:
			label(RECORDING_PROMPT, gfx.theme.accent_text, CONTROL_FONT_SIZE)
		case count == 0:
			icon(.Plus, gfx.theme.text_dim, BINDING_PLUS_SIZE)
			label("Add binding", gfx.theme.text_dim, CONTROL_FONT_SIZE)
		case:
			icon(.Plus, gfx.theme.text_dim, BINDING_PLUS_SIZE)
		}
	}

	if !recording do tooltip(id, "Add binding", "Enter")
	if clicked(id, list) {
		if recording {
			w.recording = nil
		} else {
			start_recording(cmd)
		}
	}
}


// The focused row's command, if it is a keybinding row
@(private = "file")
focused_row_command :: proc() -> (cmd: Command, ok: bool) {
	w := &g.settings_window
	if w.zone != .Rows || w.focus < 0 || w.focus >= len(w.items) {
		return
	}
	return w.items[w.focus].(Command)
}


// --- Picker page -------------------------------------------------------------------

@(private = "file")
picker_page :: proc(width, height: f32) {
	w := &g.settings_window
	x := w.picker
	options := picker_options(x, line_edit_string(&w.filter))
	current := current_value(x)
	list := clay.ID("PickerList")

	// Done once the row is in view; the list may not be laid out yet
	if w.picker_reveal {
		i := option_index(options, current)
		if i < 0 || scroll_into_view(list, clay.ID("PickerRow", u32(i))) {
			w.picker_reveal = false
		}
	}

	if clay.UI(clay.ID("PickerPage"))({
		backgroundColor = gfx.theme.panel,
		overlayColor = clear_overlay(gfx.theme.panel),
		cornerRadius = clay.CornerRadiusAll(8),
		transition = transition({.OverlayColor}, enter = .Fade),
		layout = {
			sizing = {clay.SizingFixed(width), clay.SizingFixed(height)},
			layoutDirection = .TopToBottom,
			padding = clay.PaddingAll(SETTINGS_PAD),
			childGap = HEADER_GAP,
		},
	}) {
		// Back button and title
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(HEADER_HEIGHT)},
				childAlignment = {y = .Center},
				childGap = CONTROL_SPACING,
			},
		}) {
			back_id := clay.ID("PickerBack")
			if icon_button(back_id, .Chevron_Left, CONTROL_HEIGHT, 18, "Back to settings", "Esc") {
				queue_picker_click(Picker_Back{})
			}
			label(SETTINGS[x].name, gfx.theme.text_bright, HEADER_FONT, .SemiBold)
		}

		// Dark or light themes, and the filter
		if x == .Theme {
			shown := w.dark_themes ? 0 : 1
			choice, changed := segmented(u32(Setting.Theme), {"Dark", "Light"}, shown)
			if changed do queue_picker_click(Picker_Themes{dark = choice == 0})
		}
		// The filter has the keys while the list (not an extra setting) does
		placeholder := x == .Theme ? "Filter themes" : "Filter fonts"
		filter_id := clay.ID("PickerFilter")
		if clicked(filter_id) do w.extra_focus = -1
		look := Field_Look{height = HEADER_HEIGHT, holder = .Settings}
		text_field(filter_id, &w.filter, placeholder, w.extra_focus < 0, look)

		// The options
		if clay.UI(list)(page_list(clay.GetScrollOffset())) {
			for o, i in options do option_row(x, o, i, o.value == current, list)

			scanning := is_font_setting(x) && !g.fonts.scanned
			note := ""
			switch {
			case scanning:          note = "Looking for installed fonts…"
			case len(options) == 0: note = "No matches"
			}
			if note != "" {
				if clay.UI()({layout = {padding = {left = ROW_PAD_X, top = ROW_PAD_Y}}}) {
					label(note, gfx.theme.text_dim, FONT_SIZE_SMALL)
				}
			}
		}
		list_scrollbar(list, &w.scrollbar_drag, POPUP_LAYER)

		// The settings adjusted along with the list
		extras := picker_extras(x)
		if len(extras) > 0 {
			if clay.UI()({
				layout = {
					sizing = {width = clay.SizingGrow()},
					layoutDirection = .TopToBottom,
					padding = {top = CONTROL_SPACING},
					childGap = ROW_GAP,
				},
				border = {color = gfx.theme.border, width = {top = 1}},
			}) {
				for e, i in extras do extra_row(e, i)
			}
		}

		// The keys
		hints := clay.ID("PickerHints")
		switch {
		case w.extra_focus >= 0: key_hints(hints, "←→ adjust", "↑↓ row", "Enter done")
		case len(extras) > 0:    key_hints(hints, "↑↓ font", "Tab size", "Enter done", "Esc back")
		case x == .Theme:        key_hints(hints, "↑↓ choose", "←→ dark/light", "Enter done")
		case:                    key_hints(hints, "↑↓ choose", "Enter done", "Esc back")
		}
	}
}


// One of the settings below a picker's list: its name and a stepper
@(private = "file")
extra_row :: proc(x: Setting, index: int) {
	w := &g.settings_window
	id := clay.ID("PickerExtra", u32(x))
	focused := w.extra_focus == index
	if clicked(id) do w.extra_focus = index

	if clay.UI(id)({
		layout = {
			sizing = {width = clay.SizingGrow(), height = clay.SizingFixed(EXTRA_ROW_HEIGHT)},
			padding = {left = ROW_PAD_X, right = 4},
			childAlignment = {y = .Center},
		},
		backgroundColor = focused || clay.Hovered() ? gfx.theme.hover : {},
		cornerRadius = clay.CornerRadiusAll(ROW_RADIUS),
		border = {
			color = focused ? gfx.theme.accent : {},
			width = focused ? clay.BorderOutside(1) : {},
		},
	}) {
		label(SETTINGS[x].name, gfx.theme.text)
		push_right()
		dir := stepper(x, {})
		if dir != 0 do step_extra(x, dir)
	}
}


// One option. A click applies it; a second click on the applied one closes the
// window, like Enter
@(private = "file")
option_row :: proc(
	x: Setting,
	o: Picker_Option,
	index: int,
	selected: bool,
	list: clay.ElementId,
) {
	id := clay.ID("PickerRow", u32(index))
	if clicked(id, list) {
		keep := selected && g.mouse_clicks >= 2
		queue_picker_click(Picker_Option_Click{value = strings.clone(o.value), keep = keep})
	}

	if clay.UI(id)({
		layout = {
			sizing = {width = clay.SizingGrow(), height = clay.SizingFixed(PICKER_ROW_HEIGHT)},
			padding = {left = 10, right = 10},
			childGap = 10,
			childAlignment = {y = .Center},
		},
		backgroundColor = row_fill(selected),
		cornerRadius = clay.CornerRadiusAll(ROW_RADIUS),
		border = {
			color = selected ? gfx.theme.accent : {},
			width = selected ? clay.BorderOutside(1) : {},
		},
	}) {
		if x == .Theme {
			if i, ok := gfx.theme_index(o.value); ok {
				theme_swatch(gfx.THEMES[i])
			}
		}

		label(o.label, selected ? gfx.theme.text_bright : gfx.theme.text)

		bundled_mono := x == .Font_Family && o.value == gfx.BUNDLED_FAMILY
		bundled_sans := (x == .Markdown_Font || x == .Ui_Font) && gfx.is_bundled_family(o.value)
		if bundled_mono || bundled_sans {
			push_right()
			label("bundled", gfx.theme.text_dim, FONT_SIZE_SMALL)
		}
	}
}


// A small sample of a theme: its background with a few of its syntax colors
@(private = "file")
theme_swatch :: proc(spec: gfx.Theme_Spec) {
	SAMPLE :: [?]syntax.Highlight{.Keyword, .String, .Function, .Type}

	if clay.UI()({
		layout = {
			sizing = {clay.SizingFixed(44), clay.SizingFixed(20)},
			padding = {left = 6, right = 6},
			childGap = 3,
			childAlignment = {y = .Center},
		},
		backgroundColor = gfx.rgb(spec.bg),
		cornerRadius = clay.CornerRadiusAll(4),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		for h in SAMPLE {
			if clay.UI()({
				layout = {sizing = {clay.SizingFixed(5), clay.SizingFixed(10)}},
				backgroundColor = gfx.rgb(spec.syntax[h]),
				cornerRadius = clay.CornerRadiusAll(1),
			}) {}
		}
	}
}
