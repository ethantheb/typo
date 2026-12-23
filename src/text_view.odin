package editor

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import clay "../vendor/clay-odin"
import "buffer"
import "langs"
import "markdown"
import "syntax"
import sdl "../vendor/sdl3"
import ttf "../vendor/sdl3/ttf"
import "gfx"
import "textedit"
import "uitime"

// The plain text view, as a textedit.Kind: one row per line on a column grid
// with a line-number gutter, colored by the highlighter (or, for a Markdown
// file shown as text, by markdown.highlight_range). Only visible lines are
// read from the buffer, and only their visible columns are shaped, so the cost
// per frame doesn't grow with file size


TEXT_KIND := textedit.Kind {
	frame_begin = text_frame_begin,
	frame_end   = text_frame_end,
	draw        = draw_text_view,
	offset_at   = text_offset_at,
	char_at     = text_char_at,
	char_rect   = text_char_rect,
	over_text   = text_over_text,
	max_scroll  = text_max_scroll,
	sideways    = text_sideways,
	scroll_step = text_scroll_step,
	reveal      = text_reveal,
	anchor      = text_anchor,
	same_row    = text_same_row,
	move        = text_move,
	page_height = text_page_height,
	edit_key    = text_edit_key,
	text_input  = text_input,
	press       = text_press,
	drag_x      = text_drag_x,
	pointer     = text_pointer,
	grid_at     = text_grid_at,
}

TEXT_MARGIN :: 8 // logical pixels between the gutter and the text
// How far the bracket matching the one at the caret is looked for, to mark it
BRACKET_SCAN :: 16 << 10

// The UI thread's time marking the selected text elsewhere and the matching
// bracket (perf.odin's marks_limit)
@(thread_local)
marks_ui: uitime.Share
// Lines longer than this don't mark the selected text
OCCURRENCE_LINE_MAX :: 16 << 10

// How far past the view, in font sizes, the places marked on a line are
// worked out: further than anything drawn for a place reaches past it and
// its neighbours' (a selection's padding and rounded corners, a bracket's box)
COLUMNS_REACH :: 2
// Perf suite: every place's column worked out, however far out of view, to
// check those past COLUMNS_REACH draw what shows alike
text_exact_columns: bool

Visible_Line :: struct {
	text:  string, // without the line ending
	start: int,    // document offset
}

// The widest line the text view has shown, which sets how far it scrolls
// sideways. Only lines that come into view are measured, so a huge file costs
// no more than a small one; the width grows as wider lines show
Widest_Line :: struct {
	line, cols:  int,
	// The lines in view when last measured, and the document's version then
	version:     u64,
	first, last: int,
}


// The row height of a text view, at its zoom
text_line_height :: proc(v: ^textedit.View) -> int {
	return editor_line_height(textedit.zoom(v))
}


// Where a line's top is, in logical pixels from the text's top: the lines and
// the gaps above it (text_gaps.odin)
text_line_top :: proc(e: ^Editor, line: int) -> f64 {
	lh := f64(text_line_height(e))
	return (f64(line) + gaps_rows_through(&e.gaps, line)) * lh
}


// The line at `y` logical pixels from the text's top, within the text, and
// whether `y` is in a gap above it rather than on the line
text_line_at :: proc(e: ^Editor, y: f64) -> (line: int, in_gap: bool) {
	lh := f64(text_line_height(e))
	at, gap := gaps_line_at(&e.gaps, max(y, 0) / lh)
	return clamp(at, 0, buffer.line_count(e.buf) - 1), gap >= 0
}


// The gutter's width, the gaps a frame further open or closed, the anchor
// line put back in place after a zoom, and the widest line measured over the
// lines then in view
@(private = "file")
text_frame_begin :: proc(v: ^textedit.View) {
	e := editor_of(v)
	digits := len(fmt.tprintf("%d", buffer.line_count(e.buf)))
	e.gutter_w = f32(max(digits, 3)) * e.char_w + 28

	inline_frame(e)
	gaps_frame(e)
	if a, ok := v.anchor.?; ok {
		v.anchor = nil
		y := text_line_top(e, a.line) - a.y
		textedit.scroll_to(v, clamp(y, 0, text_max_scroll(v)))
	}

	measure_view(e)
}


// Opens and closes the gaps a frame further; those above the view's top move
// the scroll with them, so what shows stays where it is
@(private = "file")
gaps_frame :: proc(e: ^Editor) {
	if !e.gaps.moving do return

	lh := f64(text_line_height(e))
	t := g.settings.smooth_scroll ? scroll_ease_step() : 1
	grown := gaps_step(&e.gaps, t, e.scroll_y / lh) * lh
	e.scroll_y += grown
	e.target_y += grown
}


// The caret's line if it is in view, else the top line
@(private = "file")
text_anchor :: proc(v: ^textedit.View) -> textedit.Anchor {
	e := editor_of(v)
	lh := f64(text_line_height(v))
	caret := buffer.offset_to_line(v.buf, v.sels[v.primary].head)
	caret_y := text_line_top(e, caret) - v.scroll_y
	if caret_y >= 0 && caret_y + lh <= f64(v.view.h) {
		return {caret, caret_y}
	}

	top, _ := text_line_at(e, v.scroll_y)
	return {top, text_line_top(e, top) - v.scroll_y}
}


// The lines in view, [first, last): from the one at the top (or below the
// gap there) to one past the bottom
text_lines_in_view :: proc(e: ^Editor) -> (first, last: int) {
	first, _ = text_line_at(e, e.scroll_y)
	bottom, _ := text_line_at(e, e.scroll_y + f64(e.view.h))
	return first, min(bottom + 2, buffer.line_count(e.buf))
}


