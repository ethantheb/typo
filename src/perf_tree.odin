package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"

// Perf phase: a folder of TREE_FILES files open in the sidebar's tree. Only
// the rows in view are laid out, so scrolling it costs a frame what a short
// tree does (a result: its frames' CPU while a notch a frame scrolls it);
// scrolled to its end, the last file's row is there and reacts to the
// pointer. On the frame the window grows taller, the rows fill the list.
// A rename started at the top stays while scrolled out of view. Its scroll
// bar's thumb drags it; a touchpad scrolls it exactly as far as it went;
// focusing a file far down scrolls its row into view.
// A new entry's row goes after its folder's contents (a collapsed folder
// opens, the project's after the whole tree), scrolled into view, and stays
// while scrolled out of it. The folder is closed and deleted at the end


@(private = "file")
TREE_FILES :: 2000

@(private = "file")
Tree_Step :: enum {
	Listed,    // the folder's files are in the tree
	Shrunk,    // the window made shorter, then the list scrolled
	Grown,     // the window its height again
	Scroll,    // scrolled down a notch a frame, renaming the first file
	End,       // put at the end; its scroll bar's thumb pressed
	Thumb,     // the thumb held, moved up
	Dragged,   // let go; a notch with smooth scrolling off
	Notch,     // a touchpad's input over several frames
	Touchpad,  // once it rests; the last file focused, from the top
	Revealed,  // its row in view; a terminal focused
	Terminal,  // the tree scrolled to its top; the file focused again
	Back,      // the tree still at its top
	Create,    // naming a new file in the folder, from the tree's top
	Away,      // scrolled back to the top
	Collapsed, // naming a new folder in the folder collapsed
	Named,     // Enter on a name
	Root,      // naming a new folder in the project
	Leaving,   // left with a press, the writer held back
	Left,      // made once the writer goes on
	Done,
}

@(private = "file")
ts: struct {
	step:     Tree_Step,
	mark:     int,  // the frame the step began
	mouse:    [2]f32,
	height:   i32,  // the window's, before it was made shorter
	scrolled: bool, // the list was scrolled while the window was shorter
	frames:   int,  // p.frames when the notches began
	at:       f32,  // the list's scroll before a step moved it
	notch:    f32,  // how far a notch scrolls it
	before:   string, // owned; the file focused before the last file took its place
	file:     ^Pane,  // the last file's
	terminal: ^Pane,  // one opened here, as none was
}

// The p95 CPU (ms) of a frame while the tree scrolls a notch a frame
@(private = "file")
TREE_SCROLL_LIMIT :: 6

// The UI thread's part (ms) of the folder's files landing in the tree
@(private = "file")
TREE_LIST_LIMIT :: 5

// A touchpad's input: fractions of a notch, a frame each
@(private = "file")
TREE_TOUCHPAD_STROKE :: 0.25
@(private = "file")
TREE_TOUCHPAD_FRAMES :: 12

// Rows the list is scrolled down while the window is shorter, so the rows
// shown once it grows were never laid out before
@(private = "file")
SHRUNK_SCROLL_ROWS :: 100


