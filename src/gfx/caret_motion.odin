package gfx

import "core:hash"
import "core:math"
import "core:slice"
import "core:time"

import clay "../../vendor/clay-odin"
import sdl "../../vendor/sdl3"
import ttf "../../vendor/sdl3/ttf"
import "../uitime"

// Carets that move to where they go (the animated caret setting), after
// Neovide's cursor (MIT): each of a caret's four corners chases its place with
// a critically damped spring, the corners leading the way on shorter springs
// than those trailing, so a caret going far stretches into a trail and snaps
// together where it lands. The trail setting runs from VS Code's smooth caret
// (an 80 ms slide, the shape kept) at 0 to Neovide's trail at 1, a little
// longer; typing leaves a see-through smear behind a caret that is at once
// where the text ends (corner_lengths has the curve).
//
// Every caret is drawn through here. Per frame: carets_frame_begin; per owner
// (what draws carets: an editor, a field, a terminal) carets_begin, then
// caret_moves for each caret, which says whether it moves (else the owner
// draws it as always), then carets_end, which draws the moving ones over the
// owner's content, all at once; carets_layer_end as each layer of the window
// (a z index) is drawn, and carets_frame_end last. Only the carets that have
// the keys move, and they are one cursor: when the keys go to another owner (a
// pane, a field, the command palette), its caret travels there from where the
// keys' caret was drawn a moment ago, drawn over the layer of the owner it
// goes to, in that owner's fade, and under the layers above (menus, dialogs).
// Moves go on with their owner's box when it moves or resizes. Settled, a
// caret is drawn exactly as without the setting


CARET_SLIDE      :: 0.08 // s: VS Code's smooth caret: a move at the subtle end, a short one always
CARET_TRAIL      :: 0.2  // s: the trailing corners' at full strength (Neovide's 0.15)
CARET_SHORT_COLS :: 2    // a move along a row by at most this many columns is short
CARET_SMEAR      :: 0.5  // typing's smear's opacity: the text typed shows through it
CARET_SETTLED    :: 0.25 // px: a corner this close to its place is there
CARET_DT_MAX     :: 1.0 / 30 // s: the most one frame moves carets (a long frame doesn't jump)
CARET_UNSEEN     :: 600 * time.Millisecond // a caret out of view longer starts afresh
// The keys' caret drawn this recently is where the next owner's comes from
CARET_TRAVEL_GAP :: 250 * time.Millisecond

// What the user did since the last frame (carets_frame_begin), which tells how
// a change of an owner's text moves its carets
Caret_Input :: enum {
	None,    // nothing that edits: a change came from elsewhere (a reload, a server)
	Typed,   // typing (text, Backspace, Enter): the front there at once, a smear behind
	Command, // an editing command (paste, undo): moves as the keys move it
}

// What an owner's carets share in a frame (carets_begin)
Caret_Owner :: struct {
	id:      u64,    // what draws them, stable while it shows
	keys:    bool,   // they have the keys: only those move
	count:   int,    // how many it has (several selections)
	primary: int,    // the one that travels when the keys come to it
	at:      int,    // the primary's place in the text, in view or not
	version: u64,    // its text's: a change moves its carets as Caret_Input says
	typing:  bool,   // every move is typing's (a terminal's cursor follows its output)
	snap:    bool,   // their moves this frame jump (a terminal's screen moved under its cursor)
	layout:  u64,    // what lays out their text (caret_layout): a change jumps those at rest
	origin:  [2]f32, // pixels: its box's top left; moves go on with the box
	clip:    Rect,   // pixels: where its moving carets are drawn
	cell:    f32,    // pixels: a column's width, which tells short moves
}

// A caret as its owner draws it this frame (caret_moves)
Caret :: struct {
	index:       int,  // which of its owner's
	at:          int,  // its place in the text: the same when only the view moves
	box:         Rect, // pixels: as drawn (draw_caret's bar: caret_bar)
	radius:      f32,  // of its corners, pixels
	color:       clay.Color,

	// A block cursor's character, drawn over it where it is
	glyph:       ^ttf.Text,
	glyph_at:    [2]f32,
	glyph_color: clay.Color,
}

