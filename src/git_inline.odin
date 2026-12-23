package editor

// Inline diffs: a change expanded in place in the text view. Its removed
// lines (the last commit's) show between the file's lines in a gap
// (text_gaps.odin), tinted as the diff view tints them, their changed words
// too, and its added lines are tinted. Buttons on it open the diff there, stage
// it, unstage it, revert it or collapse it. A press on its mark or a command
// (Show or hide change) expands it. As in Zed, the removed lines are no part of the text: carets,
// selections and copying pass them by. A change opens and closes easing, the
// text above it staying in place.
//
// What is expanded is each view's (Inline_Diff): the changes it shows, by
// where they start, kept through edits as the gaps are and matched against
// the marks whenever new ones land (Change_Marks.generation). Rendered
// Markdown and a diff's sides don't show them

import "core:math"
import "core:slice"

import ttf "../vendor/sdl3/ttf"
import clay "../vendor/clay-odin"
import "buffer"
import "gfx"
import "syntax"


Inline_Diff :: struct {
	all:        bool,         // every change expanded, new ones too
	open:       [dynamic]int, // where each change expanded starts (anchors), sorted
	generation: u64,          // the marks' the gaps were made from
	due:        bool,         // matched again once the marks are of the text as it is
	toggle_at:  Maybe(int),   // a place whose change toggles then (an anchor)
	clicked:    Maybe(Inline_Click),
	buttons:    clay.ElementId, // the buttons' row as last laid out, if any
}

Inline_Action :: enum u8 {
	Open_Diff,
	Stage,
	Unstage,
	Revert,
	Collapse,
}

// A press on a change's button, applied next frame
Inline_Click :: struct {
	action: Inline_Action,
	ref:    Change_Ref,
}

// What draws a text view's gaps needs: its box, gutter and text's left, a
// column's width, a row's height, the text's place in its row and where the
// text's top is drawn (pixels), and the columns in view
Gap_Paint :: struct {
	b:                    gfx.Rect,
	gutter, text_x, adv:  f32,
	lh, text_dy:          f32,
	origin:               f64,
	scale:                f32,
	font:                 ^ttf.Font,
	first_col, col_count: int,
}

// A change's buttons: their size, the icons', and their row's inset from the
// view's right
@(private = "file")
INLINE_BUTTON :: 22

@(private = "file")
INLINE_ICON :: 13

@(private = "file")
INLINE_INSET :: 12


inline_destroy :: proc(e: ^Editor) {
	delete(e.inline.open)
	text_gaps_destroy(&e.gaps)
	e.inline = {}
}


// Whether a view shows inline diffs: the text view of a file, not a diff's side
inline_shown :: proc(e: ^Editor) -> bool {
	return !e.plain && e.kind == &TEXT_KIND
}


// Before the text view's frame: a button pressed last frame, and the gaps
// following new marks. Marks of an older version of the text (the loader was
// at work while it changed) wait for those of the text as it is: their lines
// aren't its lines, and the gaps follow the edits meanwhile
inline_frame :: proc(e: ^Editor) {
	if !inline_shown(e) do return

	in_ := &e.inline
	if click, ok := in_.clicked.?; ok {
		in_.clicked = nil
		inline_act(e, click)
	}
	if !marks_current(e) do return

	if in_.due || in_.generation != e.changes.generation {
		inline_match(e)
	}
	if at, ok := in_.toggle_at.?; ok {
		in_.toggle_at = nil
		hunk := hunk_at_line(e, anchor_line(e.buf, at))
		if hunk >= 0 do inline_toggle(e, hunk)
	}
}


// Whether the marks are of the text as it is
marks_current :: proc(e: ^Editor) -> bool {
	m := &e.changes
	return !m.known || m.signature.version == e.buf.version
}


