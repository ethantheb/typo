package editor

import "core:path/filepath"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "langs"
import "mdview"
import "plugins"
import "textedit"

// The right-click menu: on a file or folder in the tree or the space under it,
// on a file under RECENT (files and folders with Git items: git_menu.odin), on
// a pane's title, on a terminal on the shelf, on an editor's text, on an
// editor's change mark (git_marks.odin), on
// the shelf's + and the status bar's terminal button (what new terminals are),
// on a keybinding's or a language server's row in the settings window, a
// plugin's select (its options, plugin_view.odin), a plugin pane's text
// (plugin_select.odin) or a rendered table's row or column handle (a left press:
// mdview/table_controls.odin). The File menu
// (file_menu.odin, a left press on its button) is one too. A
// chosen item runs at the start of the next frame (context_menu_frame). Up and
// Down highlight items, Enter chooses one (menu_handle_event). A press
// outside the menu, or Esc, closes it; so does a shortcut, which then runs


Menu_Command :: enum {
	New_File,
	New_Folder,
	Rename_File,
	Delete_File,
	Pin_File,
	Unpin_File,
	Reveal,           // in the system's file manager
	Add_Binding,      // records one more for `binding`
	Reset_Binding,    // `binding`'s bindings back to the defaults
	Configure_Server, // opens `server`'s page
	Remove_Server,    // asks first
	Reset_Server,     // its table removed: as built in again
	Rename_Terminal,
	Restart_Terminal,
	Pin_Terminal,   // restarts it in herdr-core
	Unpin_Terminal, // restarts it here
	Default_Local,  // new terminals run here
	Default_Pinned, // new terminals run in herdr-core
	Close_Pane,
	App_Command,    // runs the item's `command` as its keys would (the File menu)
	Editor_Command, // runs the item's `command` in the editor
	Open_Change_Diff, // the change's diff, beside the editor
	Stage_Change,
	Unstage_Change,
	Revert_Change,
	Plugin_Choice,  // an option of a plugin's select: the plugin hears the change
	Plugin_Copy,       // a plugin pane's selection
	Plugin_Select_All, // all of its text
	Plugin_Copy_Node,  // the message under the pointer (its node, in `choice`)
	Table_Edit,     // the item's `table_op` on `table`, in the pane's editor

	// A file's or folder's changes in the sidebar (git_menu.odin)
	Git_Open_Changes,
	Git_Mark_Resolved,
	Git_Stage,
	Git_Unstage,
	Git_Discard,
}

Menu_Item :: struct {
	label:     string,
	icon:      gfx.Icon,
	cmd:       Menu_Command,
	danger:    bool,
	command:   Command, // of an App_ or Editor_Command item, its shortcut shown beside it
	table_op:  mdview.Table_Op, // of a Table_Edit item
	disabled:  bool,
	separator: bool, // a line between groups, not an item
	checked:   bool, // a check at its right: the choice in effect
}

Context_Menu :: struct {
	open:   bool,
	at:     [2]f32,
	items:  [MENU_MAX_ITEMS]Menu_Item,
	count:  int,
	path:   string,       // owned; the file or folder it is for
	title:  string,       // a header in place of the path's name, or "" (static)
	server: string,       // owned; the language server it is for, its header
	binding: Command,     // the command whose keybindings it is for
	pane:   ^Pane,        // the pane it is for
	place:  Rename_Place, // where it was opened, where Rename edits the name
	chosen: Maybe(Menu_Command),
	chosen_index: int,    // the item chosen
	opened: u64,          // frame
	change: Change_Ref,   // the change mark it is for, in the pane's editor
	choice: Plugin_Choice, // the plugin's select it is for
	table:  mdview.Table_Ref, // the table row or column it is for, in the pane's editor
	file_menu: bool,      // the File menu (file_menu.odin), its button lit
	anchor: gfx.Rect,     // the button it drops from (the File menu's), else empty
	hot:    Maybe(int),   // the item highlighted, under the pointer or moved to with keys
	pointer: [2]f32,      // where the pointer was last frame, or when it opened
	reveal: bool,         // the keys moved the highlight: scroll to it
}

