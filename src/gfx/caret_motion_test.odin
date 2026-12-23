package gfx

import "core:math"
import "core:math/rand"
import "core:testing"
import "core:time"

import sdl "../../vendor/sdl3"

// The caret motion: its springs, the corners' lengths (rising with the
// strength), and the rules for when a caret moves, follows the view or its
// box, jumps, travels to another owner, or where it is clipped; the batched
// shape


// --- The springs -------------------------------------------------------------------

// A corner gets to its place without passing it, and is exactly there once
// it settles
@(test)
test_caret_spring_settles :: proc(t: ^testing.T) {
	c := Corner{offset = {120, -40}, length = CARET_TRAIL}
	last := c.offset

	frames := 0
	for c.offset != {} && frames < 240 {
		spring_step(&c, 1.0 / 60)
		frames += 1

		for axis in 0 ..< 2 {
			same_side := c.offset[axis] * last[axis] >= 0
			closer := abs(c.offset[axis]) <= abs(last[axis])
			testing.expectf(t, same_side && closer, "frame %d: %v after %v", frames, c.offset, last)
		}
		last = c.offset
	}

	testing.expect_value(t, c.offset, [2]f32{})
	testing.expect_value(t, c.speed, [2]f32{})
	testing.expectf(t, frames <= 45, "took %d frames to settle", frames)
}


// A corner is where it would be after the same time at any frame rate
@(test)
test_caret_spring_frame_rate :: proc(t: ^testing.T) {
	rates := [?]int{30, 50, 60, 120, 240}
	at: [len(rates)][2]f32
	for rate, i in rates {
		c := Corner{offset = {300, -90}, length = 0.15}
		for _ in 0 ..< rate / 10 do spring_step(&c, 1 / f32(rate))
		at[i] = c.offset
	}

	for rate, i in rates {
		gap := at[i] - at[0]
		same := abs(gap.x) < 0.05 && abs(gap.y) < 0.05
		testing.expectf(t, same, "%d fps: %v, %v", rate, at[i], at[0])
	}
	testing.expectf(t, at[0].x > 10 && at[0].x < 300, "after 0.1 s: %v", at[0])
}


// A corner sent elsewhere while moving keeps its speed, unless that would
// carry it past its new place
@(test)
test_caret_retarget_no_overshoot :: proc(t: ^testing.T) {
	// Fast toward the place: it would pass it
	c := Corner{speed = {-5000, 0}}
	retarget(&c, {50, 0}, 0.2)
	for _ in 0 ..< 60 {
		spring_step(&c, 1.0 / 120)
		testing.expectf(t, c.offset.x >= 0, "passed its place: %v", c.offset)
	}

	// Away from the place: kept, and still no overshoot
	c = Corner{speed = {800, 0}}
	retarget(&c, {50, 0}, 0.2)
	testing.expect_value(t, c.speed.x, f32(800))
	for _ in 0 ..< 120 {
		spring_step(&c, 1.0 / 120)
		testing.expectf(t, c.offset.x >= 0, "passed its place: %v", c.offset)
	}
	testing.expect_value(t, c.offset, [2]f32{})
}