// Widens the widest line to the lines in view, unless they were measured at
// this version of the document already
measure_view :: proc(e: ^Editor) {
	w := &e.widest
	count := buffer.line_count(e.buf)
	first, last := text_lines_in_view(e)

	same_lines := w.first == first && w.last == last
	if same_lines && w.version == e.buf.version {
		return
	}
	w.version, w.first, w.last = e.buf.version, first, last

	lo := buffer.line_start(e.buf, first)
	hi := last < count ? buffer.line_start(e.buf, last) : buffer.length(e.buf)
	for l, i in visible_lines(e, first, last, lo, hi) {
		widen(e, first + i, l.text)
	}
}


// Makes `line` (its text, capped like line_text) the widest if it is wider
@(private = "file")
widen :: proc(e: ^Editor, line: int, text: string) {
	// A byte takes at most a tab's columns
	if len(text) * textedit.TAB_WIDTH <= e.widest.cols do return

	cols := textedit.visual_col(text, len(text))
	if cols > e.widest.cols {
		e.widest.line = line
		e.widest.cols = cols
	}
}


// Keeps the widest line through a frame's edits: it moves with the lines
// around it, and an edit to it forgets it, as it may have narrowed. The lines
// in view are measured again before the view next scrolls (text_frame_begin)
widest_line_edited :: proc(e: ^Editor, changes: []buffer.Change) {
	w := &e.widest
	for c in changes {
		if w.line > c.old_end.row {
			w.line += c.new_end.row - c.old_end.row
		} else if w.line >= c.start.row {
			w.line = c.start.row
			w.cols = 0
		}
	}
}


// A Markdown file shown as text keeps its structure parsed for what is in view
@(private = "file")
text_frame_end :: proc(v: ^textedit.View) {
	e := editor_of(v)
	if e.md == nil do return

	_, last := text_lines_in_view(e)
	markdown.doc_update(e.md, e.buf, last + markdown.LOOKAHEAD_LINES, markdown.PARSE_BUDGET)
}


@(private = "file")
text_offset_at :: proc(v: ^textedit.View, p: [2]f32) -> int {
	e := editor_of(v)

	y := f64(p.y - e.view.y) + e.scroll_y
	if y < 0 do return 0

	line, _ := text_line_at(e, y)
	text, start := textedit.line_text(e, line)

	col := int((p.x - e.view.x - e.gutter_w - TEXT_MARGIN + e.scroll_x) / e.char_w + 0.5)
	return start + textedit.byte_at_col(text, max(col, 0))
}


// The line and column nearest a point, columns going on past a line's end
@(private = "file")
text_grid_at :: proc(v: ^textedit.View, p: [2]f32) -> [2]int {
	e := editor_of(v)

	y := f64(p.y - e.view.y) + e.scroll_y
	line, _ := text_line_at(e, y)
	col := int((p.x - e.view.x - e.gutter_w - TEXT_MARGIN + e.scroll_x) / e.char_w + 0.5)
	return {line, max(col, 0)}
}


// The character under a point: the column it is in, not the nearest boundary,
// and nothing past the line's end
@(private = "file")
text_char_at :: proc(v: ^textedit.View, p: [2]f32) -> (offset: int, ok: bool) {
	e := editor_of(v)

	y := f64(p.y - e.view.y) + e.scroll_y
	if y < 0 do return
	line, in_gap := text_line_at(e, y)
	if in_gap || y >= text_line_top(e, line) + f64(text_line_height(e)) {
		return
	}

	x := p.x - e.view.x - e.gutter_w - TEXT_MARGIN + e.scroll_x
	if x < 0 do return
	col := int(x / e.char_w)

	// The line up to that column: a column takes at most 4 bytes, so a long
	// line isn't read whole every frame the pointer is over it
	start := buffer.line_start(e.buf, line)
	end := buffer.line_end(e.buf, line)
	n := min(end - start, (col + 1) * 4)
	text := string(buffer.read_alloc(e.buf, start, start + n))

	i := textedit.byte_at_col(text, col)
	if i >= len(text) do return
	return start + i, true
}


// Where the character at `offset` is drawn, in logical window coordinates
@(private = "file")
text_char_rect :: proc(v: ^textedit.View, offset: int) -> (r: gfx.Rect, ok: bool) {
	e := editor_of(v)
	lh := text_line_height(e)

	line := buffer.offset_to_line(e.buf, offset)
	y := e.view.y + f32(text_line_top(e, line) - e.scroll_y)
	if y + f32(lh) < e.view.y || y > e.view.y + e.view.h {
		return
	}

	text, start := textedit.line_text(e, line)
	col := textedit.visual_col(text, offset - start)
	x := e.view.x + e.gutter_w + TEXT_MARGIN - e.scroll_x + f32(col) * e.char_w
	return {x, y, e.char_w, f32(lh)}, true
}


// A press on a change mark opens its menu; Ctrl+click goes to the definition
// of what was clicked
@(private = "file")
text_press :: proc(v: ^textedit.View, p: [2]f32, mods: sdl.Keymod, clicks: int) -> bool {
	e := editor_of(v)
	if inline_buttons_at(e, p) do return true
	if hunk := change_at(e, p); hunk >= 0 {
		inline_toggle_mark(e, hunk)
		return true
	}
	if mods & sdl.KMOD_CTRL == {} || clicks != 1 {
		return false
	}

	lo, _, on_symbol := definition_link(e, p)
	if !on_symbol do return false

	textedit.set_single_selection(e, {lo, lo, -1})
	lsp_go_to_definition(e, lo)
	return true
}


// A hand over a change mark, and over a symbol while Ctrl is held, where a
// click goes to its definition
@(private = "file")
text_pointer :: proc(v: ^textedit.View, p: [2]f32, over_text: bool) -> textedit.Pointer {
	e := editor_of(v)
	if change_at(e, p) >= 0 do return .Hand

	ctrl := sdl.GetModState() & sdl.KMOD_CTRL != {}
	if ctrl && over_text {
		_, _, on_symbol := definition_link(e, p)
		if on_symbol do return .Hand
	}
	return .Text
}


