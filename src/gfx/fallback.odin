package gfx

// Fallback fonts: the system's fonts for characters a font lacks
// (FALLBACK_FONTS). Opening them all takes milliseconds, seconds from a cold
// disk, so a thread does it: a set of them for each size and fit, shared by every
// font of that size (Body and SemiBold, an editor's faces). A font gets its set
// once some text needs a character it lacks (ensure_fallbacks).
//
// Until its set is open another size's stands in, so a zoom step doesn't blink,
// nor another display scale (the sets of before are kept until the new are open);
// with none open yet the characters missing are left blank rather than drawn as
// boxes. fallbacks_frame, at a frame's start, attaches the sets that are open,
// and what was measured and laid out without them is done again.
//
// SDL_ttf opens faces under a lock of its own but closes them without it, which
// FreeType doesn't allow beside another thread's opening: every font is opened
// and closed through open_with and close_font, under `font_lock`. A font is
// otherwise used by one thread at a time: the opener's, then the UI's

import "base:runtime"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import sdl "../../vendor/sdl3"
import ttf "../../vendor/sdl3/ttf"
import "../uitime"


// The fallback fonts at a size, open or on their way
Fallback_Set :: struct {
	id:    u64, // for the opener; never reused
	size:  f32, // in pixels
	fit:   Glyph_Fit,
	fonts: [dynamic]^ttf.Font, // owned; in FALLBACK_FONTS' order
	ready: bool,
	old:   bool, // from before the fonts were opened anew, not asked for since
}

// What backs a font up
Backing :: struct {
	set:      ^Fallback_Set, // its size's
	stand_in: ^Fallback_Set, // another size's, attached until `set` is ready
}

@(private = "file")
Fallback_Request :: struct {
	set:   u64,
	size:  f32,
	fit:   Glyph_Fit,
	lcd:   i32,
	epoch: u64,
}

@(private = "file")
Fallback_Result :: struct {
	set:   u64,
	fonts: [dynamic]^ttf.Font, // owned
}

@(private = "file")
opener: struct {
	thread:   ^thread.Thread, // started by the first request
	epoch:    u64, // atomic; requests of an earlier one aren't wanted anymore

	// Shared, under the mutex
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	stop:     bool,
	requests: [dynamic]Fallback_Request,
	results:  [dynamic]Fallback_Result,
	closing:  [dynamic]^ttf.Font, // of sets let go of, which take a while to close
}

// Held while a font is opened or closed
@(private)
font_lock: sync.Mutex

@(private = "file")
next_set_id: u64

// Backing fonts up: its share of the UI thread, which the perf suite limits
@(thread_local)
fallback_ui: uitime.Share


// --- UI thread ---------------------------------------------------------------------

// Backs `font` up with the fallback fonts if `s` has a character it lacks
ensure_fallbacks :: proc(ts: ^Text_System, font: ^ttf.Font, s: string) {
	if font in ts.backing || !lacks_character(font, s) {
		return
	}
	uitime.timed(&fallback_ui)

	set := fallback_set(ts, ttf.GetFontSize(font), font_fit(font))
	b := Backing{set = set}
	if !set.ready do b.stand_in = nearest_ready(ts, set)

	attached := set.ready ? set : b.stand_in
	if attached != nil do attach(font, attached)
	ts.backing[font] = b
}


// Attaches the sets that finished opening to the fonts waiting for them. True
// when there were any: text measured with those fonts is measured again
fallbacks_frame :: proc(ts: ^Text_System) -> bool {
	if !fallbacks_opening(ts) do return false
	uitime.timed(&fallback_ui)

	results: []Fallback_Result
	if sync.guard(&opener.mutex) {
		results = slice.clone(opener.results[:], context.temp_allocator)
		clear(&opener.results)
	}
	landed := false
	for r in results {
		for set in ts.fallback_sets {
			if set.id != r.set do continue
			set.fonts = r.fonts
			set.ready = true
			set_landed(ts, set)
			landed = true
		}
	}
	if !landed do return false

	// What stood in from before the fonts were opened anew has done so
	if !fallbacks_opening(ts) do close_old(ts)

	clear(&ts.widths)
	ts.generation += 1
	return true
}


// Whether fonts wait for fallback fonts that are being opened: text may show
// with characters left blank or of another size
fallbacks_opening :: proc(ts: ^Text_System) -> bool {
	for set in ts.fallback_sets {
		if !set.ready do return true
	}
	return false
}