// A plugin's select the menu lists the options of, or the view (and message)
// the menu on a pane's text is for; its strings are its own, as the plugin's
// tree may be replaced while it is open
Plugin_Choice :: struct {
	plugin:   ^plugins.Plugin,
	view:     u32,
	node:     string,                 // owned
	values:   [MENU_MAX_ITEMS]string, // owned
	labels:   [MENU_MAX_ITEMS]string, // owned
	tips:     [MENU_MAX_ITEMS]string, // owned
	decision: bool,                   // only the user chooses, not typo ctl's input
}

MENU_WIDTH            :: 180
MENU_WIDTH_SHORTCUTS  :: 240 // with shortcuts beside the items
MENU_ROW_HEIGHT       :: 28
MENU_SEPARATOR_HEIGHT :: 9
MENU_MAX_ITEMS        :: plugins.SELECT_MAX_OPTIONS // a plugin's select's options
MENU_WIDTH_CHOICES    :: 220 // a plugin's select

// A file in the tree; its first item pins or unpins it (file_items)
@(private = "file")
FILE_ITEMS := [?]Menu_Item {
	PIN_ITEM,
	REVEAL_ITEM,
	{separator = true},
	{label = "Rename", icon = .Pencil, cmd = .Rename_File},
	{label = "Delete", icon = .Trash,  cmd = .Delete_File, danger = true},
}

@(private = "file")
PIN_ITEM :: Menu_Item{label = "Pin", icon = .Pin, cmd = .Pin_File}

@(private = "file")
UNPIN_ITEM :: Menu_Item{label = "Unpin", icon = .Pin_Off, cmd = .Unpin_File}

@(private = "file")
REVEAL_ITEM :: Menu_Item{label = REVEAL_LABEL, icon = .Folder_Open, cmd = .Reveal}

// A folder in the tree
@(private = "file")
FOLDER_ITEMS := [?]Menu_Item {
	{label = "New file",   icon = .File_Plus,   cmd = .New_File},
	{label = "New folder", icon = .Folder_Plus, cmd = .New_Folder},
	REVEAL_ITEM,
	{separator = true},
	{label = "Rename",     icon = .Pencil,      cmd = .Rename_File},
	{label = "Delete",     icon = .Trash,       cmd = .Delete_File, danger = true},
}

// The empty space under the tree: the workspace root's
@(private = "file")
ROOT_ITEMS := [?]Menu_Item {
	{label = "New file",   icon = .File_Plus,   cmd = .New_File},
	{label = "New folder", icon = .Folder_Plus, cmd = .New_Folder},
	REVEAL_ITEM,
}

// A keybinding's row in the settings window (open_binding_menu turns off what
// doesn't apply)
@(private = "file")
BINDING_ITEMS := [?]Menu_Item {
	{label = "Add binding",      icon = .Plus, cmd = .Add_Binding},
	{label = "Reset to default", icon = .Undo, cmd = .Reset_Binding},
}

// A terminal's; its third item pins or unpins it (terminal_items)
@(private = "file")
TERMINAL_ITEMS := [?]Menu_Item {
	{label = "Rename",  icon = .Pencil,  cmd = .Rename_Terminal},
	{label = "Restart", icon = .Restart, cmd = .Restart_Terminal},
	{label = "Pin",     icon = .Pin,     cmd = .Pin_Terminal},
	{separator = true},
	{label = "Close",   icon = .Close,   cmd = .Close_Pane},
}

// What new terminals are (default_items checks the one in effect)
@(private = "file")
DEFAULT_ITEMS := [?]Menu_Item {
	{label = "Local", icon = .Terminal, cmd = .Default_Local},
	{label = "Pinned", icon = .Pin, cmd = .Default_Pinned},
}

// A rendered table's row handle, each running its `table_op` (open_table_menu
// sets them up and turns off what doesn't apply)
@(private = "file")
TABLE_ROW_ITEMS := [?]Menu_Item {
	{label = "Insert row above", icon = .Plus,         table_op = .Insert_Before},
	{label = "Insert row below", icon = .Plus,         table_op = .Insert_After},
	{separator = true},
	{label = "Move up",          icon = .Chevron_Up,   table_op = .Move_Before},
	{label = "Move down",        icon = .Chevron_Down, table_op = .Move_After},
	{separator = true},
	{label = "Delete row",       icon = .Trash,        table_op = .Delete, danger = true},
}