@(private)
phase_long_tree :: proc(p: ^Perf, frame: int) -> bool {
	folder := path_in_dir(p, "long_tree")
	first := tree_file(p, 0)
	last := tree_file(p, TREE_FILES - 1)

	if frame == 0 {
		tree_begin(p, folder)
		tree_next(.Listed, frame)
		return false
	}

	list := clay.ID("SidebarFiles")
	area, _ := element_rect(list)

	// The first frame laid out at the window's height again, whatever else waits
	if ts.step == .Grown {
		grown := g.window_h == ts.height
		if !grown && frame - ts.mark < 600 {
			return false
		}
		check(p, "the window grows back", grown)
		check(p, "on the frame the list grows, its rows in view are laid out", rows_laid_out(area))

		// Rename the first file, typing a new name
		tree_scroll_top()
		rename_start_file(first, .Tree)
		perf_type("renamed")

		g.mouse_pos = {area.x + area.w / 2, area.y + area.h / 2}
		ts.frames = len(p.frames)
		tree_next(.Scroll, frame)
		return false
	}

	// Steps that move the list look while it eases
	moving := ts.step == .Scroll || ts.step == .Notch
	if frame < ts.mark + 2 || (g.animating && !moving) {
		return false
	}

	switch ts.step {
	case .Listed: // only the rows at the top are laid out
		listed := len(g.workspace.visible) > TREE_FILES
		if !listed && frame - ts.mark < 300 {
			return false
		}
		check(p, "the folder's files are listed", listed)
		ms := time.duration_milliseconds(io_ui_time)
		result(p, "the folder listed, UI thread", ms, "ms", TREE_LIST_LIMIT)

		_, last_laid_out := element_rect(tree_row_id(last))
		check(p, "rows out of view aren't laid out", !last_laid_out)

		// A shorter window
		ts.height = g.window_h
		set_window_height(max(ts.height - 300, 360))
		tree_next(.Shrunk, frame)

	case .Shrunk: // scrolled down while shorter, then the window grows back
		shrunk := g.window_h < ts.height
		if !shrunk && frame - ts.mark < 600 {
			return false
		}
		if !ts.scrolled {
			check(p, "the window gets shorter", shrunk)
			scroll := clay.GetScrollContainerData(list)
			if scroll.found do scroll.scrollPosition.y = -SHRUNK_SCROLL_ROWS * TREE_ROW_HEIGHT
			ts.scrolled = true
			ts.mark = frame
			return false
		}

		set_window_height(ts.height)
		tree_next(.Grown, frame)

	case .Grown: // above, on its first frame

	case .Scroll: // a notch down every frame, timed
		g.wheel = {0, -1}
		if frame - ts.mark < 120 do return false

		result(p, "tree scrolling, frames p95 CPU", scroll_p95(p), "ms", TREE_SCROLL_LIMIT)

		// Then to the end
		scroll := clay.GetScrollContainerData(list)
		if scroll.found {
			end := scroll.contentDimensions.height - scroll.scrollContainerDimensions.height
			scroll.scrollPosition.y = -max(end, 0)
		}
		tree_next(.End, frame)

	case .End: // the last file's row is laid out in the list, and reacts
		row, laid_out := element_rect(tree_row_id(last))
		check(p, "scrolled to the end, the last file's row shows", laid_out && in_list(row, area))

		// Its scroll bar's thumb, at the end
		thumb, has_thumb := element_rect(clay.ID("ListThumb", list.id))
		at_end := has_thumb && thumb.y + thumb.h > area.y + area.h - 8
		check(p, "it has a scroll bar, its thumb at the end", at_end)
		check(p, "beside its rows, which leave it room", tree_rows_clear(thumb))

		g.mouse_pos = {row.x + row.w / 2, row.y + row.h / 2}
		index, on_row := tree_row_under_pointer()
		reacts := on_row && g.workspace.nodes[index].path == last
		check(p, "and reacts to the pointer", reacts)

		// The rename, its row far out of view, is still under way
		r := &g.rename
		renaming_first := r.active && r.shown && r.place == .Tree && r.path == first
		kept := renaming_first && line_edit_string(&r.edit) == "renamed.txt"
		check(p, "a rename survives its row scrolling out of view", kept)
		perf_press(sdl.K_ESCAPE)
		check(p, "Esc ends it", !g.rename.active && os.exists(first))

		// Take the thumb
		ts.at = tree_scroll()
		g.mouse_pos = {thumb.x + thumb.w / 2, thumb.y + thumb.h / 2}
		g.mouse_pressed, g.mouse_down, g.mouse_clicks = true, true, 1
		tree_next(.Thumb, frame)

	case .Thumb: // held: moved up, the list follows
		g.mouse_pressed = false
		g.mouse_pos.y -= area.h / 4
		tree_next(.Dragged, frame)

	case .Dragged:
		check(p, "dragging the thumb up scrolls the tree up", tree_scroll() < ts.at - 100)
		g.mouse_down = false

		// A notch, at once
		g.mouse_pos = {area.x + area.w / 2, area.y + area.h / 2}
		g.settings.smooth_scroll = false
		ts.at = tree_scroll()
		g.wheel = {0, 1}
		tree_next(.Notch, frame)

	case .Notch: // then a touchpad's fractions of a notch, over frames
		if frame == ts.mark + 2 {
			ts.notch = ts.at - tree_scroll()
			g.settings.smooth_scroll = g.settings.user.smooth_scroll
			ts.at = tree_scroll()
		}
		if frame - ts.mark - 2 < TREE_TOUCHPAD_FRAMES {
			g.wheel = {0, TREE_TOUCHPAD_STROKE}
			g.wheel_precise = true
			return false
		}
		g.wheel_precise = false
		tree_next(.Touchpad, frame)

	case .Touchpad: // rested exactly as far as the input went
		if smooth_scrolling() do return false

		went := ts.at - tree_scroll()
		speed := f32(g.settings.touchpad_speed)
		want := ts.notch * TREE_TOUCHPAD_STROKE * TREE_TOUCHPAD_FRAMES * speed
		check(p, "a notch scrolls the tree", ts.notch > 0)
		check(p, "a touchpad scrolls it exactly as far as it went", abs(went - want) < 1)

		// The last file, focused with the tree at its top, in place of the file
		// in use
		tree_scroll_top()
		if q := g.panes.last_editor; q != nil {
			if e, is_file := q.content.(^Editor); is_file {
				ts.before = strings.clone(e.path)
			}
		}
		ts.file = open_loaded(last)
		tree_next(.Revealed, frame)

	case .Revealed:
		row, laid_out := element_rect(tree_row_id(last))
		in_view := laid_out && in_list(row, area)
		check(p, "focusing a file far down scrolls its row into view", in_view)

		// A terminal takes the keys, one opened if none is
		terminal := tree_terminal()
		if terminal == nil {
			terminal = panes_new_terminal()
			ts.terminal = terminal
		}
		pane_focus(terminal)
		tree_next(.Terminal, frame)

	case .Terminal: // scrolled away from the file's row, which gets the keys back
		tree_scroll_top()
		pane_focus(ts.file)
		tree_next(.Back, frame)

	case .Back:
		kept := tree_scroll() == 0 && g.panes.focused == ts.file
		check(p, "the file's keys back from a terminal leave the tree's scroll", kept)
		ts.file = nil

		if ts.terminal != nil {
			pane_close(ts.terminal, ask = false)
			ts.terminal = nil
		}

		// The file before back in its place
		if ts.before != "" {
			open_loaded(ts.before)
		} else if pane := pane_with_file(last); pane != nil {
			pane_close(pane, ask = false)
		}
		delete(ts.before)
		ts.before = ""

		// A new file in the folder, from the tree's top
		tree_scroll_top()
		create_start(folder, folder = false)
		g.mouse_pos = ts.mouse
		tree_next(.Create, frame)

	case .Create: // after the folder's last file, scrolled into view
		row, below := new_entry_below(last)
		check(p, "a new file's row is after its folder's files", below)
		check(p, "and scrolled into view", in_list(row, area))

		tree_scroll_top()
		tree_next(.Away, frame)

	case .Away:
		r := &g.rename
		row, _ := element_rect(clay.ID("NewEntryRow"))
		naming := r.active && r.shown && creating_in(folder)
		check(p, "a new entry's row out of view stays", naming && row.y >= area.y + area.h)
		perf_press(sdl.K_ESCAPE)
		check(p, "Esc drops it", !g.rename.active)

		// A new folder in the folder collapsed
		folder_toggle(folder)
		create_start(folder, folder = true)
		tree_next(.Collapsed, frame)

	case .Collapsed: // the folder opens, the row after its files; Enter on no name
		check(p, "naming in a collapsed folder opens it", folder_expanded(folder))
		row, below := new_entry_below(last)
		check(p, "its row is after the folder's files, in view", below && in_list(row, area))

		perf_press(sdl.K_RETURN)
		refused := g.rename.active && g.rename.error != ""
		check(p, "Enter on no name keeps the field", refused)

		perf_type("new_folder")
		perf_press(sdl.K_RETURN)
		tree_next(.Named, frame)

	case .Named: // made on the writer thread, the field there meanwhile
		if g.rename.creating != 0 && frame - ts.mark < 600 {
			return false
		}
		made := os.is_dir(path_in_dir(p, fmt.tprintf("long_tree%cnew_folder", os.Path_Separator)))
		check(p, "Enter on a name creates it", made && !g.rename.active)

		// A new file in the project, from the tree's top
		tree_scroll_top()
		create_start(g.workspace.root, folder = true)
		tree_next(.Root, frame)

	case .Root: // after the whole tree, in view
		visible := g.workspace.visible
		bottom := g.workspace.nodes[visible[len(visible) - 1]].path
		row, below := new_entry_below(bottom)
		check(p, "a new folder in the project goes after the whole tree", below)
		check(p, "in view", in_list(row, area))

		// Named, then a press in the gap above the tree. The writer doesn't make
		// it yet, as when it is busy
		io_hold_writes(true)
		perf_type("left_folder")
		g.mouse_pos = {area.x + area.w / 2, area.y - SIDEBAR_TOP_GAP / 2}
		g.mouse_pressed, g.mouse_clicks = true, 1
		tree_next(.Leaving, frame)

	case .Leaving: // the keys are the pane's before the folder is made
		check(p, "leaving the field asks for the folder", g.rename.creating != 0)
		check(p, "leaving the field gives the keys back", !field_has_keys())
		io_hold_writes(false)
		tree_next(.Left, frame)

	case .Left: // made
		if g.rename.creating != 0 && frame - ts.mark < 600 {
			return false
		}
		left := path_in_dir(p, "left_folder")
		check(p, "leaving it keeps the name", os.is_dir(left) && !g.rename.active)
		_ = os.remove(left)

		tree_end(folder)
		check(p, "the folder is deleted at the end", !os.exists(folder))
		tree_next(.Done, frame)

	case .Done:
		return true
	}
	return false
}


