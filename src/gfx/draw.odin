package gfx

import "base:runtime"
import "core:math"

import clay "../../vendor/clay-odin"
import sdl "../../vendor/sdl3"
import ttf "../../vendor/sdl3/ttf"

// Drawing primitives on the SDL renderer, in pixels


// The window's renderer, set by the app when it creates it
renderer: ^sdl.Renderer

CORNER_SEGMENTS :: 8


// --- Clips and overlays ------------------------------------------------------------

// Clip rectangles nest (a clipped text field inside a scrolling list): each one
// is intersected with the one around it, and ending it restores the outer one.
// They nest as deep as a plugin's tree does. The drawing thread's own (tests
// draw on several), from the heap allocator
@(private = "file", thread_local)
clip_stack: [dynamic]sdl.Rect

// Clay overlay colors (used to fade elements in): everything drawn inside one
// is mixed toward the overlay's color by its alpha. They nest too
@(private = "file", thread_local)
overlay_stack: [dynamic]clay.Color


// Starts a frame: no clips or overlays
begin_frame :: proc() {
	clear(&clip_stack)
	clear(&overlay_stack)
}


push_clip :: proc(r: sdl.Rect) {
	flush_text()

	r := r
	outer, clipped := current_clip()
	if clipped && !sdl.GetRectIntersection(r, outer, &r) {
		r = {} // no overlap: clip everything
	}

	if clip_stack == nil do clip_stack = make([dynamic]sdl.Rect, runtime.heap_allocator())
	append(&clip_stack, r)
	_ = sdl.SetRenderClipRect(renderer, &r)
}


pop_clip :: proc() {
	flush_text()
	if len(clip_stack) > 0 do pop(&clip_stack)

	outer, clipped := current_clip()
	_ = sdl.SetRenderClipRect(renderer, clipped ? &outer : nil)
}


// The clip in effect (pixels), if any
current_clip :: proc() -> (r: sdl.Rect, clipped: bool) {
	if len(clip_stack) == 0 do return {}, false
	return clip_stack[len(clip_stack) - 1], true
}


// Clips to a custom element's bounds (pixels), rounded outward
push_clip_box :: proc(b: clay.BoundingBox) {
	push_clip({i32(b.x), i32(b.y), i32(math.ceil(b.width)), i32(math.ceil(b.height))})
}


push_overlay :: proc(c: clay.Color) {
	if overlay_stack == nil {
		overlay_stack = make([dynamic]clay.Color, runtime.heap_allocator())
	}
	append(&overlay_stack, c)
}


pop_overlay :: proc() {
	if len(overlay_stack) > 0 do pop(&overlay_stack)
}


@(private)
apply_overlays :: proc(c: clay.Color) -> clay.Color {
	c := c
	for o in overlay_stack {
		t := o.a / 255
		c.rgb += (o.rgb - c.rgb) * t
	}
	return c
}


@(private)
to_fcolor :: proc(c: clay.Color) -> sdl.FColor {
	c := apply_overlays(c)
	return {c.r / 255, c.g / 255, c.b / 255, c.a / 255}
}


@(private = "file")
set_color :: proc(c: clay.Color) {
	c := apply_overlays(c)
	_ = sdl.SetRenderDrawColor(renderer, u8(c.r), u8(c.g), u8(c.b), u8(c.a))
}


// --- Shapes and text ---------------------------------------------------------------

// Draws the subpixel text drawn so far: the text engine queues it to draw it
// all in its two passes. Anything else drawn, a clip change or presenting must
// come after this
flush_text :: proc() {
	if text_system.engine == nil do return

	_ = ttf.FlushRendererText(text_system.engine)
}


// Where a text was drawn, in pixels (see text_log)
Drawn_Text :: struct {
	text: ^ttf.Text,
	x, y: f32,
}

// When set, every text drawn is added to it (the perf suite's checks)
text_log: ^[dynamic]Drawn_Text


draw_text :: proc(text: ^ttf.Text, x, y: f32, c: clay.Color) {
	if text == nil do return
	if text_log != nil do append(text_log, Drawn_Text{text, x, y})

	c := apply_overlays(c)
	_ = ttf.SetTextColor(text, u8(c.r), u8(c.g), u8(c.b), u8(c.a))
	_ = ttf.DrawRendererText(text, x, y)
}


