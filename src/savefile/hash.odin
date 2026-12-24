package savefile

import "core:hash/xxhash"

// The hash of a text in pieces (XXH3, 64 bits), the same however it is cut up and
// the same as of all of it at once (xxhash.XXH3_64_default).
//
// core:hash/xxhash's own streaming isn't: after a piece of more than its buffer
// that leaves less than a stripe waiting, the end of the buffer should hold the
// bytes before those, and has the piece's first instead (XXH3_update's `tail`).
// hash_add puts them there


Hasher :: ^xxhash.XXH3_state

@(private = "file")
STRIPE :: xxhash.XXH_STRIPE_LEN


// A new hash (temp)
hash_begin :: proc() -> Hasher {
	state, _ := xxhash.XXH3_create_state(context.temp_allocator)
	return state
}


hash_add :: proc(state: Hasher, bytes: []u8) {
	if len(bytes) == 0 do return // refused
	xxhash.XXH3_64_update(state, bytes)

	waiting := int(state.buffered_size)
	if len(bytes) > len(state.buffer) && waiting < STRIPE {
		end := len(bytes) - waiting
		copy(state.buffer[len(state.buffer) - STRIPE:], bytes[end - STRIPE:end])
	}
}


hash_end :: proc(state: Hasher) -> u64 {
	return xxhash.XXH3_64_digest(state)
}