// ... and its column handle
@(private = "file")
TABLE_COLUMN_ITEMS := [?]Menu_Item {
	{label = "Insert column left",  icon = .Plus,          table_op = .Insert_Before},
	{label = "Insert column right", icon = .Plus,          table_op = .Insert_After},
	{separator = true},
	{label = "Move left",           icon = .Chevron_Left,  table_op = .Move_Before},
	{label = "Move right",          icon = .Chevron_Right, table_op = .Move_After},
	{separator = true},
	{label = "Delete column",       icon = .Trash,         table_op = .Delete, danger = true},
}

@(private = "file")
FILE_PANE_ITEMS := [?]Menu_Item {
	{label = "Rename", icon = .Pencil, cmd = .Rename_File},
	{label = "Delete", icon = .Trash,  cmd = .Delete_File, danger = true},
	{label = "Close",  icon = .Close,  cmd = .Close_Pane},
}

// On an editor's text, each running its command (open_editor_menu sets them up
// and turns off what doesn't apply)
@(private = "file")
EDITOR_ITEMS := [?]Menu_Item {
	{label = "Go to definition", icon = .Go_To,      command = .Go_To_Definition},
	{label = "Find references",  icon = .Search,     command = .Find_References},
	{label = "Rename symbol",    icon = .Pencil,     command = .Rename_Symbol},
	{separator = true},
	{label = "Cut",              icon = .Scissors,   command = .Cut},
	{label = "Copy",             icon = .Copy,       command = .Copy},
	{label = "Paste",            icon = .Clipboard,  command = .Paste},
	{separator = true},
	{label = "Select all",       icon = .Select_All, command = .Select_All},
}


@(private)
menu_open :: proc(items: []Menu_Item, path: string, pane: ^Pane, place: Rename_Place) {
	menu_close()

	m := &g.menu
	m.open = true
	m.at = g.mouse_pos
	m.pointer = g.mouse_pos
	m.count = copy(m.items[:], items)
	m.path = strings.clone(path)
	m.pane = pane
	m.place = place
	m.opened = g.frame
}


menu_close :: proc() {
	m := &g.menu
	delete(m.path)
	delete(m.server)
	delete(m.choice.node)
	for i in 0 ..< MENU_MAX_ITEMS {
		delete(m.choice.values[i])
		delete(m.choice.labels[i])
		delete(m.choice.tips[i])
	}
	m^ = {}
}


// Keys while a menu is open: Up and Down move the highlight over the items
// that apply, Enter chooses the highlighted one, Esc closes. A shortcut
// closes the menu and goes on as it would without it (false); other keys and
// text stay here
menu_handle_event :: proc(event: ^sdl.Event) -> bool {
	m := &g.menu
	if !m.open do return false
	if event.type != .KEY_DOWN do return true

	switch event.key.key {
	case sdl.K_ESCAPE:
		menu_close()
	case sdl.K_UP:
		if menu_takes_input() do menu_step(-1)
	case sdl.K_DOWN:
		if menu_takes_input() do menu_step(+1)
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		if i, ok := m.hot.?; ok && menu_takes_input() {
			m.chosen = m.items[i].cmd
			m.chosen_index = i
		}
	case:
		if _, is_command := command_for_key(event.key); is_command {
			menu_close()
			return false
		}
	}
	return true
}


// Whether this frame's pointer and press, or the key being handled, may move
// the highlight or choose an item: a plugin's decision (its select's
// `decision`) and a message's Copy (the plugin's text, onto the clipboard) take
// only the user's own input, not what typo ctl feeds in
@(private = "file")
menu_takes_input :: proc() -> bool {
	return !g.menu.choice.decision || !g.control_input
}


// Whether item i is highlighted
menu_lit :: proc(i: int) -> bool {
	hot, ok := g.menu.hot.?
	return ok && hot == i
}


// Moves the highlight to the next item that applies in direction `dir`,
// around past either end; from none, to the first or the last
@(private = "file")
menu_step :: proc(dir: int) {
	m := &g.menu
	from, has := m.hot.?
	if !has {
		from = dir > 0 ? -1 : m.count
	}

	for step in 1 ..= m.count {
		i := (from + dir * step + 2 * m.count) % m.count
		item := m.items[i]
		if item.separator || item.disabled {
			continue
		}

		m.hot = i
		m.reveal = true
		return
	}
}