fill_rect :: proc(x, y, w, h: f32, c: clay.Color) {
	if w <= 0 || h <= 0 {
		return
	}

	flush_text()
	set_color(c)
	r := sdl.FRect{x, y, w, h}
	_ = sdl.RenderFillRect(renderer, &r)
}


// A filled triangle (small markers; its edges aren't smoothed)
fill_triangle :: proc(a, b, d: [2]f32, c: clay.Color) {
	flush_text()

	fc := to_fcolor(c)
	verts := [3]sdl.Vertex {
		{position = sdl.FPoint(a), color = fc},
		{position = sdl.FPoint(b), color = fc},
		{position = sdl.FPoint(d), color = fc},
	}
	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), nil, 0)
}


// A straight line `width` pixels thick, its sides fading out over a pixel
fill_line :: proc(from, to: [2]f32, width: f32, c: clay.Color) {
	d := to - from
	length := math.sqrt(d.x * d.x + d.y * d.y)
	if length <= 0 || width <= 0 {
		return
	}

	flush_text()

	normal := [2]f32{-d.y, d.x} / length
	fc := to_fcolor(c)
	clear := fc
	clear.a = 0

	// Across the line: outside it, one edge, the other edge, outside it. A line
	// a pixel thin or less peaks in its middle
	half := width / 2
	offsets := [4]f32{-half - 0.5, -half + 0.5, half - 0.5, half + 0.5}
	if width <= 1 {
		offsets[1] = 0
		offsets[2] = 0
	}
	colors := [4]sdl.FColor{clear, fc, fc, clear}

	verts: [8]sdl.Vertex
	for k in 0 ..< 4 {
		verts[k] = {position = sdl.FPoint(from + normal * offsets[k]), color = colors[k]}
		verts[4 + k] = {position = sdl.FPoint(to + normal * offsets[k]), color = colors[k]}
	}

	// Two triangles between each pair of neighboring strips
	indices: [18]i32
	for k in 0 ..< 3 {
		a, b := i32(k), i32(4 + k)
		copy(indices[k * 6:], []i32{a, a + 1, b, a + 1, b + 1, b})
	}

	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), &indices[0], len(indices))
}


// Rounded rectangles are convex, so a triangle fan from the centre covers them,
// inset half a pixel; a ring fading out to half a pixel outside smooths the edge
fill_rounded_rect :: proc(b: clay.BoundingBox, r: clay.CornerRadius, c: clay.Color) {
	if r.topLeft <= 0 && r.topRight <= 0 && r.bottomLeft <= 0 && r.bottomRight <= 0 {
		fill_rect(b.x, b.y, b.width, b.height, c)
		return
	}

	flush_text()

	// Each corner's centre, radius and starting angle, clockwise from the top right
	max_r := min(b.width, b.height) / 2
	top_left := min(r.topLeft, max_r)
	top_right := min(r.topRight, max_r)
	bottom_right := min(r.bottomRight, max_r)
	bottom_left := min(r.bottomLeft, max_r)
	x_end := b.x + b.width
	y_end := b.y + b.height

	corners := [4]struct {
		cx, cy, radius, start: f32,
	} {
		{x_end - top_right, b.y + top_right, top_right, -math.PI / 2},
		{x_end - bottom_right, y_end - bottom_right, bottom_right, 0},
		{b.x + bottom_left, y_end - bottom_left, bottom_left, math.PI / 2},
		{b.x + top_left, b.y + top_left, top_left, math.PI},
	}

	// The fan's centre, then the ring around the corners: inner points, outer points
	RING :: 4 * (CORNER_SEGMENTS + 1)
	fc := to_fcolor(c)
	clear := fc
	clear.a = 0

	verts: [1 + 2 * RING]sdl.Vertex
	verts[0] = {position = {b.x + b.width / 2, b.y + b.height / 2}, color = fc}
	k := 0
	for corner in corners {
		for s in 0 ..= CORNER_SEGMENTS {
			a := corner.start + f32(s) / CORNER_SEGMENTS * (math.PI / 2)
			n := [2]f32{math.cos(a), math.sin(a)}
			p := [2]f32{corner.cx, corner.cy} + n * corner.radius
			verts[1 + k] = {position = sdl.FPoint(p - n * 0.5), color = fc}
			verts[1 + RING + k] = {position = sdl.FPoint(p + n * 0.5), color = clear}
			k += 1
		}
	}

	// A fan triangle and two ring triangles per step
	indices: [9 * RING]i32
	for i in 0 ..< RING {
		j := (i + 1) % RING
		in_i, in_j := i32(1 + i), i32(1 + j)
		out_i, out_j := in_i + RING, in_j + RING
		copy(indices[i * 9:], []i32{0, in_i, in_j, in_i, out_i, out_j, in_i, out_j, in_j})
	}

	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), &indices[0], len(indices))
}