// The caret motion's share of the UI thread, which the perf suite limits
@(thread_local)
caret_ui: uitime.Share


// A corner on its way: where it is drawn from its place, and how it gets there
@(private)
Corner :: struct {
	offset: [2]f32, // from its place to where it is drawn, pixels
	speed:  [2]f32, // the offset's change, pixels per second
	length: f32,    // its spring's time to (nearly) get there, seconds
}

// A caret of the owner with the keys, as last fed
@(private)
Moving :: struct {
	using caret: Caret,
	corners:     [4]Corner, // top left, top right, bottom right, bottom left
	clip:        sdl.Rect,  // drawn in while it moves: its owner's, in the clip it was fed in
	epoch:       u64,       // the reset it was last fed after; an older one: never fed
	fed:         u64,       // the frame it was last fed in
	seen:        time.Tick, // when
	moving:      bool,      // not yet in its place: drawn by carets_end
	travel:      bool,      // came from another owner: drawn as its owner's layer ends
	stale:       bool,      // moved while out of view: it shows up in its place
	typed:       bool,      // typing moved it: whole in its place, its smear see-through
}

// The kinds of move, each on springs of its own (corner_lengths)
@(private)
Move :: enum {
	Short,  // along a row by a column or two
	Long,
	Typed,  // typing's, however far: its leading corners never behind the text
	Travel, // the keys' caret coming from another owner
}

// How an owner's carets move this frame
@(private = "file")
Style :: enum {
	Move,   // as the keys or the mouse move them
	Typing,
	Jump,   // in place at once: an edit that isn't the user's, a terminal's screen moving
}

@(private, thread_local)
motion: struct {
	on:          bool,
	strength:    f32, // 0..1
	dt:          f32, // this frame's, seconds
	frame:       u64,
	now:         time.Tick,
	input:       Caret_Input, // this frame's

	// The owner whose carets have the keys, as it last began, and its carets
	owner:       Caret_Owner,
	begun:       u64, // the frame it last began in; 0: never
	carets:      [dynamic]Moving,
	epoch:       u64, // counts the carets' resets: those fed before one are new
	travel_from: Maybe([4][2]f32), // its primary caret's start, for its first feed

	// Where the keys' caret was last drawn, for the next owner's to come from
	last:        struct {
		owner:   u64,
		corners: [4][2]f32,
		seen:    time.Tick,
	},

	// This frame
	drawing:     bool, // between carets_begin and carets_end of the owner with the keys
	claimed:     bool, // an owner has taken the keys
	style:       Style,
	reflowed:    bool, // the owner's text was laid out anew
	moved:       [dynamic]int, // the owner's carets on their way, as fed
	batch:       Hull_Batch,   // their shapes, drawn together
	moving:      bool, // a caret is still on its way

	// The caret travelling, drawn as its owner's layer ends: its shape in its
	// owner's fade, and a block's character
	travel:      Hull_Batch,
	travel_text: Travel_Text,
}

// A travelling block's character over its shape, in its owner's fade
@(private = "file")
Travel_Text :: struct {
	text:  ^ttf.Text,
	at:    [2]f32,
	color: clay.Color,
	clip:  sdl.Rect, // where the cell and the shape overlap
}


// --- A frame -------------------------------------------------------------------

// Starts a frame's carets: the setting, its strength (0..1), the frame's time
// and what the user did since the last frame
carets_frame_begin :: proc(on: bool, strength, dt: f32, input := Caret_Input.None) {
	m := &motion

	// Off forgets everything, so turning it on starts afresh
	if !on {
		if m.on {
			clear(&m.carets)
			m.owner = {}
			m.begun = 0
			m.last = {}
			m.on = false
		}
		m.moving = false
		return
	}

	uitime.timed(&caret_ui)
	clear(&m.travel.verts)
	clear(&m.travel.indices)
	m.travel_text = {}
	m.on = on
	m.strength = clamp(strength, 0, 1)
	m.dt = clamp(dt, 0, CARET_DT_MAX)
	m.input = input
	m.frame += 1
	m.claimed = false
	m.moving = false
}


