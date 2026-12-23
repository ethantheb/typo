package editor

import "core:math"
import "core:strings"
import "core:unicode/utf8"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "buffer"
import "gfx"
import "textedit"

// A text field of several lines (the Git pane's commit message, a plugin's
// text area): a textedit.View in the interface font, with its own kind
// (AREA_KIND), so caret movement, selections, words, undo and the clipboard
// are the editor's. It grows with its rows up to a limit, then scrolls. A line
// wider than the box scrolls sideways to keep the caret in view, or with
// `wrap` breaks onto more rows (`area_rows`). Its owner decides focus (before
// calling text_area, so the press that focuses it places the caret) and takes
// the keys it wants first (Esc, Ctrl+Enter); text_area_event does the rest


Text_Area :: struct {
	using tv:    textedit.View,
	focused:     bool,   // has the keys: draws the caret and the selection (set per frame)
	placeholder: string, // shown dimmed while empty (set per frame; not owned)
	dragging:    bool,
	drag_from:   int,    // where the press was, for word and line drags
	wrap:        bool,   // long lines break at the box's width instead of scrolling sideways
	min_rows:    int,    // its least height in rows (0: TEXT_AREA_MIN_LINES)

	// The widest line's width, measured while scrolled sideways, and the buffer
	// version it was measured in
	widest:      f32,
	widest_of:   Maybe(u64),
	drag_mode:   enum {
		Char,
		Word,
		Line,
	},

	// The rows shown, as laid out for `rows_key` (area_rows)
	rows:        [dynamic]Area_Row,
	rows_key:    Rows_Key,
}

// A row of the box: bytes [start, end) of the text, a whole line or, wrapped,
// the part of it on one row
Area_Row :: struct {
	line:       int,
	start, end: int,
	last:       bool, // its line's last row
}

// What the rows were laid out for
@(private = "file")
Rows_Key :: struct {
	version: u64,
	width:   f32, // the wrapping width, 0 without wrapping
	fonts:   u64, // the fonts' generation: other fonts measure otherwise
	wrap:    bool,
	valid:   bool,
}

// How a text area looks
TEXT_AREA_SIZE      :: FONT_SIZE_UI
TEXT_AREA_PADDING   :: 8 // above and below the text (beside it: area_inset_x)
TEXT_AREA_MIN_LINES :: 3
TEXT_AREA_MAX_LINES :: 10

AREA_KIND := textedit.Kind {
	frame_begin = area_frame_nothing,
	frame_end   = area_frame_nothing,
	draw        = draw_area,
	offset_at   = area_offset_at,
	over_text   = area_over_text,
	max_scroll  = area_max_scroll,
	scroll_step = area_scroll_step,
	reveal      = area_reveal,
	same_row    = area_same_row,
	move        = area_move,
	page_height = area_page_height,
	edit_key    = area_edit_key,
	text_input  = area_text_input,
}


text_area_init :: proc(ta: ^Text_Area) {
	ta.buf = new(buffer.Buffer)
	buffer.buffer_init(ta.buf, nil)
	append(&ta.sels, Selection{0, 0, -1})
	ta.kind = &AREA_KIND
}


text_area_destroy :: proc(ta: ^Text_Area) {
	if ta.buf != nil {
		buffer.buffer_destroy(ta.buf)
		free(ta.buf)
	}
	delete(ta.sels)
	delete(ta.rows)
	ta^ = {}
}


// The text (temp)
text_area_string :: proc(ta: ^Text_Area) -> string {
	return buffer.text(ta.buf)
}


// Empties it; undo can bring the text back
text_area_clear :: proc(ta: ^Text_Area) {
	text_area_set(ta, "")
}


// Replaces the text, as one undo step, the caret at its end and the view at
// its start: text set from outside (typo ctl git message) reads from the top
text_area_set :: proc(ta: ^Text_Area, text: string) {
	textedit.select_all(ta)
	textedit.apply(ta, .Other, textedit.selection_ranges(ta), {text})
	ta.reveal = false
	ta.scroll_x, ta.target_x = 0, 0
	textedit.scroll_to(ta, 0)
}