// The word under a point, if a server can say where it is defined
@(private = "file")
definition_link :: proc(e: ^Editor, p: [2]f32) -> (lo, hi: int, ok: bool) {
	offset := text_char_at(e, p) or_return
	if langs.client_with(&e.lsp, .Definition) == nil do return

	lo, hi = textedit.word_at(e, offset)
	return lo, hi, hi > lo && textedit.is_word_byte(buffer.byte_at(e.buf, offset))
}


@(private = "file")
text_over_text :: proc(v: ^textedit.View, p: [2]f32) -> bool {
	e := editor_of(v)
	text_area := gfx.Rect{e.view.x + e.gutter_w, e.view.y, e.view.w - e.gutter_w, e.view.h}
	return gfx.rect_contains(text_area, p)
}


// The last line can scroll to the top
@(private = "file")
text_max_scroll :: proc(v: ^textedit.View) -> f64 {
	e := editor_of(v)
	end := text_line_top(e, buffer.line_count(v.buf)) - f64(text_line_height(e))
	return max(end, 0)
}


// As far as the widest line shown, with room for the caret after its end
@(private = "file")
text_sideways :: proc(v: ^textedit.View) -> (max_scroll: f32, area: gfx.Rect) {
	e := editor_of(v)
	area = {e.view.x + e.gutter_w, e.view.y, e.view.w - e.gutter_w, e.view.h}
	content := f32(e.widest.cols) * e.char_w
	return max(content - text_width(e), 0), area
}


// The width the text shows in, less two columns kept clear for the caret
@(private = "file")
text_width :: proc(e: ^Editor) -> f32 {
	return e.view.w - e.gutter_w - TEXT_MARGIN - e.char_w * 2
}


@(private = "file")
text_scroll_step :: proc(v: ^textedit.View) -> f64 {
	return f64(text_line_height(v))
}


@(private = "file")
text_reveal :: proc(v: ^textedit.View) {
	e := editor_of(v)
	head := e.sels[e.primary].head
	line := buffer.offset_to_line(e.buf, head)

	// Vertically: the caret's line
	lh := f64(text_line_height(e))
	top := text_line_top(e, line)
	ty, tx := e.target_y, e.target_x
	h := f64(e.view.h)
	outside := top < ty || top + lh > ty + h
	switch {
	case outside && e.center: ty = top + lh / 2 - h / 2
	case top < ty:            ty = top
	case top + lh > ty + h:   ty = top + lh - h
	}

	// Sideways: the caret's column, its line now measured for how far the
	// view scrolls
	text, start := textedit.line_text(e, line)
	widen(e, line, text)
	x := f32(textedit.visual_col(text, head - start)) * e.char_w
	text_w := text_width(e)
	if x < tx do tx = max(x - e.char_w * 4, 0)
	if x > tx + text_w do tx = x - text_w

	if ty != e.target_y do textedit.scroll_to(e, ty)
	if tx != e.target_x do e.scroll_x, e.target_x = tx, tx
}


@(private = "file")
text_same_row :: proc(v: ^textedit.View, a, b: int) -> bool {
	return buffer.offset_to_line(v.buf, a) == buffer.offset_to_line(v.buf, b)
}


// Lines a page moves
@(private = "file")
page_lines :: proc(v: ^textedit.View) -> int {
	return max(int(v.view.h) / text_line_height(v) - 1, 1)
}


@(private = "file")
text_page_height :: proc(v: ^textedit.View) -> f64 {
	return f64(page_lines(v) * text_line_height(v))
}


@(private = "file")
text_move :: proc(v: ^textedit.View, m: textedit.Move, s: Selection) -> (head, col: int) {
	#partial switch m {
	case .Left:      return textedit.prev_boundary(v, s.head), -1
	case .Right:     return textedit.next_boundary(v, s.head), -1
	case .Up:        return vertical(v, s, -1)
	case .Down:      return vertical(v, s, +1)
	case .Page_Up:   return vertical(v, s, -page_lines(v))
	case .Page_Down: return vertical(v, s, page_lines(v))
	case .Home:      return smart_home(v, s.head), -1
	case .End:
		line := buffer.offset_to_line(v.buf, s.head)
		return buffer.line_end(v.buf, line), -1
	}
	return s.head, -1
}


// Moves `lines` lines up/down keeping the preferred visual column. A long
// line's columns come from the editor's table, read once for every caret on
// it (textedit.Col_Table)
@(private = "file")
vertical :: proc(v: ^textedit.View, s: Selection, lines: int) -> (head, col: int) {
	table := &editor_of(v).col_table
	line := buffer.offset_to_line(v.buf, s.head)
	col = s.col
	if col < 0 do col = textedit.col_table_col(table, v, line, s.head)

	target := line + lines
	if target < 0 do return 0, col
	if target >= buffer.line_count(v.buf) do return buffer.length(v.buf), col

	return textedit.col_table_offset(table, v, target, col), col
}


// Home goes to the first non-blank character, or to column 0 if already there
@(private = "file")
smart_home :: proc(v: ^textedit.View, offset: int) -> int {
	line := buffer.offset_to_line(v.buf, offset)
	start := buffer.line_start(v.buf, line)
	indent := textedit.col_table_indent(&editor_of(v).col_table, v, line)
	return offset == start + indent ? start : start + indent
}


@(private = "file")
text_edit_key :: proc(v: ^textedit.View, key: sdl.KeyboardEvent) -> bool {
	ctrl := key.mod & sdl.KMOD_CTRL != {}

	switch key.key {
	case sdl.K_BACKSPACE:              textedit.delete_text(v, -1, ctrl, indent_stops = true)
	case sdl.K_DELETE:                 textedit.delete_text(v, +1, ctrl)
	case sdl.K_RETURN, sdl.K_KP_ENTER: textedit.newline(v)
	case sdl.K_TAB:                    tab_key(v, key.mod & sdl.KMOD_SHIFT != {})
	case:
		return false
	}
	return true
}


