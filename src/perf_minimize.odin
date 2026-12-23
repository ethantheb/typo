package editor

import sdl "../vendor/sdl3"

// Perf phase: minimizing the window. Windows makes a minimized window a stub
// of a few hundred pixels; the layout and the terminals' grids keep the size
// they had, as a shell made that small loses the start of its prompt. Then it is
// minimized as from outside the suite (Show desktop), which the suite undoes


@(private = "file")
MINIMIZE_FRAMES :: 20 // to notice each change, and for a terminal to follow it

@(private = "file")
mz: struct {
	window: [2]i32, // the layout's size before
	real:   [2]i32, // the window's, in pixels
	grid:   [2]u16, // the terminal's columns and rows
	kept:   bool,   // all of them, in every frame since
}


@(private)
phase_minimize :: proc(p: ^Perf, frame: int) -> bool {
	when ODIN_OS != .Windows do return true

	t := focused_terminal()
	if t == nil {
		check(p, "a terminal is open to minimize", false)
		return true
	}

	hwnd := window_handle()
	size: [2]i32
	_ = sdl.GetWindowSizeInPixels(g.window, &size.x, &size.y)
	minimized := .MINIMIZED in sdl.GetWindowFlags(g.window)

	if frame == 0 {
		mz = {
			window = {g.window_w, g.window_h},
			real   = size,
			grid   = {t.session.cols, t.session.rows},
			kept   = true,
		}
		p.minimizing = true
		minimize_window_quietly(hwnd, true)
		return false
	}

	same_window := mz.window == {g.window_w, g.window_h}
	same_grid := mz.grid == {t.session.cols, t.session.rows}
	mz.kept &&= same_window && same_grid

	switch frame {
	case MINIMIZE_FRAMES:
		check(p, "the window is minimized, to a stub", minimized && size.y < mz.real.y / 2)
		check(p, "the layout and the terminal keep their size meanwhile", mz.kept)
		minimize_window_quietly(hwnd, false)
		p.minimizing = false

	case 2 * MINIMIZE_FRAMES:
		check(p, "the window is back at its size", !minimized && size == mz.real)
		check(p, "and the terminal never changed its own", mz.kept)

		// As something outside the suite would; put back before the next frame
		minimize_window_quietly(hwnd, true)

	case 2 * MINIMIZE_FRAMES + 1:
		check(p, "minimized from outside, it is put back", !minimized && size == mz.real)
		check(p, "and isn't given the focus", .INPUT_FOCUS not_in sdl.GetWindowFlags(g.window))
		return true
	}
	return false
}