@(private = "file")
tree_file :: proc(p: ^Perf, i: int) -> string {
	return path_in_dir(p, fmt.tprintf("long_tree%cfile_%04d.txt", os.Path_Separator, i))
}


// Writes the folder's files and opens it in the tree, at the top
@(private = "file")
tree_begin :: proc(p: ^Perf, folder: string) {
	ts = {mouse = g.mouse_pos}

	_ = os.make_directory_all(folder)
	for i in 0 ..< TREE_FILES {
		_ = os.write_entire_file(tree_file(p, i), transmute([]u8)string("x\n"))
	}

	g.sidebar_visible = true
	perf_refresh_tree()
	finder_invalidate()

	// Read on the lister thread: not shown open before its rows are there
	io_ui_time = 0
	workspace_expand(&g.workspace, {folder})
	waits := folder_expanded(folder) && len(g.workspace.visible) < TREE_FILES
	for node in g.workspace.nodes {
		if node.path == folder && node_open(&g.workspace, node) {
			waits = false
		}
	}
	check(p, "a folder expanded is shown open once its files are listed", waits)
	tree_scroll_top()
}


// Closes the folder in the tree and deletes it, back at the top, the pointer
// where it was
@(private = "file")
tree_end :: proc(folder: string) {
	if folder_expanded(folder) do folder_toggle(folder)

	// Its files would stay in the project for the phases after
	_ = os.remove_all(folder)
	perf_refresh_tree()
	finder_invalidate()

	tree_scroll_top()
	g.mouse_pos = ts.mouse
}


