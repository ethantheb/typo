package buffer

import "core:math/rand"
import "core:strings"
import "core:testing"

// Randomized tests against a naive reference: a plain byte array edited the
// same way. Run with: odin test src/buffer


@(private)
make_buffer :: proc(s: string) -> Buffer {
	b: Buffer
	buffer_init(&b, transmute([]u8)strings.clone(s))
	return b
}


@(private = "file")
check_lines :: proc(t: ^testing.T, b: ^Buffer, ref: string) {
	expected_lines := strings.count(ref, "\n") + 1
	testing.expect_value(t, line_count(b), expected_lines)

	// Each line's start and end
	start := 0
	for line in 0 ..< expected_lines {
		testing.expect_value(t, line_start(b, line), start)

		next := strings.index_byte(ref[start:], '\n')
		end := next < 0 ? len(ref) : start + next
		content_end := end

		// A '\r' is only part of the line ending when a '\n' follows it
		if next >= 0 && content_end > start && ref[content_end - 1] == '\r' {
			content_end -= 1
		}
		testing.expect_value(t, line_end(b, line), content_end)
		start = end + 1
	}

	// The line at each offset
	for offset in 0 ..= len(ref) {
		testing.expect_value(t, offset_to_line(b, offset), strings.count(ref[:offset], "\n"))
	}
}


@(private = "file")
random_text :: proc(n: int) -> string {
	alphabet := "ab\nc\r\n xyz"
	sb := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< n {
		strings.write_byte(&sb, alphabet[rand.int_max(len(alphabet))])
	}
	return strings.to_string(sb)
}


@(test)
test_basic_edits :: proc(t: ^testing.T) {
	b := make_buffer("hello\nworld")
	defer buffer_destroy(&b)

	sels := []Selection{{0, 0, -1}}
	begin(&b, .Other, 0, sels)
	replace(&b, 5, 0, ", there")
	replace(&b, 0, 1, "J")
	end(&b, sels)
	testing.expect_value(t, text(&b), "Jello, there\nworld")
	check_lines(t, &b, "Jello, there\nworld")

	_, ok := undo(&b)
	testing.expect(t, ok)
	testing.expect_value(t, text(&b), "hello\nworld")

	_, ok = redo(&b)
	testing.expect(t, ok)
	testing.expect_value(t, text(&b), "Jello, there\nworld")
}


@(test)
test_empty_buffer :: proc(t: ^testing.T) {
	b := make_buffer("")
	defer buffer_destroy(&b)

	testing.expect_value(t, length(&b), 0)
	testing.expect_value(t, line_count(&b), 1)
	testing.expect_value(t, line_start(&b, 0), 0)
	testing.expect_value(t, line_end(&b, 0), 0)

	begin(&b, .Typing, 0, {})
	replace(&b, 0, 0, "a\n")
	end(&b, {})
	check_lines(t, &b, "a\n")
}


@(test)
test_random_against_reference :: proc(t: ^testing.T) {
	rand.reset(1234)
	ref := make([dynamic]u8)
	defer delete(ref)
	append(&ref, random_text(200))

	b := make_buffer(string(ref[:]))
	defer buffer_destroy(&b)

	snapshots := make([dynamic]string)
	defer {
		for s in snapshots do delete(s)
		delete(snapshots)
	}
	append(&snapshots, strings.clone(string(ref[:])))

	// Random steps of a few edits each, made to the buffer and the reference. A
	// step whose edits all replace nothing with nothing isn't an undo step
	for step in 0 ..< 400 {
		begin(&b, .Other, u64(step) * 10 * COALESCE_NS, {})
		changed := false
		for _ in 0 ..< 1 + rand.int_max(3) {
			offset := rand.int_max(len(ref) + 1)
			remove := min(rand.int_max(8), len(ref) - offset)
			text := random_text(rand.int_max(6))
			replace(&b, offset, remove, text)
			remove_range_ref(&ref, offset, remove)
			inject_at(&ref, offset, ..transmute([]u8)text)
			if remove > 0 || len(text) > 0 {
				changed = true
			}
		}
		end(&b, {})
		if changed do append(&snapshots, strings.clone(string(ref[:])))

		testing.expect_value(t, text(&b), string(ref[:]))
		if step % 50 == 0 do check_lines(t, &b, string(ref[:]))
		free_all(context.temp_allocator)
	}
	check_lines(t, &b, string(ref[:]))

	// Undo everything, checking each intermediate state
	for i := len(snapshots) - 2; i >= 0; i -= 1 {
		_, ok := undo(&b)
		testing.expect(t, ok)
		testing.expect_value(t, text(&b), snapshots[i])
	}
	_, ok := undo(&b)
	testing.expect(t, !ok)

	// Then redo it all
	for i in 1 ..< len(snapshots) {
		redo(&b)
		testing.expect_value(t, text(&b), snapshots[i])
	}
	check_lines(t, &b, snapshots[len(snapshots) - 1])
}