// Ends a frame's carets. Returns whether a caret is still on its way (frames
// must come)
carets_frame_end :: proc() -> (moving: bool) {
	carets_layer_end()
	return motion.on && motion.moving
}


// Ends a layer of the window (a z index) as it is drawn: a caret travelling
// into it goes over all of it, under the layers above
carets_layer_end :: proc() {
	m := &motion
	if len(m.travel.indices) == 0 do return

	uitime.timed(&caret_ui)
	hull_batch_flush(&m.travel)

	t := m.travel_text
	m.travel_text = {}
	if t.text == nil do return

	push_clip(t.clip)
	draw_text(t.text, t.at.x, t.at.y, t.color)
	pop_clip()
}


// Whether a caret is on its way, as of the last frame drawn
carets_moving :: proc() -> bool {
	return motion.moving
}


// The owner whose carets had the keys in the last frame drawn; 0: none
carets_keys_owner :: proc() -> u64 {
	m := &motion
	if !m.on || m.begun != m.frame {
		return 0
	}
	return m.owner.id
}


// Frees what the carets keep
carets_destroy :: proc() {
	delete(motion.carets)
	delete(motion.moved)
	hull_batch_destroy(&motion.batch)
	hull_batch_destroy(&motion.travel)
	motion = {}
}


// --- An owner ------------------------------------------------------------------

// Starts an owner's carets this frame. Only the first owner that has the keys
// in a frame moves its carets
carets_begin :: proc(o: Caret_Owner) {
	m := &motion
	m.drawing = false
	if !m.on || !o.keys || m.claimed || o.count <= 0 {
		return
	}

	uitime.timed(&caret_ui)
	m.claimed = true
	m.drawing = true
	clear(&m.moved)

	// The keys came to it, or it wasn't drawn last frame: its carets start
	// where they are, its primary from where the keys' caret was drawn
	came := o.id != m.owner.id || m.begun == 0 || m.begun + 1 != m.frame
	switch {
	case came:
		m.travel_from = travel_start(o.id)
		reset_carets(o.count)
	case o.count != len(m.carets):
		reset_carets(o.count)
	case:
		follow_box(o)
		mark_stale(o)
	}

	m.style = move_style(o, !came && o.version != m.owner.version)
	m.reflowed = !came && o.layout != m.owner.layout
	m.owner = o
	m.begun = m.frame
	m.now = time.tick_now()
}


// Feeds one of the owner's carets. Returns true if it is on its way, drawn by
// carets_end; false: the owner draws it as always
caret_moves :: proc(c: Caret) -> bool {
	m := &motion
	if !m.drawing || c.index < 0 || c.index >= len(m.carets) {
		return false
	}

	uitime.timed(&caret_ui)
	mc := &m.carets[c.index]
	shape := c.radius != mc.radius || c.box.w != mc.box.w || c.box.h != mc.box.h
	moved := c.at != mc.at || shape
	switch {
	case mc.epoch != m.epoch || mc.stale || time.tick_diff(mc.seen, m.now) > CARET_UNSEEN:
		// New, out of view a while or moved meanwhile: in its place, unless
		// it travels here
		mc^ = {caret = c, epoch = m.epoch}
		from, travels := m.travel_from.?
		if travels && c.index == m.owner.primary {
			start_travel(mc, from)
			m.travel_from = nil
		}

	case m.reflowed && mc.moving:
		// Its text laid out anew (a zoom, lines wrapped at a new width): on
		// its way, it goes on from where it is drawn
		kept: [4]f32
		for corner, i in mc.corners do kept[i] = corner.length
		aim(mc, c, kept)

	case m.reflowed, moved && m.style == .Jump:
		mc^ = {caret = c, epoch = m.epoch}

	case moved:
		// Moved in the text (or changed shape): from where it was drawn last,
		// out of view meanwhile too (a jump the view follows)
		jump(mc, c)

	case:
		// The same place in the text: it goes with the view (scrolling)
	}

	mc.caret = c
	mc.clip = feed_clip()
	mc.fed = m.frame
	mc.seen = m.now
	for &corner in mc.corners do spring_step(&corner, m.dt)

	if c.index == m.owner.primary {
		m.last = {m.owner.id, drawn_corners(mc^), m.now}
	}

	mc.moving = !in_place(mc^)
	if !mc.moving {
		mc.travel = false
		return false
	}
	m.moving = true
	append(&m.moved, c.index)
	return true
}