// --- Selections --------------------------------------------------------------------

// A selection's padding beside its text and the radius of its corners, for
// text of a size (all in pixels)
selection_look :: proc(text_size: f32) -> (pad, radius: f32) {
	return math.round(text_size * 0.2), math.round(text_size * 0.3)
}


// Draws one selection from its rows (pixels, top to bottom), each widened by
// `pad` on both sides. Rows that touch and overlap make one shape: rounded on
// the outside, curving into the inside corners where rows of different widths
// meet. Rows that don't (a gap, or no overlap) are shapes of their own
fill_selection :: proc(rows: []Rect, pad, radius: f32, c: clay.Color) {
	if len(rows) == 0 do return

	flush_text()
	fc := to_fcolor(c)

	for i in 0 ..< len(rows) {
		piece := selection_piece(rows, i, pad, radius)
		for f in piece.fillets[:piece.n_fillets] {
			fill_fillet(f.corner, f.dir, f.radius, fc)
		}

		box := piece.box
		fill_rounded_rect({box.x, box.y, box.w, box.h}, piece.corners, c)
	}
}


// A row of a selection's shape: its box (widened by the padding), the radius
// of each of its corners, and the inside corners where it meets the row above
Selection_Piece :: struct {
	box:       Rect,
	corners:   clay.CornerRadius,
	fillets:   [2]Fillet,
	n_fillets: int,
}

// An inside corner's curve: the square of side `radius` at `corner` toward
// `dir` (each ±1), less a quarter disc (see fill_fillet)
Fillet :: struct {
	corner, dir: [2]f32,
	radius:      f32,
}


// The shape of row i of a selection (see fill_selection)
selection_piece :: proc(rows: []Rect, i: int, pad, radius: f32) -> (p: Selection_Piece) {
	row := rows[i]
	r := Rect{row.x - pad, row.y, row.w + 2 * pad, row.h}
	p.box = r
	p.corners = {radius, radius, radius, radius}

	// Where a row above or below joins it, its corners are rounded only where
	// it reaches past that row
	if above, ok := joined_row(rows, i, i - 1, pad); ok {
		p.corners.topLeft = outer_radius(above.x - r.x, radius)
		p.corners.topRight = outer_radius(r.x + r.w - (above.x + above.w), radius)
		inner_corners(&p, above, r, radius)
	}
	if below, ok := joined_row(rows, i, i + 1, pad); ok {
		p.corners.bottomLeft = outer_radius(below.x - r.x, radius)
		p.corners.bottomRight = outer_radius(r.x + r.w - (below.x + below.w), radius)
	}
	return p
}


// Row j of a selection, widened, if it joins row i: right above or below it,
// overlapping it sideways
@(private = "file")
joined_row :: proc(rows: []Rect, i, j: int, pad: f32) -> (r: Rect, ok: bool) {
	if j < 0 || j >= len(rows) {
		return
	}

	a, b := rows[min(i, j)], rows[max(i, j)]
	touching := abs(a.y + a.h - b.y) <= 1
	overlap := min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
	if !touching || overlap + 2 * pad <= 0 {
		return
	}

	row := rows[j]
	return {row.x - pad, row.y, row.w + 2 * pad, row.h}, true
}


// The radius of a corner where a row reaches `past` beyond the row it joins:
// rounded if it does, square if not, and small enough to leave room for the
// inside corner across from it
@(private = "file")
outer_radius :: proc(past, radius: f32) -> f32 {
	if past < 0.5 do return 0
	return min(radius, past / 2)
}


