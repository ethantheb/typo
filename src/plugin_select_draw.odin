package editor

// Where a plugin pane's texts show, and drawing the selection in them
// (plugin_select.odin). A text that can be selected is declared to Clay with a
// mark (`text_mark`) as its element's user data. Once the frame is laid out,
// the texts drawn (Clay leaves out those outside the window) are gathered into
// the view's fragments: a line, or a piece of one, with the bytes of the node's
// text it shows. The next frame's presses and drags look the pointer up in
// them, and the selection is drawn from them, so only what is in view is ever
// measured, and only where the selection's ends or the pointer are.
//
// A selected node's fragments make one shape (gfx.fill_selection), drawn
// before its first text; backgrounds inside the node (a code span's, a diff
// line's) carry the mark too and are drawn before that, so the order is
// background, selection, text, as in the editor

import "core:math"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"
import "plugins"
import "uitime"


// A line's break, or an empty line, selected: this much of the font's size
@(private = "file")
BREAK_WIDTH :: 0.4

// What a text element shows: its node's own text, or one made from it (long
// words broken, lines cut), which is matched against it to find its places.
// Temp, made each frame; every user data given to Clay is one
Text_Mark :: struct {
	view:      ^Plugin_View,
	node:      ^plugins.Node,
	text:      int, // its place in the tree's texts
	key:       u64, // its node's id, hashed
	selected:  bool,
	drawn:     bool, // the selection was drawn

	shown:     string, // the text made from the node's, or ""
	shown_at:  int,    // where in the node's text it starts
	cut_lines: bool,   // each of its lines is the start of the node's
	matched:   [2]int, // how far the two were matched: bytes of `shown`, of the text

	first:     int, // its fragments, in the view's
	count:     int,
	backs:     [dynamic]^clay.RenderCommand, // its backgrounds, while selected
}

// A line of a text as it was drawn, or a piece of one: bytes [start, end) of
// the node's text
Text_Frag :: struct {
	text:       int, // the node's place in the tree's texts
	key:        u64, // its id, hashed: finds it in a newer tree
	start, end: int,
	rect:       gfx.Rect, // as tall as its line
	font:       gfx.Font_Id,
	size:       u16,
	cut:        bool, // "…" follows: the rest of the text isn't shown
}


// The mark of a node's text element, nil if it can't be selected. `shown` is
// the text drawn, from byte `at` of the node's
text_mark :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	shown: string,
	at := 0,
	cut_lines := false,
) -> rawptr {
	index := int(uintptr(n) - uintptr(raw_data(v.tree.nodes))) / size_of(plugins.Node)
	if index >= len(v.tree.places) || v.tree.places[index] < 0 {
		return nil
	}

	mark := new(Text_Mark, context.temp_allocator)
	mark.view = v
	mark.node = n
	mark.text = int(v.tree.places[index])
	mark.key = v.tree.texts[mark.text].key
	mark.shown = shown
	mark.shown_at = at
	mark.cut_lines = cut_lines
	mark.matched = {0, at}

	from, to, ok := select_range(v)
	mark.selected = ok && mark.text >= from.text && mark.text <= to.text
	if mark.selected {
		mark.backs = make([dynamic]^clay.RenderCommand, context.temp_allocator)
	}
	return mark
}


// --- Gathering ---------------------------------------------------------------------

// Before a frame is drawn: the plugin panes' fragments, from its render
// commands
plugin_select_gather :: proc(commands: ^clay.ClayArray(clay.RenderCommand)) {
	uitime.timed(&plugins.ui_share)

	panes := false
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if !is_view do continue

		clear(&v.frags)
		v.frags_of = v.trees
		if v.tree != nil do panes = true
	}
	if !panes do return

	window := gfx.Rect{0, 0, f32(g.window_w), f32(g.window_h)}
	clips := make([dynamic]gfx.Rect, context.temp_allocator)
	append(&clips, window)

	for i in 0 ..< int(commands.length) {
		cmd := &commands.internalArray[i]
		clip := clips[len(clips) - 1]

		#partial switch cmd.commandType {
		case .ScissorStart:
			b := cmd.boundingBox
			append(&clips, rect_overlap(clip, {b.x, b.y, b.width, b.height}))
		case .ScissorEnd:
			if len(clips) > 1 do pop(&clips)
		case .Rectangle:
			mark := (^Text_Mark)(cmd.userData)
			if mark != nil && mark.selected {
				append(&mark.backs, cmd)
			}
		case .Text:
			mark := (^Text_Mark)(cmd.userData)
			if mark != nil do add_frag(mark, cmd, clip)
		}
	}
}


