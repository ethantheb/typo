package editor

// Text with spans in plugin panes (plugins' Markdown: strong, emphasis,
// strikethrough, code and links) is wrapped here rather than by Clay, which
// gives a text one style. Its words go onto lines of the room it has, each
// line a row of pieces of one style, and each piece in a box as wide as its
// text is drawn (its pen's advance, `text_pen`), so pieces sit side by side as
// one text's characters do; Clay measures a word by its ink and a space on its
// own, which would let a piece's end run into the next. Lines are filled by an
// estimate, then held to the room by the exact widths: a word that doesn't fit
// goes on to the next line. A code piece's box has the code background; a
// link's pieces are underlined while the pointer is over one of them, and a
// click follows it as rendered Markdown does (mdview.link_action); a drag from
// one selects its text (plugin_select.odin). A text
// takes at most plugins.rich_rows lines this way (what its elements were
// counted by); the rest, in a pane too narrow for it, is drawn as plain
// wrapped text

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "localpath"
import "mdview"
import "plugins"


// A code piece's box: the room each side of its text beside a space or a
// line's end; beside other text (a comma after it) only CODE_PAD_TIGHT, so
// the box doesn't push that text away
@(private)
CODE_PAD :: 3

@(private = "file")
CODE_PAD_TIGHT :: 1

// A run of a line in one style: bytes [start, end) of the text
@(private)
Rich_Piece :: struct {
	start, end: int,
	style:      plugins.Span_Styles,
	span:       int, // its span (a link's pieces hover together), or -1
	nth:        int, // its place among its span's pieces (they are in a run)
	w:          f32, // its box's width: its text's as drawn, a code box's padding
}

@(private)
Rich_Line :: struct {
	first, count: int, // its pieces
	w:            f32,
	ellipsis:     bool, // "…" follows: the lines after it are cut (max_lines)
}

@(private)
Rich_Layout :: struct {
	pieces: [dynamic]Rich_Piece,
	lines:  [dynamic]Rich_Line,
	rest:   int, // where the text past the lines laid out starts (its length if none)
}

// The state of laying a text out
@(private = "file")
Rich_Builder :: struct {
	text:      string,
	spans:     []plugins.Text_Span,
	size:      u16,
	font:      gfx.Font_Id, // the text's style's
	room:      f32,
	most:      int, // lines, then the rest is plain
	max_lines: int, // lines, then "…" (0: all)
	out:       ^Rich_Layout,
	line_w:    f32, // the line's width so far, estimated
	cursor:    int, // the first span not ended before the place laid out
	words:     [dynamic]Word_Mark, // the line's words
	spaces:    [gfx.Font_Id]f32,   // a space's advance in each font used (0: not yet known)
	done:      bool, // a limit was reached
}

// What a line held before a word, to put back when it doesn't fit
@(private = "file")
Rich_Mark :: struct {
	pieces: int,
	last:   Rich_Piece,
	line_w: f32,
	cursor: int,
}

// A word on the line: what the line held before it, and where it starts
// (after its spaces)
@(private = "file")
Word_Mark :: struct {
	mark: Rich_Mark,
	at:   int,
}


// Lays a text with spans out within `room`: at most `most` lines, the rest
// left plain (temp)
@(private)
rich_layout :: proc(
	n: ^plugins.Node,
	room: f32,
	size: u16,
	font: gfx.Font_Id,
	most: int,
) -> Rich_Layout {
	out := Rich_Layout {
		pieces = make([dynamic]Rich_Piece, context.temp_allocator),
		lines  = make([dynamic]Rich_Line, context.temp_allocator),
		rest   = len(n.text),
	}
	b := Rich_Builder {
		text      = n.text,
		spans     = n.spans,
		size      = size,
		font      = font,
		room      = room,
		most      = max(most, 1),
		max_lines = int(n.max_lines),
		out       = &out,
		words     = make([dynamic]Word_Mark, context.temp_allocator),
	}
	text := n.text

	i := 0
	wrapped := false
	for !b.done {
		// The end: the last line, unless a word of it moves on
		if i >= len(text) {
			if len(out.pieces) == line_first(&b) && len(out.lines) > 0 {
				break
			}

			i, wrapped = finish_line(&b, len(text))
			if i >= len(text) do break
			continue
		}

		// A line break
		if text[i] == '\n' {
			i, wrapped = finish_line(&b, i + 1)
			continue
		}

		// The spaces before the next word, and the word
		gap_end := i
		for gap_end < len(text) && text[gap_end] == ' ' {
			gap_end += 1
		}
		word_end := gap_end
		for word_end < len(text) && text[word_end] != ' ' && text[word_end] != '\n' {
			word_end += 1
		}
		if word_end == gap_end {
			i = gap_end // spaces ending a line
			continue
		}

		// The word on this line, after its spaces (not at a wrapped line's start)
		empty := len(out.pieces) == line_first(&b)
		from := empty && wrapped ? gap_end : i
		mark := line_mark(&b)
		add_range(&b, from, word_end)
		if b.line_w <= line_room(&b) {
			append(&b.words, Word_Mark{mark, gap_end})
			i = word_end
			continue
		}
		put_back(&b, mark)

		// Too wide: on the next line, or broken where it fits on a line of its own
		if !empty {
			i, _ = finish_line(&b, gap_end)
			wrapped = true
			continue
		}
		break_word(&b, from, word_end)
		wrapped = true
		i = word_end
	}
	return out
}