// Tab inserts a level of indentation (a tab, or spaces to the next level), or
// with a selection over several lines indents them; Shift+Tab outdents the
// lines the selections are on
@(private = "file")
tab_key :: proc(v: ^textedit.View, shift: bool) {
	switch {
	case shift:                             textedit.indent_lines(v, -1)
	case textedit.selection_spans_lines(v): textedit.indent_lines(v, +1)
	case v.indent.spaces > 0:
		texts := make([]string, len(v.sels), context.temp_allocator)
		table := &editor_of(v).col_table
		for s, i in v.sels do texts[i] = textedit.indent_at(table, v, textedit.sel_lo(s))
		textedit.apply(v, .Other, textedit.selection_ranges(v), texts)
	case:
		textedit.insert(v, "\t", .Other)
	}
}


@(private = "file")
text_input :: proc(v: ^textedit.View, text: string) {
	textedit.type_text(v, text)
}


// Drag-selecting past the text's left or right edge scrolls sideways
@(private = "file")
text_drag_x :: proc(v: ^textedit.View, p: [2]f32) {
	e := editor_of(v)
	left := e.view.x + e.gutter_w

	dx: f32
	if p.x > e.view.x + e.view.w do dx = (p.x - e.view.x - e.view.w) * 0.25 + 2
	if p.x < left && e.scroll_x > 0 {
		dx = -((left - p.x) * 0.25 + 2)
	}

	if dx != 0 {
		x := max(e.scroll_x + dx, 0)
		e.scroll_x, e.target_x = x, x
	}
}


// --- Drawing -----------------------------------------------------------------------