// Adds a text drawn to its view's fragments, if some of it is inside `clip`
@(private = "file")
add_frag :: proc(mark: ^Text_Mark, cmd: ^clay.RenderCommand, clip: gfx.Rect) {
	v := mark.view
	n := mark.node
	data := cmd.renderData.text
	s := string(data.stringContents.chars[:data.stringContents.length])

	start, end, cut, ok := shown_bytes(mark, s)
	if !ok {
		// Not the node's: the "…" after what was cut
		if mark.count > 0 do v.frags[len(v.frags) - 1].cut = true
		return
	}

	// Its line, as tall as the node's lines are, the text in its middle. Clay
	// puts a text's top where its height, centered in the line, starts, and
	// gives a text of spaces alone no height
	b := cmd.boundingBox
	f := Text_Frag {
		text  = mark.text,
		key   = mark.key,
		start = start,
		end   = end,
		font  = gfx.Font_Id(data.fontId),
		size  = data.fontSize,
		cut   = cut,
	}
	size, font, line := text_style(n.style)
	line_h := n.kind == .Text ? f32(line) : CODE_LINE_HEIGHT
	middle := b.y
	if strings.trim_left(s, " ") != "" {
		middle += gfx.font_metrics(&gfx.text_system, f.font, f.size).height / 2
	}
	if n.kind == .Text && f.font in gfx.CELL_FONTS {
		top, bottom := code_shift(font, size, f.font, f.size)
		middle -= (f32(top) - f32(bottom)) / 2
	}
	f.rect = {b.x, middle - line_h / 2, b.width, line_h}

	// The empty lines before it, which draw nothing
	for k := empty_lines(n.text, start); k > 0; k -= 1 {
		empty := f
		empty.start = start - k
		empty.end = empty.start
		empty.cut = false
		empty.rect.y -= f32(k) * line_h
		empty.rect.w = 0
		add_visible(mark, empty, clip)
	}
	add_visible(mark, f, clip)
}


@(private = "file")
add_visible :: proc(mark: ^Text_Mark, f: Text_Frag, clip: gfx.Rect) {
	r := f.rect
	inside_y := r.y < clip.y + clip.h && r.y + r.h > clip.y
	inside_x := r.x < clip.x + clip.w && r.x + r.w >= clip.x
	if !inside_y || !inside_x {
		return
	}

	v := mark.view
	if mark.count == 0 do mark.first = len(v.frags)
	mark.count += 1
	append(&v.frags, f)
}


// How many empty lines end just before byte `at`, where a line starts
@(private)
empty_lines :: proc(text: string, at: int) -> int {
	i := at
	for i > 0 && text[i - 1] == '\n' {
		i -= 1
	}

	// The first line break ends the line before them, if there is one
	breaks := at - i
	return i > 0 ? max(breaks - 1, 0) : breaks
}


// The bytes of the node's text that `s`, a part of what is drawn for it, shows
// (cut: "…" ends it); not ok if it isn't of its text
@(private = "file")
shown_bytes :: proc(mark: ^Text_Mark, s: string) -> (start, end: int, cut, ok: bool) {
	if at, inside := part_at(mark.node.text, s); inside {
		return at, at + len(s), false, true
	}

	at, inside := part_at(mark.shown, s)
	if !inside do return
	start, _ = match_shown(mark, at)
	end, cut = match_shown(mark, at + len(s), before = true)
	return start, max(start, end), cut, true
}


// Where `s` is in `text`, if it is a part of the same memory
@(private = "file")
part_at :: proc(text, s: string) -> (at: int, ok: bool) {
	base := uintptr(raw_data(text))
	p := uintptr(raw_data(s))
	if len(s) == 0 || p < base || p + uintptr(len(s)) > base + uintptr(len(text)) {
		return
	}
	return int(p - base), true
}