// Ends an owner's carets: draws those moving in its text over its content,
// in the clips they were fed in; one travelling here waits for the owner's
// layer to end (carets_layer_end), in the fade the owner is drawn in
carets_end :: proc() {
	m := &motion
	if !m.drawing do return

	uitime.timed(&caret_ui)
	m.drawing = false
	m.travel_from = nil // only for the frame it began
	if len(m.moved) == 0 do return

	draw_moved()
	for i in m.moved {
		if m.carets[i].travel do add_travel(&m.carets[i])
	}
}


// The bar draw_caret draws for a caret at (x, y), h tall: its box and the
// radius of its round ends (pixels)
caret_bar :: proc(x, y, h, scale: f32) -> (box: Rect, radius: f32) {
	w := max(math.round(2 * scale), 2)
	inset := math.round(scale)
	return {x, y + inset, w, h - 2 * inset}, w / 2
}


// A text caret, caret `index` of the owner begun, `at` its offset: drawn as
// draw_caret draws it unless it is on its way (caret_moves)
draw_text_caret :: proc(index, at: int, x, y, h, scale: f32, c: clay.Color) {
	box, radius := caret_bar(x, y, h, scale)
	if caret_moves({index = index, at = at, box = box, radius = radius, color = c}) {
		return
	}
	draw_caret(x, y, h, scale, c)
}


// What lays out carets' text besides the text itself (zoom, the font's size,
// a wrapping width), as one value for Caret_Owner.layout
caret_layout :: proc(values: ..f32) -> u64 {
	return hash.fnv64a(slice.to_bytes(values))
}


// How the owner's carets move this frame; `changed`: its text changed
@(private = "file")
move_style :: proc(o: Caret_Owner, changed: bool) -> Style {
	m := &motion
	switch {
	case o.snap:                  return .Jump
	case o.typing:                return .Typing
	case !changed:                return .Move
	case m.input == .Command:     return .Move
	case m.input == .Typed:       return .Typing
	}
	return .Jump // a change that isn't the user's: a reload, a server's edit
}


// The owner's box moved (a pane moving, the window resized): its carets'
// moves go on with it, a caret coming from another owner where it is on screen
@(private = "file")
follow_box :: proc(o: Caret_Owner) {
	m := &motion
	shift := o.origin - m.owner.origin
	if shift == {} do return

	for &mc in m.carets {
		if mc.epoch != m.epoch do continue

		mc.box.x += shift.x
		mc.box.y += shift.y
		mc.glyph_at += shift
		if mc.travel {
			for &corner in mc.corners do corner.offset -= shift
		}
	}
}


// The primary caret moving while out of view (scrolled away, then a press in
// view) shows up in its place, not from where it was seen; one that went out
// of view as it moved (a jump the view follows) comes from there
@(private = "file")
mark_stale :: proc(o: Caret_Owner) {
	m := &motion
	if o.primary < 0 || o.primary >= len(m.carets) {
		return
	}

	c := &m.carets[o.primary]
	unseen := c.epoch == m.epoch && c.fed + 1 != m.frame
	if unseen && o.at != m.owner.at {
		c.stale = true
	}
}