// A string as it is drawn for now: with nothing to draw a character with yet, it
// is left blank, a space for each of its bytes, so places in the string stay
// (temp)
@(private)
without_missing :: proc(ts: ^Text_System, font: ^ttf.Font, s: string) -> string {
	b, backed := ts.backing[font]
	if !backed || b.set.ready || b.stand_in != nil {
		return s
	}

	out := make([]u8, len(s), context.temp_allocator)
	copy(out, s)
	for r, i in s {
		if r < 0x80 || ttf.FontHasGlyph(font, u32(r)) {
			continue
		}
		for k := i; k < len(s) && (k == i || s[k] & 0xc0 == 0x80); k += 1 {
			out[k] = ' '
		}
	}
	return string(out)
}


// Closes every set, those on their way too. After the fonts they back up
@(private)
fallbacks_clear :: proc(ts: ^Text_System) {
	drop_requests()
	for set in ts.fallback_sets {
		close_all(set.fonts)
		free(set)
	}
	clear(&ts.fallback_sets)
	clear(&ts.backing)
}


// Keeps the open sets when the fonts are opened anew (another scale or
// smoothing), after those closed: a size asked for again has its set at once, and
// the others stand in until the new ones are open. Sets on their way are asked
// for again as they are needed
@(private)
fallbacks_keep :: proc(ts: ^Text_System) {
	if !fallbacks_opening(ts) do close_old(ts)

	drop_requests()
	#reverse for set, i in ts.fallback_sets {
		if !set.ready {
			free(set)
			ordered_remove(&ts.fallback_sets, i)
			continue
		}

		set.old = true
		for font in set.fonts do _ = ttf.SetFontLCD(font, lcd_order(ts))
	}
	clear(&ts.backing)
}


// Has the opener close the sets not asked for since the fonts were opened anew,
// once no font has them: nothing else uses their fonts then
@(private = "file")
close_old :: proc(ts: ^Text_System) {
	sync.guard(&opener.mutex)
	#reverse for set, i in ts.fallback_sets {
		if !set.old do continue
		append(&opener.closing, ..set.fonts[:])
		delete(set.fonts)
		free(set)
		ordered_remove(&ts.fallback_sets, i)
	}
	sync.cond_signal(&opener.cond)
}


// What the opener was asked for and didn't hand over isn't wanted anymore
@(private = "file")
drop_requests :: proc() {
	sync.atomic_add(&opener.epoch, 1)
	sync.guard(&opener.mutex)
	clear(&opener.requests)
	for r in opener.results do close_all(r.fonts)
	clear(&opener.results)
}


// Ends the opener's thread, which finishes the font it is opening. After
// fallbacks_clear
@(private)
fallbacks_stop :: proc() {
	if opener.thread == nil do return

	if sync.guard(&opener.mutex) do opener.stop = true
	sync.cond_signal(&opener.cond)
	thread.join(opener.thread)
	thread.destroy(opener.thread)

	for r in opener.results do close_all(r.fonts)
	delete(opener.results)
	delete(opener.requests)
	close_all(opener.closing)
	opener = {}
}


// Opens a font as `props` says. Any thread
@(private)
open_with :: proc(props: sdl.PropertiesID) -> ^ttf.Font {
	sync.guard(&font_lock)
	return ttf.OpenFontWithProperties(props)
}


@(private)
close_font :: proc(font: ^ttf.Font) {
	sync.guard(&font_lock)
	ttf.CloseFont(font)
}


@(private = "file")
close_all :: proc(fonts: [dynamic]^ttf.Font) {
	for font in fonts do close_font(font)
	delete(fonts)
}


@(private = "file")
lacks_character :: proc(font: ^ttf.Font, s: string) -> bool {
	for r in s {
		if r >= 0x80 && !ttf.FontHasGlyph(font, u32(r)) {
			return true
		}
	}
	return false
}


// The set for a size, asked for if it is new
@(private = "file")
fallback_set :: proc(ts: ^Text_System, size: f32, fit: Glyph_Fit) -> ^Fallback_Set {
	for set in ts.fallback_sets {
		if set.size == size && set.fit == fit {
			set.old = false
			return set
		}
	}

	next_set_id += 1
	set := new(Fallback_Set)
	set.id, set.size, set.fit = next_set_id, size, fit
	append(&ts.fallback_sets, set)

	if opener.thread == nil {
		opener.requests = make([dynamic]Fallback_Request)
		opener.results = make([dynamic]Fallback_Result)
		opener.closing = make([dynamic]^ttf.Font)
		opener.thread = thread.create_and_start(opener_proc, runtime.default_context())
	}
	request := Fallback_Request {
		set   = set.id,
		size  = size,
		fit   = fit,
		lcd   = lcd_order(ts),
		epoch = sync.atomic_load(&opener.epoch),
	}
	if sync.guard(&opener.mutex) do append(&opener.requests, request)
	sync.cond_signal(&opener.cond)
	return set
}