// The byte of the node's text that byte `at` of what is shown for it stands
// for; with `before`, where the byte before it ends. The two are matched from
// where the last call left off, as a frame's lines come in order: what is
// shown may break a word, put a line break where spaces were, or end early (a
// line, or the whole text with "…": `ended`)
@(private)
match_shown :: proc(mark: ^Text_Mark, at: int, before := false) -> (source: int, ended: bool) {
	shown := mark.shown
	text := mark.node.text
	t, s := mark.matched[0], mark.matched[1]
	if t > at do t, s = 0, mark.shown_at

	for t < at && !ended {
		c := shown[t]
		here := s < len(text) ? text[s] : 0
		switch {
		case s < len(text) && here == c:
			t += 1
			s += 1
		case c == '\n' && mark.cut_lines:
			// The rest of the line isn't shown
			for s < len(text) && text[s] != '\n' {
				s += 1
			}
			s = min(s + 1, len(text))
			t += 1
		case (c == '\n' || c == ' ') && is_blank(here):
			t += 1
			s += 1
		case c == '\n':
			t += 1 // a word broken onto the next line
		case is_blank(here):
			s += 1 // spaces the line's end took
		case:
			ended = true // "…"
		}
	}
	if !ended do mark.matched = {t, s}

	// What is shown there starts after the spaces a line's end took
	if !before && !ended && t < len(shown) {
		for s < len(text) && text[s] != shown[t] && is_blank(text[s]) {
			s += 1
		}
	}
	return s, ended
}


@(private = "file")
is_blank :: proc(c: u8) -> bool {
	return c == ' ' || c == '\n'
}


// --- Drawing -----------------------------------------------------------------------

// A marked element about to be drawn: the first of a selected node draws the
// backgrounds inside it and its selection. Whether the element is already
// drawn (one of those backgrounds)
plugin_select_draw :: proc(cmd: ^clay.RenderCommand, scale: f32) -> bool {
	mark := (^Text_Mark)(cmd.userData)
	if !mark.selected do return false

	uitime.timed(&plugins.ui_share)
	if !mark.drawn {
		mark.drawn = true
		for back in mark.backs do draw_rectangle(back, scale)
		draw_node_selection(mark, scale)
	}
	return cmd.commandType == .Rectangle
}


// A node's selection: a row for each of its lines in view, as one shape
@(private = "file")
draw_node_selection :: proc(mark: ^Text_Mark, scale: f32) {
	v := mark.view
	n := mark.node
	from, to, ok := select_range(v)
	if !ok || mark.count == 0 {
		return
	}

	lo := mark.text == from.text ? from.at : 0
	hi := mark.text == to.text ? to.at : plugins.text_end(n)

	rows := make([dynamic]gfx.Rect, 0, mark.count, context.temp_allocator)
	size: u16
	for f in v.frags[mark.first:][:mark.count] {
		x0, x1, some := frag_span(n, f, lo, hi)
		if !some do continue

		// In pixels, a row's pieces as one
		size = max(size, f.size)
		left := math.round(x0 * scale)
		right := math.round(x1 * scale)
		top := math.round(f.rect.y * scale)
		bottom := math.round((f.rect.y + f.rect.h) * scale)

		last := len(rows) - 1
		if last >= 0 && abs(rows[last].y - top) <= 1 {
			row := &rows[last]
			right = max(right, row.x + row.w)
			row.x = min(row.x, left)
			row.w = right - row.x
			continue
		}
		append(&rows, gfx.Rect{left, top, right - left, bottom - top})
	}

	pad, radius := gfx.selection_look(f32(size) * scale)
	gfx.fill_selection(rows[:], pad, radius, gfx.theme.selection)
}


// What bytes [lo, hi) of the node's text cover of a fragment, from x0 to x1;
// some is false for nothing
@(private = "file")
frag_span :: proc(
	n: ^plugins.Node,
	f: Text_Frag,
	lo, hi: int,
) -> (
	x0, x1: f32,
	some: bool,
) {
	start := max(lo, f.start)
	end := min(hi, f.end)

	// The line's break is part of it: shown on lines of code and empty lines
	breaks := hi > f.end && lo <= f.end && f.end < len(n.text) && n.text[f.end] == '\n'
	breaks &&= n.kind != .Text || f.start == f.end
	if start >= end && !breaks {
		return
	}

	x0 = f.rect.x + frag_x(n, f, start < end ? start : f.end)
	x1 = f.rect.x + frag_x(n, f, min(end, f.end))
	if breaks do x1 += f32(f.size) * BREAK_WIDTH
	return x0, x1, true
}