// At the subtle end every corner takes as long (no stretch); at full strength
// the corners leading the move get there at once and the trailing ones last
@(test)
test_caret_corner_lengths :: proc(t: ^testing.T) {
	box := Rect{0, 0, 2, 20}
	right := [2]f32{400, 0}

	subtle := corner_lengths(right, box, .Long, 0)
	for l in subtle do testing.expect_value(t, l, f32(CARET_SLIDE))

	// Top left, top right, bottom right, bottom left: right and down leads
	full := corner_lengths(right, box, .Long, 1)
	testing.expect_value(t, full[1], f32(0))
	testing.expect_value(t, full[2], f32(0))
	testing.expect_value(t, full[0], f32(CARET_TRAIL))
	testing.expect_value(t, full[3], f32(CARET_TRAIL))

	down_right := corner_lengths({300, 300}, {0, 0, 20, 20}, .Long, 0.5)
	testing.expect(t, down_right[2] < down_right[1] && down_right[1] < down_right[0])
	testing.expect_value(t, down_right[1], down_right[3])

	// A short move keeps the shape; typing's leading corners are there at
	// once, its trailing ones a long move's; travel is still at the subtle end
	for s in ([]f32{0, 0.5, 1}) {
		short := corner_lengths({16, 0}, box, .Short, s)
		for l in short do testing.expect_value(t, l, f32(CARET_SLIDE))

		trailing := math.lerp(f32(CARET_SLIDE), CARET_TRAIL, s)
		typed := corner_lengths({16, 0}, box, .Typed, s)
		testing.expect_value(t, typed[1], f32(0))
		testing.expect_value(t, typed[2], f32(0))
		testing.expect_value(t, typed[0], trailing)
		testing.expect_value(t, typed[3], trailing)

		// Backspace: the left corners lead
		back := corner_lengths({-16, 0}, box, .Typed, s)
		testing.expect_value(t, back[0], f32(0))
		testing.expect_value(t, back[3], f32(0))
		testing.expect_value(t, back[1], trailing)

		// Enter at a long line's end: the left edge is there at once
		enter := corner_lengths({-400, 20}, box, .Typed, s)
		testing.expect_value(t, enter[0], f32(0))
		testing.expect_value(t, enter[3], f32(0))
		testing.expect_value(t, enter[1], trailing)
	}
	for l in corner_lengths(right, box, .Travel, 0) do testing.expect_value(t, l, f32(0))
}


// No kind of move gets quicker or less stretched as the strength rises;
// typing's leading corners are there at once at any strength, and its trail
// is never shorter than a slide
@(test)
test_caret_lengths_rise :: proc(t: ^testing.T) {
	box := Rect{0, 0, 2, 20}
	dirs := [][2]f32{{8, 0}, {-400, 0}, {0, 300}, {300, -300}, {-50, 700}}

	for move in Move {
		for dir in dirs {
			last_time, last_stretch: f32
			for step in 0 ..= 20 {
				s := f32(step) / 20
				lengths := corner_lengths(dir, box, move, s)
				hi := max(lengths[0], lengths[1], lengths[2], lengths[3])
				lo := min(lengths[0], lengths[1], lengths[2], lengths[3])

				rises := hi >= last_time - 1e-6 && hi - lo >= last_stretch - 1e-6
				testing.expectf(t, rises, "%v %v at %.2f: %v", move, dir, s, lengths)
				if move == .Typed {
					testing.expectf(t, lo == 0, "typing's front at %.2f takes %v", s, lo)
					testing.expectf(t, hi >= CARET_SLIDE, "typing's trail at %.2f is %v", s, hi)
				}
				last_time, last_stretch = hi, hi - lo
			}
		}
	}
}


// --- Carets --------------------------------------------------------------------

@(private = "file")
Step :: struct {
	strength: f32,
	dt:       f32,
	input:    Caret_Input,
}


// A frame drawing one owner's carets: whether each moves
@(private = "file")
frame :: proc(
	o: Caret_Owner,
	carets: []Caret,
	step := Step{strength = 1, dt = 1.0 / 60},
) -> (
	moving: [4]bool,
	still_moving: bool,
) {
	carets_frame_begin(true, step.strength, step.dt, step.input)
	if o.id != 0 {
		carets_begin(o)
		for c, i in carets {
			c := c
			c.index = i
			moving[i] = caret_moves(c)
		}
		carets_end()
	}
	return moving, carets_frame_end()
}


@(private = "file")
bar :: proc(at: int, x, y: f32) -> Caret {
	box, radius := caret_bar(x, y, 20, 1)
	return {at = at, box = box, radius = radius}
}


@(private = "file")
keys_owner :: proc(id: u64, count := 1) -> Caret_Owner {
	return {id = id, keys = true, count = count, cell = 8}
}