// The inside corners where `above` meets `r` below it: on each side where one
// reaches further, a curve from its edge into the other's side
@(private = "file")
inner_corners :: proc(p: ^Selection_Piece, above, r: Rect, radius: f32) {
	y := r.y

	// Left: beside the narrower one's left edge, above or below the join
	left := r.x - above.x
	if left > 0.5 {
		add_fillet(p, {{r.x, y}, {-1, 1}, min(radius, left / 2, r.h / 2)})
	} else if left < -0.5 {
		add_fillet(p, {{above.x, y}, {-1, -1}, min(radius, -left / 2, above.h / 2)})
	}

	// Right
	right := above.x + above.w - (r.x + r.w)
	if right > 0.5 {
		add_fillet(p, {{r.x + r.w, y}, {1, 1}, min(radius, right / 2, r.h / 2)})
	} else if right < -0.5 {
		x := above.x + above.w
		add_fillet(p, {{x, y}, {1, -1}, min(radius, -right / 2, above.h / 2)})
	}
}


@(private = "file")
add_fillet :: proc(p: ^Selection_Piece, f: Fillet) {
	p.fillets[p.n_fillets] = f
	p.n_fillets += 1
}


// Fills the square of side `radius` beside an inside corner, toward `dir`
// (each ±1), less the quarter disc a curve of that radius leaves empty: the
// shape beside it turns the corner on that curve. Its curved edge fades over
// a pixel, like fill_rounded_rect's
@(private = "file")
fill_fillet :: proc(corner, dir: [2]f32, radius: f32, fc: sdl.FColor) {
	if radius < 1 do return

	clear := fc
	clear.a = 0
	centre := corner + dir * radius

	// The corner, then along the curve a solid point and a clear one per step
	verts: [1 + 2 * (CORNER_SEGMENTS + 1)]sdl.Vertex
	verts[0] = {position = sdl.FPoint(corner), color = fc}
	for s in 0 ..= CORNER_SEGMENTS {
		a := f32(s) / CORNER_SEGMENTS * (math.PI / 2)
		n := [2]f32{-dir.x * math.cos(a), -dir.y * math.sin(a)} // from the centre toward the corner
		p := centre + n * radius
		verts[1 + 2 * s] = {position = sdl.FPoint(p + n * 0.5), color = fc}
		verts[2 + 2 * s] = {position = sdl.FPoint(p - n * 0.5), color = clear}
	}

	// A fan triangle from the corner and two edge triangles per step
	indices: [9 * CORNER_SEGMENTS]i32
	for s in 0 ..< CORNER_SEGMENTS {
		solid, edge := i32(1 + 2 * s), i32(2 + 2 * s)
		next_solid, next_edge := solid + 2, edge + 2
		fan := []i32{0, solid, next_solid}
		ring := []i32{solid, edge, next_edge, solid, next_edge, next_solid}
		copy(indices[s * 9:], fan)
		copy(indices[s * 9 + 3:], ring)
	}

	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), &indices[0], len(indices))
}


// A text caret at (x, y), h tall (pixels): a bar with rounded ends
draw_caret :: proc(x, y, h, scale: f32, c: clay.Color) {
	b, r := caret_bar(x, y, h, scale)
	fill_rounded_rect({b.x, b.y, b.w, b.h}, {r, r, r, r}, c)
}


// Round hulls (the moving carets' shapes) drawn together: one draw for all
// added since the last flush
Hull_Batch :: struct {
	verts:   [dynamic]sdl.Vertex,
	indices: [dynamic]i32,
}


