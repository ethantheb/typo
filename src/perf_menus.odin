package editor

import "core:fmt"
import "core:os"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "langs"

// A perf phase for the right-click menus beyond the tree's basics: Open in
// Explorer on a file and on the space under the tree (the file manager replaced
// by reveal_hook), a keybinding's Reset and a server's Remove in the settings
// window, and a search's results kept where they were scrolled across a
// server's page


@(private = "file")
menus_perf: struct {
	step:     int,
	revealed: string, // owned; what Open in Explorer last showed
	scroll:   f32,    // the settings list's position before a server's page
	row:      gfx.Rect, // a keybinding's row there
	command:  Command,  // that row's
}

@(private = "file")
CUSTOM_SERVER :: "perf-custom"


@(private = "file")
record_reveal :: proc(path: string) {
	delete(menus_perf.revealed)
	menus_perf.revealed = strings.clone(path)
}


// Right-clicks a file in the tree and the space under it, choosing Open in
// Explorer each time; then in the settings window resets a keybinding from its
// row's menu, opens a server's page and comes back to the list as it was
// scrolled, and removes the server from its row's menu
phase_more_menus :: proc(p: ^Perf, frame: int) -> bool {
	mp := &menus_perf
	w := &g.settings_window
	file := path_in_dir(p, "reveal_me.txt")
	sidebar := Command.Toggle_Sidebar

	if frame == 0 {
		mp.step = 1
		p.mark_frame = frame
		reveal_hook = record_reveal
		g.sidebar_visible = true
		_ = os.write_entire_file(file, transmute([]u8)string("shown"))
		perf_refresh_tree()
		return false
	}
	waited := frame - p.mark_frame

	switch mp.step {
	case 1: // right-click the file's row, once the sidebar is uncovered
		if g.animating && waited < 600 {
			return false
		}

		r, shown := element_rect(tree_row_id(file))
		if !shown && waited < 60 {
			return false
		}
		check(p, "the file is in the tree", shown)
		if !shown do return finish_more_menus(file)
		right_click_at(r)
		menus_next(p, frame)

	case 2: // Open in Explorer
		reveal := menu_item_index(.Reveal)
		labeled := reveal >= 0 && g.menu.items[reveal].label == REVEAL_LABEL
		check(p, "a file's menu has " + REVEAL_LABEL, g.menu.open && labeled)
		click_menu_item(reveal)
		menus_next(p, frame)

	case 3: // the file shown; right-click under the files
		if mp.revealed == "" && waited < 10 {
			return false
		}

		check(p, REVEAL_LABEL + " shows the file", same_path(mp.revealed, file))
		r, _ := element_rect(clay.ID("SidebarFiles"))
		g.mouse_pos, g.right_pressed = {r.x + 40, r.y + r.h - 10}, true
		set_string(&mp.revealed, "")
		menus_next(p, frame)

	case 4: // the root's menu: New file, Open in Explorer
		m := &g.menu
		root_menu := m.open && m.path == g.workspace.root && menu_item_index(.New_File) == 0
		check(p, "right-click under the files offers " + REVEAL_LABEL, root_menu)
		click_menu_item(menu_item_index(.Reveal))
		menus_next(p, frame)

	case 5: // the project shown; a keybinding changed, a server added, the settings
		if mp.revealed == "" && waited < 10 {
			return false
		}

		check(p, "under the files it shows the project", mp.revealed == g.workspace.root)
		g.settings.bindings[sidebar] = {}
		langs.server_override(&g.settings.servers, CUSTOM_SERVER)
		settings_changed()
		settings_window_toggle()
		menus_next(p, frame)

	case 6: // its row in view
		if g.animating && waited < 600 {
			return false
		}

		settings_focus_item(sidebar)
		menus_next(p, frame)

	case 7: // once it is in view
		r, shown := element_rect(item_row_id(sidebar))
		if (!shown || w.reveal > 0) && waited < 60 {
			return false
		}

		right_click_at(r)
		menus_next(p, frame)

	case 8: // the row's menu resets it
		reset := menu_item_index(.Reset_Binding)
		titled := g.menu.open && g.menu.title == COMMANDS[sidebar].name
		on := reset >= 0 && !g.menu.items[reset].disabled
		check(p, "right-click on a changed keybinding offers Reset", titled && on)
		click_menu_item(reset)
		menus_next(p, frame)

	case 9: // again, now that it is the default
		if waited < 2 do return false

		check(p, "Reset from the menu puts its bindings back", !bindings_changed(sidebar))
		r, _ := element_rect(item_row_id(sidebar))
		right_click_at(r)
		menus_next(p, frame)

	case 10: // Reset is off; then a search's results, which a server's row is among
		reset := menu_item_index(.Reset_Binding)
		off := g.menu.open && reset >= 0 && g.menu.items[reset].disabled
		check(p, "a keybinding at its defaults has Reset off", off)
		menu_close()

		line_edit_set(&w.search, "e", 1, 1)
		search_changed()
		menus_next(p, frame)

	case 11: // scrolled down: a server's page from there, after noting a row in view
		if waited < 2 do return false
		if waited == 2 {
			data := clay.GetScrollContainerData(clay.ID("SettingsList"))
			if data.found do data.scrollPosition.y = -600
			return false
		}
		if waited < 4 do return false

		list, _ := element_rect(clay.ID("SettingsList"))
		for cmd in Command {
			r, shown := element_rect(item_row_id(cmd))
			if shown && r.y > list.y {
				mp.command = cmd
				mp.row = r
				break
			}
		}
		mp.scroll = w.list_scroll
		check(p, "the settings list is scrolled", mp.scroll < -100)
		open_server_page(CUSTOM_SERVER)
		menus_next(p, frame)

	case 12: // Esc back to the list
		if waited < 2 do return false

		_, page := element_rect(clay.ID("ServerPage"))
		check(p, "the server's page shows", page && w.server_page == CUSTOM_SERVER)
		perf_press(sdl.K_ESCAPE)
		menus_next(p, frame)

	case 13: // the list's first frame back: where it was
		data := clay.GetScrollContainerData(clay.ID("SettingsList"))
		r, shown := element_rect(item_row_id(mp.command))
		kept := w.server_page == "" && data.found && data.scrollPosition.y == mp.scroll
		in_place := shown && abs(r.y - mp.row.y) < 0.5
		check(p, "back from a server's page the list is where it was", kept && in_place)
		menus_next(p, frame)

	case 14: // and stays there
		r, _ := element_rect(item_row_id(mp.command))
		check(p, "the list doesn't move after its first frame back", abs(r.y - mp.row.y) < 0.5)

		list, _ := element_rect(clay.ID("SettingsList"))
		g.mouse_pos = {list.x + list.w / 2, list.y + list.h / 2}
		menus_next(p, frame)

	case 15: // the wheel, once the page has faded in (it takes no pointer before)
		if g.animating && waited < 600 {
			return false
		}

		mp.scroll = w.list_scroll
		g.wheel = {0, -1}
		menus_next(p, frame)

	case 16: // it scrolls; then search for the server
		if w.list_scroll == mp.scroll && waited < 120 {
			return false
		}

		check(p, "the wheel scrolls the list back from the page", w.list_scroll != mp.scroll)
		search := CUSTOM_SERVER
		line_edit_set(&w.search, search, len(search), len(search))
		menus_next(p, frame)

	case 17: // right-click the server's row
		if waited < 2 do return false

		index := -1
		for row, i in server_rows() {
			if row.name == CUSTOM_SERVER do index = i
		}
		r, _ := element_rect(item_row_id(Server_Item(index)))
		right_click_at(r)
		menus_next(p, frame)

	case 18: // Remove server
		remove := menu_item_index(.Remove_Server)
		offered := g.menu.open && g.menu.server == CUSTOM_SERVER && remove >= 0
		check(p, "right-click on an added server offers Remove", offered)
		click_menu_item(remove)
		menus_next(p, frame)

	case 19: // after asking
		_, removing := g.dialog.purpose.(Removing_Server)
		asking := g.dialog.open && removing
		if !asking && waited < 10 {
			return false
		}

		check(p, "Remove from the menu asks first", asking)
		g.dialog.choice = 0
		menus_next(p, frame)

	case 20:
		table := langs.find_server_override(g.settings.servers[:], CUSTOM_SERVER)
		if table != nil && waited < 10 {
			return false
		}

		check(p, "the server is removed", table == nil)
		return finish_more_menus(file)
	}
	return false
}