@(private = "file")
drawn :: proc(index: int) -> [4][2]f32 {
	return drawn_corners(motion.carets[index])
}


// A caret moved in its text goes there over some frames, inside the box its
// two places make, and ends exactly there
@(test)
test_caret_moves_and_settles :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	moving, _ := frame(o, {bar(0, 100, 40)})
	testing.expect(t, !moving[0], "a new caret is drawn in place")

	frames := 0
	to := bar(500, 600, 400)
	for {
		moving, still := frame(o, {to})
		testing.expect_value(t, still, moving[0])
		if !moving[0] do break

		frames += 1
		for p in drawn(0) {
			inside := p.x >= 100 - 0.01 && p.x <= 602.01 && p.y >= 41 - 0.01 && p.y <= 419.01
			testing.expectf(t, inside, "frame %d: corner %v outside the move", frames, p)
		}
		if frames > 120 do break
	}
	testing.expectf(t, frames > 3 && frames <= 60, "moved for %d frames", frames)
	testing.expect_value(t, drawn(0), box_corners(to.box))
}


// A caret whose place in the text stays goes with the view at once
@(test)
test_caret_follows_view :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	frame(o, {bar(7, 100, 300)})
	moving, still := frame(o, {bar(7, 100, 40)})
	testing.expect(t, !moving[0] && !still, "scrolling moved the caret")

	// Moving while scrolled: from where it was drawn
	frame(o, {bar(7, 100, 40)})
	moving, _ = frame(o, {bar(9, 116, 60)})
	testing.expect(t, moving[0])
}


// A caret jumps when its text is laid out anew while it rests, its count
// changes, the owner says so or its text changes from elsewhere, and doesn't
// move without the keys
@(test)
test_caret_snaps :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)})
	o.layout = 2
	moving, _ := frame(o, {bar(40, 400, 300)})
	testing.expect(t, !moving[0], "a new layout animated")

	// Edits: typing's and a command's move it, others' put it in place
	o.version = 1
	typed := Step{strength = 1, dt = 1.0 / 60, input = .Typed}
	moving, _ = frame(o, {bar(41, 408, 300)}, typed)
	testing.expect(t, moving[0], "typing didn't animate")
	for _ in 0 ..< 30 do frame(o, {bar(41, 408, 300)})

	o.version = 2
	command := Step{strength = 1, dt = 1.0 / 60, input = .Command}
	moving, _ = frame(o, {bar(90, 100, 500)}, command)
	testing.expect(t, moving[0], "a command's edit didn't animate")
	for _ in 0 ..< 60 do frame(o, {bar(90, 100, 500)})

	o.version = 3
	moving, _ = frame(o, {bar(20, 200, 60)})
	testing.expect(t, !moving[0], "an edit from elsewhere animated")

	two := o
	two.count = 2
	moving, _ = frame(two, {bar(25, 300, 40), bar(10, 180, 40)})
	testing.expect(t, !moving[0] && !moving[1], "a new caret count animated")

	snap := o
	snap.snap = true
	frame(snap, {bar(0, 100, 40)})
	moving, _ = frame(snap, {bar(90, 300, 340)})
	testing.expect(t, !moving[0], "a snap animated")

	away := o
	away.keys = false
	moving, _ = frame(away, {bar(5, 500, 40)})
	testing.expect(t, !moving[0], "a caret without the keys animated")
	moving, _ = frame(o, {bar(6, 100, 400)})
	testing.expect(t, !moving[0], "a caret came back from where it was before")

	// Off: drawn in place, and nothing kept
	carets_frame_begin(false, 1, 1.0 / 60)
	carets_begin(o)
	testing.expect(t, !caret_moves(bar(7, 50, 50)))
	carets_end()
	testing.expect(t, !carets_frame_end())
	testing.expect_value(t, len(motion.carets), 0)
}


// Several carets move by index
@(test)
test_caret_several :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1, 2)
	frame(o, {bar(0, 100, 40), bar(10, 100, 60)})
	moving, _ := frame(o, {bar(0, 100, 40), bar(30, 260, 60)})
	testing.expect(t, !moving[0] && moving[1])
}