// Adds the convex hull of up to HULL_MAX points, grown by `radius` (at least
// half a pixel): its corners are arcs of that radius, and its edge fades out
// over a pixel as fill_rounded_rect's does. One point makes a disc, two a
// capsule. The color takes the overlays in effect now
hull_batch_add :: proc(b: ^Hull_Batch, points: [][2]f32, radius: f32, c: clay.Color) {
	hull, n := convex_hull(points)
	if n == 0 || radius < 0.5 {
		return
	}

	fc := to_fcolor(c)
	clear := fc
	clear.a = 0

	// A fixed step along the arcs
	segments := arc_segments(radius)
	step := math.PI / 2 / f32(segments)
	turn := ARC_TURNS[segments]

	// Room for them all at once: a whole turn at every vertex, the most a
	// sweep can be
	base := i32(len(b.verts))
	most := n * (4 * segments + 2)
	non_zero_resize(&b.verts, int(base) + 1 + 2 * most)
	verts := b.verts[base:]

	// A fan from the hull's centre
	centre: [2]f32
	for p in hull[:n] do centre += p / f32(n)
	verts[0] = {position = sdl.FPoint(centre), color = fc}

	// Around the hull: at each vertex an arc from the normal of the edge coming
	// in to that of the edge going out, its inner (solid) and outer (clear)
	// points, turned a step at a time
	k: i32 = 0
	for i in 0 ..< n {
		p := hull[i]
		from := [2]f32{1, 0}
		to := from
		sweep: f32 = 2 * math.PI
		if n > 1 {
			from = edge_normal(p - hull[(i + n - 1) % n])
			to = edge_normal(hull[(i + 1) % n] - p)
			sweep = math.atan2(from.x * to.y - from.y * to.x, from.x * to.x + from.y * to.y)
			if sweep < 0 do sweep += 2 * math.PI
		}

		steps := max(int(math.ceil(sweep / step - 1e-3)), 1)
		dir := from
		for s in 0 ..= steps {
			if s == steps do dir = to
			verts[1 + 2 * k] = {position = sdl.FPoint(p + dir * (radius - 0.5)), color = fc}
			verts[2 + 2 * k] = {position = sdl.FPoint(p + dir * (radius + 0.5)), color = clear}
			dir = {dir.x * turn.x - dir.y * turn.y, dir.x * turn.y + dir.y * turn.x}
			k += 1
		}
	}

	non_zero_resize(&b.verts, int(base + 1 + 2 * k))

	// A fan triangle and two ring triangles per point
	first := len(b.indices)
	non_zero_resize(&b.indices, first + 9 * int(k))
	for j in 0 ..< k {
		next := (j + 1) % k
		inner, outer := base + 1 + 2 * j, base + 2 + 2 * j
		next_inner, next_outer := base + 1 + 2 * next, base + 2 + 2 * next
		(^[9]i32)(&b.indices[first + 9 * int(j)])^ = {
			base, inner, next_inner,
			inner, outer, next_outer,
			inner, next_outer, next_inner,
		}
	}
}


// Room for `shapes` more hulls of up to four points, made at once: a batch
// growing as thousands of points are added copies them over and over. Not
// zeroed, as each is written before it is drawn
hull_batch_reserve :: proc(b: ^Hull_Batch, shapes: int, radius: f32) {
	// Each arc ends besides its steps, and the last hull asks for the most
	points := 4 * arc_segments(radius) + 2 * 4
	most := HULL_MAX * (4 * CORNER_SEGMENTS + 2)
	non_zero_reserve(&b.verts, len(b.verts) + shapes * (1 + 2 * points) + 2 * most)
	non_zero_reserve(&b.indices, len(b.indices) + shapes * 9 * points)
}


// The steps a quarter turn of an arc is drawn in: about one per 2 pixels of
// it, so a caret's small corners take few
@(private = "file")
arc_segments :: proc(radius: f32) -> int {
	return clamp(int(math.ceil(radius * math.PI / 4)), 1, CORNER_SEGMENTS)
}


// Draws what the batch holds, in the clip in effect, and empties it
hull_batch_flush :: proc(b: ^Hull_Batch) {
	if len(b.indices) == 0 do return

	flush_text()
	verts, indices := i32(len(b.verts)), i32(len(b.indices))
	_ = sdl.RenderGeometry(renderer, nil, &b.verts[0], verts, &b.indices[0], indices)
	clear(&b.verts)
	clear(&b.indices)
}


hull_batch_destroy :: proc(b: ^Hull_Batch) {
	delete(b.verts)
	delete(b.indices)
	b^ = {}
}


// The cosine and sine of a quarter turn in n steps, by n: a hull's arcs turn
// by one at a time
@(private = "file")
ARC_TURNS := [CORNER_SEGMENTS + 1][2]f32 {
	{1, 0},
	{0, 1},
	{0.70710678118654752440, 0.70710678118654752440},
	{0.86602540378443864676, 0.5},
	{0.92387953251128675613, 0.38268343236508977173},
	{0.95105651629515357212, 0.30901699437494742410},
	{0.96592582628906828675, 0.25881904510252076235},
	{0.97492791218182360702, 0.22252093395631440429},
	{0.98078528040323044912, 0.19509032201612826785},
}

#assert(CORNER_SEGMENTS == 8) // ARC_TURNS has a turn for each count up to 8