// Gives the view the gaps of the changes it expands, from the marks as they
// are now. A change is expanded if a line kept for it falls in it
@(private = "file")
inline_match :: proc(e: ^Editor) {
	m := &e.changes
	in_ := &e.inline
	wanted := make([dynamic]Text_Gap, context.temp_allocator)
	open := make([dynamic]int, context.temp_allocator)

	// The lines of the places kept
	lines := make([]int, len(in_.open), context.temp_allocator)
	for at, i in in_.open {
		lines[i] = anchor_line(e.buf, at)
	}

	k := 0
	for h in m.hunks {
		// Places kept for no change are dropped
		for k < len(lines) && lines[k] < h.new_lo {
			k += 1
		}
		end := max(h.new_hi, h.new_lo + 1)
		kept := k < len(lines) && lines[k] < end
		if !in_.all && !kept {
			continue
		}

		append(&open, hunk_anchor(e.buf, h))
		removed := h.old_hi - h.old_lo
		if removed > 0 {
			gap := Text_Gap {
				line    = h.new_lo,
				target  = f64(removed),
				kind    = .Removed,
				removed = removed_retain(m.removed),
				first   = h.first,
				old_lo  = h.old_lo,
			}
			append(&wanted, gap)
		}
	}

	clear(&in_.open)
	append(&in_.open, ..open[:])
	gaps_set(&e.gaps, e.buf, wanted[:])
	in_.generation = m.generation
	in_.due = false
}


// Moves what a view expands with its text through edits
inline_edited :: proc(e: ^Editor, changes: []buffer.Change) {
	gaps_edited(&e.gaps, e.buf, changes)
	for &at in e.inline.open {
		for c in changes do at = anchor_through(at, c)
	}
	if at, ok := e.inline.toggle_at.?; ok {
		for c in changes do at = anchor_through(at, c)
		e.inline.toggle_at = at
	}
}


// Whether a change is expanded in the view: a place kept is in its lines
inline_is_open :: proc(e: ^Editor, h: Change_Hunk) -> bool {
	if !inline_shown(e) || len(e.inline.open) == 0 {
		return false
	}

	i, _ := slice.binary_search(e.inline.open[:], hunk_anchor(e.buf, h))
	if i >= len(e.inline.open) do return false

	line := anchor_line(e.buf, e.inline.open[i])
	return line >= h.new_lo && line < max(h.new_hi, h.new_lo + 1)
}


// Where a change is kept expanded: the start of its first line, or just past
// the text's end for lines removed after the last one
@(private = "file")
hunk_anchor :: proc(b: ^buffer.Buffer, h: Change_Hunk) -> int {
	if h.new_lo >= buffer.line_count(b) {
		return buffer.length(b) + 1
	}
	return buffer.line_start(b, h.new_lo)
}


// The line a place kept is on: past the last line for one past the text's end
@(private = "file")
anchor_line :: proc(b: ^buffer.Buffer, at: int) -> int {
	if at > buffer.length(b) do return buffer.line_count(b)
	return buffer.offset_to_line(b, at)
}


// Expands or collapses the change at the primary caret, once the marks are of
// the text as it is. False if there is none
inline_toggle_at_caret :: proc(e: ^Editor) -> bool {
	head := e.sels[e.primary].head
	if !marks_current(e) {
		e.inline.toggle_at = head
		return true
	}

	hunk := hunk_at_line(e, buffer.offset_to_line(e.buf, head))
	if hunk < 0 do return false
	inline_toggle(e, hunk)
	return true
}


// Expands or collapses a change of the marks, which are of the text as it is
inline_toggle :: proc(e: ^Editor, hunk: int) {
	m := &e.changes
	if hunk < 0 || hunk >= len(m.hunks) {
		return
	}

	// Every change expanded: all but this one stay so
	in_ := &e.inline
	if in_.all {
		in_.all = false
		clear(&in_.open)
		for h in m.hunks {
			append(&in_.open, hunk_anchor(e.buf, h))
		}
	}

	h := m.hunks[hunk]
	open := inline_is_open(e, h)
	start := hunk_anchor(e.buf, h)
	i, _ := slice.binary_search(in_.open[:], start)
	if open {
		ordered_remove(&in_.open, i)
	} else {
		inject_at(&in_.open, i, start)
	}
	inline_match(e)
}