// The widest line of a text with spans when only its line breaks end lines
@(private)
rich_width :: proc(n: ^plugins.Node, size: u16, font: gfx.Font_Id) -> f32 {
	lay := rich_layout(n, max(f32), size, font, max(int))
	widest: f32
	for line in lay.lines {
		widest = max(widest, line.w)
	}
	return widest
}


// The font and size of a piece in `style`, in a text whose style takes `font`
@(private)
piece_font :: proc(
	font: gfx.Font_Id,
	size: u16,
	style: plugins.Span_Styles,
) -> (
	gfx.Font_Id,
	u16,
) {
	heavy := font == .SemiBold || font == .Bold
	switch {
	case .Code in style:
		return .Bold in style ? .Editor_Bold : .Editor, size - 1
	case .Italic in style:
		return .Bold in style || heavy ? .Bold_Italic : .Italic, size
	case .Bold in style:
		return heavy ? .Bold : .SemiBold, size
	}
	return font, size
}


// A text's width as drawn: where its pen ends, so that what follows it
// starts there
@(private)
text_pen :: proc(s: string, font: gfx.Font_Id, size: u16) -> f32 {
	ts := &gfx.text_system
	if font in gfx.CELL_FONTS {
		f := gfx.text_get_font(ts, font, size)
		if f != nil {
			return gfx.cell_text_width(ts, f, size, s) / gfx.scale
		}
	}
	return gfx.text_caret_x(ts, font, size, s, len(s))
}


// --- Laying out ---------------------------------------------------------------------

@(private = "file")
line_first :: proc(b: ^Rich_Builder) -> int {
	lines := b.out.lines
	if len(lines) == 0 do return 0

	last := lines[len(lines) - 1]
	return last.first + last.count
}


// The room of the line laid out: the last one before a cut keeps room for "…"
@(private = "file")
line_room :: proc(b: ^Rich_Builder) -> f32 {
	if b.max_lines > 0 && len(b.out.lines) == b.max_lines - 1 {
		return b.room - text_pen("…", b.font, b.size)
	}
	return b.room
}


// Ends the line laid out at its exact width: while that is past the room, its
// last word moves on to the next line (unless nothing comes before it). The
// next line starts at `next`, or at the word moved; whether one was
@(private = "file")
finish_line :: proc(b: ^Rich_Builder, next: int) -> (resume: int, moved: bool) {
	resume = next
	for {
		w := exact_widths(b)
		if w <= line_room(b) || len(b.words) == 0 {
			break
		}

		last := b.words[len(b.words) - 1]
		if last.mark.pieces == line_first(b) && last.mark.line_w == 0 {
			break
		}

		pop(&b.words)
		put_back(b, last.mark)
		resume = last.at
		moved = true
	}

	end_line(b, resume)
	return
}


// Gives the line's pieces their widths as drawn; the line's. Italic text
// before upright text keeps room for its slant past its advance
@(private = "file")
exact_widths :: proc(b: ^Rich_Builder) -> f32 {
	total: f32
	pieces := b.out.pieces[line_first(b):]
	for &p, k in pieces {
		font, size := piece_font(b.font, b.size, p.style)
		p.w = text_pen(b.text[p.start:p.end], font, size)

		left, right := code_pads(b.text, p)
		p.w += left + right

		upright_next := k + 1 < len(pieces) && .Italic not_in pieces[k + 1].style
		if .Italic in p.style && upright_next {
			p.w += italic_slack(size)
		}
		total += p.w
	}
	return total
}


