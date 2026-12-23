package editor

// Gaps: rows a text view shows between its lines that aren't its text: an
// expanded change's removed lines (git_inline.odin), filler where a diff's
// other side has more lines (diff_view.odin). A gap is above a line (below
// the last for the line count) and some rows tall, part of a row while it
// opens or closes. The text view lays its lines out around them
// (text_line_top, text_line_at), so carets, selections, find's marks and
// problems are never in one, and copying never takes one: they aren't text.
//
// A view keeps its gaps sorted with their running sums, so a line's place is
// a binary search: a frame costs what is in view, however many gaps there
// are. A gap holds to the start of its line through edits (gaps_edited), as
// an anchor that text inserted there pushes along, so a line joined to the
// one above takes its gap there and an undo brings both back. A gap
// opens and closes easing as scrolling does (gaps_step), the text above it
// staying where it is; one above the view's top moves the scroll with it, so
// what shows doesn't move

import "core:math"
import "core:slice"

import "buffer"


Gap_Kind :: enum u8 {
	Removed, // a change's removed lines
	Filler,  // a diff side's rows beside the other side's lines
}

Text_Gap :: struct {
	line:    int, // above this line
	at:      int, // the line's start, through edits; -1 below the last line
	rows:    f64, // its height now
	target:  f64, // the height it eases to; 0 for one closing
	kind:    Gap_Kind,

	// A Removed gap's lines: a reference to the marks' (the gap's own), its
	// first line there and that line's in the staged text
	removed: ^Removed_Lines,
	first:   int,
	old_lo:  int,
}

Text_Gaps :: struct {
	list:   [dynamic]Text_Gap, // by line
	above:  [dynamic]f64,      // rows of the gaps before each (and of all, last)
	moving: bool,              // one eases to its height
}

// Where a gap stops easing (rows)
@(private = "file")
GAP_SETTLED :: 0.002


text_gaps_destroy :: proc(gs: ^Text_Gaps) {
	for gap in gs.list do removed_release(gap.removed)
	delete(gs.list)
	delete(gs.above)
	gs^ = {}
}


// The running sums, after the list changed
@(private = "file")
gaps_sum :: proc(gs: ^Text_Gaps) {
	resize(&gs.above, len(gs.list) + 1)
	total: f64
	for gap, i in gs.list {
		gs.above[i] = total
		total += gap.rows
	}
	gs.above[len(gs.list)] = total
}