// A press on a change's mark expands or collapses it, once the marks are of the
// text as it is
inline_toggle_mark :: proc(e: ^Editor, hunk: int) {
	if marks_current(e) {
		inline_toggle(e, hunk)
		return
	}

	// Its line in the text as it is, near enough until then
	line := min(e.changes.hunks[hunk].new_lo, buffer.line_count(e.buf) - 1)
	e.inline.toggle_at = buffer.line_start(e.buf, line)
}


// Expands every change, or collapses them all when any is expanded (at once,
// or once the marks are of the text as it is)
inline_toggle_all :: proc(e: ^Editor) {
	in_ := &e.inline
	in_.toggle_at = nil
	if in_.all || len(in_.open) > 0 {
		in_.all = false
		clear(&in_.open)
	} else {
		in_.all = true
	}

	in_.due = true
	if marks_current(e) do inline_match(e)
}


// The change at a line: in its lines, or beside where its removed lines were.
// -1 for none
hunk_at_line :: proc(e: ^Editor, line: int) -> int {
	m := &e.changes
	for i := first_change_at(m, line); i < len(m.hunks); i += 1 {
		h := m.hunks[i]
		if h.new_lo > line + 1 do break

		in_lines := line >= h.new_lo && line < max(h.new_hi, h.new_lo + 1)
		above_removed := h.new_lo == h.new_hi && line == h.new_lo - 1
		if in_lines || above_removed {
			return i
		}
	}
	return -1
}


// The rows a change's removed lines take in the view now (0 when collapsed)
shown_rows :: proc(e: ^Editor, h: Change_Hunk) -> f64 {
	if len(e.gaps.list) == 0 do return 0

	lo, hi := gaps_on_line(&e.gaps, h.new_lo)
	for i in lo ..< hi {
		gap := e.gaps.list[i]
		if gap.kind == .Removed do return gap.rows
	}
	return 0
}


@(private = "file")
inline_act :: proc(e: ^Editor, click: Inline_Click) {
	switch click.action {
	case .Open_Diff:
		p := pane_of_view(e)
		if p != nil do git_change_open_diff(p, e, click.ref)
	case .Stage:    git_change_stage(e, click.ref)
	case .Unstage:  git_change_unstage(e, click.ref)
	case .Revert:   git_change_revert(e, click.ref)
	case .Collapse:
		if click.ref.generation == e.changes.generation {
			inline_toggle(e, click.ref.hunk)
		}
	}
}


// --- Drawing -----------------------------------------------------------------------

// The gaps in view, behind the text: a change's removed lines on their tint,
// changed words tinted more; a diff side's filler
draw_gaps :: proc(e: ^Editor, p: Gap_Paint) {
	if len(e.gaps.list) == 0 do return

	lh := f64(text_line_height(e))
	lo, hi := gaps_in_rows(&e.gaps, e.scroll_y / lh, f64(e.view.h) / lh + 1)
	for i in lo ..< hi {
		gap := e.gaps.list[i]
		y1, y2 := gap_px(e, p, i)
		if y2 <= y1 do continue

		rect := gfx.Rect{p.b.x + p.gutter, y1, p.b.w - p.gutter, y2 - y1}
		switch gap.kind {
		case .Filler:
			gfx.fill_rect(rect.x, rect.y, rect.w, rect.h, gfx.theme.diff_filler)
		case .Removed:
			gfx.fill_rect(rect.x, rect.y, rect.w, rect.h, gfx.theme.diff_removed)
			draw_removed_lines(e, p, gap, rect)
		}
	}
}


// A gap's rows in pixels, top and bottom
@(private = "file")
gap_px :: proc(e: ^Editor, p: Gap_Paint, i: int) -> (top, bottom: f32) {
	gap := e.gaps.list[i]
	at := f64(gap.line) + e.gaps.above[i]
	top = f32(math.round(p.origin + at * f64(p.lh)))
	bottom = f32(math.round(p.origin + (at + gap.rows) * f64(p.lh)))
	return
}