// A code piece's padding each side: CODE_PAD beside a space or the text's
// end, CODE_PAD_TIGHT beside other text; none for other pieces
@(private)
code_pads :: proc(text: string, p: Rich_Piece) -> (left, right: f32) {
	if .Code not_in p.style do return 0, 0

	left = p.start == 0 || text[p.start - 1] == ' ' ? CODE_PAD : CODE_PAD_TIGHT
	right = p.end >= len(text) || text[p.end] == ' ' ? CODE_PAD : CODE_PAD_TIGHT
	return
}


// The room an italic piece keeps for its slant before upright text
@(private)
italic_slack :: proc(size: u16) -> f32 {
	return f32(size) / 12
}


// Ends the line laid out (its pieces' widths exact); the next starts at
// `next`. Past the most lines what is left is cut ("…") or left plain
@(private = "file")
end_line :: proc(b: ^Rich_Builder, next: int) {
	first := line_first(b)
	line := Rich_Line{first = first, count = len(b.out.pieces) - first}
	for p in b.out.pieces[first:] {
		line.w += p.w
	}
	append(&b.out.lines, line)
	b.line_w = 0
	clear(&b.words)

	if strings.trim_space(b.text[next:]) == "" do return

	lines := len(b.out.lines)
	switch {
	case b.max_lines > 0 && lines >= b.max_lines:
		b.out.lines[lines - 1].ellipsis = true
		b.done = true
	case lines >= b.most:
		b.out.rest = next
		b.done = true
	}
}


@(private = "file")
line_mark :: proc(b: ^Rich_Builder) -> Rich_Mark {
	mark := Rich_Mark{pieces = len(b.out.pieces), line_w = b.line_w, cursor = b.cursor}
	if mark.pieces > 0 do mark.last = b.out.pieces[mark.pieces - 1]
	return mark
}


@(private = "file")
put_back :: proc(b: ^Rich_Builder, mark: Rich_Mark) {
	resize(&b.out.pieces, mark.pieces)
	if mark.pieces > 0 do b.out.pieces[mark.pieces - 1] = mark.last
	b.line_w = mark.line_w
	b.cursor = mark.cursor
}


// The styles and span at byte `i`, and where they end (at most `to`)
@(private = "file")
style_at :: proc(b: ^Rich_Builder, i, to: int) -> (style: plugins.Span_Styles, span, end: int) {
	for b.cursor < len(b.spans) && int(b.spans[b.cursor].end) <= i {
		b.cursor += 1
	}

	if b.cursor >= len(b.spans) do return {}, -1, to
	s := b.spans[b.cursor]
	if int(s.start) > i do return {}, -1, min(int(s.start), to)
	return s.style, b.cursor, min(int(s.end), to)
}


// Adds bytes [from, to) to the line, a piece per style
@(private = "file")
add_range :: proc(b: ^Rich_Builder, from, to: int) {
	i := from
	for i < to {
		style, span, end := style_at(b, i, to)
		add_run(b, i, end, style, span)
		i = end
	}
}


// Adds bytes [from, to), all in one style, to the line: to its last piece
// when they carry it on, else as a piece of their own. Its width is an
// estimate until the line ends
@(private = "file")
add_run :: proc(b: ^Rich_Builder, from, to: int, style: plugins.Span_Styles, span: int) {
	font, size := piece_font(b.font, b.size, style)
	w := run_estimate(b, b.text[from:to], font, size)

	pieces := &b.out.pieces
	if len(pieces) > line_first(b) {
		last := &pieces[len(pieces) - 1]
		if last.end == from && last.span == span && last.style == style {
			last.end = to
			last.w += w
			b.line_w += w
			return
		}
	}

	// Its place among its span's pieces
	nth := 0
	if len(pieces) > 0 && span >= 0 && pieces[len(pieces) - 1].span == span {
		nth = pieces[len(pieces) - 1].nth + 1
	}

	if .Code in style do w += 2 * CODE_PAD
	piece := Rich_Piece{start = from, end = to, style = style, span = span, nth = nth, w = w}
	append(pieces, piece)
	b.line_w += w
}