// A step after an undo that changes nothing (Backspace at the start) keeps
// what can be redone; one that changes something drops it
@(test)
test_no_op_step_keeps_redo :: proc(t: ^testing.T) {
	b := make_buffer("")
	defer buffer_destroy(&b)

	type_char(&b, "a", 0)
	undo(&b)

	begin(&b, .Deleting, 1, {})
	replace(&b, 0, 0, "")
	end(&b, {})
	_, redone := redo(&b)
	testing.expect(t, redone)
	testing.expect_value(t, text(&b), "a")

	undo(&b)
	type_char(&b, "b", 2)
	_, redone = redo(&b)
	testing.expect(t, !redone)
	testing.expect_value(t, text(&b), "b")
}


@(test)
test_typing_coalesces :: proc(t: ^testing.T) {
	b := make_buffer("")
	defer buffer_destroy(&b)

	sel := []Selection{{0, 0, -1}}
	for c, i in "hello" {
		begin(&b, .Typing, u64(i), sel)
		replace(&b, i, 0, string([]u8{u8(c)}))
		sel[0] = {i + 1, i + 1, -1}
		end(&b, sel)
	}
	testing.expect_value(t, text(&b), "hello")

	// One undo step for the whole word, and one tree node for all of it
	testing.expect_value(t, len(b.history.groups), 1)
	testing.expect_value(t, len(b.nodes) - 1 - len(b.free), 1)

	undo(&b)
	testing.expect_value(t, text(&b), "")
}


// Types one character as a typing step, at time `now`
@(private = "file")
type_char :: proc(b: ^Buffer, c: string, now: u64) {
	at := length(b)
	sel := []Selection{{at, at, -1}}
	begin(b, .Typing, now, sel)
	replace(b, at, 0, c)
	sel[0] = {at + 1, at + 1, -1}
	end(b, sel)
}


// Typing while a write is under way doesn't merge into the text being written:
// once written, the buffer is still modified, and undo gets back to the saved
// text. A write whose text can't be reached again leaves nothing saved
@(test)
test_typing_during_a_write :: proc(t: ^testing.T) {
	b := make_buffer("")
	defer buffer_destroy(&b)

	// "ab" is written while "c" is typed, quick enough to coalesce otherwise
	type_char(&b, "a", 0)
	type_char(&b, "b", 1)
	begin_save(&b)
	type_char(&b, "c", 2)
	end_save(&b, true)
	testing.expect(t, is_modified(&b), "typed during the write")

	undo(&b)
	testing.expect_value(t, text(&b), "ab")
	testing.expect(t, !is_modified(&b), "back to the written text")

	// A failed write saves nothing
	redo(&b)
	begin_save(&b)
	end_save(&b, false)
	testing.expect(t, is_modified(&b), "the write failed")

	// Undo past the written text, then a new step: it is gone
	begin_save(&b)
	undo(&b)
	type_char(&b, "x", 10)
	end_save(&b, true)
	testing.expect(t, is_modified(&b), "the written text is unreachable")
	undo(&b)
	testing.expect(t, is_modified(&b), "and stays so")
}


@(test)
test_large_blocks :: proc(t: ^testing.T) {
	// Spans many newline-index blocks
	rand.reset(99)
	lines := strings.repeat("line of text\r\n", 20_000)
	b := make_buffer(lines)
	defer {
		buffer_destroy(&b)
		delete(lines)
	}

	testing.expect(t, b.crlf)
	testing.expect_value(t, line_count(&b), 20_001)
	testing.expect_value(t, line_start(&b, 12_345), 12_345 * 14)
	testing.expect_value(t, line_end(&b, 12_345), 12_345 * 14 + 12)
	testing.expect_value(t, offset_to_line(&b, 12_345 * 14 + 5), 12_345)

	begin(&b, .Other, 0, {})
	replace(&b, 100_000, 50_000, "X\n")
	end(&b, {})

	ref := strings.concatenate({lines[:100_000], "X\n", lines[150_000:]})
	defer delete(ref)
	testing.expect_value(t, text(&b), ref)
	testing.expect_value(t, line_count(&b), strings.count(ref, "\n") + 1)
	testing.expect_value(t, line_start(&b, 15_000), nth_line_start(ref, 15_000))
}


@(private = "file")
nth_line_start :: proc(s: string, n: int) -> int {
	if n == 0 do return 0

	count := 0
	for c, i in s {
		if c == '\n' {
			count += 1
			if count == n do return i + 1
		}
	}
	return len(s)
}


// Removes `count` bytes at `offset` of the reference text
@(private)
remove_range_ref :: proc(ref: ^[dynamic]u8, offset, count: int) {
	copy(ref[offset:], ref[offset + count:])
	resize(ref, len(ref) - count)
}


