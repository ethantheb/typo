package buffer

// Undo history. Because store bytes are never modified, an edit is recorded as
// the piece descriptors it removed and inserted, never as copies of text, so
// undoing a huge deletion is as cheap as a small one. Everything lives in a few
// append-only arrays; redo branches are dropped by truncating them


Selection :: struct {
	anchor: int,
	head:   int, // the end that moves; the caret is drawn here
	col:    int, // preferred visual column for vertical movement, or -1
}

Edit_Kind :: enum u8 {
	Other,
	Typing,
	Deleting,
}

@(private)
Range :: struct {
	lo, hi: int,
}

@(private)
Edit :: struct {
	offset:       int,
	removed:      Range, // into History.pieces
	inserted:     Range,
	removed_len:  int,
	inserted_len: int,
}

@(private)
Group :: struct {
	edits:        Range, // into History.edits
	sels_start:   int,   // history arrays' lengths when the group began, for truncation
	pieces_start: int,
	before:       Range, // into History.selections
	after:        Range,
	kind:         Edit_Kind,
	time:         u64,
}

History :: struct {
	pieces:     [dynamic]Piece,
	edits:      [dynamic]Edit,
	groups:     [dynamic]Group,
	selections: [dynamic]Selection,
	applied:    int,  // groups[:applied] are in effect
	open:       bool, // between begin and end
	coalesced:  bool, // the open step continues the previous group
	save_point:  int,  // value of `applied` when last saved; -1 if unreachable
	writing:     bool, // a write of the text is under way (begin_save)
	write_point: int,  // value of `applied` when it began; -1 if unreachable since

	// A step begun over undone ones, not recorded until its first edit, so one
	// that changes nothing keeps them for redo
	deferred:      bool,
	deferred_sels: [dynamic]Selection,
	deferred_kind: Edit_Kind,
	deferred_time: u64,
}

// Groups of the same kind closer together than this merge into one undo step
COALESCE_NS :: 1_000_000_000


history_destroy :: proc(h: ^History) {
	delete(h.pieces)
	delete(h.edits)
	delete(h.groups)
	delete(h.selections)
	delete(h.deferred_sels)
	h^ = {}
}


is_modified :: proc(b: ^Buffer) -> bool {
	return b.history.applied != b.history.save_point
}


mark_saved :: proc(b: ^Buffer) {
	b.history.save_point = b.history.applied
}


// A write of the text as it is now begins (taken from a snapshot). Steps after
// it never merge into it, so end_save can mark this text as saved even if the
// buffer was edited meanwhile
begin_save :: proc(b: ^Buffer) {
	h := &b.history
	h.writing = true
	h.write_point = h.applied
}


// The write begun with begin_save ended: when it succeeded, the text it wrote
// is the saved state (still modified if edited since)
end_save :: proc(b: ^Buffer, ok: bool) {
	h := &b.history
	if !h.writing do return

	if ok do h.save_point = h.write_point
	h.writing = false
}


// Whether the text is the one the write under way writes, not edited since
is_being_saved :: proc(b: ^Buffer) -> bool {
	h := &b.history
	return h.writing && h.applied == h.write_point
}


// Whether `applied` is a state a step must not change: saved, or being written
@(private = "file")
is_kept_state :: proc(h: ^History) -> bool {
	return h.applied == h.save_point || h.writing && h.applied == h.write_point
}


// --- Steps -------------------------------------------------------------------------

// Starts recording an undo step. Consecutive steps of the same kind (e.g.
// typing) coalesce if they follow quickly and the selections are unchanged
// since the previous step ended
begin :: proc(b: ^Buffer, kind: Edit_Kind, now: u64, sels: []Selection) {
	h := &b.history
	assert(!h.open)
	h.open = true

	// Never coalesce into the saved state (or one being written), so undo can
	// always get back to it
	h.coalesced = false
	can_coalesce :=
		kind != .Other &&
		h.applied == len(h.groups) &&
		h.applied > 0 &&
		!is_kept_state(h)
	if can_coalesce {
		last := &h.groups[h.applied - 1]
		if last.kind == kind &&
		   now - last.time < COALESCE_NS &&
		   same_selections(h.selections[last.after.lo:last.after.hi], sels) {
			last.time = now
			h.coalesced = true
			return
		}
	}

	// Over undone steps, it waits for its first edit (which discards them)
	if h.applied < len(h.groups) {
		h.deferred = true
		h.deferred_kind = kind
		h.deferred_time = now
		clear(&h.deferred_sels)
		append(&h.deferred_sels, ..sels)
		return
	}

	open_group(h, kind, now, sels)
}


// Records a new step's group, after the steps in effect
@(private = "file")
open_group :: proc(h: ^History, kind: Edit_Kind, now: u64, sels: []Selection) {
	// It discards anything that was undone
	if h.applied < len(h.groups) {
		g := h.groups[h.applied]
		resize(&h.edits, g.edits.lo)
		resize(&h.pieces, g.pieces_start)
		resize(&h.selections, g.sels_start)
		resize(&h.groups, h.applied)
		if h.save_point > h.applied do h.save_point = -1
		if h.writing && h.write_point > h.applied {
			h.write_point = -1
		}
	}

	g := Group {
		edits        = {len(h.edits), len(h.edits)},
		sels_start   = len(h.selections),
		pieces_start = len(h.pieces),
		kind         = kind,
		time         = now,
	}
	g.before = push_selections(h, sels)
	append(&h.groups, g)
	h.applied = len(h.groups)
}