// The widest line's width, to its end's caret
text_area_widest :: proc(ta: ^Text_Area) -> f32 {
	widest: f32
	for line in 0 ..< buffer.line_count(ta.buf) {
		text, _ := textedit.line_text(ta, line)
		widest = max(widest, area_x(text, len(text)))
	}
	return widest
}


// A row's height
text_area_line_height :: proc() -> f32 {
	m := gfx.font_metrics(&gfx.text_system, .Body, TEXT_AREA_SIZE)
	return math.round(m.height * 1.3)
}


// The box's height for its rows, within its limits
text_area_height :: proc(ta: ^Text_Area) -> f32 {
	least := ta.min_rows > 0 ? ta.min_rows : TEXT_AREA_MIN_LINES
	rows := clamp(len(area_rows(ta)), least, TEXT_AREA_MAX_LINES)
	return f32(rows) * text_area_line_height() + 2 * TEXT_AREA_PADDING
}


// The rows the text shows: a line each, or with `wrap` its lines broken at
// the box's width (from last frame's layout), after a space where one fits
area_rows :: proc(ta: ^Text_Area) -> []Area_Row {
	width := ta.wrap ? max(ta.view.w - FIELD_CARET_WIDTH, 0) : 0
	key := Rows_Key{ta.buf.version, width, gfx.text_system.generation, ta.wrap, true}
	if key == ta.rows_key do return ta.rows[:]

	ta.rows_key = key
	clear(&ta.rows)
	for line in 0 ..< buffer.line_count(ta.buf) {
		text, start := textedit.line_text(ta, line)
		wrap_line(&ta.rows, line, text, start, width)
	}
	return ta.rows[:]
}


// A line's rows: as many as it takes at `width` (0: one)
@(private = "file")
wrap_line :: proc(rows: ^[dynamic]Area_Row, line: int, text: string, start: int, width: f32) {
	from := 0
	for width > 0 && from < len(text) {
		rest := text[from:]
		fits := gfx.text_fit(&gfx.text_system, .Body, TEXT_AREA_SIZE, rest, width)
		if fits >= len(rest) do break

		// After the last space that fits (or the space just past them), else
		// at the edge, a character at least
		cut := strings.last_index_byte(rest[:fits], ' ') + 1
		if rest[fits] == ' ' do cut = fits + 1
		if cut <= 0 {
			_, first := utf8.decode_rune_in_string(rest)
			cut = max(fits, first)
		}

		append(rows, Area_Row{line, start + from, start + from + cut, false})
		from += cut
	}
	append(rows, Area_Row{line, start + from, start + len(text), true})
}


// Whether the primary caret is on the first row, and on the last
text_area_caret_ends :: proc(ta: ^Text_Area) -> (first, last: bool) {
	rows := area_rows(ta)
	if len(rows) == 0 || len(ta.sels) == 0 {
		return true, true
	}

	head := ta.sels[clamp(ta.primary, 0, len(ta.sels) - 1)].head
	row := row_of(rows, head)
	return row == 0, row == len(rows) - 1
}


// The row an offset is on: at a wrapped row's end, the next one's start
@(private = "file")
row_of :: proc(rows: []Area_Row, offset: int) -> int {
	lo, hi := 0, len(rows) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if rows[mid].start <= offset {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}


// A row's text (temp)
@(private = "file")
row_text :: proc(v: ^textedit.View, r: Area_Row) -> string {
	text, start := textedit.line_text(v, r.line)
	lo := clamp(r.start - start, 0, len(text))
	hi := clamp(r.end - start, lo, len(text))
	return text[lo:hi]
}


// The byte of a row's text at x, kept before a wrapped row's end (that place
// is the next row's start)
@(private = "file")
row_caret_at :: proc(r: Area_Row, text: string, x: f32) -> int {
	at := gfx.text_caret_at(&gfx.text_system, .Body, TEXT_AREA_SIZE, text, x)
	if !r.last && at >= len(text) && len(text) > 0 {
		_, size := utf8.decode_last_rune_in_string(text)
		at = len(text) - size
	}
	return at
}


// The text's inset from the box's sides: as far as its capitals are from the
// box's top (the padding, half the row's extra height and the font's own space
// above its capitals), so the gaps beside and above the text look the same
@(private = "file")
area_inset_x :: proc() -> f32 {
	m := gfx.font_metrics(&gfx.text_system, .Body, TEXT_AREA_SIZE)
	above := (text_area_line_height() - m.height) / 2 + m.ascent - m.cap_height
	return math.round(TEXT_AREA_PADDING + max(above, 0))
}


// --- Keys --------------------------------------------------------------------------

// Typing, editing keys and the field commands (select all, clipboard, undo).
// Returns whether the event was one
text_area_event :: proc(ta: ^Text_Area, event: ^sdl.Event) -> bool {
	#partial switch event.type {
	case .TEXT_INPUT:
		textedit.insert(ta, string(event.text.text))
		caret_typed()
		return true

	case .KEY_DOWN:
		version := ta.buf.version
		cmd, bound := command_for_key(event.key)
		if bound && cmd in FIELD_COMMANDS {
			area_command(ta, cmd)
			if ta.buf.version != version do caret_commanded()
			return true
		}

		handled := textedit.key(ta, event.key)
		if ta.buf.version != version do caret_typed()
		return handled
	}
	return false
}


