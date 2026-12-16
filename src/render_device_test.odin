package editor

import "core:testing"
import "core:time"

// While no renderer can be made, one is tried at most every RETRY_EVERY however
// often frames come (input wakes them every few milliseconds), the lost
// renderer's driver alone until its time is up and at least the first time


// Steps through `span` a frame every `frame`, counting the tries; each try at
// least RETRY_EVERY after the one before
@(private = "file")
count_tries :: proc(
	t: ^testing.T,
	r: ^Retry,
	start: time.Tick,
	span, frame: time.Duration,
) -> (
	tries, alone: int,
) {
	last: time.Tick
	for at := time.Duration(0); at <= span; at += frame {
		now := time.tick_add(start, at)
		try, by_itself := retry_step(r, now)
		if !try do continue

		if tries > 0 {
			testing.expect(t, time.tick_diff(last, now) >= RETRY_EVERY, "tried too soon")
		}
		last = now
		tries += 1
		if by_itself do alone += 1
	}
	return
}


@(test)
test_retry_at_most_every_retry_every :: proc(t: ^testing.T) {
	start := time.tick_now()
	r := Retry{alone = time.tick_add(start, LOST_DRIVER_TIME), next_try = start}

	// Frames every 4 ms for 3 s: one try at once, then one per RETRY_EVERY
	tries, alone := count_tries(t, &r, start, 3 * time.Second, 4 * time.Millisecond)
	testing.expect_value(t, tries, 16)
	testing.expect_value(t, alone, 16)
}


@(test)
test_retry_alone_then_the_others :: proc(t: ^testing.T) {
	start := time.tick_now()
	r := Retry{alone = time.tick_add(start, LOST_DRIVER_TIME), next_try = start}

	// A frame every 250 ms (SDL's rate meanwhile) for 12 s: the lost driver
	// alone for LOST_DRIVER_TIME, then SDL's others
	tries, alone := count_tries(t, &r, start, 12 * time.Second, 250 * time.Millisecond)
	testing.expect_value(t, tries, 49)
	testing.expect_value(t, alone, 40)
}


@(test)
test_retry_alone_once_at_least :: proc(t: ^testing.T) {
	// Going back to a driver: it is tried once, then SDL's others
	start := time.tick_now()
	r := Retry{alone = start, next_try = start}

	try, alone := retry_step(&r, start)
	testing.expect(t, try && alone)

	try, alone = retry_step(&r, time.tick_add(start, RETRY_EVERY))
	testing.expect(t, try && !alone)
}
