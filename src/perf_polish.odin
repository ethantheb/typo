package editor

import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import "gfx"
import "textedit"

// Perf phase: how small things look, read back from the window.
//  - The bracket beside the caret and its match get a soft box behind them;
//    an empty pair ("{}") gets none. Each is read back with the marks on and
//    off: the box is the difference, which a glyph's edge can't pass for.
//  - The sidebar search's panel grows out of its field as a pane moves, over
//    several frames.
//  - Its border, a dialog's focused button's border and the finder's field
//    ring are the same at their top and bottom, left and right: their boxes
//    sit on whole pixels, so no side is cut short or smeared.
// Each state stays up for a moment (POLISH_SHOW) so the window can be looked at


@(private = "file")
Polish_Step :: enum {
	Open,        // a file with brackets, the caret before "{x}"
	Marked,      // shown: its brackets read back
	Marked_Off,  // read back again with the marks off
	Paired,      // both marked; the caret into "{}", read back
	Empty_Off,   // read back again with the marks off
	Empty,       // no mark; the sidebar's search opened
	Growing,     // the panel grows until it rests; it is read back
	Ring,        // its border; a dialog up
	Dialog,      // once it rests, its focused button read back
	Button,      // the button's border; the finder opened
	Finder,      // once it rests, its field read back
	Finder_Ring, // the field's ring
}

@(private = "file")
POLISH_FILE :: "polish_brackets.odin"

@(private = "file")
POLISH_TEXT :: "a := {x}\nb := {}\n"

// How long each state stays up
@(private = "file")
POLISH_SHOW :: 400 * time.Millisecond

// The panel's opening (ms), at most: its grow (TRANSITION_SECONDS) and a few
// frames
@(private = "file")
PANEL_OPEN_LIMIT :: 1000 * TRANSITION_SECONDS + 60

// Pixels around an element read back with it
@(private = "file")
AROUND :: 2

@(private = "file")
po: struct {
	step:    Polish_Step,
	since:   time.Tick,
	pane:    ^Pane,
	before:  string,    // owned; the file open before, reopened at the end
	sidebar: bool,      // the sidebar showed before, as it does again at the end
	marked:  [][4]u8,   // owned; the brackets' area read back with the marks on
	box:     gfx.Rect,  // the element read back (logical pixels)
	opened:  time.Tick, // the panel opened
	last:    gfx.Rect,  // the panel's rect last frame
	still:   int,       // frames it has kept that rect
	frames:  int,       // frames it changed in
	rested:  f64,       // ms from opening to the frame it reached its rect
}


phase_polish :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		po = {}
		po.since = time.tick_now()
	}

	switch po.step {
	case .Open:
		po.sidebar = g.sidebar_visible
		g.sidebar_visible = true
		if e := focused_editor(); e != nil {
			po.before = strings.clone(e.path)
		}

		path := path_in_dir(p, POLISH_FILE)
		_ = os.write_entire_file(path, transmute([]u8)string(POLISH_TEXT))
		po.pane = open_loaded(path)
		e := po.pane.content.(^Editor)
		textedit.set_single_selection(e, {5, 5, -1}) // "|{x}"
		g.settings.highlight_brackets = true
		polish_next(.Marked)

	case .Marked:
		if !polish_shown() do return false
		want_frame(p, bracket_area(po.pane.content.(^Editor), 0, 5, 7))
		polish_next(.Marked_Off)

	case .Marked_Off:
		marks_off(p, bracket_area(po.pane.content.(^Editor), 0, 5, 7))
		polish_next(.Paired)

	case .Paired:
		marked := marked_pixels(p) > 40
		check(p, "the bracket at the caret and its match are marked", marked)

		e := po.pane.content.(^Editor)
		g.settings.highlight_brackets = true
		textedit.set_single_selection(e, {15, 15, -1}) // "{|}"
		want_frame(p, bracket_area(e, 1, 5, 6))
		finder_ensure_index()
		polish_next(.Empty_Off)

	case .Empty_Off:
		if !polish_shown() do return false
		marks_off(p, bracket_area(po.pane.content.(^Editor), 1, 5, 6))
		polish_next(.Empty)

	case .Empty:
		// Then the panel, with the files listed at once
		if g.finder.indexing do return false
		check(p, "an empty pair isn't marked", marked_pixels(p) == 0)
		g.settings.highlight_brackets = true

		sidebar_search_open()
		po.opened = time.tick_now()
		polish_next(.Growing)

	case .Growing:
		if !panel_rests() do return false

		check(p, "the search's panel grows over several frames", po.frames >= 3)
		result(p, "sidebar search panel opening", po.rested, "ms", PANEL_OPEN_LIMIT)
		want_around(p, clay.ID("SidebarSearchPanel"))
		polish_next(.Ring)

	case .Ring:
		if !polish_shown() do return false
		check(p, "the search panel's border is the same on every side", symmetric(p))

		sidebar_search_close()
		ask_reset_settings()
		polish_next(.Dialog)

	case .Dialog:
		if g.animating do return false
		want_around(p, clay.ID("DialogButton", u32(g.dialog.focus)))
		polish_next(.Button)

	case .Button:
		if !polish_shown() do return false
		check(p, "a dialog's focused button has its whole border", symmetric(p))
		dialog_close()
		finder_open(.Files)
		polish_next(.Finder)

	case .Finder:
		if g.animating do return false
		want_around(p, clay.ID("FinderInput"))
		polish_next(.Finder_Ring)

	case .Finder_Ring:
		if !polish_shown() do return false
		check(p, "the finder's field ring is the same on every side", symmetric(p))
		finder_close()

		// Back as it was: the file open before in place of the phase's, the
		// sidebar as it showed
		if po.before != "" do open_loaded(po.before)
		g.sidebar_visible = po.sidebar
		delete(po.before)
		delete(po.marked)
		return true
	}
	return false
}


