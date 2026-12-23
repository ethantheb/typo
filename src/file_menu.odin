package editor

import "core:path/filepath"

import clay "../vendor/clay-odin"
import "gfx"

// The File menu: a button opening the menu of what a File menu has, at the
// window's top left in typo's caption strip, the menu under it; where the
// system draws the window's frame, first in the status bar, the menu above
// it. Each item runs a command as its keys would, showing them, and is off
// where the command doesn't apply (command_applies). A press on the button
// while the menu shows closes it, as any press outside a menu does


FILE_MENU_W    :: 28
FILE_MENU_H    :: 22 // as the folder's name beside it
FILE_MENU_ICON :: 14 // its lines as tall as the name's capitals

// What a File menu has, in the order editors list it: making, opening, the
// file at hand, then typo itself
@(private = "file")
FILE_MENU_ITEMS := [?]Menu_Item {
	{label = "New file", icon = .File_Plus, cmd = .App_Command, command = .New_File},
	{label = "New terminal", icon = .Terminal, cmd = .App_Command, command = .New_Terminal},
	{label = "New window", icon = .App_Window, cmd = .App_Command, command = .New_Window},
	{separator = true},
	{label = "Find file", icon = .Search, cmd = .App_Command, command = .Find_File},
	{label = "Open folder…", icon = .Folder_Open, cmd = .App_Command, command = .Open_Folder},
	{label = "Recent projects", icon = .History, cmd = .App_Command, command = .Open_Project},
	{separator = true},
	{label = "Save", icon = .Save, cmd = .App_Command, command = .Save},
	{label = "Close pane", icon = .Close, cmd = .App_Command, command = .Close_Pane},
	{separator = true},
	{label = "Settings", icon = .Settings, cmd = .App_Command, command = .Open_Settings},
	{label = "Restart typo", icon = .Restart, cmd = .App_Command, command = .Restart_App},
	{label = "Quit", icon = .Log_Out, cmd = .App_Command, command = .Quit},
}


// The button's element id
file_menu_id :: proc() -> clay.ElementId {
	return clay.ID("FileMenu")
}


// The button, `size` big, lit while hovered or while its menu shows
file_menu_button :: proc(size: [2]f32, icon_size: u16) {
	id := file_menu_id()
	open := g.menu.open && g.menu.file_menu
	hovered := ui_interactive() && pointer_in(id)

	background: clay.Color
	switch {
	case open:    background = gfx.theme.selected
	case hovered: background = gfx.theme.hover
	}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFixed(size.x), clay.SizingFixed(size.y)},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(CAPTION_RADIUS),
	}) {
		lit := open || hovered
		icon(.Menu, lit ? gfx.theme.text : gfx.theme.text_dim, icon_size)
	}

	if !open do tooltip(id, "Menu")
	if clicked(id) do file_menu_open()
}


// Opens the menu from the button, its items off where their commands don't
// apply
file_menu_open :: proc() {
	items := FILE_MENU_ITEMS
	for &item in items {
		if !item.separator do item.disabled = !command_applies(item.command)
	}

	menu_open(items[:], "", nil, .Title)
	g.menu.anchor, _ = element_rect(file_menu_id())
	g.menu.file_menu = true
}


// New file: names one in the tree, in the folder of the file being edited
// when it is in the project, else in the project's folder. The tree shows the
// folder, and the sidebar shows. Not without a project
new_file :: proc() -> bool {
	ws := &g.workspace
	if ws.root == "" do return false

	dir := ws.root
	e := focused_editor()
	if e != nil && path_within(e.path, ws.root) {
		dir = file_folder_in_tree(ws, e.path) or_else ws.root
	}

	g.sidebar_visible = true
	create_start(dir, folder = false)
	return true
}


// The folder a file of the project is in, as the tree's row has its path,
// shown: every folder down to it expanded. Not found for the project's own
// files
@(private = "file")
file_folder_in_tree :: proc(ws: ^Workspace, file: string) -> (path: string, ok: bool) {
	workspace_reveal(ws, file)

	folder := filepath.dir(file)
	for node, i in ws.nodes {
		if i > 0 && node.is_dir && same_path(node.path, folder) {
			return node.path, true
		}
	}

	// Its row comes with the folders asked for
	if workspace_listing(ws) && folder != ws.root {
		return folder, true
	}
	return
}
