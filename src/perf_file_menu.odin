package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"

// Perf phase: the File menu (file_menu.odin). Its button is at the window's
// top left in typo's caption strip (else first in the status bar); a press on
// it opens the menu under it (above it in the status bar), its items commands
// showing their keys, and a press on it again closes it. With no pane
// focused, Save and Close pane are off, and Up and Down skip them as they
// skip separators. With it open the strip still drags the window, and a
// press the system takes there or on the maximize button closes it (its
// messages sent to the window as the system sends them). Enter chooses the
// highlighted item: New window starts an empty window (launch_hook). New file
// names a new file in the tree in the folder of the file being edited,
// opening the folders down to it; Ctrl+N with the menu open closes it and
// does the same. In a short window the menu stays below the caption strip,
// scrolling, and a menu reaching over the strip takes presses there from the
// system


@(private = "file")
File_Menu_Step :: enum {
	Press,    // the button pressed
	Open,     // the menu from it; its first row's texts wanted
	Drawn,    // those texts drawn; the button pressed again
	Closed,   // closed; keys in a menu with no pane focused; the button again
	Strip,    // the strip still drags; the system's right press on it
	Shut,     // that closed it; opened again
	Maximize, // the system's press on the maximize button
	Spent,    // that closed it, the window as it was; the button again
	Keys,     // Down to New window, Enter
	Launched, // an empty window started; the folders closed; the button again
	Reopened, // New file pressed
	Naming,   // a new file named in the editor's folder; the button again
	Shortcut, // Ctrl+N with the menu open; the window made short
	Resized,  // the button pressed in the short window
	Short,    // the menu below the strip; a menu at the pointer over the strip
	Flipped,  // presses on it there are typo's; the size put back
	Restored, // back as it was
}

@(private = "file")
fm: struct {
	step:     File_Menu_Step,
	mark:     int,     // the frame the step began
	pane:     ^Pane,   // the file's, beside the others
	before:   ^Pane,   // the pane focused before, focused again at the end
	sidebar:  bool,    // the sidebar showed before
	mouse:    [2]f32,  // the pointer before
	size:     [2]i32,  // the window's size before
	launches: int,     // windows the launch hook was asked for
	launched: string,  // owned; the folder of the last
}

@(private = "file")
FILE_MENU_DIR :: "file_menu_dir"

// A height the menu doesn't fit under the caption strip in
@(private = "file")
FILE_MENU_SHORT_H :: 300