// Reopens the most recent step, so edits up to `end` join it. Returns false
// (opening nothing) if there is none, it was undone, or its result is saved or
// being written
amend :: proc(b: ^Buffer) -> bool {
	h := &b.history
	assert(!h.open)
	if h.applied == 0 || h.applied < len(h.groups) || is_kept_state(h) {
		return false
	}

	h.open, h.coalesced = true, true
	return true
}


// Finishes the step begun with `begin`, recording the selections after it
end :: proc(b: ^Buffer, sels: []Selection) {
	h := &b.history
	assert(h.open)
	h.open = false

	// A deferred step that changed nothing: the undone steps stay for redo
	if h.deferred {
		h.deferred = false
		return
	}

	// Nothing changed (e.g. backspace at the start of the file): drop the step
	g := &h.groups[len(h.groups) - 1]
	if !h.coalesced && g.edits.lo == len(h.edits) {
		resize(&h.selections, g.sels_start)
		pop(&h.groups)
		h.applied = len(h.groups)
		return
	}

	g.edits.hi = len(h.edits)
	g.after = push_selections(h, sels)
}


// Replaces [offset, offset+remove_len) with text, recording it in the open step
replace :: proc(b: ^Buffer, offset, remove_len: int, text: string) {
	h := &b.history
	assert(h.open, "replace outside begin/end")

	// Replacing nothing with nothing (Backspace at the start) isn't an edit
	if remove_len == 0 && len(text) == 0 {
		return
	}

	// The first edit of a deferred step records it
	if h.deferred {
		h.deferred = false
		open_group(h, h.deferred_kind, h.deferred_time, h.deferred_sels[:])
	}

	e := Edit{offset = offset, removed_len = remove_len, inserted_len = len(text)}
	change := begin_change(b, offset, remove_len, lf_within(b, offset, remove_len))

	e.removed.lo = len(h.pieces)
	remove_range(b, offset, remove_len, &h.pieces)
	e.removed.hi = len(h.pieces)

	e.inserted.lo = len(h.pieces)
	if len(text) > 0 do insert_text(b, offset, text, &h.pieces)
	e.inserted.hi = len(h.pieces)

	append(&h.edits, e)
	end_change(b, change, len(text), count_lf(transmute([]u8)text))
}


// Reverts the most recent step. Returns the selections from before it
undo :: proc(b: ^Buffer) -> (sels: []Selection, ok: bool) {
	h := &b.history
	if h.open || h.applied == 0 {
		return nil, false
	}

	h.applied -= 1
	g := h.groups[h.applied]
	for i := g.edits.hi - 1; i >= g.edits.lo; i -= 1 {
		e := h.edits[i]
		inserted := h.pieces[e.inserted.lo:e.inserted.hi]
		removed := h.pieces[e.removed.lo:e.removed.hi]
		change := begin_change(b, e.offset, e.inserted_len, pieces_lf(inserted))
		remove_range(b, e.offset, e.inserted_len, nil)
		insert_pieces(b, e.offset, removed)
		end_change(b, change, e.removed_len, pieces_lf(removed))
	}

	return h.selections[g.before.lo:g.before.hi], true
}


// Re-applies the most recently undone step. Returns the selections after it
redo :: proc(b: ^Buffer) -> (sels: []Selection, ok: bool) {
	h := &b.history
	if h.open || h.applied == len(h.groups) {
		return nil, false
	}

	g := h.groups[h.applied]
	h.applied += 1
	for i in g.edits.lo ..< g.edits.hi {
		e := h.edits[i]
		inserted := h.pieces[e.inserted.lo:e.inserted.hi]
		removed := h.pieces[e.removed.lo:e.removed.hi]
		change := begin_change(b, e.offset, e.removed_len, pieces_lf(removed))
		remove_range(b, e.offset, e.removed_len, nil)
		insert_pieces(b, e.offset, inserted)
		end_change(b, change, e.inserted_len, pieces_lf(inserted))
	}

	return h.selections[g.after.lo:g.after.hi], true
}


// The line feeds in pieces
@(private = "file")
pieces_lf :: proc(pieces: []Piece) -> int {
	lf := 0
	for p in pieces do lf += p.lf
	return lf
}


@(private)
push_selections :: proc(h: ^History, sels: []Selection) -> Range {
	lo := len(h.selections)
	append(&h.selections, ..sels)
	return {lo, len(h.selections)}
}


@(private)
same_selections :: proc(a, b: []Selection) -> bool {
	if len(a) != len(b) do return false

	for s, i in a {
		if s.anchor != b[i].anchor || s.head != b[i].head {
			return false
		}
	}
	return true
}