@(private = "file")
draw_text_view :: proc(v: ^textedit.View, b: gfx.Rect, scale: f32, caret_on: bool) {
	e := editor_of(v)
	zoom := textedit.zoom(v)
	font := gfx.text_get_font(&gfx.text_system, .Editor, editor_font_size(zoom))
	if font == nil do return

	gfx.push_clip_box({b.x, b.y, b.w, b.h})
	defer gfx.pop_clip()

	// Metrics
	adv := e.char_w * scale
	line_height := editor_line_height(zoom)
	lh := f32(line_height) * scale
	gutter := math.round(e.gutter_w * scale)
	text_x := b.x + gutter + TEXT_MARGIN * scale - e.scroll_x * scale
	text_dy := math.round((lh - f32(ttf.GetFontHeight(font))) / 2)

	// The lines and columns in view, each line's row in pixels
	line_count := buffer.line_count(e.buf)
	first, last := text_lines_in_view(e)
	origin := textedit.scroll_origin(b.y, e.scroll_y, scale)
	tops := make([]f32, last - first, context.temp_allocator)
	bottoms := make([]f32, last - first, context.temp_allocator)
	for line, i in first ..< last {
		tops[i], bottoms[i] = text_row_px(e, line, origin, lh)
	}

	first_col := int(e.scroll_x / e.char_w)
	col_count := int((b.w - gutter) / adv) + 2

	// The columns whose places are worked out (textedit.Line_Cols): those in
	// view and a margin beyond what is drawn for a place reaches, so a place
	// past them, drawn at their edge, is out of sight as it would be at its own
	reach := COLUMNS_REACH * f32(editor_font_size(zoom)) * scale
	drawn_cols := [2]int {
		min(int(math.floor((b.x - reach - text_x) / adv)), first_col),
		int(math.ceil((b.x + b.w + reach - text_x) / adv)),
	}
	cut := [2]f32{b.x - reach, b.x + b.w + reach}
	if text_exact_columns do drawn_cols = {-1, max(int)}

	// Syntax highlights for all visible bytes in one call (capped like the
	// visible text, for enormous lines)
	hl_start := buffer.line_start(e.buf, first)
	hl_end := last < line_count ? buffer.line_start(e.buf, last) : buffer.length(e.buf)
	hl_len := min(hl_end, hl_start + textedit.MAX_LINE_SCAN) - hl_start
	hl := make([]syntax.Highlight, hl_len, context.temp_allocator)
	styles: []markdown.Text_Styles
	if e.md != nil {
		styles = make([]markdown.Text_Styles, len(hl), context.temp_allocator)
		markdown.highlight_range(e.md, e.buf, hl_start, hl, styles)
	} else {
		syntax.highlight_range(&e.hl, e.buf, hl_start, hl)
	}

	// By style: regular, bold, italic, bold italic (drawn bold)
	bold := gfx.text_get_font(&gfx.text_system, .Editor_Bold, editor_font_size(zoom))
	italic := gfx.text_get_font(&gfx.text_system, .Editor_Italic, editor_font_size(zoom))
	fonts := [4]^ttf.Font{font, bold, italic, bold}

	// Box drawing and blocks, drawn as shapes filling their cells
	box_line := gfx.box_line_width(.Editor, font, adv)
	boxes: gfx.Box_Batch

	primary := e.sels[e.primary]
	primary_line := buffer.offset_to_line(e.buf, primary.head)

	// The symbol under the pointer while Ctrl is held, underlined as a link
	link_lo, link_hi := -1, -1
	ctrl := sdl.GetModState() & sdl.KMOD_CTRL != {}
	if ctrl && editor_text_hit(e, g.mouse_pos) && ui_interactive() {
		if lo, hi, ok := definition_link(e, g.mouse_pos); ok {
			link_lo, link_hi = lo, hi
		}
	}

	lines := visible_lines(e, first, last, hl_start, hl_end)
	cols := make([]textedit.Line_Cols, len(lines), context.temp_allocator)
	for l, i in lines {
		marks := line_marks(e, l)
		cols[i] = textedit.line_cols(l.text, drawn_cols[0], drawn_cols[1], marks)
	}

	needle, whole, needle_at := occurrence_needle(e)
	bracket_a, bracket_b, brackets := matching_brackets(e)
	mark_pad, mark_radius := gfx.selection_look(f32(editor_font_size(zoom)) * scale)

	// Behind the text: the gaps' rows, the diff's shading, the caret line,
	// marks (search matches), the selected text elsewhere and the matching
	// brackets
	paint := Gap_Paint {
		b         = b,
		gutter    = gutter,
		text_x    = text_x,
		adv       = adv,
		lh        = lh,
		text_dy   = text_dy,
		origin    = origin,
		scale     = scale,
		font      = font,
		first_col = first_col,
		col_count = col_count,
	}
	draw_gaps(e, paint)
	for l, i in lines {
		line := first + i
		y := tops[i]
		end := l.start + len(l.text)
		lc := &cols[i]

		if line == primary_line && primary.anchor == primary.head {
			gfx.fill_rect(b.x + gutter, y, b.w - gutter, lh, gfx.theme.current_line)
		}
		draw_line_diff(e, paint, line, l.text, y, bottoms[i])

		// The marks in the columns drawn
		if mark_on_line(e, l) {
			lo_drawn, hi_drawn := textedit.line_cols_window(lc)
			from := textedit.first_mark_at(e, l.start + lo_drawn)
			for j := from; j < len(e.marks); j += 1 {
				lo, hi := e.marks[j][0], e.marks[j][1]
				if lo > l.start + hi_drawn do break

				x1 := cols_x(lc, max(lo, l.start) - l.start, text_x, adv)
				x2 := cols_x(lc, min(hi, end) - l.start, text_x, adv)
				gfx.fill_rect(x1, y, x2 - x1, lh, gfx.theme.find_match)
			}
		}

		// The selected text elsewhere, shaped as the selection is. Columns
		// counted on from one place to the next, as each from the line's start
		// would take a scan
		if needle != "" && len(l.text) <= OCCURRENCE_LINE_MAX {
			col, pos := 0, 0
			bottom := bottoms[i]
			for at in occurrences_in(l.text, needle, whole) {
				col = cols_after(l.text, pos, at, col)
				end_col := cols_after(l.text, at, at + len(needle), col)
				pos = at
				if l.start + at == needle_at do continue

				x1 := math.round(text_x + f32(col) * adv)
				x2 := math.round(text_x + f32(end_col) * adv)
				row := [1]gfx.Rect{{x1, y, x2 - x1, bottom - y}}
				gfx.fill_selection(row[:], mark_pad, mark_radius, gfx.theme.word_match)
			}
		}

		// The bracket beside the caret and its match, in the columns drawn
		for at in ([2]int{bracket_a, bracket_b}) {
			if !brackets do break
			if at < l.start || at >= end {
				continue
			}

			k := at - l.start
			lo_drawn, hi_drawn := textedit.line_cols_window(lc)
			if k < lo_drawn || k >= hi_drawn {
				continue
			}

			x1 := cols_x(lc, k, text_x, adv)
			x2 := cols_x(lc, k + 1, text_x, adv)
			baseline := y + text_dy + f32(ttf.GetFontAscent(font))
			draw_bracket_mark(font, l.text[k], {x1, y, x2 - x1, lh}, baseline)
		}
	}
	draw_rulers(b, gutter, text_x, adv, scale)

	grid := Text_Grid{text_x, origin, adv, lh, tops, bottoms, drawn_cols, cut}
	draw_selections(e, lines, cols, first, grid, scale)

	// The text and what goes over it
	for l, i in lines {
		y := tops[i]
		end := l.start + len(l.text)
		lc := &cols[i]
		row := Text_Row{lc, l.start, y, bottoms[i] - y}

		// The text, run by run, and the characters drawn as shapes filling their
		// cells, from the columns drawn
		lo := clamp(l.start - hl_start, 0, len(hl))
		hi := clamp(end - hl_start, lo, len(hl))
		line_styles := styles != nil ? styles[lo:hi] : nil
		from, from_col := textedit.line_cols_start(lc)
		runs := editor_runs(l.text, hl[lo:hi], line_styles, first_col, col_count, from, from_col)
		for run in runs {
			x := math.round(text_x + f32(run.col) * adv)
			color := gfx.theme.syntax[run.hl]
			if r, is_box := gfx.box_glyph_in(run.text); is_box {
				x2 := math.round(text_x + f32(run.col + 1) * adv)
				y2 := bottoms[i]
				gfx.box_batch_add(&boxes, r, x, y, x2 - x, y2 - y, box_line, color)
				continue
			}

			face := (.Bold in run.style ? 1 : 0) + (.Italic in run.style ? 2 : 0)
			run_font := fonts[face]
			if run_font == nil do run_font = font
			gfx.draw_text(gfx.text_get(&gfx.text_system, run_font, run.text), x, y + text_dy, color)
		}
		gfx.box_batch_draw(&boxes)

		// Struck through text
		for run in runs {
			if .Strike not_in run.style do continue

			x := math.round(text_x + f32(run.col) * adv)
			strike_y := math.round(y + lh / 2)
			strike_w := f32(utf8.rune_count(run.text)) * adv
			color := gfx.theme.syntax[run.hl]
			gfx.fill_rect(x, strike_y, strike_w, max(math.round(scale), 1), color)
		}

		draw_problems(e, row, grid, b, scale)

		// The Ctrl+click link
		if link_lo < end && link_hi > l.start {
			x1 := cols_x(lc, max(link_lo, l.start) - l.start, text_x, adv)
			x2 := cols_x(lc, min(link_hi, end) - l.start, text_x, adv)
			thickness := max(math.round(scale), 1)
			gfx.fill_rect(x1, y + lh - 2 * thickness, x2 - x1, thickness, gfx.theme.md_link)
		}

		if caret_on do draw_carets(e, row, grid, scale)
	}

	// Gutter, drawn last so horizontally scrolled text slides under it; the
	// caret line's highlight continues across it
	gfx.fill_rect(b.x, b.y, gutter, b.h, gfx.theme.gutter)
	if primary.anchor == primary.head && primary_line >= first && primary_line < last {
		i := primary_line - first
		gfx.fill_rect(b.x, tops[i], gutter, bottoms[i] - tops[i], gfx.theme.current_line)
	}
	draw_gaps_gutter(e, paint)
	draw_change_marks(e, b, gutter, first, last, origin, lh, scale)

	// Line numbers use a smaller font, baseline-aligned with the text
	num_font := gfx.text_get_font(&gfx.text_system, .Editor, gutter_font_size(zoom))
	if num_font == nil do return

	num_dy := text_dy + f32(ttf.GetFontAscent(font) - ttf.GetFontAscent(num_font))
	num_right := b.x + gutter - math.round(16 * scale)
	for line in first ..< last {
		t := gfx.text_get(&gfx.text_system, num_font, fmt.tprintf("%d", line + 1))
		if t == nil do continue

		w, h: i32
		_ = ttf.GetTextSize(t, &w, &h)
		y := tops[line - first]
		color := line == primary_line ? gfx.theme.text_dim : gfx.theme.text_faint
		gfx.draw_text(t, num_right - f32(w), y + num_dy, color)
	}
}