// Where a caret fed now is drawn while it moves: its owner's clip, within the
// clip in effect (a code block scrolled sideways)
@(private = "file")
feed_clip :: proc() -> (r: sdl.Rect) {
	o := motion.owner.clip
	x0, y0 := math.floor(o.x), math.floor(o.y)
	x1, y1 := math.ceil(o.x + o.w), math.ceil(o.y + o.h)
	r = {i32(x0), i32(y0), i32(x1 - x0), i32(y1 - y0)}

	if outer, clipped := current_clip(); clipped {
		if !sdl.GetRectIntersection(r, outer, &r) do r = {}
	}
	return
}


// --- The springs ---------------------------------------------------------------

// How long each corner's spring takes for a move by `dir` (the place's) of
// `box`, at `strength` (0..1). No kind of move gets quicker or less stretched
// as the strength rises:
// - short: CARET_SLIDE at any strength, the shape kept (quicker at full
//   strength would make the subtle end the slowest)
// - long: whole after CARET_SLIDE to CARET_TRAIL, its leading corners' springs
//   shorter by the strength, so the stretch (trailing less leading) grows from
//   none to all of it, the head there at once at full strength
// - typed: the corners facing the move (its front half) there at once at any
//   strength, so the caret's front is never behind the text typed; the rest
//   longer the more they face away, the one facing away most as a long move's
//   trailing corners, so each keystroke leaves a smear, from a slide's length
//   to a long trail
// - travel: a long move's, times min(2 strength, 1): none at the subtle end
@(private)
corner_lengths :: proc(dir: [2]f32, box: Rect, move: Move, strength: f32) -> (lengths: [4]f32) {
	s := clamp(strength, 0, 1)
	if move == .Short {
		return {CARET_SLIDE, CARET_SLIDE, CARET_SLIDE, CARET_SLIDE}
	}

	trailing := math.lerp(f32(CARET_SLIDE), CARET_TRAIL, s)
	if move == .Travel do trailing *= min(2 * s, 1)
	leading := trailing * (1 - s)

	// How much each corner leads: its direction from the box's centre along
	// the move, from the least to the most of the four (Neovide's alignment)
	length := math.sqrt(dir.x * dir.x + dir.y * dir.y)
	half := [2]f32{box.w / 2, box.h / 2}
	sides := [4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}

	along: [4]f32
	for side, i in sides {
		v := side * half
		v_len := math.sqrt(v.x * v.x + v.y * v.y)
		if length > 0 && v_len > 0 {
			along[i] = (v.x * dir.x + v.y * dir.y) / (v_len * length)
		}
	}

	lo := min(along[0], along[1], along[2], along[3])
	hi := max(along[0], along[1], along[2], along[3])
	for a, i in along {
		lead: f32 = hi - lo > 1e-6 ? (a - lo) / (hi - lo) : 1
		if move == .Typed {
			lengths[i] = trailing * max(1 - 2 * lead, 0)
		} else {
			lengths[i] = math.lerp(trailing, leading, lead)
		}
	}
	return
}


// Moves a corner one step of `dt` seconds along its spring: critically
// damped, so it never passes its place; within CARET_SETTLED of it, it is there
@(private)
spring_step :: proc(c: ^Corner, dt: f32) {
	if c.offset == {} && c.speed == {} {
		return
	}
	if c.length <= 0 {
		c.offset, c.speed = {}, {}
		return
	}

	// x(t) = (a + b t) e^(-w t), from x(0) = a and x'(0) = v
	w := 4 / c.length
	e := math.exp(-w * dt)
	for axis in 0 ..< 2 {
		a := c.offset[axis]
		v := c.speed[axis]
		b := v + w * a
		c.offset[axis] = (a + b * dt) * e
		c.speed[axis] = (v - w * b * dt) * e

		if abs(c.offset[axis]) < CARET_SETTLED {
			c.offset[axis] = 0
			c.speed[axis] = 0
		}
	}
}


