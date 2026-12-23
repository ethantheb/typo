package editor

import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "buffer"
import sdl "../vendor/sdl3"
import "gfx"
import "syntax"
import "textedit"

// Perf phases: editing that depends on the editor font's widths. A Shift+Alt
// drag selects a rectangle of columns, one selection per line, its sides at
// the columns under the pointer's press and where it is; a ruler is drawn at
// its column's place. Select all occurrences, at its most. And typing at
// carets down a large file while its re-parses are under way


// Carets spread down the file, and the frames of typing at them
@(private = "file")
CARETS :: 40
@(private = "file")
CARET_FRAMES :: 61


// Typing at carets from near the top of a large file (tree-sitter, 400 KB) to
// its end while each keystroke's re-parse is under way on its thread: what the
// typing at each caret decides by (in a string? a comment?) is lexed from the
// first edit the tree hasn't been parsed for, and the text between the carets
// once per keystroke, not once per caret (syntax_limit). A pair's opener, a
// quote and Enter, each taken back the frame after
phase_carets_while_parsing :: proc(p: ^Perf, frame: int) -> bool {
	@(static) before: string // owned; the file open before, reopened at the end
	@(static) pending: int   // keystrokes typed while a re-parse was under way
	path := path_in_dir(p, "carets.odin")

	switch {
	case frame == 0:
		e := focused_editor()
		before = e != nil ? strings.clone(e.path) : ""
		pending = 0

		code := generate_code(400 << 10)
		defer delete(code)
		_ = os.write_entire_file(path, transmute([]u8)code)
		close_files()
		e = open_loaded(path).content.(^Editor)
		syntax.parse_budget_override = 0

		// A caret at a line's end every so many lines
		lines := buffer.line_count(e.buf)
		clear(&e.sels)
		for k in 0 ..< CARETS {
			at := buffer.line_end(e.buf, 10 + k * (lines - 20) / CARETS)
			append(&e.sels, textedit.Selection{at, at, -1})
		}
		e.primary = 0
		textedit.normalize(e)

	case frame < CARET_FRAMES:
		e := focused_editor()
		if frame % 2 == 0 {
			textedit.undo(e)
			return false
		}

		if syntax.ts_parsing(&e.hl.ts) do pending += 1
		switch frame / 2 % 3 {
		case 0: editor_text_input(e, "(")
		case 1: editor_text_input(e, "\"")
		case 2: editor_handle_key(e, {key = sdl.K_RETURN})
		}

	case:
		typed := CARET_FRAMES / 2
		check(p, "typing went on while re-parses were under way", pending > typed / 2)

		// The file as it was: closed and gone, the one before back
		syntax.parse_budget_override = nil
		close_files()
		_ = os.remove(path)
		if before != "" do open_loaded(before)
		delete(before)
		before = ""
		return true
	}
	return false
}


// Select all occurrences in a text with more than it takes, each part of the
// text read once: one frame's work
phase_all_occurrences :: proc(p: ^Perf, frame: int) -> bool {
	text := strings.repeat("word and ", 2 * textedit.MAX_OCCURRENCES)

	text_buf: buffer.Buffer
	v := textedit.View{buf = &text_buf}
	buffer.buffer_init(v.buf, transmute([]u8)text)
	defer {
		buffer.buffer_destroy(v.buf)
		delete(v.sels)
	}
	append(&v.sels, textedit.Selection{1, 1, -1})

	start := time.tick_now()
	textedit.select_all_occurrences(&v)
	ms := time.duration_milliseconds(time.tick_since(start))

	check(p, "it takes as many as it may", len(v.sels) == textedit.MAX_OCCURRENCES)
	result(p, "select all occurrences (10,000)", ms, "ms", 20)
	return true
}


// Columns from the press to the drag, and lines below the press
@(private = "file")
COLUMNS_WIDE :: 6
@(private = "file")
COLUMNS_LINES :: 3
// Frames the editor may take to be laid out
@(private = "file")
COLUMNS_LAYOUT_WAIT :: 60