// The keys' caret travels to another owner from where it was drawn the frame
// before, unless that is gone; at the subtle end it doesn't
@(test)
test_caret_travels :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	editor := keys_owner(1)
	field := keys_owner(2)
	frame(editor, {bar(3, 300, 500)})
	moving, still := frame(field, {bar(0, 200, 60)})
	testing.expect(t, moving[0] && still, "the caret didn't travel")
	testing.expect(t, motion.carets[0].travel)
	start := drawn(0)
	testing.expectf(t, start[3].y > 100, "it started at %v", start)

	// Back, and settled
	frame(editor, {bar(3, 300, 500)})
	for _ in 0 ..< 60 do frame(editor, {bar(3, 300, 500)})
	moving, still = frame(editor, {bar(3, 300, 500)})
	testing.expect(t, !moving[0] && !still)

	// Frames without a caret between (a pane loading): it still travels
	frame({}, {})
	moving, _ = frame(field, {bar(0, 200, 60)})
	testing.expect(t, moving[0], "the caret didn't travel over a frame without carets")
	for _ in 0 ..< 60 do frame(field, {bar(0, 200, 60)})

	// Drawn a while ago: it is just there
	frame(editor, {bar(3, 300, 500)})
	frame({}, {})
	motion.last.seen = time.tick_add(time.tick_now(), -2 * CARET_TRAVEL_GAP)
	moving, _ = frame(field, {bar(0, 200, 60)})
	testing.expect(t, !moving[0], "the caret came from a stale place")

	subtle := Step{strength = 0, dt = 1.0 / 60}
	frame(editor, {bar(3, 300, 500)}, subtle)
	moving, _ = frame(field, {bar(0, 200, 60)}, subtle)
	testing.expect(t, !moving[0], "the caret travelled at the subtle end")
}


// At the subtle end moves slide without stretching
@(test)
test_caret_subtle :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	subtle := Step{strength = 0, dt = 1.0 / 60}
	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)}, subtle)

	to := bar(200, 400, 340)
	moving, _ := frame(o, {to}, subtle)
	testing.expect(t, moving[0])
	for frames := 0; moving[0] && frames < 60; frames += 1 {
		p := drawn(0)
		testing.expectf(t, abs(p[1].x - p[0].x - to.box.w) < 0.01, "stretched: %v", p)
		testing.expectf(t, abs(p[3].y - p[0].y - to.box.h) < 0.01, "stretched: %v", p)
		moving, _ = frame(o, {to}, subtle)
	}
	testing.expect(t, !moving[0], "it didn't settle")
}


// Typing at any strength: the caret's front is where the text ends in the
// frame of the key, never behind it, and a smear trails behind on its row,
// never ahead of the front; the smear grows with the strength
@(test)
test_caret_typing :: proc(t: ^testing.T) {
	smears: [3]f32
	for s, run in ([]f32{0, 0.3, 1}) {
		smears[run] = type_and_watch(t, s)
	}

	testing.expectf(t, smears[0] > 1, "no smear at the subtle end: %v", smears)
	rises := smears[0] < smears[1] && smears[1] < smears[2]
	testing.expectf(t, rises, "the smear doesn't grow with the strength: %v", smears)
}