// The most points hull_batch_add takes
HULL_MAX :: 8


// An edge's outward normal: hulls go clockwise on screen (y down)
@(private = "file")
edge_normal :: proc(edge: [2]f32) -> [2]f32 {
	n := [2]f32{edge.y, -edge.x}
	return n / max(math.sqrt(n.x * n.x + n.y * n.y), 1e-6)
}


// The convex hull of up to HULL_MAX points, clockwise on screen, without
// points on its edges or repeated (Andrew's monotone chain)
convex_hull :: proc(points: [][2]f32) -> (hull: [HULL_MAX][2]f32, n: int) {
	// Sorted by x, then y
	sorted: [HULL_MAX][2]f32
	count := min(len(points), HULL_MAX)
	copy(sorted[:], points[:count])
	for i in 1 ..< count {
		for j := i; j > 0 && before(sorted[j], sorted[j - 1]); j -= 1 {
			sorted[j], sorted[j - 1] = sorted[j - 1], sorted[j]
		}
	}

	// The lower chain left to right, then the upper one back
	chain: [2 * HULL_MAX][2]f32
	m := 0
	for pass in 0 ..< 2 {
		floor := m
		for s in 0 ..< count {
			p := pass == 0 ? sorted[s] : sorted[count - 1 - s]
			for m >= floor + 2 && cross(chain[m - 2], chain[m - 1], p) <= 1e-4 {
				m -= 1
			}
			if m > floor && near(chain[m - 1], p) {
				continue
			}
			chain[m] = p
			m += 1
		}
		m -= 1 // each chain's last point starts the other
	}

	for i in 0 ..< max(m, 0) {
		if n > 0 && near(hull[n - 1], chain[i]) {
			continue
		}
		hull[n] = chain[i]
		n += 1
	}
	if n == 0 && count > 0 {
		hull[0] = sorted[0]
		n = 1
	}
	return
}


@(private = "file")
before :: proc(a, b: [2]f32) -> bool {
	return a.x < b.x || (a.x == b.x && a.y < b.y)
}


// Twice the signed area of the triangle o, a, b: positive when it turns clockwise on screen
@(private = "file")
cross :: proc(o, a, b: [2]f32) -> f32 {
	return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
}


@(private = "file")
near :: proc(a, b: [2]f32) -> bool {
	return abs(a.x - b.x) < 1e-3 && abs(a.y - b.y) < 1e-3
}


// A border inside a box (pixels), its widths logical. Sides are whole pixels
// thick, so on a box on whole pixels they are crisp and meet the smoothed
// corners where those are as thick
draw_border :: proc(
	b: clay.BoundingBox,
	r: clay.CornerRadius,
	w: clay.BorderWidth,
	c: clay.Color,
	scale: f32,
) {
	left := border_pixels(w.left, scale)
	right := border_pixels(w.right, scale)
	top := border_pixels(w.top, scale)
	bottom := border_pixels(w.bottom, scale)
	x_end := b.x + b.width
	y_end := b.y + b.height

	// Corners no larger than the box has room for, as fill_rounded_rect's
	max_r := min(b.width, b.height) / 2
	r := clay.CornerRadius {
		min(r.topLeft, max_r),
		min(r.topRight, max_r),
		min(r.bottomLeft, max_r),
		min(r.bottomRight, max_r),
	}

	// The straight sides, between the corners
	if left > 0 {
		length := b.height - r.topLeft - r.bottomLeft
		fill_rect(b.x, b.y + r.topLeft, left, length, c)
	}
	if right > 0 {
		length := b.height - r.topRight - r.bottomRight
		fill_rect(x_end - right, b.y + r.topRight, right, length, c)
	}
	if top > 0 {
		length := b.width - r.topLeft - r.topRight
		fill_rect(b.x + r.topLeft, b.y, length, top, c)
	}
	if bottom > 0 {
		length := b.width - r.bottomLeft - r.bottomRight
		fill_rect(b.x + r.bottomLeft, y_end - bottom, length, bottom, c)
	}

	// The rounded corners
	if r.topLeft > 0 {
		center := [2]f32{b.x + r.topLeft, b.y + r.topLeft}
		draw_arc(center, r.topLeft, top, 2 * QUARTER, QUARTER, c)
	}
	if r.topRight > 0 {
		center := [2]f32{x_end - r.topRight, b.y + r.topRight}
		draw_arc(center, r.topRight, top, -QUARTER, QUARTER, c)
	}
	if r.bottomRight > 0 {
		center := [2]f32{x_end - r.bottomRight, y_end - r.bottomRight}
		draw_arc(center, r.bottomRight, bottom, 0, QUARTER, c)
	}
	if r.bottomLeft > 0 {
		center := [2]f32{b.x + r.bottomLeft, y_end - r.bottomLeft}
		draw_arc(center, r.bottomLeft, bottom, QUARTER, QUARTER, c)
	}
}