// The menu of a plugin's select, at `at` (under it): its options, the chosen
// one checked, each with its tooltip
open_plugin_menu :: proc(v: ^Plugin_View, n: ^plugins.Node, at: [2]f32) {
	menu_close()

	m := &g.menu
	m.open = true
	m.at = at
	m.pointer = g.mouse_pos
	m.opened = g.frame
	m.choice.plugin = v.plugin
	m.choice.view = v.id
	m.choice.node = strings.clone(n.id)
	m.choice.decision = .Decision in n.flags

	m.count = min(len(n.options), MENU_MAX_ITEMS)
	for o, i in n.options[:m.count] {
		m.choice.values[i] = strings.clone(o.value)
		m.choice.labels[i] = strings.clone(o.label)
		m.choice.tips[i] = strings.clone(o.tip)
		m.items[i] = {
			label   = m.choice.labels[i],
			cmd     = .Plugin_Choice,
			checked = o.value == n.value,
		}
	}
}


// A plugin's select's option was chosen: its plugin hears it, if the view is
// still open
@(private = "file")
run_plugin_choice :: proc() {
	m := &g.menu
	c := &m.choice
	v := plugin_view_by_id(c.plugin, c.view)
	if v == nil do return

	plugins.post_ui(v.plugin, v.id, c.node, .Change, c.values[m.chosen_index])
}


// The menu on a keybinding's row in the settings window: Add unless it has all
// the bindings it can, Reset while they aren't the defaults
open_binding_menu :: proc(cmd: Command, changed, full: bool) {
	items := BINDING_ITEMS
	items[0].disabled = full
	items[1].disabled = !changed

	menu_open(items[:], "", nil, .Title)
	g.menu.title = COMMANDS[cmd].name
	g.menu.binding = cmd
}


// The menu on a language server's row in the settings window: its page, then
// Remove for a server the settings added, else Reset while its table changes it
open_server_menu :: proc(name: string, builtin, has_table: bool) {
	items := [?]Menu_Item {
		{label = "Configure", icon = .Settings, cmd = .Configure_Server},
		{separator = true},
		{label = "Remove server", icon = .Trash, cmd = .Remove_Server, danger = true},
	}
	if builtin {
		items[2] = {
			label    = "Reset to built-in",
			icon     = .Undo,
			cmd      = .Reset_Server,
			disabled = !has_table,
		}
	}

	menu_open(items[:], "", nil, .Title)
	g.menu.server = strings.clone(name)
}


// Before the panes' frames: runs a chosen item, closes the menu on a press
// outside it (which does nothing else), opens one on a right-click
context_menu_frame :: proc() {
	m := &g.menu

	if cmd, ok := m.chosen.?; ok {
		m.chosen = nil
		run_menu_command(cmd)
		menu_close()
	}

	// A press outside closes it
	pressed := g.mouse_pressed || g.right_pressed
	if m.open && pressed && m.opened != g.frame && !pointer_in(clay.ID("ContextMenu")) {
		menu_close()
		g.mouse_pressed = false
	}

	if !g.right_pressed || g.panes.drag.pane != nil {
		return
	}

	// A keybinding's or a language server's row in the settings window
	if g.settings_window.open && !g.dialog.open && pointer_in(clay.ID("Settings")) {
		settings_context_menu()
		return
	}
	if !ui_interactive() do return

	// What new terminals are: on the shelf's + or the status bar's button
	on_new := pointer_on_sidebar() && pointer_in(clay.ID("NewTerminal"))
	if on_new || pointer_in(clay.ID("TerminalToggle")) {
		menu_open(default_items(), "", nil, .Shelf)
		g.menu.title = "New terminals"
		return
	}

	// A pane's title, or a terminal on the shelf
	for p in g.panes.open {
		if pane_live(p) && pointer_in(clay.ID("PaneTitle", p.id)) {
			switch c in p.content {
			case ^Editor:               menu_open(FILE_PANE_ITEMS[:], c.path, p, .Title)
			case ^Terminal:             menu_open(terminal_items(c), "", p, .Title)
			case ^Git_View, ^Diff_View, ^Plugin_View: // no menu
			}
			return
		}

		on_shelf := pointer_in(clay.ID("ShelfRow", p.id)) && pointer_in(clay.ID("ShelfList"))
		if pointer_on_sidebar() && on_shelf {
			menu_open(terminal_items(p.content.(^Terminal)), "", p, .Shelf)
			return
		}
	}

	// An editor's text, a diff's side's too
	for p in g.panes.open {
		e := pane_editor(p)
		if e == nil || !pane_live(p) || e.status != .Text {
			continue
		}

		if !pointer_in(editor_element(p)) do continue
		if hunk := change_at(e, g.mouse_pos); hunk >= 0 {
			open_change_menu(e, hunk)
			return
		}
		if editor_text_hit(e, g.mouse_pos) {
			open_editor_menu(p, e)
			return
		}
	}

	// A plugin pane's text
	for p in g.panes.open {
		if plugin_text_menu(p) do return
	}

	// A file under RECENT: pinning it or not, showing it in the file manager,
	// and its Git items
	if path, ok := recent_file_under_pointer(); ok {
		item := project_pinned(path) ? UNPIN_ITEM : PIN_ITEM
		items := with_git_items({item, REVEAL_ITEM}, path, .Recent_File)
		menu_open(items, path, nil, .Tree)
		return
	}

	// A file or folder in the tree, or the space under it (the project's folder)
	if index, ok := tree_row_under_pointer(); ok {
		node := g.workspace.nodes[index]
		items := node.is_dir ? FOLDER_ITEMS[:] : file_items(node.path)
		place: Git_Menu_Place = node.is_dir ? .Folder : .Tree_File
		items = with_git_items(items, node.path, place)
		menu_open(items, node.path, nil, .Tree)
	} else if pointer_on_sidebar() && pointer_in(clay.ID("SidebarFiles")) {
		root := g.workspace.root
		menu_open(with_git_items(ROOT_ITEMS[:], root, .Folder), root, nil, .Tree)
	}
}