@(private = "file")
area_command :: proc(ta: ^Text_Area, cmd: Command) {
	#partial switch cmd {
	case .Select_All: textedit.select_all(ta)
	case .Undo:       textedit.undo(ta)
	case .Redo:       textedit.redo(ta)
	case .Copy, .Cut:
		text := textedit.copy_text(ta, cmd == .Cut)
		_ = sdl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
	case .Paste:
		raw := sdl.GetClipboardText()
		if raw == nil do return
		defer sdl.free(raw)
		textedit.paste(ta, string(cstring(raw)))
	}
}


// --- The box -----------------------------------------------------------------------

// The text area's box, or with `bare` only its text, in a box its owner draws.
// While `focused` it takes the mouse and shows the caret
text_area :: proc(
	id: clay.ElementId,
	ta: ^Text_Area,
	placeholder: string,
	focused: bool,
	bare := false,
) {
	ta.focused = focused
	ta.placeholder = placeholder
	textedit.take_changes(ta)

	// The text's place from last frame's layout, then the mouse and the scroll
	inset := area_inset_x()
	if r, ok := element_rect(id); ok {
		pad := f32(TEXT_AREA_PADDING)
		ta.view = {r.x + inset, r.y + pad, max(r.w - 2 * inset, 0), max(r.h - 2 * pad, 0)}
	}
	if focused do area_mouse(id, ta)
	text_area_scroll(ta)

	background: clay.Color
	border: clay.BorderElementConfig
	if !bare {
		edge := focused ? gfx.theme.accent : gfx.theme.border
		background = gfx.theme.bg
		border = {color = edge, width = clay.BorderOutside(1)}
	}
	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(text_area_height(ta))},
			padding = {
				left = u16(inset),
				right = u16(inset),
				top = TEXT_AREA_PADDING,
				bottom = TEXT_AREA_PADDING,
			},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(6),
		border = border,
		transition = transition({.Height, .BorderColor}),
	}) {
		custom_element({}, ta)
	}

	// The I-beam over it (and while selecting in it)
	hovered := ui_interactive() && pointer_in(id)
	if hovered || (ta.dragging && g.mouse_down) {
		g.over_text_field = true
	}
}


// Scrolls to the caret when asked, within what the text needs in the box's
// size from last frame's layout
text_area_scroll :: proc(ta: ^Text_Area) {
	// Not before the box has a size: an edit made before its first layout
	// would scroll the text out of a box no wider than nothing
	if ta.reveal && ta.view.w > 0 {
		area_reveal(ta)
		ta.reveal = false
	}
	ta.scroll_y = clamp(ta.target_y, 0, area_max_scroll(ta))
	ta.target_y = ta.scroll_y

	// Sideways no further than the widest line needs, so a box that widened
	// since the caret was revealed, or text that got narrower, shows from the
	// start again. Measured only while scrolled sideways; wrapped text never is
	if ta.wrap {
		ta.scroll_x, ta.target_x = 0, 0
		return
	}
	if ta.scroll_x <= 0 || ta.view.w <= 0 {
		return
	}

	measured, ok := ta.widest_of.?
	if !ok || measured != ta.buf.version {
		ta.widest = text_area_widest(ta)
		ta.widest_of = ta.buf.version
	}
	room := max(ta.view.w - FIELD_CARET_WIDTH, 0)
	ta.scroll_x = clamp(ta.scroll_x, 0, max(ta.widest - room, 0))
	ta.target_x = ta.scroll_x
}