// A run's width, about: its words as Clay measures them and its spaces'
// advances
@(private = "file")
run_estimate :: proc(b: ^Rich_Builder, s: string, font: gfx.Font_Id, size: u16) -> f32 {
	if b.spaces[font] == 0 {
		SPACES :: "        "
		b.spaces[font] = text_pen(SPACES, font, size) / len(SPACES)
	}

	w: f32
	rest := s
	for word in strings.split_iterator(&rest, " ") {
		w += clay_word_width(word, font, size)
	}
	return w + f32(strings.count(s, " ")) * b.spaces[font]
}


// Lays out a word wider than a line, from an empty line: broken where the
// room ends, at least a character a line
@(private = "file")
break_word :: proc(b: ^Rich_Builder, from, to: int) {
	i := from
	for i < to && !b.done {
		style, span, end := style_at(b, i, to)
		font, size := piece_font(b.font, b.size, style)
		pad: f32 = .Code in style ? 2 * CODE_PAD : 0

		// What of this style's part fits after what the line holds
		part := b.text[i:end]
		fits := fit_bytes(part, line_room(b) - b.line_w - pad, font, size)
		if fits == 0 {
			if len(b.out.pieces) > line_first(b) {
				finish_line(b, i)
				continue
			}
			_, fits = utf8.decode_rune_in_string(part)
		}

		add_run(b, i, i + fits, style, span)
		i += fits
		if fits < len(part) do finish_line(b, i)
	}
}


// How many bytes of `s` (no spaces) fit in `room` as drawn, whole characters:
// measured as far as fits, so a long word's pieces cost what each does
@(private = "file")
fit_bytes :: proc(s: string, room: f32, font: gfx.Font_Id, size: u16) -> int {
	if room <= 0 do return 0

	n := text_fit_prefix(s, room, size, font)
	for n > 0 && text_pen(s[:n], font, size) > room {
		_, last := utf8.decode_last_rune_in_string(s[:n])
		n -= last
	}
	return n
}


// --- Declaring ----------------------------------------------------------------------

// Declares a text with spans wrapped at `room` (more than ROW_TEXT_LEAST)
@(private)
rich_text_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	size, font, line_h := text_style(n.style)
	lay := rich_layout(n, room, size, font, plugins.rich_rows(n) - 1)
	color := text_color(n)
	mark := text_mark(v, n, "")

	// The link under the pointer: all its pieces are underlined
	hovered := -1
	if ui_interactive() {
		for p in lay.pieces {
			if p.span >= 0 && pointer_in(piece_id(v, n, p.span, p.nth)) {
				hovered = p.span
			}
		}
	}

	column := clay.ElementDeclaration {
		layout = {
			sizing = {width = clay.SizingFit({max = room})},
			layoutDirection = .TopToBottom,
		},
	}
	if clay.UI()(column) {
		for line in lay.lines {
			row := clay.ElementDeclaration {
				layout = {
					sizing = {height = clay.SizingFixed(f32(line_h))},
					childAlignment = {y = .Center},
				},
			}
			if clay.UI()(row) {
				for k in line.first ..< line.first + line.count {
					piece_ui(pane, v, n, lay.pieces[k], hovered, color, mark)
				}
				if line.ellipsis {
					config := rich_text_config(color, font, size, line_h)
					config.userData = mark
					clay.TextDynamic("…", config)
				}
			}
		}

		// What didn't fit in the lines it was counted for, plain
		if lay.rest < len(n.text) {
			rest := break_long_words(n.text[lay.rest:], room, size, font)
			config := rich_text_config(color, font, size, line_h)
			config.wrapMode = .Words
			config.userData = text_mark(v, n, rest, lay.rest)
			clay.TextDynamic(rest, config)
		}
	}
}


// The element id of a styled piece: its span's `nth` piece
@(private)
piece_id :: proc(v: ^Plugin_View, n: ^plugins.Node, span, nth: int) -> clay.ElementId {
	return node_id(v, fmt.tprintf("%s/span%d.%d", n.id, span, nth))
}


@(private = "file")
rich_text_config :: proc(
	color: clay.Color,
	font: gfx.Font_Id,
	size, line_h: u16,
) -> clay.TextElementConfig {
	return {
		textColor = color,
		fontId = u16(font),
		fontSize = size,
		lineHeight = line_h,
		wrapMode = .None,
	}
}


