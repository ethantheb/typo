package savefile

import "core:hash/xxhash"
import "core:testing"


// The hash of a text stays the same with another compiler's core library: copies
// and records are read by typos built with others. In pieces that core's own
// streaming got wrong once
@(test)
test_hash_stays :: proc(t: ^testing.T) {
	text := make([]u8, (1 << 20) + 10)
	defer delete(text)
	for &b, i in text do b = u8('a' + (i * 7) % 26)

	Case :: struct {
		length: int,
		hash:   u64,
	}
	cases := []Case {
		{0, 0x2d06800538d394c2},
		{1, 0xe6c632b61e964e1f},
		{200, 0x7d75d81144c52f0d},
		{1034, 0x6e31d3e86660b8b2},
		{len(text), 0x342b181b296847ca},
	}
	for c in cases {
		state := hash_begin()
		hash_add(state, text[:c.length])
		testing.expect_value(t, hash_end(state), c.hash)
	}
	free_all(context.temp_allocator)
}


// A text's hash is the same in pieces of any size as of all of it at once, as
// what a save wrote is compared with what is read back
@(test)
test_hash_in_pieces :: proc(t: ^testing.T) {
	text := make([]u8, 3000)
	defer delete(text)
	for &b, i in text do b = u8(i * 7 + i / 256)

	for n in 1 ..= len(text) {
		whole := xxhash.XXH3_64_default(text[:n])
		for piece in ([]int{100, 256, 257, 300, 1000, 1500, len(text)}) {
			state := hash_begin()
			for at := 0; at < n; at += piece {
				hash_add(state, text[at:min(at + piece, n)])
			}
			testing.expectf(t, hash_end(state) == whole, "%d bytes by %d", n, piece)
		}
		free_all(context.temp_allocator)
	}
}