// A change's removed lines, from the top of their gap down as far as it is
// open: only the rows in view
@(private = "file")
draw_removed_lines :: proc(e: ^Editor, p: Gap_Paint, gap: Text_Gap, rect: gfx.Rect) {
	r := gap.removed
	if r == nil do return

	gfx.push_clip_box({rect.x, rect.y, rect.w, rect.h})
	defer gfx.pop_clip()

	// The rows in the box and the view
	top := max(rect.y, p.b.y)
	bottom := min(rect.y + rect.h, p.b.y + p.b.h)
	count := int(gap.target)
	from := clamp(int((top - rect.y) / p.lh), 0, count)
	to := clamp(int(math.ceil((bottom - rect.y) / p.lh)), from, count)

	for row in from ..< to {
		y := rect.y + f32(row) * p.lh
		line := removed_line(r, gap.first + row)
		for w in words_on_line(r.words, gap.old_lo + row) {
			x1 := col_x(line, w.lo, p.text_x, p.adv)
			x2 := col_x(line, min(w.hi, len(line)), p.text_x, p.adv)
			width := max(x2 - x1, math.round(p.scale))
			gfx.fill_rect(x1, y, width, p.lh, gfx.theme.diff_removed_word)
		}

		hl := make([]syntax.Highlight, len(line), context.temp_allocator)
		for run in editor_runs(line, hl, nil, p.first_col, p.col_count) {
			x := math.round(p.text_x + f32(run.col) * p.adv)
			t := gfx.text_get(&gfx.text_system, p.font, run.text)
			gfx.draw_text(t, x, y + p.text_dy, gfx.theme.text_dim)
		}
	}
}


// The gaps' part of the gutter, over the gutter's fill
draw_gaps_gutter :: proc(e: ^Editor, p: Gap_Paint) {
	if len(e.gaps.list) == 0 do return

	lh := f64(text_line_height(e))
	lo, hi := gaps_in_rows(&e.gaps, e.scroll_y / lh, f64(e.view.h) / lh + 1)
	for i in lo ..< hi {
		y1, y2 := gap_px(e, p, i)
		if y2 <= y1 do continue

		removed := e.gaps.list[i].kind == .Removed
		color := removed ? gfx.theme.diff_removed : gfx.theme.diff_filler
		gfx.fill_rect(p.b.x, y1, p.gutter, y2 - y1, color)
	}
}


// A line's tint when it is one of an expanded change's added lines, its
// changed words tinted more (top and bottom: its row in pixels)
draw_line_diff :: proc(e: ^Editor, p: Gap_Paint, line: int, text: string, top, bottom: f32) {
	if e.diff_side != nil {
		draw_diff_line(e, p, line, text, top, bottom)
		return
	}

	m := &e.changes
	if len(e.inline.open) == 0 || !inline_shown(e) {
		return
	}

	i := first_change_at(m, line)
	if i >= len(m.hunks) do return
	h := m.hunks[i]
	if line < h.new_lo || line >= h.new_hi || !inline_is_open(e, h) {
		return
	}

	x := p.b.x + p.gutter
	gfx.fill_rect(x, top, p.b.w - p.gutter, bottom - top, gfx.theme.diff_added)
	for w in words_on_line(m.new_words, line) {
		x1 := col_x(text, w.lo, p.text_x, p.adv)
		x2 := col_x(text, min(w.hi, len(text)), p.text_x, p.adv)
		width := max(x2 - x1, math.round(p.scale))
		gfx.fill_rect(x1, top, width, bottom - top, gfx.theme.diff_added_word)
	}
}


// --- Buttons -----------------------------------------------------------------------