// A corner's spring from where it is drawn, keeping its speed unless that
// would carry it past its place (x(t) crosses 0 when a and b differ in sign)
@(private)
retarget :: proc(c: ^Corner, offset: [2]f32, length: f32) {
	c.offset = offset
	c.length = length
	if length <= 0 do return

	w := 4 / length
	for axis in 0 ..< 2 {
		a := c.offset[axis]
		b := c.speed[axis] + w * a
		if a == 0 || a * b < 0 {
			c.speed[axis] = a == 0 ? 0 : -w * a
		}
	}
}


// A caret that moved in its owner's text, by a kind of move
@(private = "file")
jump :: proc(mc: ^Moving, c: Caret) {
	m := &motion
	dir := centre(c.box) - centre(mc.box)

	// Along a row by a column or two (arrows, mostly)
	cell := m.owner.cell > 0 ? m.owner.cell : c.box.h / 2
	short := abs(dir.y) < 0.5 && abs(dir.x) <= CARET_SHORT_COLS * cell + 0.01

	move := short ? Move.Short : Move.Long
	if m.style == .Typing do move = .Typed
	aim(mc, c, corner_lengths(dir, c.box, move, m.strength))
	mc.typed = move == .Typed
}


// Each corner from where it is drawn toward the caret's new place, on
// springs of `lengths`
@(private = "file")
aim :: proc(mc: ^Moving, c: Caret, lengths: [4]f32) {
	before := box_corners(mc.box)
	after := box_corners(c.box)
	for &corner, i in mc.corners {
		drawn := before[i] + corner.offset
		retarget(&corner, drawn - after[i], lengths[i])
	}
}


// The keys' caret arriving from another owner: from its corners there
@(private = "file")
start_travel :: proc(mc: ^Moving, from: [4][2]f32) {
	m := &motion
	after := box_corners(mc.box)
	dir := centre(mc.box) - (from[0] + from[2]) / 2

	lengths := corner_lengths(dir, mc.box, .Travel, m.strength)
	for &corner, i in mc.corners {
		corner = {}
		retarget(&corner, from[i] - after[i], lengths[i])
	}
	mc.travel = true
	mc.typed = false
}


// Where the keys' caret was drawn last, for a new owner's to come from: its
// primary caret's corners, if another owner drew it a moment ago
@(private = "file")
travel_start :: proc(id: u64) -> Maybe([4][2]f32) {
	last := motion.last
	if last.owner == 0 || last.owner == id {
		return nil
	}
	if time.tick_diff(last.seen, time.tick_now()) > CARET_TRAVEL_GAP {
		return nil
	}
	return last.corners
}


// The owner's carets anew, `count` of them: all new by their epoch, so only
// those added are written (many carets merging costs nothing)
@(private = "file")
reset_carets :: proc(count: int) {
	m := &motion
	m.epoch += 1
	resize(&m.carets, count)
}


@(private = "file")
in_place :: proc(mc: Moving) -> bool {
	for corner in mc.corners {
		if corner.offset != {} do return false
	}
	return true
}


// --- Drawing -------------------------------------------------------------------

@(private)
box_corners :: proc(b: Rect) -> [4][2]f32 {
	return {{b.x, b.y}, {b.x + b.w, b.y}, {b.x + b.w, b.y + b.h}, {b.x, b.y + b.h}}
}


@(private = "file")
centre :: proc(b: Rect) -> [2]f32 {
	return {b.x + b.w / 2, b.y + b.h / 2}
}


@(private)
drawn_corners :: proc(mc: Moving) -> (corners: [4][2]f32) {
	place := box_corners(mc.box)
	for i in 0 ..< 4 do corners[i] = place[i] + mc.corners[i].offset
	return
}