// A press places the caret (Shift extends, a double press selects a word, a
// triple press the line); dragging selects; the wheel scrolls
@(private = "file")
area_mouse :: proc(id: clay.ElementId, ta: ^Text_Area) {
	// The wheel, before a list the box is in (as far as it has text to scroll)
	over := ui_interactive() && pointer_in(id)
	if over && area_max_scroll(ta) > 0 {
		g.scroll.on_area = true
	}
	if wheel_takes(rawptr(ta), ui_interactive(through_cards = true), over) {
		notches := f64(wheel_amount(g.settings.touchpad_speed).y)
		ta.target_y -= notches * f64(g.settings.scroll_lines) * f64(text_area_line_height())
	}

	if clicked(id) {
		at := area_offset_at(ta, g.mouse_pos)
		shift := sdl.GetModState() & sdl.KMOD_SHIFT != {}
		ta.dragging = true
		ta.drag_from = at
		ta.drag_mode = .Char

		switch {
		case g.mouse_clicks >= 3:
			lo, hi := textedit.line_span(ta, buffer.offset_to_line(ta.buf, at))
			textedit.set_single_selection(ta, {lo, hi, -1})
			ta.drag_mode = .Line
		case g.mouse_clicks == 2:
			lo, hi := textedit.word_at(ta, at)
			textedit.set_single_selection(ta, {lo, hi, -1})
			ta.drag_mode = .Word
		case shift:
			s := ta.sels[ta.primary]
			textedit.set_single_selection(ta, {s.anchor, at, -1})
		case:
			textedit.set_single_selection(ta, {at, at, -1})
		}
		ta.reveal = true
		return
	}

	if !ta.dragging do return
	if !g.mouse_down {
		ta.dragging = false
		return
	}

	// Extending the selection, by characters, words or lines
	at := area_offset_at(ta, g.mouse_pos)
	switch ta.drag_mode {
	case .Char:
		ta.sels[ta.primary].head = at
	case .Word, .Line:
		lo, hi := area_unit_at(ta, ta.drag_from)
		at_lo, at_hi := area_unit_at(ta, at)
		if at < lo {
			ta.sels[ta.primary] = {hi, at_lo, -1}
		} else {
			ta.sels[ta.primary] = {lo, max(hi, at_hi), -1}
		}
	}
	textedit.normalize(ta)
	ta.reveal = true
}


// The word or line at an offset, as the drag selects
@(private = "file")
area_unit_at :: proc(ta: ^Text_Area, offset: int) -> (lo, hi: int) {
	if ta.drag_mode == .Word do return textedit.word_at(ta, offset)
	return textedit.line_span(ta, buffer.offset_to_line(ta.buf, offset))
}


// --- The kind ----------------------------------------------------------------------

@(private = "file")
area_of :: proc(v: ^textedit.View) -> ^Text_Area {
	return container_of(v, Text_Area, "tv")
}


@(private = "file")
area_frame_nothing :: proc(v: ^textedit.View) {}


// The x of byte i of a line's text, from the text's left
@(private = "file")
area_x :: proc(text: string, i: int) -> f32 {
	return gfx.text_caret_x(&gfx.text_system, .Body, TEXT_AREA_SIZE, text, i)
}


@(private = "file")
area_offset_at :: proc(v: ^textedit.View, p: [2]f32) -> int {
	rows := area_rows(area_of(v))
	lh := f64(text_area_line_height())
	y := f64(p.y - v.view.y) + v.scroll_y
	r := rows[clamp(int(y / lh), 0, len(rows) - 1)]

	x := p.x - v.view.x + v.scroll_x
	return r.start + row_caret_at(r, row_text(v, r), x)
}