// The open set of the size nearest to a set's, if there is one of its fit
@(private = "file")
nearest_ready :: proc(ts: ^Text_System, to: ^Fallback_Set) -> ^Fallback_Set {
	best: ^Fallback_Set
	for set in ts.fallback_sets {
		if !set.ready || set.fit != to.fit {
			continue
		}
		if best == nil || math.abs(set.size - to.size) < math.abs(best.size - to.size) {
			best = set
		}
	}
	return best
}


@(private = "file")
attach :: proc(font: ^ttf.Font, set: ^Fallback_Set) {
	for fallback in set.fonts {
		_ = ttf.AddFallbackFont(font, fallback)
	}
}


// A set is open: the fonts waiting for it get it in place of what stood in, and
// lay their text out again
@(private = "file")
set_landed :: proc(ts: ^Text_System, set: ^Fallback_Set) {
	for fallback in set.fonts do set_coverage(ts, fallback)

	for font, &b in ts.backing {
		if b.set != set do continue

		// Text objects made without it hold blanks
		drop_texts(ts, font)
		if b.stand_in != nil {
			for fallback in b.stand_in.fonts {
				ttf.RemoveFallbackFont(font, fallback)
			}
			b.stand_in = nil
		}
		attach(font, set)
		drop_layouts(ts, font)
	}
}


// SDL_ttf keeps a font's last layouts when its fallbacks change: a change of
// its coverage table drops them
@(private = "file")
drop_layouts :: proc(ts: ^Text_System, font: ^ttf.Font) {
	other: [256]u8
	_ = ttf.SetFontCoverageTable(font, &other[0])
	_ = ttf.SetFontCoverageTable(font, nil)
	set_coverage(ts, font)
}


// --- The opener's thread -----------------------------------------------------------

@(private = "file")
opener_proc :: proc() {
	paths := fallback_paths()
	defer {
		for path in paths do delete(path)
		delete(paths)
	}

	for {
		request, ok := next_request()
		if !ok do return

		// Dropped between two fonts once it isn't wanted
		fonts := make([dynamic]^ttf.Font, 0, len(paths))
		for path in paths {
			if sync.atomic_load(&opener.epoch) != request.epoch do break
			font := open_font({path = path}, request.size, request.fit, request.lcd)
			if font != nil do append(&fonts, font)
		}
		free_all(context.temp_allocator)

		wanted := false
		if sync.guard(&opener.mutex) {
			wanted = sync.atomic_load(&opener.epoch) == request.epoch
			if wanted do append(&opener.results, Fallback_Result{request.set, fonts})
		}
		if !wanted {
			close_all(fonts)
			continue
		}
		if wake != nil do wake(nil)
	}
}


// Waits for a set to open, closing the fonts let go of meanwhile. False once
// stopping
@(private = "file")
next_request :: proc() -> (request: Fallback_Request, ok: bool) {
	sync.guard(&opener.mutex)
	for !opener.stop && len(opener.requests) == 0 {
		font, any := pop_safe(&opener.closing)
		if !any {
			sync.cond_wait(&opener.cond, &opener.mutex)
			continue
		}

		sync.unlock(&opener.mutex)
		close_font(font)
		sync.lock(&opener.mutex)
	}
	if opener.stop do return
	return pop_front(&opener.requests), true
}


// The FALLBACK_FONTS that exist on this system (owned, as are the paths)
@(private = "file")
fallback_paths :: proc() -> []string {
	when ODIN_OS == .Windows {
		windir := os.get_env("WINDIR", context.temp_allocator)
		windows := windir != "" ? windir : `C:\Windows`
		font_dir := strings.concatenate({windows, `\Fonts\`}, context.temp_allocator)
	} else {
		font_dir := ""
	}

	paths := make([dynamic]string, context.temp_allocator)
	for name in FALLBACK_FONTS {
		path := strings.concatenate({font_dir, name}, context.temp_allocator)
		if os.exists(path) do append(&paths, strings.clone(path))
	}
	return slice.clone(paths[:])
}
