package editor

// Perf phase for fallback fonts (gfx/fallback.odin): the first unusual character
// at a size, a zoom step and fonts opened again don't wait for them

import "core:time"

import ttf "../vendor/sdl3/ttf"
import "gfx"
import "uitime"

@(private = "file")
Step :: enum {
	First,  // no size this near is open: blank until it is
	Zoomed, // another size stands in
	Again,  // fonts are dropped while a set is being opened
	Kept,   // fonts are opened anew, for another smoothing and another scale
}

// Sizes nothing else uses
@(private = "file")
SIZES := [Step]u16 {
	.First  = 37,
	.Zoomed = 39,
	.Again  = 41,
	.Kept   = 43,
}

@(private = "file")
SAMPLE :: "→ ✓ 漢字"

// How long a set may take to open before the phase gives up
@(private = "file")
OPEN_LIMIT :: 20 * time.Second

@(private = "file")
state: struct {
	step:    Step,
	started: bool,
	since:   time.Tick,
	worst:   time.Duration, // of the UI thread's share in a frame
	before:  f32,           // the sample's width until its fonts are open
	width:   f32,           // and at the first size, with them
}


@(private)
phase_fallback_fonts :: proc(p: ^Perf, frame: int) -> bool {
	ts := &gfx.text_system
	s := &state

	// Those the phases before asked for land first; only this phase's count
	if !s.started {
		if gfx.fallbacks_opening(ts) do return false

		s.started = true
		if s.step == .First {
			gfx.text_clear_caches(ts)
			g.measure_stale = true
			s.worst = 0
			_ = uitime.take(&gfx.fallback_ui)
		}
		fallbacks_ask(p)
		return false
	}
	s.worst = max(s.worst, uitime.take(&gfx.fallback_ui))

	waited := time.tick_since(s.since)
	if gfx.fallbacks_opening(ts) && waited < OPEN_LIMIT {
		return false
	}

	fallbacks_landed(p)
	s.started = false
	if s.step != max(Step) {
		s.step += Step(1)
		return false
	}

	worst := time.duration_milliseconds(s.worst)
	result(p, "fallback fonts, UI thread, worst", worst, "ms", 2)
	state = {}
	return true
}


// Measures the sample at the step's size, as the first text with characters
// the font lacks
@(private = "file")
fallbacks_ask :: proc(p: ^Perf) {
	ts := &gfx.text_system
	s := &state
	size := SIZES[s.step]
	if s.step == .Kept do fallbacks_kept(p)

	font := gfx.text_get_font(ts, .Body, size)
	t := time.tick_now()
	s.before = gfx.text_width(ts, .Body, size, SAMPLE)
	took := ms_since(t)
	s.since = time.tick_now()
	check(p, "fallback fonts open off the UI thread", gfx.fallbacks_opening(ts))

	switch s.step {
	case .First:
		result(p, "first text needing fallback fonts", took, "ms", 2)
		check(p, "nothing stands in for the first", !has_sample(font))
	case .Zoomed:
		result(p, "the first at another size", took, "ms", 2)
		check(p, "another size stands in", has_sample(font))
	case .Kept:
		check(p, "sets of before stand in", has_sample(font))
	case .Again:
		gfx.text_clear_caches(ts)
		g.measure_stale = true
		check(p, "dropping fonts drops those on their way", !gfx.fallbacks_opening(ts))
		s.before = gfx.text_width(ts, .Body, size, SAMPLE)
	}
}


// With a set open: other fonts for another smoothing, and back, have it at
// once; at another display scale it stands in, and is there still going back
@(private = "file")
fallbacks_kept :: proc(p: ^Perf) {
	ts := &gfx.text_system
	size := SIZES[.Again]
	scale := gfx.scale
	smoothing := ts.antialiasing
	other: gfx.Antialiasing = smoothing == .Grayscale ? .Subpixel : .Grayscale

	kept := true
	for aa in ([]gfx.Antialiasing{other, smoothing}) {
		gfx.text_set_antialiasing(ts, aa)
		kept &= shows_sample(size) && !gfx.fallbacks_opening(ts)
	}
	check(p, "another smoothing keeps the fallback fonts", kept)

	gfx.set_scale(ts, scale * 1.25)
	stands_in := shows_sample(size) && gfx.fallbacks_opening(ts)
	check(p, "they stand in at another display scale", stands_in)
	gfx.set_scale(ts, scale)
	back := shows_sample(size) && !gfx.fallbacks_opening(ts)
	check(p, "and are there going back", back)

	// Opened anew once more: the set stands in for the step's size, then goes
	gfx.text_clear_caches(ts, keep_fallbacks = true)
	g.measure_stale = true
}


// Measures the sample in the interface's font: whether no character is missing
@(private = "file")
shows_sample :: proc(size: u16) -> bool {
	ts := &gfx.text_system
	_ = gfx.text_width(ts, .Body, size, SAMPLE)
	return has_sample(gfx.text_get_font(ts, .Body, size))
}


// Checks the fonts that landed are used, and shared
@(private = "file")
fallbacks_landed :: proc(p: ^Perf) {
	ts := &gfx.text_system
	s := &state
	size := SIZES[s.step]

	opened := !gfx.fallbacks_opening(ts)
	check(p, "the fallback fonts open", opened)
	if !opened do return
	if s.step == .First do result(p, "opening them", ms_since(s.since), "ms")

	font := gfx.text_get_font(ts, .Body, size)
	width := gfx.text_width(ts, .Body, size, SAMPLE)
	check(p, "text takes them once open", has_sample(font) && width != s.before)

	// A size up, the same text is wider: what stood in is gone
	if s.step == .First do s.width = width
	if s.step == .Zoomed do check(p, "at the text's own size", width > s.width)

	// Those from before the fonts were opened anew are closed by then
	old := 0
	for set in ts.fallback_sets {
		if set.old do old += 1
	}
	check(p, "sets no longer used are closed", old == 0)

	// Another font of the size has them at once, the same ones
	sets := len(ts.fallback_sets)
	bold := gfx.text_get_font(ts, .SemiBold, size)
	_ = gfx.text_width(ts, .SemiBold, size, SAMPLE)
	shared := has_sample(bold) && len(ts.fallback_sets) == sets
	check(p, "fonts of a size share them", shared && !gfx.fallbacks_opening(ts))
}


@(private = "file")
has_sample :: proc(font: ^ttf.Font) -> bool {
	for r in SAMPLE {
		if !ttf.FontHasGlyph(font, u32(r)) do return false
	}
	return true
}