@(private = "file")
area_over_text :: proc(v: ^textedit.View, p: [2]f32) -> bool {
	return gfx.rect_contains(v.view, p)
}


@(private = "file")
area_max_scroll :: proc(v: ^textedit.View) -> f64 {
	content := f64(len(area_rows(area_of(v)))) * f64(text_area_line_height())
	return max(content - f64(v.view.h), 0)
}


@(private = "file")
area_scroll_step :: proc(v: ^textedit.View) -> f64 {
	return f64(text_area_line_height())
}


// Scrolls so the primary caret's row and column show
@(private = "file")
area_reveal :: proc(v: ^textedit.View) {
	ta := area_of(v)
	rows := area_rows(ta)
	lh := f64(text_area_line_height())
	head := v.sels[v.primary].head
	row := row_of(rows, head)

	// Vertically
	top := f64(row) * lh
	if top < v.target_y do v.target_y = top
	if top + lh > v.target_y + f64(v.view.h) {
		v.target_y = top + lh - f64(v.view.h)
	}

	// Sideways, keeping room for the caret (wrapped text fits)
	if ta.wrap do return
	r := rows[row]
	x := area_x(row_text(v, r), head - r.start)
	room := max(v.view.w - FIELD_CARET_WIDTH, 0)
	if x < v.scroll_x do v.scroll_x = x
	if x > v.scroll_x + room do v.scroll_x = x - room
	v.target_x = v.scroll_x
}


@(private = "file")
area_same_row :: proc(v: ^textedit.View, a, b: int) -> bool {
	rows := area_rows(area_of(v))
	return row_of(rows, a) == row_of(rows, b)
}


@(private = "file")
area_page_height :: proc(v: ^textedit.View) -> f64 {
	return max(f64(v.view.h) - f64(text_area_line_height()), f64(text_area_line_height()))
}


// Left and Right by character, Up and Down by row keeping the caret's x (the
// selection's goal, in pixels), Home and End to the row's ends, then the line's
@(private = "file")
area_move :: proc(v: ^textedit.View, m: textedit.Move, s: Selection) -> (head, col: int) {
	line := buffer.offset_to_line(v.buf, s.head)
	step := 0

	#partial switch m {
	case .Left:      return textedit.prev_boundary(v, s.head), -1
	case .Right:     return textedit.next_boundary(v, s.head), -1
	case .Home:      return row_home(v, s.head, buffer.line_start(v.buf, line)), -1
	case .End:       return row_end(v, s.head, buffer.line_end(v.buf, line)), -1
	case .Up:        step = -1
	case .Down:      step = 1
	case .Page_Up:   step = -page_rows(v)
	case .Page_Down: step = page_rows(v)
	case:            return s.head, -1
	}

	// The goal x, kept across rows
	rows := area_rows(area_of(v))
	row := row_of(rows, s.head)
	goal := s.col
	if goal < 0 {
		r := rows[row]
		goal = int(area_x(row_text(v, r), s.head - r.start))
	}

	target := row + step
	if target < 0 do return 0, goal
	if target >= len(rows) do return buffer.length(v.buf), goal

	r := rows[target]
	return r.start + row_caret_at(r, row_text(v, r), f32(goal)), goal
}


// Home on a wrapped line: its row's start, or from there the line's
@(private = "file")
row_home :: proc(v: ^textedit.View, head, line_start: int) -> int {
	rows := area_rows(area_of(v))
	if len(rows) == 0 do return line_start

	start := rows[row_of(rows, head)].start
	return head == start ? line_start : start
}


// End on a wrapped line: its row's end (before the space it broke after, so
// the caret stays on the row), or from there the line's
@(private = "file")
row_end :: proc(v: ^textedit.View, head, line_end: int) -> int {
	rows := area_rows(area_of(v))
	if len(rows) == 0 do return line_end

	r := rows[row_of(rows, head)]
	if r.last do return line_end

	text := row_text(v, r)
	end := r.end
	if len(text) > 0 {
		_, size := utf8.decode_last_rune_in_string(text)
		end -= size
	}
	return head == end ? line_end : end
}


@(private = "file")
page_rows :: proc(v: ^textedit.View) -> int {
	return max(int(v.view.h / text_area_line_height()) - 1, 1)
}


