package editor

// A file's changes since the last commit, each with what of it is staged: the
// diff from HEAD's version to the staged one and from that to the file's text,
// put together (diff.compose). Change marks (git_marks.odin), inline diffs and
// the staged diff (diff_load.odin) show these, so staging a change doesn't
// take it out of view

import "buffer"
import "diff"


Change_Part :: enum u8 {
	Staged,   // the staged version differs from HEAD's there
	Unstaged, // the text differs from the staged version there
}

Change_Parts :: bit_set[Change_Part]

// A change: HEAD's lines [old_lo, old_hi) are the text's [new_lo, new_hi)
Change :: struct {
	using lines:      diff.Line_Hunk, // as shown: without the lines both have at its ends
	parts:            Change_Parts,
	whole:            diff.Line_Hunk, // the lines staging, unstaging and reverting replace
	base_lo, base_hi: int,            // the bytes those take in the staged text
}


// The changes from HEAD's text to `now` through the staged one, in the
// context's allocator. The same text for `head` and `staged` is a file with
// nothing staged, or one HEAD doesn't have
changes_between :: proc(
	head, staged, now: ^buffer.Buffer,
	head_text, staged_text, now_text: []u8,
) -> []Change {
	first: []diff.Line_Hunk
	if head != staged {
		first, _, _ = diff.line_hunks(head_text, staged_text, context.temp_allocator)
	}
	second, _, _ := diff.line_hunks(staged_text, now_text, context.temp_allocator)

	composed := diff.compose(first, second, context.temp_allocator)
	out := make([]Change, len(composed))
	for h, i in composed {
		c := &out[i]
		c.lines, c.whole = h.lines, h.lines
		c.base_lo, c.base_hi = hunk_bytes(staged, h.mid_lo, h.mid_hi)
		if h.first do c.parts += {.Staged}
		if h.second do c.parts += {.Unstaged}
		if h.first && h.second {
			c.lines = without_same_ends(c.lines, head, now)
		}
	}
	return out
}


// A change's lines without those both texts have at its start and end: lines
// staged, then put back in the file. One that is only such lines stays whole,
// as what is staged would be committed
@(private = "file")
without_same_ends :: proc(h: diff.Line_Hunk, old, new: ^buffer.Buffer) -> diff.Line_Hunk {
	out := h
	for out.old_lo < out.old_hi && out.new_lo < out.new_hi {
		if buffer_line(old, out.old_lo) != buffer_line(new, out.new_lo) do break
		out.old_lo += 1
		out.new_lo += 1
	}
	for out.old_lo < out.old_hi && out.new_lo < out.new_hi {
		if buffer_line(old, out.old_hi - 1) != buffer_line(new, out.new_hi - 1) do break
		out.old_hi -= 1
		out.new_hi -= 1
	}

	nothing_left := out.old_lo == out.old_hi && out.new_lo == out.new_hi
	return nothing_left ? h : out
}