// A file's items in the tree, the first pinning it or, if pinned, unpinning it
// (temp)
@(private = "file")
file_items :: proc(path: string) -> []Menu_Item {
	items := make([]Menu_Item, len(FILE_ITEMS), context.temp_allocator)
	copy(items, FILE_ITEMS[:])
	if project_pinned(path) do items[0] = UNPIN_ITEM
	return items
}


// A file's or folder's items with its Git items after their first group, set
// apart (temp)
@(private = "file")
with_git_items :: proc(
	items: []Menu_Item,
	path: string,
	place: Git_Menu_Place,
) -> []Menu_Item {
	git_items := git_menu_items(path, place)
	if len(git_items) == 0 do return items

	// The first group ends at its separator, or with the items
	at := len(items)
	for item, i in items {
		if item.separator {
			at = i
			break
		}
	}

	out := make([dynamic]Menu_Item, 0, len(items) + len(git_items) + 1, context.temp_allocator)
	append(&out, ..items[:at])
	append(&out, Menu_Item{separator = true})
	append(&out, ..git_items)
	append(&out, ..items[at:])
	return out[:]
}


// A terminal's items, the third pinning it (unless herdr-core isn't there) or,
// if pinned, unpinning it (temp)
@(private = "file")
terminal_items :: proc(t: ^Terminal) -> []Menu_Item {
	items := make([]Menu_Item, len(TERMINAL_ITEMS), context.temp_allocator)
	copy(items, TERMINAL_ITEMS[:])
	if t.persistent {
		items[2] = {label = "Unpin", icon = .Pin_Off, cmd = .Unpin_Terminal}
	} else {
		items[2].disabled = persist_missing() || !persist_possible()
	}
	return items
}


// What new terminals can be, the one in effect checked (temp)
@(private = "file")
default_items :: proc() -> []Menu_Item {
	items := make([]Menu_Item, len(DEFAULT_ITEMS), context.temp_allocator)
	copy(items, DEFAULT_ITEMS[:])
	pinned := persist_wanted()
	items[0].checked = !pinned
	items[1].checked = pinned
	items[1].disabled = !pinned && persist_missing()
	return items
}


// The menu on an editor's text: a click outside the selection first moves the
// caret there, as in other editors, so the items act on what was clicked
@(private = "file")
open_editor_menu :: proc(p: ^Pane, e: ^Editor) {
	offset := e.kind.offset_at(e, g.mouse_pos)
	inside := false
	for s in e.sels {
		lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
		if lo != hi && offset >= lo && offset <= hi {
			inside = true
		}
	}
	if !inside {
		textedit.show_caret(e, false)
		textedit.set_single_selection(e, {offset, offset, -1})
		textedit.normalize(e)
	}
	pane_focus(p)

	// What applies here
	has_selection := false
	for s in e.sels {
		if s.anchor != s.head do has_selection = true
	}
	items := EDITOR_ITEMS
	for &item in items {
		if !item.separator do item.cmd = .Editor_Command
		#partial switch item.command {
		case .Go_To_Definition: item.disabled = langs.client_with(&e.lsp, .Definition) == nil
		case .Find_References:  item.disabled = langs.client_with(&e.lsp, .References) == nil
		case .Rename_Symbol:    item.disabled = langs.client_with(&e.lsp, .Rename) == nil
		case .Cut, .Copy:       item.disabled = !has_selection
		}
	}
	menu_open(items[:], "", p, .Title)
}