// The owner's carets on their way that travel or don't: those moving in its
// text in the clips they were fed in (one draw for each run of the same
// clip), one travelling in the clip in effect
@(private = "file")
draw_moved :: proc() {
	m := &motion

	// A typed caret is two shapes: its smear and itself
	shapes := m.style == .Typing ? 2 * len(m.moved) : len(m.moved)
	hull_batch_reserve(&m.batch, shapes, max(m.carets[m.moved[0]].radius, 0.5))

	clip: Maybe(sdl.Rect)
	for i in m.moved {
		mc := &m.carets[i]
		if mc.travel do continue

		if clip != mc.clip {
			hull_batch_flush(&m.batch)
			if clip != nil do pop_clip()
			push_clip(mc.clip)
			clip = mc.clip
		}
		draw_moving(mc)
	}

	hull_batch_flush(&m.batch)
	if clip != nil do pop_clip()
}


// A caret on its way: the shape its corners make, its corners as round as
// the caret's (a bar's round ends stay round), then a block's character.
// Typing's smear lies over the text typed: it is see-through, the caret drawn
// whole in its place over it
@(private = "file")
draw_moving :: proc(mc: ^Moving) {
	m := &motion
	corners := drawn_corners(mc^)
	if mc.typed {
		smear := mc.color
		smear.a *= CARET_SMEAR
		add_caret_shape(&m.batch, corners, mc.radius, smear)
		add_caret_shape(&m.batch, box_corners(mc.box), mc.radius, mc.color)
	} else {
		add_caret_shape(&m.batch, corners, mc.radius, mc.color)
	}

	if mc.glyph == nil do return

	// The character over the shape
	hull_batch_flush(&m.batch)
	clip, overlap := glyph_clip(mc^, corners)
	if !overlap do return

	push_clip(clip)
	draw_text(mc.glyph, mc.glyph_at.x, mc.glyph_at.y, mc.glyph_color)
	pop_clip()
}


// The travelling caret, drawn as its owner's layer ends (carets_layer_end):
// its shape takes the fade its owner is drawn in now, as does its character
@(private = "file")
add_travel :: proc(mc: ^Moving) {
	m := &motion
	corners := drawn_corners(mc^)
	add_caret_shape(&m.travel, corners, mc.radius, mc.color)

	m.travel_text = {}
	if mc.glyph == nil do return

	clip, overlap := glyph_clip(mc^, corners)
	if !overlap do return

	color := apply_overlays(mc.glyph_color)
	m.travel_text = {mc.glyph, mc.glyph_at, color, clip}
}


// Where a block's character shows over its moving shape: where its cell and
// the shape's bounds overlap
@(private = "file")
glyph_clip :: proc(mc: Moving, corners: [4][2]f32) -> (clip: sdl.Rect, overlap: bool) {
	lo := lowest(corners)
	hi := highest(corners)
	b := mc.box
	x0, y0 := max(lo.x, b.x), max(lo.y, b.y)
	x1, y1 := min(hi.x, b.x + b.w), min(hi.y, b.y + b.h)
	if x1 <= x0 || y1 <= y0 {
		return {}, false
	}

	return {i32(x0), i32(y0), i32(math.ceil(x1 - x0)), i32(math.ceil(y1 - y0))}, true
}


// The shape a caret's four corners make: the convex hull of each corner moved
// in by `radius` (half a pixel at least, for the smoothed edge), grown by it
// again. At rest that is the caret's own box with its rounded corners
@(private)
add_caret_shape :: proc(b: ^Hull_Batch, corners: [4][2]f32, radius: f32, c: clay.Color) {
	r := max(radius, 0.5)
	inward := [4][2]f32{{1, 1}, {-1, 1}, {-1, -1}, {1, -1}}

	core: [4][2]f32
	for p, i in corners do core[i] = p + inward[i] * r
	hull_batch_add(b, core[:], r, c)
}


@(private = "file")
lowest :: proc(p: [4][2]f32) -> [2]f32 {
	return {min(p[0].x, p[1].x, p[2].x, p[3].x), min(p[0].y, p[1].y, p[2].y, p[3].y)}
}


@(private = "file")
highest :: proc(p: [4][2]f32) -> [2]f32 {
	return {max(p[0].x, p[1].x, p[2].x, p[3].x), max(p[0].y, p[1].y, p[2].y, p[3].y)}
}