// The new entry's row and whether it is laid out below the row of `path`, as
// last laid out
@(private = "file")
new_entry_below :: proc(path: string) -> (row: gfx.Rect, below: bool) {
	entry, entry_shown := element_rect(clay.ID("NewEntryRow"))
	above, above_shown := element_rect(tree_row_id(path))
	return entry, entry_shown && above_shown && entry.y >= above.y + above.h
}


// Whether a row is wholly in the list's area
@(private = "file")
in_list :: proc(row, area: gfx.Rect) -> bool {
	return row.h > 0 && row.y >= area.y && row.y + row.h <= area.y + area.h + 1
}


// Whether every tree row in the list's area, as last laid out, was laid out
@(private = "file")
rows_laid_out :: proc(area: gfx.Rect) -> bool {
	scroll := clay.GetScrollContainerData(clay.ID("SidebarFiles"))
	if !scroll.found do return false

	for index, i in g.workspace.visible {
		top := area.y + scroll.scrollPosition.y + f32(i) * TREE_ROW_HEIGHT
		if top + TREE_ROW_HEIGHT <= area.y do continue
		if top >= area.y + area.h do break

		_, laid_out := element_rect(tree_row_id(g.workspace.nodes[index].path))
		if !laid_out do return false
	}
	return true
}