// The menu on an editor's change mark (hunk `hunk` of its change marks): what
// applies to it, staged or not
open_change_menu :: proc(e: ^Editor, hunk: int) {
	p := pane_of_editor(e)
	if p == nil do return

	pane_focus(p)
	parts := e.changes.hunks[hunk].parts
	items := make([dynamic]Menu_Item, context.temp_allocator)
	append(&items, Menu_Item{label = "Open diff", icon = .Git_Compare, cmd = .Open_Change_Diff})
	if .Unstaged in parts {
		append(&items, Menu_Item{label = "Stage change", icon = .Plus, cmd = .Stage_Change})
	}
	if .Staged in parts {
		append(&items, Menu_Item{label = "Unstage change", icon = .Minus, cmd = .Unstage_Change})
	}
	if .Unstaged in parts {
		label := .Staged in parts ? "Revert to staged version" : "Revert change"
		append(&items, Menu_Item{separator = true})
		append(&items, Menu_Item{label = label, icon = .Undo, cmd = .Revert_Change})
	}

	menu_open(items[:], "", p, .Title)
	g.menu.title = change_title(e, hunk)
	g.menu.change = {hunk, e.changes.generation}
}


// The menu of a rendered table's row or column handle, at `at` (under it)
open_table_menu :: proc(e: ^Editor, ref: mdview.Table_Ref, at: [2]f32) {
	p := pane_of_editor(e)
	if p == nil do return

	items := ref.axis == .Row ? TABLE_ROW_ITEMS : TABLE_COLUMN_ITEMS
	for &item in items {
		if item.separator do continue

		item.cmd = .Table_Edit
		item.disabled = !mdview.table_op_applies(ref, item.table_op)
	}

	pane_focus(p)
	menu_open(items[:], "", p, .Title)
	g.menu.at = at
	g.menu.table = ref
	switch {
	case ref.axis == .Column: g.menu.title = "Column"
	case ref.index == 0:      g.menu.title = "Header row"
	case:                     g.menu.title = "Row"
	}
}


@(private = "file")
run_menu_command :: proc(cmd: Menu_Command) {
	m := &g.menu

	switch cmd {
	case .Editor_Command:
		// The item's command, in the editor the menu is on
		e := pane_editor(m.pane)
		if e != nil do editor_run_command(e, m.items[m.chosen_index].command)
	case .New_File:        create_start(m.path, folder = false)
	case .New_Folder:      create_start(m.path, folder = true)
	case .Rename_File:     rename_start_file(m.path, m.place, m.pane)
	case .Delete_File:     ask_delete_file(m.path)
	case .Pin_File:        project_pin(m.path)
	case .Unpin_File:      project_unpin(m.path)
	case .Reveal:          reveal_path(m.path)
	case .Add_Binding:     settings_add_binding(m.binding)
	case .Reset_Binding:   settings_reset_bindings(m.binding)
	case .Remove_Server:   queue_server_op(.Remove, m.server)
	case .Reset_Server:    queue_server_op(.Reset, m.server)
	case .Configure_Server:
		if g.settings_window.open do open_server_page(m.server)
	case .Rename_Terminal: rename_start_terminal(m.pane, m.place)
	case .Pin_Terminal:    terminal_ask_repin(m.pane, pinned = true)
	case .Unpin_Terminal:  terminal_ask_repin(m.pane, pinned = false)
	case .Default_Local:   persist_set_wanted(false)
	case .Default_Pinned:  persist_set_wanted(true)
	case .Close_Pane:      pane_close(m.pane)
	case .App_Command:     run_command(m.items[m.chosen_index].command)
	case .Open_Change_Diff, .Stage_Change, .Unstage_Change, .Revert_Change:
		run_change_command(cmd)
	case .Git_Open_Changes, .Git_Mark_Resolved, .Git_Stage, .Git_Unstage, .Git_Discard:
		git_menu_run(cmd, m.path)
	case .Plugin_Choice:
		run_plugin_choice()
	case .Plugin_Copy, .Plugin_Select_All, .Plugin_Copy_Node:
		plugin_text_menu_run(cmd)
	case .Table_Edit:
		// On the table as it was when the menu opened (table_edit refuses
		// another text)
		e := pane_editor(m.pane)
		if e != nil && e.status == .Text {
			op := m.items[m.chosen_index].table_op
			mdview.table_edit(&e.md_view, m.table, op)
		}
	case .Restart_Terminal:
		if t, ok := m.pane.content.(^Terminal); ok {
			terminal_restart(t)
			pane_show(m.pane)
		}
	}
}