@(private = "file")
area_edit_key :: proc(v: ^textedit.View, key: sdl.KeyboardEvent) -> bool {
	ctrl := key.mod & sdl.KMOD_CTRL != {}

	switch key.key {
	case sdl.K_BACKSPACE:              textedit.delete_text(v, -1, ctrl)
	case sdl.K_DELETE:                 textedit.delete_text(v, +1, ctrl)
	case sdl.K_RETURN, sdl.K_KP_ENTER: textedit.insert(v, buffer.newline(v.buf), .Other)
	case:
		return false
	}
	return true
}


@(private = "file")
area_text_input :: proc(v: ^textedit.View, text: string) {
	textedit.insert(v, text)
}


// --- Drawing -----------------------------------------------------------------------

// Draws the lines in view (pixels): selections, the text or the placeholder,
// and the caret while focused
draw_text_area :: proc(ta: ^Text_Area, b: clay.BoundingBox, scale: f32) {
	box := gfx.Rect{b.x, b.y, b.width, b.height}
	gfx.carets_begin(area_carets(ta, box, scale))
	draw_area(ta, box, scale, ta.focused && !caret_away())
	gfx.carets_end()
}


@(private = "file")
draw_area :: proc(v: ^textedit.View, b: gfx.Rect, scale: f32, caret_on: bool) {
	ta := area_of(v)
	ts := &gfx.text_system
	font := gfx.text_get_font(ts, .Body, TEXT_AREA_SIZE)
	if font == nil do return

	gfx.push_clip_box({b.x, b.y, b.w, b.h})
	defer gfx.pop_clip()

	lh := text_area_line_height() * scale
	m := gfx.font_metrics(ts, .Body, TEXT_AREA_SIZE)
	text_dy := math.round((lh - m.height * scale) / 2)
	x0 := b.x - ta.scroll_x * scale

	// The placeholder while empty
	if buffer.length(ta.buf) == 0 {
		text := gfx.text_get(ts, font, ta.placeholder)
		gfx.draw_text(text, math.round(x0), math.round(b.y + text_dy), gfx.theme.text_faint)
		if caret_on {
			x, y := math.round(x0), math.round(b.y)
			gfx.draw_text_caret(ta.primary, 0, x, y, lh, scale, gfx.theme.caret)
		}
		return
	}

	// The rows in view
	rows := area_rows(ta)
	first := int(ta.scroll_y / f64(text_area_line_height()))
	last := min(first + int(b.h / lh) + 2, len(rows))
	y0 := b.y - f32(ta.scroll_y) * scale + f32(first) * lh

	for i in first ..< last {
		r := rows[i]
		text := row_text(ta, r)
		start, end := r.start, r.end
		y := math.round(y0 + f32(i - first) * lh)

		// Selections on this row, a little past its line's end when they
		// continue (a wrapped row's end is the next row's)
		if caret_on {
			for s in ta.sels {
				lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
				starts_after := lo > end || (!r.last && lo == end)
				if hi < start || starts_after || lo == hi {
					continue
				}

				x1 := area_x(text, max(lo, start) - start) * scale
				x2 := area_x(text, min(hi, end) - start) * scale
				if hi > end && r.last {
					x2 += math.round(4 * scale)
				}
				radius := 2 * scale
				box := clay.BoundingBox{x0 + x1, y, x2 - x1, lh}
				corners := clay.CornerRadius{radius, radius, radius, radius}
				gfx.fill_rounded_rect(box, corners, gfx.theme.selection)
			}
		}

		if len(text) > 0 {
			t := gfx.text_get(ts, font, text)
			gfx.draw_text(t, math.round(x0), y + text_dy, gfx.theme.text_bright)
		}

		// Carets (one at a wrapped row's end is drawn at the next row's start)
		if !caret_on do continue
		for s, j in ta.sels {
			on_row := s.head < end || (s.head == end && r.last)
			if s.head < start || !on_row {
				continue
			}

			x := math.round(x0 + area_x(text, s.head - start) * scale)
			gfx.draw_text_caret(j, s.head, x, y, lh, scale, gfx.theme.caret)
		}
	}
}