// Where byte `at` of the node's text is drawn in a fragment, from its left.
// Clay's width of a text is its words' and spaces' sum, a little off
@(private = "file")
frag_x :: proc(n: ^plugins.Node, f: Text_Frag, at: int) -> f32 {
	if at <= f.start do return 0
	if at >= f.end && f.font in gfx.CELL_FONTS {
		return f.rect.w
	}

	// Within the text as it is now: a newer tree's may be shorter
	end := min(f.end, len(n.text))
	start := min(f.start, end)
	text := n.text[start:end]
	return gfx.text_caret_x(&gfx.text_system, f.font, f.size, text, min(at, end) - start)
}


// --- Hit testing -------------------------------------------------------------------

// The place in the view's texts nearest to `pos`, within `region` (a scroll's
// node, or -1 for all): the line at its height, or the nearest one, then the
// place in it. Right of a line is its end, of the last one shown of a text
// that is cut the text's
@(private)
place_at :: proc(v: ^Plugin_View, pos: [2]f32, region: i32) -> (place: Text_Place, ok: bool) {
	best := -1
	nearest: [2]f32
	for &f, i in v.frags {
		text, there := frag_text(v, &f)
		if !there do continue
		if region >= 0 && v.tree.texts[text].region != region {
			continue
		}

		away := [2]f32 {
			distance_outside(pos.x, f.rect.x, f.rect.w),
			distance_outside(pos.y, f.rect.y, f.rect.h),
		}
		closer := away.y < nearest.y || (away.y == nearest.y && away.x < nearest.x)
		if best < 0 || closer {
			best = i
			nearest = away
		}
	}
	if best < 0 do return

	// Whether another piece carries its line on
	f := v.frags[best]
	next := best + 1 < len(v.frags) ? v.frags[best + 1] : {}
	carried_on := next.text == f.text && next.start == f.end

	text, _ := frag_text(v, &v.frags[best])
	n := text_node(v.tree, text)
	return {text, frag_place(n, f, pos.x, carried_on)}, true
}


// The byte of the node's text at `x` in a fragment, or past its end; carried_on
// if another fragment goes on from there
@(private = "file")
frag_place :: proc(n: ^plugins.Node, f: Text_Frag, x: f32, carried_on: bool) -> int {
	most := plugins.text_end(n)
	start := min(f.start, most)
	end := min(f.end, most)

	if x >= f.rect.x + frag_x(n, f, f.end) {
		if f.cut do return most
		if carried_on do return end

		// A line of code cut to its block's room ends past what shows of it
		for n.kind != .Text && end < most && n.text[end] != '\n' {
			end += 1
		}
		return end
	}

	text := n.text[start:end]
	col := gfx.text_caret_at(&gfx.text_system, f.font, f.size, text, x - f.rect.x)
	return start + col
}


// The fragment under `pos`, if any: over a text, not beside it
@(private)
frag_under :: proc(v: ^Plugin_View, pos: [2]f32) -> ^Text_Frag {
	for &f in v.frags {
		if gfx.rect_contains(f.rect, pos) do return &f
	}
	return nil
}


// A fragment's text in the tree shown now: the one it was drawn from, or a
// newer one that came since
@(private)
frag_text :: proc(v: ^Plugin_View, f: ^Text_Frag) -> (text: int, ok: bool) {
	if v.frags_of == v.trees do return f.text, true

	// At the same place, as while text streams in below, or as far from it as
	// the last one found
	texts := v.tree.texts
	for shift in ([2]int{0, v.frag_shift}) {
		at := f.text + shift
		if at >= 0 && at < len(texts) && texts[at].key == f.key {
			return at, true
		}
	}
	for other, i in texts {
		if other.key == f.key {
			v.frag_shift = i - f.text
			return i, true
		}
	}
	return
}


// How far `at` is outside [start, start + size)
@(private = "file")
distance_outside :: proc(at, start, size: f32) -> f32 {
	return max(start - at, at - (start + size), 0)
}