// A change mark's item, on the editor the menu is on
@(private = "file")
run_change_command :: proc(cmd: Menu_Command) {
	m := &g.menu
	e := pane_editor(m.pane)
	if e == nil do return

	#partial switch cmd {
	case .Open_Change_Diff: git_change_open_diff(m.pane, e, m.change)
	case .Stage_Change:     git_change_stage(e, m.change)
	case .Unstage_Change:   git_change_unstage(e, m.change)
	case .Revert_Change:    git_change_revert(e, m.change)
	}
}


@(private = "file")
menu_separator :: proc() {
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(MENU_SEPARATOR_HEIGHT)},
			padding = {left = 8, right = 8, top = 4},
		},
	}) {
		if clay.UI()({
			layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(1)}},
			backgroundColor = gfx.theme.border,
		}) {}
	}
}


context_menu_ui :: proc() {
	m := &g.menu
	if !m.open do return

	g.in_popup = true
	defer g.in_popup = false

	// Wider with shortcuts beside the items
	header := m.title
	if header == "" && m.path != "" {
		header = filepath.base(m.path)
	}
	if header == "" do header = m.server
	width: f32 = MENU_WIDTH
	items_h: f32 = 0
	for item in m.items[:m.count] {
		if shows_shortcut(item) do width = MENU_WIDTH_SHORTCUTS
		if item.cmd == .Plugin_Choice do width = MENU_WIDTH_CHOICES
		items_h += item.separator ? MENU_SEPARATOR_HEIGHT : MENU_ROW_HEIGHT
	}

	// Items past the room they have scroll (a plugin's long select)
	header_h: f32 = header != "" ? 26 : 0
	x, y, list_h := menu_place(width, 8 + header_h, items_h)
	scrolls := list_h < items_h

	if clay.UI(clay.ID("ContextMenu"))(raised_panel(
		layout = {
			sizing = {width = clay.SizingFixed(width)},
			layoutDirection = .TopToBottom,
			padding = {4, 4, 4, 4},
		},
		floating = {attachTo = .Root, offset = {x, y}, zIndex = MENU_LAYER},
	)) {
		// The name of what it is for
		if header != "" {
			if clay.UI()({
				layout = {
					sizing = {width = clay.SizingGrow()},
					padding = {left = 8, right = 8, top = 2, bottom = 4},
				},
				clip = {horizontal = true},
			}) {
				label(header, gfx.theme.text_faint, FONT_SIZE_SMALL)
			}
		}

		list := clay.ID("ContextMenuList")
		if scrolls && g.frame <= m.opened + 1 {
			reveal_checked(list) // once the list is laid out
		}
		if hot, ok := m.hot.?; ok && m.reveal {
			m.reveal = false
			if scrolls do reveal_item(list, hot)
		}
		if clay.UI(list)({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(list_h)},
				layoutDirection = .TopToBottom,
				padding = {right = scrolls ? SCROLLBAR_GUTTER : 0},
			},
			clip = scrolls ? {vertical = true, childOffset = clay.GetScrollOffset()} : {},
		}) {
			menu_items_ui()
		}
		if scrolls do list_scrollbar(list, &menu_list_drag, MENU_LAYER)
	}
}


// The menu's layer, above popups and below dialogs, which the status bar's
// popups share
MENU_LAYER :: 120

// The drag of the scroll bar of a menu too long for the window
@(private = "file")
menu_list_drag: Maybe(f32)


