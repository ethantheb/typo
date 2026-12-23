package diff

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"


@(private = "file")
hunks_of :: proc(a, b: string) -> []Line_Hunk {
	hunks, _, _ := line_hunks(transmute([]u8)a, transmute([]u8)b, context.temp_allocator)
	return hunks
}


@(private = "file")
composed :: proc(a, b, c: string) -> []Composed_Hunk {
	return compose(hunks_of(a, b), hunks_of(b, c), context.temp_allocator)
}


@(test)
test_compose_says_who_changed_what :: proc(t: ^testing.T) {
	// Line 1 changed by the first, line 3 by the second, a line added by the
	// second at the end
	h := composed("a\nb\nc\nd\ne\n", "a\nB\nc\nd\ne\n", "a\nB\nc\nD\ne\nf\n")
	testing.expect_value(t, len(h), 3)
	if len(h) != 3 do return
	testing.expect_value(t, h[0], Composed_Hunk{{1, 2, 1, 2}, 1, 2, true, false})
	testing.expect_value(t, h[1], Composed_Hunk{{3, 4, 3, 4}, 3, 4, false, true})
	testing.expect_value(t, h[2], Composed_Hunk{{5, 5, 5, 6}, 5, 5, false, true})

	// Both at the same line, and lines the first added moving the second's
	h = composed("a\nb\nc\n", "new\na\nB\nc\n", "new\na\nBB\nc\n")
	testing.expect_value(t, len(h), 2)
	if len(h) != 2 do return
	testing.expect_value(t, h[0], Composed_Hunk{{0, 0, 0, 1}, 0, 1, true, false})
	testing.expect_value(t, h[1], Composed_Hunk{{1, 2, 2, 3}, 2, 3, true, true})

	testing.expect_value(t, len(composed("a\n", "a\n", "a\n")), 0)
}


// Whatever the three texts, the lines outside the changes are the same in all
// of them, and the changes are in order with a line between them
@(test)
test_compose_random :: proc(t: ^testing.T) {
	rand.reset(7)
	for _ in 0 ..< 2000 {
		texts: [3][dynamic]string
		for &lines in texts do lines.allocator = context.temp_allocator
		for i in 0 ..< rand.int_max(12) {
			append(&texts[0], fmt.tprintf("%d\n", i % 5))
		}
		for k in 1 ..< 3 {
			for line in texts[k - 1] {
				switch rand.int_max(6) {
				case 0: // removed
				case 1: append(&texts[k], "x\n")
				case 2: append(&texts[k], line, "y\n")
				case:   append(&texts[k], line)
				}
			}
		}

		joined: [3]string
		for &lines, k in texts {
			joined[k] = strings.concatenate(lines[:], context.temp_allocator)
		}
		end := Composed_Hunk {
			lines  = {len(texts[0]), 0, len(texts[2]), 0},
			mid_lo = len(texts[1]),
		}

		at: Composed_Hunk
		hunks := composed(joined[0], joined[1], joined[2])
		for k in 0 ..= len(hunks) {
			h := k < len(hunks) ? hunks[k] : end
			same := h.old_lo - at.old_hi
			ok := same >= (k == 0 || k == len(hunks) ? 0 : 1)
			ok &= h.mid_lo - at.mid_hi == same && h.new_lo - at.new_hi == same
			for i in 0 ..< (ok ? same : 0) {
				line := texts[0][at.old_hi + i]
				ok &= texts[1][at.mid_hi + i] == line && texts[2][at.new_hi + i] == line
			}
			testing.expectf(t, ok, "%q, %q, %q: %v", joined[0], joined[1], joined[2], hunks)
			if !ok do return
			at = h
		}
		free_all(context.temp_allocator)
	}
}