// Rows of the gaps above lines up to `line` (those shown above it included)
gaps_rows_through :: proc(gs: ^Text_Gaps, line: int) -> f64 {
	if len(gs.list) == 0 do return 0

	// The gaps above lines past `line` come after
	lo, hi := 0, len(gs.list)
	for lo < hi {
		mid := (lo + hi) / 2
		if gs.list[mid].line <= line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return gs.above[lo]
}


// Where gap i's top is, in rows from the text's top
@(private = "file")
gap_top :: proc(gs: ^Text_Gaps, i: int) -> f64 {
	return f64(gs.list[i].line) + gs.above[i]
}


// The first gap that ends below `r` rows from the text's top
@(private = "file")
first_gap_below :: proc(gs: ^Text_Gaps, r: f64) -> int {
	lo, hi := 0, len(gs.list)
	for lo < hi {
		mid := (lo + hi) / 2
		if gap_top(gs, mid) + gs.list[mid].rows <= r {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}


// The line at `r` rows from the text's top (not clamped to the text), or the
// gap there (-1 for none): then `line` is the line below it
gaps_line_at :: proc(gs: ^Text_Gaps, r: f64) -> (line: int, gap: int) {
	k := first_gap_below(gs, r)
	if k < len(gs.list) && gap_top(gs, k) <= r {
		return gs.list[k].line, k
	}

	above := len(gs.list) > 0 ? gs.above[k] : 0
	return int(math.floor(r - above)), -1
}


// The gaps from the one at `r` rows on, as far as `r + rows`: [lo, hi) of the
// list
gaps_in_rows :: proc(gs: ^Text_Gaps, r, rows: f64) -> (lo, hi: int) {
	lo = first_gap_below(gs, r)
	hi = lo
	for hi < len(gs.list) && gap_top(gs, hi) < r + rows {
		hi += 1
	}
	return
}


// The gaps above a line: [lo, hi) of the list
gaps_on_line :: proc(gs: ^Text_Gaps, line: int) -> (lo, hi: int) {
	hi = len(gs.list)
	for lo < hi {
		mid := (lo + hi) / 2
		if gs.list[mid].line < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	hi = lo
	for hi < len(gs.list) && gs.list[hi].line == line {
		hi += 1
	}
	return
}


// Every gap's rows
gaps_total :: proc(gs: ^Text_Gaps) -> f64 {
	return len(gs.above) > 0 ? gs.above[len(gs.above) - 1] : 0
}


// Gives a view of a text the gaps it wants (sorted by line), taking their
// references: one it has already keeps its height and eases to the new one,
// a new one opens from nothing, and one no longer wanted closes; `instant`
// sets every height at once (a diff's filler, which lines up with the other
// side)
gaps_set :: proc(gs: ^Text_Gaps, b: ^buffer.Buffer, wanted: []Text_Gap, instant := false) {
	old := slice.clone(gs.list[:], context.temp_allocator)
	clear(&gs.list)

	count := buffer.line_count(b)
	i := 0
	for w in wanted {
		w := w
		w.at = w.line < count ? buffer.line_start(b, w.line) : -1

		// Those before it close, unless already closed
		for i < len(old) && gap_before(old[i], w) {
			closing(gs, old[i], instant)
			i += 1
		}

		gap := w
		gap.rows = instant ? w.target : 0
		if i < len(old) && same_gap(old[i], w) {
			if !instant do gap.rows = old[i].rows
			removed_release(old[i].removed)
			i += 1
		}
		append(&gs.list, gap)
	}
	for i < len(old) {
		closing(gs, old[i], instant)
		i += 1
	}

	gaps_sum(gs)
	gs.moving = gaps_unsettled(gs)
}


// Keeps a gap no longer wanted while it closes
@(private = "file")
closing :: proc(gs: ^Text_Gaps, gap: Text_Gap, instant: bool) {
	if instant || gap.rows <= GAP_SETTLED {
		removed_release(gap.removed)
		return
	}

	gap := gap
	gap.target = 0
	append(&gs.list, gap)
}


@(private = "file")
same_gap :: proc(a, b: Text_Gap) -> bool {
	return a.line == b.line && a.kind == b.kind
}


@(private = "file")
gap_before :: proc(a, b: Text_Gap) -> bool {
	return a.line < b.line || (a.line == b.line && a.kind < b.kind)
}


@(private = "file")
gaps_unsettled :: proc(gs: ^Text_Gaps) -> bool {
	for gap in gs.list {
		if gap.rows != gap.target do return true
	}
	return false
}


// Eases the gaps toward their heights, one frame on (the scroll ease's step,
// `t`), and drops those closed. Returns how many rows the gaps above
// `scroll_rows` (the view's top, in rows) grew by: the scroll moves with them,
// so what is in view stays where it is
gaps_step :: proc(gs: ^Text_Gaps, t: f64, scroll_rows: f64) -> (grown_above: f64) {
	if !gs.moving do return 0

	above_view := first_gap_below(gs, scroll_rows)
	out := 0
	for gap, i in gs.list {
		gap := gap
		before := gap.rows
		gap.rows += (gap.target - gap.rows) * t
		if abs(gap.target - gap.rows) < GAP_SETTLED {
			gap.rows = gap.target
		}
		if i < above_view do grown_above += gap.rows - before

		if gap.rows <= 0 && gap.target <= 0 {
			removed_release(gap.removed)
			continue
		}
		gs.list[out] = gap
		out += 1
	}
	resize(&gs.list, out)

	gaps_sum(gs)
	gs.moving = gaps_unsettled(gs)
	return
}


// Moves the gaps with their anchors through edits of the view's text `b`
gaps_edited :: proc(gs: ^Text_Gaps, b: ^buffer.Buffer, changes: []buffer.Change) {
	if len(gs.list) == 0 do return

	count := buffer.line_count(b)
	for &gap in gs.list {
		if gap.at < 0 {
			gap.line = count
			continue
		}
		for c in changes do gap.at = anchor_through(gap.at, c)
		gap.line = buffer.offset_to_line(b, gap.at)
	}
	gaps_sum(gs)
}


// Where an anchor goes through an edit: text inserted at it pushes it along,
// and one in what was replaced goes to the replacement's end
anchor_through :: proc(at: int, c: buffer.Change) -> int {
	switch {
	case at < c.offset:              return at
	case at >= c.offset + c.old_len: return at + c.new_len - c.old_len
	}
	return c.offset + c.new_len
}