// Where a menu goes, given its width, its height beside its rows (`frame`)
// and its rows' height, and how tall its list of rows is (less than the rows
// where it scrolls): at the pointer, or above it where there is no room below.
// A menu from a button drops below it, or rises above it in the window's
// lower half (the status bar), never over what is beyond the button (the
// caption strip)
@(private = "file")
menu_place :: proc(width, frame, rows: f32) -> (x, y, list_h: f32) {
	m := &g.menu
	window := [2]f32{f32(g.window_w), f32(g.window_h)}

	// At the pointer
	a := m.anchor
	if a == {} {
		x = clamp(m.at.x, 4, window.x - width - 4)
		list_h = min(rows, max(window.y - 8 - frame, MENU_ROW_HEIGHT))
		y = m.at.y
		if y + frame + list_h > window.y - 4 {
			y = max(m.at.y - frame - list_h, 4)
		}
		return
	}

	// From a button
	x = clamp(a.x, 4, window.x - width - 4)
	if a.y + a.h / 2 < window.y / 2 {
		y = a.y + a.h + 4
		list_h = min(rows, max(window.y - 4 - y - frame, MENU_ROW_HEIGHT))
	} else {
		bottom := a.y - 4
		list_h = min(rows, max(bottom - 4 - frame, MENU_ROW_HEIGHT))
		y = bottom - frame - list_h
	}
	return
}


// Scrolls a long menu to its checked item
@(private = "file")
reveal_checked :: proc(list: clay.ElementId) {
	m := &g.menu
	for item, i in m.items[:m.count] {
		if item.checked do reveal_item(list, i)
	}
}


// Scrolls a long menu to show item i
@(private = "file")
reveal_item :: proc(list: clay.ElementId, i: int) {
	scroll := clay.GetScrollContainerData(list)
	if !scroll.found do return

	// The item's place in the list
	top: f32 = 0
	for item in g.menu.items[:i] {
		top += item.separator ? MENU_SEPARATOR_HEIGHT : MENU_ROW_HEIGHT
	}

	// scrollPosition is negative: content offset upward
	view := scroll.scrollContainerDimensions.height
	if top < -scroll.scrollPosition.y {
		scroll.scrollPosition.y = -top
	} else if top + MENU_ROW_HEIGHT > -scroll.scrollPosition.y + view {
		scroll.scrollPosition.y = -(top + MENU_ROW_HEIGHT - view)
	}
}


// Whether an item runs a command, whose key it shows at its right
@(private = "file")
shows_shortcut :: proc(item: Menu_Item) -> bool {
	#partial switch item.cmd {
	case .App_Command, .Editor_Command, .Plugin_Copy, .Plugin_Select_All:
		return true
	}
	return false
}


// The menu's items, the highlighted one lit: the one the pointer moved onto,
// or the keys moved to since (a decision's, by the user's own pointer only)
@(private = "file")
menu_items_ui :: proc() {
	m := &g.menu
	moved := g.mouse_pos != m.pointer && menu_takes_input()
	m.pointer = g.mouse_pos
	if moved do m.hot = nil

	for item, i in m.items[:m.count] {
		if item.separator {
			menu_separator()
			continue
		}

		id := clay.ID("MenuItem", u32(i))
		if moved && !item.disabled && pointer_in(id) {
			m.hot = i
		}

		// Its colors: red for a danger, faint while it doesn't apply
		text_color := item.danger ? gfx.theme.error : gfx.theme.text
		icon_color := item.danger ? gfx.theme.error : gfx.theme.text_dim
		if item.disabled {
			text_color, icon_color = gfx.theme.text_faint, gfx.theme.text_faint
		}

		if clay.UI(id)({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(MENU_ROW_HEIGHT)},
				padding = {left = 8, right = 8},
				childGap = 9,
				childAlignment = {y = .Center},
			},
			backgroundColor = menu_lit(i) ? gfx.theme.hover : {},
			cornerRadius = clay.CornerRadiusAll(5),
		}) {
			if item.cmd != .Plugin_Choice do icon(item.icon, icon_color, 14)
			label(item.label, text_color, FONT_SIZE_SIDEBAR)
			if shows_shortcut(item) {
				push_right()
				label(first_chord_label(item.command), gfx.theme.text_faint, FONT_SIZE_SMALL)
			}
			if item.checked {
				push_right()
				icon(.Check, gfx.theme.accent_text, 14)
			}
		}

		if item.cmd == .Plugin_Choice && m.choice.tips[i] != "" {
			tooltip(id, m.choice.tips[i])
		}
		if clicked(id) && !item.disabled && menu_takes_input() {
			m.chosen = item.cmd
			m.chosen_index = i
		}
	}
}