// A ring filling the box: its `amount` (0 to 1), clockwise from the top, in
// `c` and the rest in `track`. `thickness` is a share of its radius
draw_ring :: proc(b: clay.BoundingBox, amount, thickness: f32, c, track: clay.Color) {
	radius := min(b.width, b.height) / 2
	center := [2]f32{b.x + b.width / 2, b.y + b.height / 2}
	filled := clamp(amount, 0, 1) * 4

	// A quarter at a time, what is filled of it first
	for i in 0 ..< 4 {
		start := f32(i - 1) * QUARTER
		sweep := clamp(filled - f32(i), 0, 1) * QUARTER
		draw_arc(center, radius, radius * thickness, start, sweep, c)
		draw_arc(center, radius, radius * thickness, start + sweep, QUARTER - sweep, track)
	}
}


// A spinner's steps round its ring, and the part of it its head fades in over
@(private = "file")
SPINNER_SEGMENTS :: 48

@(private = "file")
SPINNER_HEAD :: 0.06


// A ring filling the box, in `c` at its head, `turn` (0 to 1) of the way round,
// fading behind it into `track`. An arc with ends would hop: they have hard
// edges, which at an icon's size move a pixel at a time. `thickness` is a share
// of its radius
draw_spinner :: proc(b: clay.BoundingBox, turn, thickness: f32, c, track: clay.Color) {
	flush_text()

	radius := min(b.width, b.height) / 2
	center := [2]f32{b.x + b.width / 2, b.y + b.height / 2}
	inner := radius * (1 - thickness)
	radii := [4]f32{radius + 0.5, radius - 0.5, inner + 0.5, max(inner - 0.5, 0)}
	head, tail := to_fcolor(c), to_fcolor(track)

	verts: [4 * (SPINNER_SEGMENTS + 1)]sdl.Vertex
	for s in 0 ..= SPINNER_SEGMENTS {
		// How far behind the head, and how much of its color is left there
		behind := f32(s) / SPINNER_SEGMENTS
		left := 1 - behind / (1 - SPINNER_HEAD)
		if left < 0 do left = (behind - (1 - SPINNER_HEAD)) / SPINNER_HEAD
		left = math.pow(left, 1.5)
		color := sdl.FColor{
			math.lerp(tail.r, head.r, left),
			math.lerp(tail.g, head.g, left),
			math.lerp(tail.b, head.b, left),
			math.lerp(tail.a, head.a, left),
		}
		clear := color
		clear.a = 0

		// Outside the ring, its outer edge, its inner edge, inside it
		angle := (turn - behind) * math.TAU - QUARTER
		colors := [4]sdl.FColor{clear, color, color, clear}
		for k in 0 ..< 4 {
			at := center + radii[k] * [2]f32{math.cos(angle), math.sin(angle)}
			verts[s * 4 + k] = {position = {at.x, at.y}, color = colors[k]}
		}
	}

	// Two triangles between each pair of neighboring circles, per step
	indices: [18 * SPINNER_SEGMENTS]i32
	n := 0
	for s in 0 ..< SPINNER_SEGMENTS {
		for k in 0 ..< 3 {
			a, b := i32(s * 4 + k), i32((s + 1) * 4 + k)
			copy(indices[n:], []i32{a, a + 1, b, a + 1, b + 1, b})
			n += 6
		}
	}
	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), &indices[0], len(indices))
}


@(private = "file")
QUARTER :: f32(math.PI / 2)


// A border's width in pixels: at least one, and whole, unless it has none
@(private = "file")
border_pixels :: proc(width: u16, scale: f32) -> f32 {
	if width == 0 do return 0
	return max(math.round(f32(width) * scale), 1)
}