// The selected text, marked where else it is in view: a selection on one
// line, not only spaces; nothing for a caret, several selections or the
// setting off. `whole`: only as a whole word, as Add next occurrence finds it;
// `at`: where the selection starts, as it isn't marked
@(private)
occurrence_needle :: proc(e: ^Editor) -> (needle: string, whole: bool, at: int) {
	uitime.timed(&marks_ui)
	if !g.settings.highlight_words || len(e.sels) != 1 {
		return
	}

	s := e.sels[0]
	lo, hi := textedit.sel_lo(s), textedit.sel_hi(s)
	if lo == hi || hi - lo > 256 {
		return
	}

	// One line, and not only spaces
	text, word := textedit.selection_needle(e, s)
	if strings.index_any(text, "\r\n") >= 0 do return
	if len(strings.trim_space(text)) == 0 do return
	return text, word, lo
}


// Where `needle` is in a line's text (as a whole word if `whole`)
@(private = "file")
occurrences_in :: proc(text, needle: string, whole: bool) -> []int {
	uitime.timed(&marks_ui)
	found := make([dynamic]int, context.temp_allocator)
	i := 0
	for {
		j := strings.index(text[i:], needle)
		if j < 0 do break

		at := i + j
		end := at + len(needle)
		before_ok := at == 0 || !textedit.is_word_byte(text[at - 1])
		after_ok := end >= len(text) || !textedit.is_word_byte(text[end])
		if !whole || (before_ok && after_ok) {
			append(&found, at)
		}
		i = at + 1
	}
	return found[:]
}


// The visual column at byte `to` of a line, from byte `from` at column `col`
@(private = "file")
cols_after :: proc(text: string, from, to, col: int) -> int {
	uitime.timed(&marks_ui)
	col := col
	for r in text[from:to] {
		col = textedit.next_col(col, r)
	}
	return col
}


// The bracket beside the primary caret (after it, else before it) and its
// match, looked for once per caret place and version of the text. An empty
// pair ("{}") isn't marked: both brackets are in plain sight
@(private)
matching_brackets :: proc(e: ^Editor) -> (a, b: int, ok: bool) {
	uitime.timed(&marks_ui)
	if !g.settings.highlight_brackets do return

	s := e.sels[e.primary]
	m := &e.brackets
	if m.head == s.head && m.version == e.buf.version && m.known {
		return m.a, m.b, m.ok
	}

	m^ = {head = s.head, version = e.buf.version, known = true}
	if s.anchor != s.head do return

	for at in ([2]int{s.head, s.head - 1}) {
		other, found := textedit.match_bracket(e, at, BRACKET_SCAN)
		if found && abs(other - at) > 1 {
			m.a, m.b, m.ok = at, other, true
			break
		}
	}
	return m.a, m.b, m.ok
}


// The rulers setting's columns, as lines down the text
@(private = "file")
draw_rulers :: proc(b: gfx.Rect, gutter, text_x, adv, scale: f32) {
	columns, count := ruler_columns(g.settings.rulers)
	width := max(math.round(scale), 1)
	for col in columns[:count] {
		x := math.round(text_x + f32(col) * adv)
		in_view := x >= b.x + gutter && x <= b.x + b.w
		if !in_view do continue
		gfx.fill_rect(x, b.y, width, b.h, gfx.theme.ruler)
	}
}


// The most rulers drawn: a project's file can set them, and every view reads
// them every frame
@(private)
RULERS_MAX :: 32


// The columns of a rulers setting ("80, 100"), read no further than
// RULERS_MAX of its parts
@(private)
ruler_columns :: proc(setting: string) -> (columns: [RULERS_MAX]int, count: int) {
	rest := setting
	for _ in 0 ..< RULERS_MAX {
		part, more := strings.split_iterator(&rest, ",")
		if !more do break

		col, ok := strconv.parse_int(strings.trim_space(part))
		if !ok || col <= 0 {
			continue
		}
		columns[count] = col
		count += 1
	}
	return
}


// A matched bracket's mark: a soft rounded box behind the glyph, around its
// ink and a little past its cell, within its row
@(private = "file")
draw_bracket_mark :: proc(font: ^ttf.Font, char: u8, cell: gfx.Rect, baseline: f32) {
	minx, maxx, miny, maxy, advance: i32
	if !ttf.GetGlyphMetrics(font, u32(char), &minx, &maxx, &miny, &maxy, &advance) {
		return
	}

	side := math.round(cell.w * 0.12)
	pad := math.round(cell.w * 0.25)
	top := max(baseline - f32(maxy) - pad, cell.y)
	bottom := min(baseline - f32(miny) + pad, cell.y + cell.h)
	box := clay.BoundingBox{cell.x - side, top, cell.w + 2 * side, bottom - top}
	radius := math.round(cell.w * 0.35)
	gfx.fill_rounded_rect(box, clay.CornerRadiusAll(radius), gfx.theme.bracket_match)
}