@(private)
phase_file_menu :: proc(p: ^Perf, frame: int) -> bool {
	// A file two folders down, so New file has a folder to open on the way
	outer := path_in_dir(p, FILE_MENU_DIR)
	folder := fmt.tprintf("%s%cinner", outer, os.Path_Separator)
	file := fmt.tprintf("%s%cinner.txt", folder, os.Path_Separator)

	if frame == 0 {
		fm = {}
		fm.sidebar = g.sidebar_visible
		fm.before = g.panes.focused
		fm.mouse = g.mouse_pos
		fm.size = {g.window_w, g.window_h}
		launch_hook = record_launch

		// Beside the panes the later phases use; the button is reachable with
		// the sidebar hidden, which New file shows
		_ = os.make_directory_all(folder)
		_ = os.write_entire_file(file, transmute([]u8)string("inner\n"))
		perf_refresh_tree()
		fm.pane = panes_open_file_beside(file)
		editor_wait_loaded(fm.pane.content.(^Editor))
		g.sidebar_visible = false

		// Wherever earlier phases left the tree, its first folders are in view
		tree := clay.GetScrollContainerData(clay.ID("SidebarFiles"))
		if tree.found do tree.scrollPosition.y = 0
		return false
	}
	waited := frame - fm.mark
	if waited < 2 || g.animating {
		return false
	}

	m := &g.menu
	button, laid_out := element_rect(file_menu_id())
	switch fm.step {
	case .Press:
		check(p, button_place_check(), laid_out && button_placed(button))
		click_element(file_menu_id())
		menu_next(.Open, frame)

	case .Open:
		check(p, "a press on the button opens the File menu", m.open && m.file_menu)

		menu, _ := element_rect(clay.ID("ContextMenu"))
		beside := abs(menu.x - max(button.x, 4)) < 1
		if window_frame.on {
			check(p, "under the button", beside && menu.y >= button.y + button.h)
		} else {
			check(p, "above the button", beside && menu.y + menu.h <= button.y)
		}

		save, _, has_save := file_menu_item(.Save)
		check(p, "it lists Save, on with a file focused", has_save && !save.disabled)

		_, index, _ := file_menu_item(.New_File)
		row, _ := element_rect(clay.ID("MenuItem", u32(max(index, 0))))
		want_texts(p, row)
		menu_next(.Drawn, frame)

	case .Drawn:
		drawn := slice.contains(p.texts[:], "New file") && slice.contains(p.texts[:], "Ctrl+N")
		check(p, "its New file row shows Ctrl+N", drawn)

		click_element(file_menu_id())
		menu_next(.Closed, frame)

	case .Closed:
		check(p, "a press on the button again closes it", !m.open)

		// Opened with no pane focused (for this step only), Save and Close
		// pane are off, and the keys pass them
		g.panes.focused = nil
		file_menu_open()
		save, _, _ := file_menu_item(.Save)
		close, _, _ := file_menu_item(.Close_Pane)
		both_off := save.disabled && close.disabled
		check(p, "with no pane focused Save and Close pane are off", both_off)

		perf_press(sdl.K_UP)
		_, quit, _ := file_menu_item(.Quit)
		check(p, "Up highlights the last item", menu_lit(quit))
		for _ in 0 ..< 3 do perf_press(sdl.K_UP)
		_, recent, _ := file_menu_item(.Open_Project)
		check(p, "Up passes separators and items that don't apply", menu_lit(recent))
		perf_press(sdl.K_ESCAPE)
		check(p, "Esc closes the menu", !m.open)
		pane_focus(fm.pane)

		click_element(file_menu_id())
		menu_next(.Strip, frame)

	case .Strip:
		// The system takes presses on the strip and the maximize button, so
		// typo is told of them by its messages, sent here as the system sends
		// them (the left press on the strip would start the system's move)
		at := strip_point()
		hit, has_frame := frame_platform_hit(at)
		if !has_frame {
			menu_next(.Keys, frame)
			break
		}
		check(p, "with the menu open the strip still drags the window", hit == .Caption)
		check(p, "the system's press on the strip sent", frame_platform_press(at, true))
		menu_next(.Shut, frame)

	case .Shut:
		check(p, "a press the system takes on the strip closes the menu", !m.open)
		file_menu_open()
		menu_next(.Maximize, frame)

	case .Maximize:
		maximize := window_frame.buttons[.Maximize]
		middle := [2]f32{maximize.x + maximize.w / 2, maximize.y + maximize.h / 2}
		sent := frame_platform_press(middle, false)
		check(p, "the system's press on the maximize button sent", sent)
		menu_next(.Spent, frame)

	case .Spent:
		check(p, "and so does one on the maximize button", !m.open)
		maximized := sdl.GetWindowFlags(g.window) & {.MAXIMIZED} != {}
		check(p, "which let go of doesn't maximize", !maximized && !window_frame.max_down)

		g.mouse_pos = fm.mouse
		click_element(file_menu_id())
		menu_next(.Keys, frame)

	case .Keys:
		// From no highlight, Down goes to New file, then on past the others
		perf_press(sdl.K_DOWN)
		_, new_file, _ := file_menu_item(.New_File)
		check(p, "Down highlights the first item", menu_lit(new_file))
		perf_press(sdl.K_DOWN)
		perf_press(sdl.K_DOWN)
		_, new_window, _ := file_menu_item(.New_Window)
		check(p, "and the next ones", menu_lit(new_window))
		perf_press(sdl.K_RETURN)
		menu_next(.Launched, frame)

	case .Launched:
		empty := fm.launches == 1 && fm.launched == ""
		check(p, "Enter chose New window, which starts a window with no project", empty)
		check(p, "and closed the menu", !m.open)

		// New file has to open the folders down to the file's
		close_folder(outer)
		click_element(file_menu_id())
		menu_next(.Reopened, frame)

	case .Reopened:
		_, index, _ := file_menu_item(.New_File)
		click_element(clay.ID("MenuItem", u32(max(index, 0))))
		menu_next(.Naming, frame)

	case .Naming:
		r := &g.rename
		named := r.active && r.create == .File && same_path(r.path, folder)
		check(p, "New file names one in the edited file's folder", named)
		check(p, "and shows the sidebar", g.sidebar_visible && !m.open)
		_, shown := element_rect(clay.ID("NewEntryRow"))
		check(p, "its row in the tree, the folders down to it opened", shown)

		// In typo's caption strip the tree's icons center under the button's
		if window_frame.on && !sidebar_on_right() {
			row, has_row := element_rect(tree_row_id(outer))
			icon_x := row.x + SIDEBAR_ROW_LEFT + PANE_ICON_SIZE / 2
			under := has_row && abs(icon_x - (button.x + button.w / 2)) < 0.5
			check(p, "the tree's top-level icons center under the button's", under)
		}

		rename_end()
		close_folder(outer)
		click_element(file_menu_id())
		menu_next(.Shortcut, frame)

	case .Shortcut:
		perf_press_chord(.N, sdl.KMOD_LCTRL)
		r := &g.rename
		named := r.active && same_path(r.path, folder)
		check(p, "Ctrl+N with the menu open closes it and runs New file", !m.open && named)

		rename_end()
		resize_for_check({fm.size.x, FILE_MENU_SHORT_H})
		menu_next(.Resized, frame)

	case .Resized:
		if !resized_for_check(p, waited) do return false
		click_element(file_menu_id())
		menu_next(.Short, frame)

	case .Short:
		// Below the strip, its list scrolling in what is left
		menu, _ := element_rect(clay.ID("ContextMenu"))
		list, _ := element_rect(clay.ID("ContextMenuList"))
		fits := menu.y >= frame_top() && menu.y + menu.h <= f32(g.window_h)
		place := window_frame.on ? "below the caption strip" : "the window"
		check(p, fmt.tprintf("in a short window the File menu fits %s", place), m.open && fits)
		check(p, "its list scrolling", list.h < menu_rows_height())

		// A menu at a pointer near the bottom rises over the strip
		menu_close()
		if window_frame.on {
			g.mouse_pos = {f32(g.window_w) / 2, f32(g.window_h) - 20}
			file_menu_open()
			m.anchor = {}
		}
		menu_next(.Flipped, frame)

	case .Flipped:
		if window_frame.on {
			menu, _ := element_rect(clay.ID("ContextMenu"))
			at := [2]f32{menu.x + menu.w / 2, frame_top() - 8}
			size := [2]f32{f32(g.window_w), f32(g.window_h)}
			over := menu.y < at.y && window_frame_hit(at, size, false) == .Client
			check(p, "a menu over the caption strip takes the presses there", over)
			menu_close()
		}

		resize_for_check(fm.size)
		menu_next(.Restored, frame)

	case .Restored:
		if !resized_for_check(p, waited) do return false

		// Back as it was
		pane_close(fm.pane, ask = false)
		_ = os.remove(file)
		_ = os.remove(folder)
		_ = os.remove(outer)
		perf_refresh_tree()
		if fm.before != nil && slice.contains(g.panes.open[:], fm.before) {
			pane_focus(fm.before)
		}
		g.sidebar_visible = fm.sidebar
		g.mouse_pos = fm.mouse
		launch_hook = nil
		delete(fm.launched)
		fm = {}
		return true
	}
	return false
}