@(private = "file")
ref_point :: proc(s: string, offset: int) -> Point {
	row := strings.count(s[:offset], "\n")
	line_start := strings.last_index_byte(s[:offset], '\n') + 1
	return {row, offset - line_start}
}


// Every edit, undo and redo reports a Change that transforms the previous
// contents into the new ones, with correct row/column points
@(test)
test_change_log :: proc(t: ^testing.T) {
	rand.reset(777)
	b := make_buffer(random_text(300))
	defer buffer_destroy(&b)
	prev := strings.clone(text(&b))
	defer delete(prev)

	for step in 0 ..< 300 {
		// A random undo, redo or edit
		switch rand.int_max(4) {
		case 0:
			undo(&b)
		case 1:
			redo(&b)
		case:
			n := length(&b)
			offset := rand.int_max(n + 1)
			begin(&b, .Other, u64(step) * 10 * COALESCE_NS, {})
			remove := min(rand.int_max(10), n - offset)
			replace(&b, offset, remove, random_text(rand.int_max(8)))
			end(&b, {})
		}

		// Its change, applied to the previous contents, gives the new ones
		cur := text(&b)
		changes := take_changes(&b)
		if cur == prev {
			testing.expect(t, len(changes) <= 1)
		} else if testing.expect_value(t, len(changes), 1) {
			c := changes[0]
			parts := []string {
				prev[:c.offset],
				cur[c.offset:][:c.new_len],
				prev[c.offset + c.old_len:],
			}
			rebuilt := strings.concatenate(parts, context.temp_allocator)
			testing.expect_value(t, rebuilt, cur)
			testing.expect_value(t, c.start, ref_point(prev, c.offset))
			testing.expect_value(t, c.old_end, ref_point(prev, c.offset + c.old_len))
			testing.expect_value(t, c.new_end, ref_point(cur, c.offset + c.new_len))
		}

		delete(prev)
		prev = strings.clone(cur)
		free_all(context.temp_allocator)
	}
}


// point_at looks for a line's start a little before the offset first: right on
// lines shorter and longer than that, whole and cut into pieces by edits
@(test)
test_points_on_long_lines :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.temp_allocator)
	for length in ([]int{0, 1, 254, 255, 256, 257, 258, 3000, 0, 5}) {
		for i in 0 ..< length do strings.write_byte(&sb, 'a' + u8(i % 26))
		strings.write_byte(&sb, '\n')
	}
	b := make_buffer(strings.to_string(sb))
	defer buffer_destroy(&b)

	for cut in ([]int{-1, 1, 300, 2000, 520, 2001}) {
		if cut >= 0 {
			begin(&b, .Other, 0, {})
			replace(&b, cut, 1, "xy")
			end(&b, {})
		}

		whole := text(&b)
		wrong := 0
		for offset in 0 ..= len(whole) {
			if point_at(&b, offset) != ref_point(whole, offset) do wrong += 1
		}
		testing.expect_value(t, wrong, 0)
	}
}


@(test)
test_chunk_at :: proc(t: ^testing.T) {
	rand.reset(4242)
	b := make_buffer(random_text(500))
	defer buffer_destroy(&b)

	begin(&b, .Other, 0, {})
	for _ in 0 ..< 50 {
		n := length(&b)
		offset := rand.int_max(n + 1)
		remove := min(rand.int_max(5), n - offset)
		replace(&b, offset, remove, random_text(rand.int_max(6)))
	}
	end(&b, {})

	// The chunks, one after another, make the whole document
	sb := strings.builder_make(context.temp_allocator)
	for offset := 0; offset < length(&b); {
		chunk := chunk_at(&b, offset)
		testing.expect(t, len(chunk) > 0)
		strings.write_bytes(&sb, chunk)
		offset += len(chunk)
	}
	testing.expect_value(t, strings.to_string(sb), text(&b))
	testing.expect_value(t, len(chunk_at(&b, length(&b))), 0)

	// Starting mid-piece returns the rest of that piece
	whole := text(&b)
	for offset in 0 ..< length(&b) {
		chunk := chunk_at(&b, offset)
		testing.expect_value(t, string(chunk), whole[offset:][:len(chunk)])
	}
}


// An untracked replace changes the text and line index but records nothing
@(test)
test_replace_untracked :: proc(t: ^testing.T) {
	b := make_buffer("one\ntwo\nthree")
	defer buffer_destroy(&b)

	replace_untracked(&b, 2, 3, "e and\nt")
	testing.expect_value(t, text(&b), "one and\ntwo\nthree")
	testing.expect_value(t, line_count(&b), 3)
	testing.expect_value(t, line_start(&b, 2), 12)

	replace_untracked(&b, 0, length(&b), "")
	testing.expect_value(t, text(&b), "")
	testing.expect_value(t, len(b.changes), 0)
	testing.expect_value(t, len(b.history.groups), 0)
}