// Types ten characters, a key every fourth frame, then four Backspaces;
// returns the most the caret's back trailed
@(private = "file")
type_and_watch :: proc(t: ^testing.T, s: f32) -> (smear: f32) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)}, {strength = s, dt = 1.0 / 60})

	at := 0
	for key in 0 ..< 14 {
		forward := key < 10
		at += forward ? 1 : -1
		o.version += 1
		to := bar(at, 100 + 8 * f32(at), 40)
		place := box_corners(to.box)

		for step in 0 ..< 4 {
			input := step == 0 ? Caret_Input.Typed : .None
			frame(o, {to}, {strength = s, dt = 1.0 / 60, input = input})
			p := drawn(0)

			// The front is there; the back trails it on the row, a few cells at most
			front := forward ? [2]int{1, 2} : [2]int{0, 3}
			back := forward ? [2]int{0, 3} : [2]int{1, 2}
			for i in front {
				testing.expectf(t, p[i] == place[i], "%.1f key %d: front %v", s, key, p)
			}
			for i in back {
				trail := forward ? place[i].x - p[i].x : p[i].x - place[i].x
				ok := trail >= -0.01 && trail <= 8 * 4 + 0.01 && p[i].y == place[i].y
				testing.expectf(t, ok, "%.1f key %d: back %v", s, key, p)
				smear = max(smear, trail)
			}
		}
	}

	// Then it settles
	to := bar(at, 100 + 8 * f32(at), 40)
	frames := 0
	for frames <= 30 {
		moving, _ := frame(o, {to}, {strength = s, dt = 1.0 / 60})
		if !moving[0] do break
		frames += 1
	}
	testing.expectf(t, frames <= 30, "%.1f: it didn't settle", s)
	testing.expect_value(t, drawn(0), box_corners(to.box))
	return
}


// A caret out of view (a jump the view follows) moves from where it was seen,
// unless that was a while ago
@(test)
test_caret_unseen :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	// Moved out of view, the view following
	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)})
	o.at = 900
	frame(o, {})
	moving, _ := frame(o, {bar(900, 100, 600)})
	testing.expect(t, moving[0], "a caret coming into view didn't move")

	// Another caret (the owner gives only the primary's place) moved while
	// out of view a while: in its place. Within the while it moves
	two := keys_owner(1, 2)
	frame(two, {bar(0, 100, 40), bar(10, 100, 600)})
	frame(two, {bar(0, 100, 40)})
	moving, _ = frame(two, {bar(0, 100, 40), bar(30, 300, 600)})
	testing.expect(t, moving[1], "another caret coming into view didn't move")

	for _ in 0 ..< 60 do frame(two, {bar(0, 100, 40), bar(30, 300, 600)})
	frame(two, {bar(0, 100, 40)})
	motion.carets[1].seen = time.tick_add(time.tick_now(), -2 * CARET_UNSEEN)
	moving, _ = frame(two, {bar(0, 100, 40), bar(50, 100, 640)})
	testing.expect(t, !moving[1], "a caret came from where it was seen long ago")

	// Scrolled out of view, then moved (a press in view): in its place
	frame(o, {})
	frame(o, {})
	o.at = 7
	moving, _ = frame(o, {bar(7, 300, 200)})
	testing.expect(t, !moving[0], "a caret moved out of view came from where it was seen")
}


// A caret on its way goes on with its owner's box when it moves (a pane
// maximized), in the box; one travelling from another owner stays where it
// is on screen
@(test)
test_caret_follows_box :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)})
	frame(o, {bar(500, 300, 400)})
	before := drawn(0)

	// The box moves right and down as the caret moves on a line: the
	// caret's motion with it
	shift := [2]f32{250, 30}
	o.origin = shift
	moving, _ := frame(o, {bar(530, 308 + shift.x, 420 + shift.y)})
	testing.expect(t, moving[0], "moving the box ended the move")
	after := drawn(0)
	for p, i in before {
		gap := after[i] - (p + shift)
		testing.expectf(t, abs(gap.x) < 60 && abs(gap.y) < 60, "corner %d: %v, %v", i, p, after[i])
	}

	// Travelling here: its trailing corner where it is on screen (the
	// leading ones are at their place at once at full strength)
	for _ in 0 ..< 60 do frame(o, {bar(530, 308 + shift.x, 420 + shift.y)})
	field := keys_owner(2)
	frame(field, {bar(0, 200, 60)})
	from := drawn(0)
	field.origin = {-400, 0}
	moving, _ = frame(field, {bar(0, -200, 60)})
	testing.expect(t, moving[0], "moving the box ended the travel")
	trailing := 2 // bottom right, going up and left
	gap := drawn(0)[trailing] - from[trailing]
	testing.expectf(t, abs(gap.x) < 100, "it left with the box: %v, %v", from, drawn(0))
}