// Where the lines in view are drawn, in pixels: the text's left (scrolled),
// where the text's top is drawn (origin), a column's width, a row's height
// and each line's row (top and bottom); and the columns whose places are
// worked out (textedit.Line_Cols)
@(private = "file")
Text_Grid :: struct {
	text_x:        f32,
	origin:        f64,
	adv, lh:       f32,
	tops, bottoms: []f32,
	drawn:         [2]int,
	cut:           [2]f32, // the pixels of the columns usually worked out
}

// A line in view as it is drawn: its columns, where it starts in the
// document, its row's top and height (pixels)
@(private = "file")
Text_Row :: struct {
	cols:  ^textedit.Line_Cols,
	start: int,
	y, h:  f32,
}


// A line's row in pixels, top and bottom, for a text drawn from `origin`
// with rows `lh` pixels tall
text_row_px :: proc(e: ^Editor, line: int, origin: f64, lh: f32) -> (top, bottom: f32) {
	at := f64(line) + gaps_rows_through(&e.gaps, line)
	top = f32(math.round(origin + at * f64(lh)))
	bottom = f32(math.round(origin + (at + 1) * f64(lh)))
	return
}


// Each selection over the lines in view as one shape (gfx.fill_selection).
// One continuing past a line's end also covers part of a cell after it, to
// show the line break is selected
@(private = "file")
draw_selections :: proc(
	e: ^Editor,
	lines: []Visible_Line,
	cols: []textedit.Line_Cols,
	first: int,
	grid: Text_Grid,
	scale: f32,
) {
	if len(lines) == 0 do return

	view_lo := lines[0].start
	bottom := lines[len(lines) - 1]
	view_hi := bottom.start + len(bottom.text)
	pad, radius := gfx.selection_look(f32(editor_font_size(textedit.zoom(e))) * scale)
	rows := make([dynamic]gfx.Rect, context.temp_allocator)

	// The first line the selections from here on reach: they are sorted
	reached := 0
	for j := textedit.first_selection_at(e, view_lo); j < len(e.sels); j += 1 {
		lo, hi := textedit.sel_lo(e.sels[j]), textedit.sel_hi(e.sels[j])
		if lo > view_hi do break

		for reached + 1 < len(lines) && lo > line_end(lines[reached]) {
			reached += 1
		}

		// Those on one line out of the columns drawn draw nothing: on to the
		// first that may be in them
		next, skip := next_in_columns(e, lines[reached], &cols[reached], lo, hi)
		if skip {
			j = next - 1
			continue
		}
		if lo == hi do continue

		// The line above the view too, which decides the shape's top corners
		clear(&rows)
		if lo < view_lo && first > 0 {
			text, start := textedit.line_text(e, first - 1)
			above_line := Visible_Line{text, start}
			marks := line_marks(e, above_line)
			above := textedit.line_cols(text, grid.drawn[0], grid.drawn[1], marks)
			top, bottom := text_row_px(e, first - 1, grid.origin, grid.lh)
			add_selection_row(&rows, above_line, &above, lo, hi, grid, {top, bottom})
		}

		for i := reached; i < len(lines) && lines[i].start <= hi; i += 1 {
			row := [2]f32{grid.tops[i], grid.bottoms[i]}
			add_selection_row(&rows, lines[i], &cols[i], lo, hi, grid, row)
		}
		gfx.fill_selection(rows[:], pad, radius, gfx.theme.selection)
	}
}


// Adds the part of line l (its row's top and bottom in pixels) that a
// selection [lo, hi] covers, if any. A part past the columns drawn is drawn
// at their edge, where it is out of sight; one wholly past them makes no row
@(private = "file")
add_selection_row :: proc(
	rows: ^[dynamic]gfx.Rect,
	l: Visible_Line,
	lc: ^textedit.Line_Cols,
	lo, hi: int,
	grid: Text_Grid,
	row: [2]f32,
) {
	end := line_end(l)
	if hi < l.start || lo > end {
		return
	}

	x1 := cols_x(lc, max(lo, l.start) - l.start, grid.text_x, grid.adv)
	x2 := cols_x(lc, min(hi, end) - l.start, grid.text_x, grid.adv)
	if hi > end do x2 += math.round(grid.adv * 0.6)
	if x2 <= x1 do return

	// With every column worked out, a row can reach millions of pixels out of
	// view, too far for its corners in view to be placed exactly: cut at the
	// pixels whose columns are usually worked out, as their edge cuts it
	if text_exact_columns {
		x1 = clamp(x1, grid.cut[0], grid.cut[1])
		x2 = clamp(x2, grid.cut[0], grid.cut[1])
	}

	append(rows, gfx.Rect{x1, row[0], x2 - x1, row[1] - row[0]})
}


// For a selection [lo, hi] on line l alone and out of the columns drawn
// there, which draws nothing: the first selection that may be in them or
// past the line, skipping those beside it
@(private = "file")
next_in_columns :: proc(
	e: ^Editor,
	l: Visible_Line,
	lc: ^textedit.Line_Cols,
	lo, hi: int,
) -> (
	next: int,
	skip: bool,
) {
	// While every column is worked out every selection is drawn, for the perf
	// suite to check that skipping them draws alike
	if text_exact_columns do return 0, false
	if lo < l.start || hi > line_end(l) {
		return 0, false
	}

	lo_drawn, hi_drawn := textedit.line_cols_window(lc)
	switch {
	case hi < l.start + lo_drawn:
		return textedit.first_selection_at(e, l.start + lo_drawn), true
	case lo > l.start + hi_drawn:
		return textedit.first_selection_at(e, line_end(l) + 1), true
	}
	return 0, false
}


@(private = "file")
line_end :: proc(l: Visible_Line) -> int {
	return l.start + len(l.text)
}


// A line's column marks from the editor's table; none while every column is
// worked out from the line's start (text_exact_columns)
@(private = "file")
line_marks :: proc(e: ^Editor, l: Visible_Line) -> ^textedit.Col_Marks {
	if text_exact_columns do return nil
	return textedit.col_table_marks(&e.col_table, e.buf.version, l.start, l.text)
}