// Part of a ring of the given thickness: `sweep`, a quarter at most, from angle
// `start` (radians, clockwise in screen space), its edges fading out over a pixel
@(private = "file")
draw_arc :: proc(center: [2]f32, radius, thickness, start, sweep: f32, c: clay.Color) {
	if thickness <= 0 || sweep <= 0 {
		return
	}

	flush_text()

	inner := max(radius - thickness, 0)
	fc := to_fcolor(c)
	clear := fc
	clear.a = 0

	// Per step: outside the ring, its outer edge, its inner edge, inside it
	radii := [4]f32{radius + 0.5, radius - 0.5, inner + 0.5, max(inner - 0.5, 0)}
	colors := [4]sdl.FColor{clear, fc, fc, clear}
	if thickness < 1 {
		middle := radius - thickness / 2
		radii[1] = middle
		radii[2] = middle
	}

	verts: [4 * (CORNER_SEGMENTS + 1)]sdl.Vertex
	for s in 0 ..= CORNER_SEGMENTS {
		a := start + f32(s) / CORNER_SEGMENTS * sweep
		ca, sa := math.cos(a), math.sin(a)
		for k in 0 ..< 4 {
			verts[s * 4 + k] = {
				position = {center.x + ca * radii[k], center.y + sa * radii[k]},
				color    = colors[k],
			}
		}
	}

	// Two triangles between each pair of neighboring circles, per step
	indices: [18 * CORNER_SEGMENTS]i32
	n := 0
	for s in 0 ..< CORNER_SEGMENTS {
		for k in 0 ..< 3 {
			a, b := i32(s * 4 + k), i32((s + 1) * 4 + k)
			copy(indices[n:], []i32{a, a + 1, b, a + 1, b + 1, b})
			n += 6
		}
	}

	_ = sdl.RenderGeometry(renderer, nil, &verts[0], len(verts), &indices[0], len(indices))
}


// Icons are Lucide glyphs, centred in the element's bounds. A badge sits on
// the top right corner, half outside: the icon is drawn through two clips that
// leave out the badge's square and a gap around it, so its lines stop short of
// the badge whatever is behind
draw_icon :: proc(data: Icon_Data, b: clay.BoundingBox) {
	badge, has_badge := data.badge.?
	if !has_badge {
		draw_glyph(data.kind, data.size, data.color, b)
		return
	}

	// The badge's square, in pixels (the bounds are scaled, sizes aren't)
	scale := b.width / f32(data.size)
	badge_size := u16(math.round(f32(data.size) * BADGE_SCALE))
	s := f32(badge_size) * scale
	gap := max(1, math.round(scale * f32(data.size) / 14))
	square := clay.BoundingBox{
		math.round(b.x + b.width - s * 0.62),
		math.round(b.y - s * 0.3),
		s,
		s,
	}

	// The icon, left of the notch, then under it (a little past its bounds, as
	// a glyph's edge may be)
	left, top := i32(b.x) - 2, i32(b.y) - 2
	right, bottom := i32(b.x + b.width) + 2, i32(b.y + b.height) + 2
	notch_left := i32(square.x - gap)
	notch_bottom := i32(square.y + s + gap)
	push_clip({left, top, max(notch_left - left, 0), bottom - top})
	draw_glyph(data.kind, data.size, data.color, b)
	pop_clip()
	push_clip({notch_left, notch_bottom, right - notch_left, max(bottom - notch_bottom, 0)})
	draw_glyph(data.kind, data.size, data.color, b)
	pop_clip()

	draw_glyph(badge.kind, badge_size, badge.color, square)
}


// One Lucide glyph of `size`, centred in `b`
@(private = "file")
draw_glyph :: proc(kind: Icon, size: u16, color: clay.Color, b: clay.BoundingBox) {
	font := text_get_font(&text_system, .Icons, size)
	if font == nil do return
	text := text_get(&text_system, font, ICON_GLYPHS[kind])
	if text == nil do return

	// Lucide draws each icon in the em square (baseline to ascent), so centre
	// on the ascent rather than the text height, which includes the line gap
	w, h: i32
	_ = ttf.GetTextSize(text, &w, &h)
	em := f32(ttf.GetFontAscent(font))
	x := math.round(b.x + (b.width - f32(w)) / 2)
	y := math.round(b.y + (b.height - em) / 2)
	draw_text(text, x, y, color)
}
