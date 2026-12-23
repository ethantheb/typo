package diff

// Two diffs in a row (a first text to a middle one, the middle one to a last)
// as one diff from the first text to the last: HEAD's version, the staged one
// and the file's. Each change knows which of the two made it


// A change from the first text (old) to the last (new)
Composed_Hunk :: struct {
	using lines:    Line_Hunk,
	mid_lo, mid_hi: int,  // the middle text's lines there
	first, second:  bool, // the first diff changes something there, the second does
}


// Composes two diffs. Hunks of theirs that overlap or touch in the middle
// text are one change
compose :: proc(
	first, second: []Line_Hunk,
	allocator := context.allocator,
) -> []Composed_Hunk {
	out := make([dynamic]Composed_Hunk, allocator)
	i, j := 0, 0

	// How far a line of the middle text is from the same line in the first
	// text and in the last, after the hunks taken so far
	to_old, to_new := 0, 0

	for i < len(first) || j < len(second) {
		h: Composed_Hunk
		h.mid_lo = max(int)
		if i < len(first) do h.mid_lo = first[i].new_lo
		if j < len(second) do h.mid_lo = min(h.mid_lo, second[j].old_lo)
		h.mid_hi = h.mid_lo
		h.old_lo = h.mid_lo + to_old
		h.new_lo = h.mid_lo + to_new

		// Every hunk that reaches it
		for {
			if i < len(first) && first[i].new_lo <= h.mid_hi {
				h.mid_hi = max(h.mid_hi, first[i].new_hi)
				to_old = first[i].old_hi - first[i].new_hi
				h.first = true
				i += 1
				continue
			}
			if j < len(second) && second[j].old_lo <= h.mid_hi {
				h.mid_hi = max(h.mid_hi, second[j].old_hi)
				to_new = second[j].new_hi - second[j].old_hi
				h.second = true
				j += 1
				continue
			}
			break
		}

		h.old_hi = h.mid_hi + to_old
		h.new_hi = h.mid_hi + to_new
		append(&out, h)
	}
	return out[:]
}