// Whether one of find's marks is on line l
@(private = "file")
mark_on_line :: proc(e: ^Editor, l: Visible_Line) -> bool {
	j := textedit.first_mark_at(e, l.start)
	return j < len(e.marks) && e.marks[j][0] <= line_end(l)
}


// The problems on a line, underlined with a wave (an empty one under the
// character after it) in the columns drawn. A problem from before them waves
// from where it starts, so the wave keeps its place in the text; it is drawn
// where it shows, in the view `b`
@(private = "file")
draw_problems :: proc(e: ^Editor, row: Text_Row, grid: Text_Grid, b: gfx.Rect, scale: f32) {
	lc := row.cols
	end := row.start + len(lc.text)

	// Waves counted from the view's left edge; from their start while every
	// column is worked out, to check that counting from the edge changes nothing
	count_from := text_exact_columns ? math.inf_f32(-1) : b.x
	shown := [2]f32{b.x, b.x + b.w}

	// From the line's start, not the columns drawn: first_problem_at backs up
	// only past problems reaching the place one after another, so one from
	// further back covering the columns drawn would be missed
	for j := textedit.first_problem_at(e, row.start); j < len(e.problems); j += 1 {
		pr := e.problems[j]
		if pr.lo > end do break

		hi := max(pr.hi, pr.lo + 1)
		if hi <= row.start do continue

		// Its part of the line, if it reaches the columns drawn (problems are
		// sorted by start)
		lo_drawn, hi_drawn := textedit.line_cols_window(lc)
		from := clamp(pr.lo, row.start, end) - row.start
		to := clamp(hi, row.start, end) - row.start
		if from > hi_drawn do break
		if to < lo_drawn do continue

		x1 := math.round(grid.text_x + f32(textedit.line_cols_exact(lc, from)) * grid.adv)
		x2 := cols_x(lc, to, grid.text_x, grid.adv)
		if x2 <= x1 do x2 = x1 + math.round(grid.adv)
		draw_wave(x1, x2, row.y + grid.lh, scale, pr.severity, count_from, shown)
	}
}


// The carets on a line in the columns drawn. Those past them are out of
// sight, as are carets on lines out of view, and the caret motion isn't fed
// them either
@(private = "file")
draw_carets :: proc(e: ^Editor, row: Text_Row, grid: Text_Grid, scale: f32) {
	lc := row.cols
	end := row.start + len(lc.text)

	// Selections are sorted
	si := textedit.first_selection_at(e, row.start)
	if si >= len(e.sels) || textedit.sel_lo(e.sels[si]) > end {
		return
	}

	lo_drawn, hi_drawn := textedit.line_cols_window(lc)
	lo, hi := row.start + lo_drawn, row.start + hi_drawn
	for j := textedit.first_selection_at(e, lo); j < len(e.sels); j += 1 {
		h := e.sels[j].head
		if textedit.sel_lo(e.sels[j]) > hi do break

		// In the columns drawn; a caret at a line's end belongs to that line,
		// not the next
		if h < lo || h > hi {
			continue
		}

		x := cols_x(lc, h - row.start, grid.text_x, grid.adv)
		gfx.draw_text_caret(j, h, x, row.y, grid.lh, scale, gfx.theme.caret)
	}
}


// The text of lines [first, last), which span document bytes [lo, hi). Reads
// the range with one buffer read and splits it, or line by line (each capped
// at MAX_LINE_SCAN) when the range is enormous
@(private = "file")
visible_lines :: proc(e: ^Editor, first, last, lo, hi: int) -> []Visible_Line {
	out := make([]Visible_Line, last - first, context.temp_allocator)

	if hi - lo > textedit.MAX_LINE_SCAN {
		for &l, i in out {
			l.text, l.start = textedit.line_text(e, first + i)
		}
		return out
	}

	text := string(buffer.read_alloc(e.buf, lo, hi))
	pos := 0
	for &l in out {
		nl := strings.index_byte(text[pos:], '\n')
		end := nl < 0 ? len(text) : pos + nl
		line := text[pos:end]
		if nl >= 0 && len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}

		l = {line, lo + pos}
		pos = min(end + 1, len(text))
	}
	return out
}


// A problem's underline from x1 to x2, ending at `bottom` (the row's bottom): a
// wave in its severity's color, dots for a hint. Counted from the last whole
// wave or dot starting at `from` or before it, and drawn only within `shown`
// (pixels, left and right), so a problem reaching far out of the view costs
// what shows
@(private = "file")
draw_wave :: proc(
	x1, x2, bottom, scale: f32,
	severity: textedit.Severity,
	from: f32,
	shown: [2]f32,
) {
	s := max(math.round(scale), 1)
	color := severity_color(severity)
	top := bottom - 3 * s

	WAVE :: [4]f32{0, 1, 2, 1}
	wave := WAVE
	period := severity == .Hint ? 2 * s : 4 * s
	skipped := max(math.floor((from - x1) / period), 0)
	end := min(x2, shown[1])

	if severity == .Hint {
		for x := x1 + skipped * period; x < end; x += 2 * s {
			if x + s > shown[0] do gfx.fill_rect(x, top + s, s, s, color)
		}
		return
	}

	i := 0
	for x := x1 + skipped * period; x < end; x += s {
		if x + s > shown[0] do gfx.fill_rect(x, top + wave[i % 4] * s, s, s, color)
		i += 1
	}
}


// Where column `i` of a line's text starts, on a grid of `adv` wide cells from
// `text_x`
@(private)
col_x :: proc(text: string, i: int, text_x, adv: f32) -> f32 {
	return math.round(text_x + f32(textedit.visual_col(text, i)) * adv)
}


// Where byte `i` of a line is drawn: its column's left (held to the columns
// drawn, textedit.line_cols_at), on a grid of `adv` wide cells from `text_x`
@(private = "file")
cols_x :: proc(lc: ^textedit.Line_Cols, i: int, text_x, adv: f32) -> f32 {
	return math.round(text_x + f32(textedit.line_cols_at(lc, i)) * adv)
}