@(private = "file")
polish_next :: proc(step: Polish_Step) {
	po.step = step
	po.since = time.tick_now()
}


// Whether the step's state has been up long enough to be looked at
@(private = "file")
polish_shown :: proc() -> bool {
	return time.tick_since(po.since) >= POLISH_SHOW
}


// A line's cells from one column to another, and a little beside them
// (logical pixels)
@(private = "file")
bracket_area :: proc(e: ^Editor, line, from, to: int) -> gfx.Rect {
	lh := f32(text_line_height(e))
	x := e.view.x + e.gutter_w + TEXT_MARGIN - e.scroll_x
	y := e.view.y + f32(f64(f32(line) * lh) - e.scroll_y)
	x1 := x + f32(from) * e.char_w - 3
	x2 := x + f32(to + 1) * e.char_w + 3
	return {x1, y, x2 - x1, lh}
}


// Keeps the area read back with the bracket marks on, and asks for it again
// with them off
@(private = "file")
marks_off :: proc(p: ^Perf, area: gfx.Rect) {
	delete(po.marked)
	po.marked = slice.clone(p.read_back)
	g.settings.highlight_brackets = false
	want_frame(p, area)
}


// Pixels the bracket marks changed: the area read back with them on against
// it with them off, the same but for the marks. -1 if either wasn't read
@(private = "file")
marked_pixels :: proc(p: ^Perf) -> int {
	on, off := po.marked, p.read_back
	if len(on) == 0 || len(on) != len(off) {
		return -1
	}

	count := 0
	for px, i in on {
		if !same_pixel(px, off[i]) do count += 1
	}
	return count
}


// Whether the panel has come to rest: its rect unchanged for a few frames and
// nothing animating. Notes the frames it changed in and when it got there
@(private = "file")
panel_rests :: proc() -> bool {
	r, _ := element_rect(clay.ID("SidebarSearchPanel"))
	if r != po.last {
		po.last = r
		po.still = 0
		po.frames += 1
		po.rested = time.duration_milliseconds(time.tick_since(po.opened))
		return false
	}

	po.still += 1
	return po.still >= 3 && !g.animating
}


// Asks for an element's box (last frame's layout) and AROUND pixels around it
@(private = "file")
want_around :: proc(p: ^Perf, id: clay.ElementId) {
	po.box, _ = element_rect(id)
	m := (AROUND + 1) / gfx.scale
	b := po.box
	want_frame(p, {b.x - m, b.y - m, b.w + 2 * m, b.h + 2 * m})
}


// Whether the element read back (want_around) is the same at its top and
// bottom edges, and at its left and right ones: from AROUND pixels outside it
// to three inside, mirrored
@(private = "file")
symmetric :: proc(p: ^Perf) -> bool {
	w := int(p.read_area.w)
	h := int(p.read_area.h)
	if w < 8 || h < 8 || len(p.read_back) != w * h {
		return false
	}

	// The element's box on whole pixels, as the renderer puts it, in the area
	s := gfx.scale
	b := po.box
	x0 := int(math.round(b.x * s)) - int(p.read_area.x)
	y0 := int(math.round(b.y * s)) - int(p.read_area.y)
	x1 := int(math.round((b.x + b.w) * s)) - int(p.read_area.x)
	y1 := int(math.round((b.y + b.h) * s)) - int(p.read_area.y)
	if x0 < AROUND || y0 < AROUND || x1 + AROUND > w || y1 + AROUND > h {
		return false
	}

	// Top and bottom, then left and right, along the box only: what is around
	// it (a popup's corner) needn't be symmetric
	for d in -AROUND ..< 3 {
		for x in x0 ..< x1 {
			top := p.read_back[(y0 + d) * w + x]
			bottom := p.read_back[(y1 - 1 - d) * w + x]
			if !same_pixel(top, bottom) do return false
		}
		for y in y0 ..< y1 {
			left := p.read_back[y * w + x0 + d]
			right := p.read_back[y * w + x1 - 1 - d]
			if !same_pixel(left, right) do return false
		}
	}
	return true
}


@(private = "file")
same_pixel :: proc(a, b: [4]u8) -> bool {
	return abs(int(a[0]) - int(b[0])) <= 6 &&
	       abs(int(a[1]) - int(b[1])) <= 6 &&
	       abs(int(a[2]) - int(b[2])) <= 6
}