// Declares a piece: its text in a box as wide as it is drawn, the code
// background behind code, a link's underline while it is hovered, a line
// through struck out text
@(private = "file")
piece_ui :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	p: Rich_Piece,
	hovered: int,
	color: clay.Color,
	mark: rawptr, // the text's (text_mark)
) {
	base_size, base_font, line_h := text_style(n.style)
	font, size := piece_font(base_font, base_size, p.style)
	text := n.text[p.start:p.end]
	url := p.span >= 0 ? n.spans[p.span].url : ""
	code := .Code in p.style

	config := rich_text_config(color, font, size, line_h)
	config.userData = mark
	box := clay.ElementDeclaration {
		layout   = {sizing = {width = clay.SizingFixed(p.w)}},
		userData = mark,
	}
	if code {
		left, right := code_pads(n.text, p)
		top, bottom := code_shift(base_font, base_size, font, size)
		box.layout.padding = {u16(left), u16(right), top, bottom}
		box.backgroundColor = gfx.theme.md_code_bg
		box.cornerRadius = clay.CornerRadiusAll(4)
		config.lineHeight = size + 3
	}
	if url != "" {
		config.textColor = gfx.theme.accent_text
		if !code do config.lineHeight = size + 3
		if hovered == p.span {
			box.border = {color = gfx.theme.accent_text, width = {bottom = 1}}
		}
	}

	// A plain piece's box needs no id
	if p.span < 0 {
		if clay.UI()(box) {
			clay.TextDynamic(text, config)
		}
		return
	}

	id := piece_id(v, n, p.span, p.nth)
	if clay.UI(id)(box) {
		clay.TextDynamic(text, config)
		if .Strike in p.style {
			left, right := code_pads(n.text, p)
			strike_line(pane, left, p.w - left - right, config.textColor)
		}
	}

	if url == "" do return
	if pointer_in(id) do tooltip(id, plugin_tip(url))
	if clicked(id) do select_link_press(v, url)
}


// A code box's padding above and below its text, putting the code on the
// text's baseline: Clay centers each in the line, its top half its font's
// height above the middle, so fonts of other heights and ascents would sit
// higher or lower. Uneven padding moves the code by half the difference
@(private)
code_shift :: proc(
	base_font: gfx.Font_Id,
	base_size: u16,
	font: gfx.Font_Id,
	size: u16,
) -> (
	top, bottom: u16,
) {
	ts := &gfx.text_system
	body := gfx.font_metrics(ts, base_font, base_size)
	code := gfx.font_metrics(ts, font, size)

	// How far the code's baseline is above the text's when both are centered
	above := (code.height - body.height) / 2 + body.ascent - code.ascent
	shift := int(math.round(2 * above))
	top = u16(1 + max(shift, 0))
	bottom = u16(1 + max(-shift, 0))
	return
}


// A line through a piece's text, `x` into its box and `w` wide
@(private = "file")
strike_line :: proc(pane: ^Pane, x, w: f32, color: clay.Color) {
	if clay.UI()({
		layout = {sizing = {clay.SizingFixed(w), clay.SizingFixed(1)}},
		floating = {
			attachTo = .Parent,
			attachment = {element = .LeftCenter, parent = .LeftCenter},
			offset = {x, 1},
			zIndex = pane_layer(pane) + 1,
			clipTo = .AttachedParent,
		},
		backgroundColor = color,
	}) {}
}


// Follows a link in a plugin's text as rendered Markdown does: web and mail
// addresses open at once, files open in typo (a relative path from the
// project's folder), anything else asks first, as does a path to another
// machine; a path that names no file (a device's, a drive's own folder) does
// nothing (localpath.resolve)
@(private)
open_plugin_link :: proc(url: string) {
	action, path, heading := mdview.link_action(url)
	switch action {
	case .Web:
		if plugin_link_hook != nil {
			plugin_link_hook(url)
			return
		}
		_ = sdl.OpenURL(strings.clone_to_cstring(url, context.temp_allocator))
	case .Ask:
		md_open_url(url)
	case .File:
		if path == "" do return

		full, local := localpath.resolve(g.project.root, path)
		if !local do return
		if !defer_action(Open_File(strings.clone(full))) do return

		delete(g.open_heading)
		g.open_heading = strings.clone(heading)
	}
}


// Stands in for the system's browser in the perf suite
plugin_link_hook: proc(url: string)