// Puts back what the phase changed, had it stopped short, and removes its file
@(private = "file")
finish_more_menus :: proc(file: string) -> bool {
	_ = os.remove(file)
	perf_refresh_tree()

	w := &g.settings_window
	line_edit_clear(&w.search)
	if w.open do settings_window_toggle()

	if bindings_changed(.Toggle_Sidebar) do settings_reset_bindings(.Toggle_Sidebar)
	if langs.find_server_override(g.settings.servers[:], CUSTOM_SERVER) != nil {
		settings_remove_server(CUSTOM_SERVER)
	}

	reveal_hook = nil
	set_string(&menus_perf.revealed, "")
	return true
}


@(private = "file")
menus_next :: proc(p: ^Perf, frame: int) {
	menus_perf.step += 1
	p.mark_frame = frame
}


// A press on the open menu's item at `index`, if it has one
@(private = "file")
click_menu_item :: proc(index: int) {
	if index >= 0 do click_element(clay.ID("MenuItem", u32(index)))
}


@(private = "file")
right_click_at :: proc(r: gfx.Rect) {
	g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
	g.right_pressed = true
}


// The dialog asking about a server's edit of many files with long paths, in the
// window as it is and in small ones: all of it shows, each path on one line
@(private)
phase_files_dialog :: proc(p: ^Perf, frame: int) -> bool {
	@(static) sizes: [3][2]i32
	@(static) at: int
	@(static) asked: bool

	if frame == 0 {
		sizes = {{g.window_w, g.window_h}, {480, 360}, {360, 420}}
		at, asked = 0, false
		p.mark_frame = 0
		return false
	}

	// Asked once the window has the size
	if !asked {
		sized := at == 0 || resized_for_check(p, frame - p.mark_frame)
		if !sized do return false

		names := make([]string, 50, context.temp_allocator)
		deep := strings.repeat("a folder/", 30, context.temp_allocator)
		for &name, i in names do name = fmt.tprintf("C:/%sfile %d.txt", deep, i)
		room := dialog_message_room()
		show_notice("Change files?", edit_question("The rename", {names, names}, room))
		asked = true
		p.mark_frame = frame
		return false
	}
	if g.animating || frame < p.mark_frame + 3 {
		return false
	}

	// Lower than the window: Clay gives a panel that needs more just the
	// window's height, the message drawn over its buttons. A path's line fits
	r, shown := element_rect(clay.ID("Dialog"))
	size := fmt.tprintf("%dx%d", g.window_w, g.window_h)
	inside := r.x >= 0 && r.x + r.w <= f32(g.window_w) && r.h < f32(g.window_h)
	check(p, fmt.tprintf("the dialog fits a window of %s (%.0f)", size, r.h), shown && inside)
	paths, whole := 0, true
	for line in strings.split_lines(g.dialog.message, context.temp_allocator) {
		if !strings.has_prefix(line, "C:/") do continue
		paths += 1
		whole &&= strings.contains(line, ".txt")
		whole &&= clay_text_width(line, .Body, FONT_SIZE_SMALL) <= dialog_message_room().width
	}
	check(p, fmt.tprintf("each path is on a line of its own (%s)", size), paths >= 2 && whole)
	dialog_close()

	at += 1
	asked = false
	p.mark_frame = frame
	if at < len(sizes) {
		resize_for_check(sizes[at])
		return false
	}
	resize_for_check(sizes[0])
	return true
}