@(private = "file")
menu_next :: proc(step: File_Menu_Step, frame: int) {
	fm.step = step
	fm.mark = frame
}


// Stands in for starting another typo
@(private = "file")
record_launch :: proc(folder: string) {
	fm.launches += 1
	delete(fm.launched)
	fm.launched = strings.clone(folder)
}


// A point of the caption strip with nothing on it, as perf_gpu's check takes
@(private = "file")
strip_point :: proc() -> [2]f32 {
	return {f32(g.window_w) / 2, TITLE_BAR_HEIGHT / 2}
}


// What the button's place is checked for, in the layout in use
@(private = "file")
button_place_check :: proc() -> string {
	if window_frame.on do return "the File menu's button is at the caption strip's left"
	return "the File menu's button is first in the status bar"
}


// The button is at the window's top left in typo's caption strip, else at
// the status bar's left
@(private = "file")
button_placed :: proc(button: gfx.Rect) -> bool {
	if window_frame.on {
		return button.x < 2 * PANE_GAP && button.y + button.h <= frame_top()
	}

	bar, _ := element_rect(clay.ID("StatusBar"))
	middle := [2]f32{button.x + button.w / 2, button.y + button.h / 2}
	return button.x < bar.x + 2 * PANE_GAP && gfx.rect_contains(bar, middle)
}


// Closes a folder in the tree
@(private = "file")
close_folder :: proc(path: string) {
	ws := &g.workspace
	for node, i in ws.nodes {
		if i > 0 && node.expanded && same_path(node.path, path) {
			workspace_toggle(ws, i)
			return
		}
	}
}


// The height of the open menu's rows
@(private = "file")
menu_rows_height :: proc() -> f32 {
	h: f32 = 0
	for item in g.menu.items[:g.menu.count] {
		h += item.separator ? MENU_SEPARATOR_HEIGHT : MENU_ROW_HEIGHT
	}
	return h
}


// The menu's item running a command, and its index among the menu's items
@(private = "file")
file_menu_item :: proc(cmd: Command) -> (item: Menu_Item, index: int, ok: bool) {
	m := &g.menu
	for it, i in m.items[:m.count] {
		if it.cmd == .App_Command && it.command == cmd {
			return it, i, true
		}
	}
	return {}, -1, false
}