// Sets the window's height in the layout's units, keeping its width
@(private = "file")
set_window_height :: proc(height: i32) {
	w := i32(math.round(f32(g.window_w) * g.coord_scale))
	h := i32(math.round(f32(height) * g.coord_scale))
	_ = sdl.SetWindowSize(g.window, w, h)
}


@(private = "file")
tree_scroll_top :: proc() {
	scroll := clay.GetScrollContainerData(clay.ID("SidebarFiles"))
	if scroll.found do scroll.scrollPosition^ = {}
}


// A terminal to focus: one in view, else one on the shelf
@(private = "file")
tree_terminal :: proc() -> ^Pane {
	shelved: ^Pane
	for q in g.panes.open {
		if !is_terminal(q) do continue

		if pane_shown(q) do return q
		shelved = q
	}
	return shelved
}


// How far down the tree is scrolled, as last laid out
@(private = "file")
tree_scroll :: proc() -> f32 {
	scroll := clay.GetScrollContainerData(clay.ID("SidebarFiles"))
	return scroll.found ? -scroll.scrollPosition.y : 0
}


// The p95 CPU of the frames since the notches began (the first left out: it
// may lay out rows not seen before)
@(private = "file")
scroll_p95 :: proc(p: ^Perf) -> f64 {
	frames := p.frames[min(ts.frames + 1, len(p.frames)):]
	if len(frames) == 0 do return 0

	cpu := make([]f64, len(frames), context.temp_allocator)
	for f, i in frames {
		cpu[i] = f[.Update] + f[.Render]
	}
	slice.sort(cpu)
	return cpu[min(int(f64(len(cpu)) * 0.95), len(cpu) - 1)]
}


// Whether the tree's rows in view end left of its scroll bar's thumb
@(private = "file")
tree_rows_clear :: proc(thumb: gfx.Rect) -> bool {
	for index in g.workspace.visible {
		row, laid_out := element_rect(tree_row_id(g.workspace.nodes[index].path))
		if laid_out && row.x + row.w > thumb.x {
			return false
		}
	}
	return true
}


@(private = "file")
folder_toggle :: proc(folder: string) {
	for node, i in g.workspace.nodes {
		if node.path == folder {
			workspace_toggle(&g.workspace, i)
			workspace_wait()
			return
		}
	}
}


@(private = "file")
folder_expanded :: proc(folder: string) -> bool {
	for node in g.workspace.nodes {
		if node.path == folder do return node.expanded
	}
	return false
}


@(private = "file")
tree_next :: proc(step: Tree_Step, frame: int) {
	ts.step = step
	ts.mark = frame
}