// An expanded change's buttons, at the right of its first row: the change
// under the pointer, else the one the caret is on. They stay in view while
// the change is
inline_buttons :: proc(p: ^Pane, e: ^Editor) {
	e.inline.buttons = {}
	if !inline_shown(e) || len(e.inline.open) == 0 || !marks_current(e) {
		return
	}

	hunk := inline_hot(e)
	if hunk < 0 do return
	m := &e.changes
	h := m.hunks[hunk]

	// The change's rows, in the view's coordinates
	lh := f32(text_line_height(e))
	gap := f32(shown_rows(e, h)) * lh
	lines_top := f32(text_line_top(e, h.new_lo) - e.scroll_y)
	top := lines_top - gap
	bottom := lines_top + f32(max(h.new_hi - h.new_lo, 0)) * lh
	y := clamp(0, top, bottom - lh)
	if bottom <= 0 || top >= e.view.h {
		return
	}

	id := clay.ID("InlineDiff", p.id)
	e.inline.buttons = id
	ref := Change_Ref{hunk, m.generation}
	size := min(f32(INLINE_BUTTON), lh)
	key := u32(p.id)

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFit(), clay.SizingFixed(lh)},
			childGap = 2,
			childAlignment = {y = .Center},
			padding = {left = 2, right = 2},
		},
		floating = {
			attachTo = .ElementWithId,
			parentId = body_id(p).id,
			attachment = {element = .RightTop, parent = .RightTop},
			offset = {-INLINE_INSET, y},
			zIndex = pane_layer(p) + 1,
			clipTo = .AttachedParent,
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(5),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		open_id := clay.ID("InlineOpenDiff", key)
		if icon_button(open_id, .Git_Compare, size, INLINE_ICON, "Open diff") {
			e.inline.clicked = Inline_Click{.Open_Diff, ref}
		}
		if .Unstaged in h.parts {
			stage_id := clay.ID("InlineStage", key)
			if icon_button(stage_id, .Plus, size, INLINE_ICON, "Stage this change") {
				e.inline.clicked = Inline_Click{.Stage, ref}
			}
		}
		if .Staged in h.parts {
			unstage_id := clay.ID("InlineUnstage", key)
			if icon_button(unstage_id, .Minus, size, INLINE_ICON, "Unstage this change") {
				e.inline.clicked = Inline_Click{.Unstage, ref}
			}
		}
		if .Unstaged in h.parts {
			revert_id := clay.ID("InlineRevert", key)
			if icon_button(revert_id, .Undo, size, INLINE_ICON, revert_label(h.parts)) {
				e.inline.clicked = Inline_Click{.Revert, ref}
			}
		}
		shortcut := first_chord_label(.Toggle_Inline_Diff)
		collapse_id := clay.ID("InlineCollapse", key)
		if icon_button(collapse_id, .Chevron_Up, size, INLINE_ICON, "Collapse", shortcut) {
			e.inline.clicked = Inline_Click{.Collapse, ref}
		}
	}
}


// What reverting a change does: one partly staged goes back to what is staged
revert_label :: proc(parts: Change_Parts) -> string {
	return .Staged in parts ? "Revert to the staged version" : "Revert this change"
}


// Whether a point (logical pixels) is on a change's buttons
inline_buttons_at :: proc(e: ^Editor, p: [2]f32) -> bool {
	if e.inline.buttons.id == 0 do return false

	r, ok := element_rect(e.inline.buttons)
	return ok && gfx.rect_contains(r, p)
}


// The expanded change whose buttons show: the one under the pointer, else the
// one the caret is on. -1 for none
@(private = "file")
inline_hot :: proc(e: ^Editor) -> int {
	m := &e.changes
	if gfx.rect_contains(e.view, g.mouse_pos) {
		// A gap past the last line is the line after it
		y := f64(g.mouse_pos.y - e.view.y) + e.scroll_y
		row := max(y, 0) / f64(text_line_height(e))
		at, gap := gaps_line_at(&e.gaps, row)
		line := min(at, buffer.line_count(e.buf) - 1)
		in_gap := gap >= 0
		if in_gap do line = at
		for i := first_change_at(m, line); i < len(m.hunks); i += 1 {
			h := m.hunks[i]
			if h.new_lo > line do break

			on_change := in_gap ? h.new_lo == line : line < h.new_hi
			if on_change && inline_is_open(e, h) {
				return i
			}
		}
	}

	line := buffer.offset_to_line(e.buf, e.sels[e.primary].head)
	at := hunk_at_line(e, line)
	if at >= 0 && inline_is_open(e, m.hunks[at]) {
		return at
	}
	return -1
}