// Text laid out anew (a zoom) while a caret moves: it goes on from where it is
// drawn rather than jump to its place
@(test)
test_caret_reflow_goes_on :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()

	o := keys_owner(1)
	frame(o, {bar(0, 100, 40)})
	frame(o, {bar(500, 300, 400)})
	frame(o, {bar(500, 300, 400)})
	before := drawn(0)

	o.layout = 9
	moving, _ := frame(o, {bar(500, 340, 460)})
	testing.expect(t, moving[0], "a new layout ended the move")
	after := drawn(0)
	gap := after[0] - before[0]
	testing.expectf(t, abs(gap.x) < 60 && abs(gap.y) < 60, "it jumped: %v, %v", before, after)

	for _ in 0 ..< 60 do frame(o, {bar(500, 340, 460)})
	testing.expect_value(t, drawn(0), box_corners(bar(500, 340, 460).box))
}


// A caret travelling into an owner is drawn as that owner's layer ends, over
// all of it, in the fade the owner was drawn in
@(test)
test_caret_travel_at_layer_end :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()
	begin_frame()
	defer begin_frame()

	editor := keys_owner(1)
	field := keys_owner(2)
	frame(editor, {bar(0, 300, 500)})

	// Fed in the field, fading in toward black at half
	carets_frame_begin(true, 1, 1.0 / 60)
	push_overlay({0, 0, 0, 128})
	carets_begin(field)
	white := bar(0, 200, 60)
	white.color = {255, 255, 255, 255}
	moving := caret_moves(white)
	carets_end()
	pop_overlay()

	testing.expect(t, moving && motion.carets[0].travel, "the caret didn't travel")
	testing.expect(t, len(motion.travel.indices) > 0, "not kept for the layer's end")
	if len(motion.travel.verts) > 1 {
		solid := motion.travel.verts[1].color
		testing.expectf(t, abs(solid.r - 0.5) < 0.02, "not in the field's fade: %v", solid)
	}

	// The layer ends: drawn
	carets_layer_end()
	testing.expect(t, len(motion.travel.indices) == 0, "not drawn as the layer ended")
	carets_frame_end()
}


// A moving caret is drawn in the clip it was fed in, within its owner's: a
// code block scrolled sideways keeps it
@(test)
test_caret_feed_clip :: proc(t: ^testing.T) {
	carets_destroy()
	defer carets_destroy()
	begin_frame()
	defer begin_frame()

	o := keys_owner(1)
	o.clip = {0, 0, 800, 600}
	frame(o, {bar(0, 100, 40)})

	carets_frame_begin(true, 1, 1.0 / 60)
	carets_begin(o)
	push_clip({50, 30, 200, 20}) // the code block
	moving := caret_moves(bar(40, 220, 32))
	pop_clip()
	carets_end()
	carets_frame_end()

	testing.expect(t, moving)
	testing.expect_value(t, motion.carets[0].clip, sdl.Rect{50, 30, 200, 20})
}


// --- The shape -----------------------------------------------------------------

// The hull goes clockwise on screen from its top left, without repeated
// points or points on its edges
@(test)
test_convex_hull :: proc(t: ^testing.T) {
	square := [][2]f32{{10, 10}, {0, 10}, {5, 5}, {0, 0}, {10, 0}, {5, 0}}
	hull, n := convex_hull(square)
	testing.expect_value(t, n, 4)
	want := [4][2]f32{{0, 0}, {10, 0}, {10, 10}, {0, 10}}
	for p, i in want do testing.expect_value(t, hull[i], p)

	line := [][2]f32{{1, 1}, {1, 9}, {1, 1}, {1, 5}}
	_, n = convex_hull(line)
	testing.expect_value(t, n, 2)

	point := [][2]f32{{3, 4}, {3, 4}, {3, 4}, {3, 4}}
	hull, n = convex_hull(point)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, hull[0], [2]f32{3, 4})
}