phase_columns :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	@(static) rulers: string
	@(static) ruler_text: [16]u8
	@(static) first, col, ruler: int
	@(static) waited: int // frames before the editor was laid out
	e := focused_editor()

	// A file the phase before opened may not be laid out yet: its columns
	// are worked out from its size
	if frame == 0 do waited = 0
	if frame == waited && !(e.shown && e.char_w > 0) {
		waited += 1
		if waited < COLUMNS_LAYOUT_WAIT do return false

		check(p, "the editor is laid out", false)
		return true
	}

	lh := f32(text_line_height(e))
	switch frame - waited {
	case 0:
		mouse = g.mouse_pos
		textedit.set_single_selection(e, {0, 0, -1})
		e.scroll_x, e.target_x = 0, 0 // a phase before may have scrolled sideways

		// A ruler three quarters across the text
		rulers = g.settings.rulers
		ruler = int((e.view.w - e.gutter_w - TEXT_MARGIN) / e.char_w * 0.75)
		g.settings.rulers = strconv.write_int(ruler_text[:], i64(ruler), 10)
		x := column_x(e, ruler)
		want_frame(p, {x - 3, e.view.y, 7, e.view.h})

		// Shift+Alt and a press at a column of the second line in view
		first = int(e.scroll_y) / int(lh) + 1
		col = 20
		sdl.SetModState(sdl.KMOD_LSHIFT | sdl.KMOD_LALT)
		g.mouse_pos = {column_x(e, col) + 0.2 * e.char_w, line_y(e, first)}
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1

	case 1:
		check(p, "a ruler is drawn at its column", ruler_at(p, e, ruler))
		check(p, "a Shift+Alt press starts a column selection", e.drag_mode == .Columns)

		// Drag down and right
		x := column_x(e, col + COLUMNS_WIDE) + 0.2 * e.char_w
		g.mouse_pos = {x, line_y(e, first + COLUMNS_LINES)}

	case 2:
		check(p, "the drag selects a row per line", len(e.sels) == COLUMNS_LINES + 1)
		check(p, "each row spans the columns dragged over", rows_span(e, first, col))
		g.mouse_down = false
		sdl.SetModState({})

	case 3:
		check(p, "letting go keeps the rows", len(e.sels) == COLUMNS_LINES + 1)
		g.settings.rulers = rulers
		g.mouse_pos = mouse
		return true
	}
	return false
}


// Where a column's left side is in the editor, in logical pixels
@(private = "file")
column_x :: proc(e: ^Editor, col: int) -> f32 {
	return e.view.x + e.gutter_w + TEXT_MARGIN - e.scroll_x + f32(col) * e.char_w
}


// The middle of a line in the editor, in logical pixels
@(private = "file")
line_y :: proc(e: ^Editor, line: int) -> f32 {
	lh := f32(text_line_height(e))
	return e.view.y + f32(f64(f32(line) * lh) - e.scroll_y) + lh / 2
}


// Whether the pixels read back (a strip around the ruler's place) have the
// ruler's color down a column where the text view draws it
@(private = "file")
ruler_at :: proc(p: ^Perf, e: ^Editor, col: int) -> bool {
	w := int(p.read_area.w)
	h := int(p.read_area.h)
	if w == 0 || len(p.read_back) != w * h {
		return false
	}

	// The column of the strip most often the ruler's color
	c := gfx.theme.ruler
	best, best_count := -1, 0
	for x in 0 ..< w {
		count := 0
		for y in 0 ..< h {
			px := p.read_back[y * w + x]
			near := abs(f32(px[0]) - c.r) <= 6 &&
			        abs(f32(px[1]) - c.g) <= 6 &&
			        abs(f32(px[2]) - c.b) <= 6
			if near do count += 1
		}
		if count > best_count {
			best, best_count = x, count
		}
	}
	if best_count < h / 3 {
		report_note("ruler: %d of %d pixels at best", best_count, h)
		return false
	}

	// Where the text view puts it, in device pixels
	s := gfx.scale
	gutter := math.round(e.gutter_w * s)
	text_x := e.view.x * s + gutter + TEXT_MARGIN * s - e.scroll_x * s
	want := int(math.round(text_x + f32(col) * e.char_w * s))
	return abs(int(p.read_area.x) + best - want) <= 1
}


// Whether the rows from `first` start at column `col` and end COLUMNS_WIDE
// further, or at their line's end where it is nearer
@(private = "file")
rows_span :: proc(e: ^Editor, first, col: int) -> bool {
	for s, i in e.sels {
		text, _ := textedit.line_text(e, first + i)
		width := textedit.visual_col(text, len(text))
		anchor := textedit.line_col(e, s.anchor)
		head := textedit.line_col(e, s.head)

		on_line := anchor[0] == first + i && head[0] == first + i
		left := anchor[1] == min(col, width)
		right := head[1] == min(col + COLUMNS_WIDE, width)
		if !on_line || !left || !right {
			return false
		}
	}
	return true
}
