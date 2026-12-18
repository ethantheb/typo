package editor

import clay "../vendor/clay-odin"
import "gfx"

// A window with no project (typo --empty, which New window starts): no folder
// in the tree, no session, its terminals local. While no pane shows, the work
// area offers a folder or a recent project, as VS Code's and Zed's empty
// windows do; the folder's name in the sidebar's header reads Open project


// The empty work area's offer: a line saying no project is open, and buttons
// opening a folder or a recent project, in the middle of the work area
empty_window_ui :: proc() {
	if g.workspace.root != "" || g.panes.root != nil {
		return
	}

	if clay.UI(clay.ID("EmptyWindow"))({
		layout = {
			layoutDirection = .TopToBottom,
			childAlignment = {x = .Center},
			childGap = 8,
		},
		floating = {
			attachTo = .ElementWithId,
			parentId = clay.ID("WorkArea").id,
			attachment = {element = .CenterCenter, parent = .CenterCenter},
			zIndex = 2,
		},
	}) {
		label("No project open", gfx.theme.text_dim, FONT_SIZE_UI)

		if clay.UI()({layout = {childGap = 4}}) {
			folder := clay.ID("EmptyOpenFolder")
			if button(folder, "Open folder…", "Open folder", first_chord_label(.Open_Folder)) {
				run_command(.Open_Folder)
			}

			recent := clay.ID("EmptyRecentProjects")
			tip := "Recent projects"
			if button(recent, tip, tip, first_chord_label(.Open_Project)) {
				run_command(.Open_Project)
			}
		}
	}
}


// The project's name as the sidebar's header shows it, or Open project
project_label :: proc() -> string {
	if g.workspace.root == "" do return "Open project"
	return folder_name(g.workspace.root)
}