// A hull's ring goes around it at its radius, closed: a point's is a circle,
// a box's its rounded corners
@(test)
test_hull_batch :: proc(t: ^testing.T) {
	b: Hull_Batch
	defer hull_batch_destroy(&b)

	hull_batch_add(&b, {{50, 50}}, 4, {255, 255, 255, 255})
	ring := b.verts[1:]
	testing.expectf(t, len(ring) >= 2 * (4 * 2 + 1), "a circle of %d points", len(ring) / 2)
	for v, j in ring {
		d := [2]f32{v.position.x - 50, v.position.y - 50}
		want: f32 = j % 2 == 0 ? 3.5 : 4.5
		got := math.sqrt(d.x * d.x + d.y * d.y)
		testing.expectf(t, abs(got - want) < 0.01, "point %d at %v from the centre", j, got)
	}
	first, last := ring[0].position, ring[len(ring) - 2].position
	closed := abs(first.x - last.x) < 0.01 && abs(first.y - last.y) < 0.01
	testing.expectf(t, closed, "open: %v, %v", first, last)

	// Each shape's indices are its own, after the first's
	n := len(b.verts)
	first_indices := len(b.indices)
	hull_batch_add(&b, {{0, 0}, {20, 0}, {20, 10}, {0, 10}}, 2, {255, 255, 255, 255})
	for i in b.indices[first_indices:] {
		testing.expect(t, int(i) >= n && int(i) < len(b.verts))
	}
	for v in b.verts[n + 1:] {
		p := v.position
		inside := p.x >= -2.51 && p.x <= 22.51 && p.y >= -2.51 && p.y <= 12.51
		testing.expectf(t, inside, "a point outside the rounded box: %v", p)
	}
}


// Any shape a moving caret stretches to, slivers and folded ones too, takes no
// more room than it is given, and each point written is on its hull's edge
@(test)
test_hull_batch_any_shape :: proc(t: ^testing.T) {
	b: Hull_Batch
	defer hull_batch_destroy(&b)
	rand.reset(4242)

	for _ in 0 ..< 20_000 {
		// Corners near each other or near a line, by more or less than rounding
		points: [4][2]f32
		spread := [2]f32{math.pow(10, rand.float32_range(-5, 3)), rand.float32_range(0, 40)}
		if rand.int_max(3) == 0 do spread.y = spread.x * 1e-4
		for &p in points {
			off := [2]f32{rand.float32_range(-1, 1), rand.float32_range(-1, 1)}
			p = {1000, 500} + off * spread
		}
		radius := rand.float32_range(0.5, 8)

		verts, indices := len(b.verts), len(b.indices)
		hull_batch_add(&b, points[:], radius, {255, 255, 255, 255})
		ring := (len(b.verts) - verts - 1) / 2
		testing.expect_value(t, len(b.verts), verts + 1 + 2 * ring)
		testing.expect_value(t, len(b.indices), indices + 9 * ring)

		for v, j in b.verts[verts + 1:] {
			want := j % 2 == 0 ? radius - 0.5 : radius + 0.5
			nearest := max(f32)
			for p in points {
				d := [2]f32{v.position.x, v.position.y} - p
				nearest = min(nearest, abs(math.sqrt(d.x * d.x + d.y * d.y) - want))
			}
			testing.expectf(t, nearest < 0.01, "%v: a point off its arc by %v", points, nearest)
		}
		clear(&b.verts)
		clear(&b.indices)
	}
}


// The caret's bar is the one draw_caret draws: whole pixels, its ends round
@(test)
test_caret_bar :: proc(t: ^testing.T) {
	box, radius := caret_bar(10, 20, 18, 1.5)
	testing.expect_value(t, box, Rect{10, 22, 3, 14})
	testing.expect_value(t, radius, f32(1.5))
	testing.expect_value(t, math.round(box.w), box.w)
}
