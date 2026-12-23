package gfx

import "core:c"
import "core:hash"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

import clay "../../vendor/clay-odin"
import sdl "../../vendor/sdl3"
import ttf "../../vendor/sdl3/ttf"

// Fonts, glyph fallback and cached text objects. Clay works in logical
// (DPI-independent) units; fonts are rasterized at size * scale so text stays
// crisp on high-DPI displays, and measurements are divided back by scale


// Clay passes these back in measure/render. The interface, the editor and
// terminal, and rendered Markdown each use their configured family (see
// text_set_source); Icons is always the bundled Lucide
Font_Id :: enum u16 {
	Body,
	SemiBold,
	Bold,
	Icons,
	Editor,
	Editor_Bold,
	Editor_Italic,
	Md_Regular,
	Md_Italic,
	Md_SemiBold,
	Md_Bold,
	Md_Bold_Italic,
	Italic,      // the interface's, for emphasis in plugins' text
	Bold_Italic,
}

// The font id of each Markdown face
MD_FONTS := [Md_Face]Font_Id {
	.Regular     = .Md_Regular,
	.Italic      = .Md_Italic,
	.SemiBold    = .Md_SemiBold,
	.Bold        = .Md_Bold,
	.Bold_Italic = .Md_Bold_Italic,
}

ICON_FONT_DATA := #load("../../assets/fonts/lucide.ttf")

// The editor font's faces, laid out in whole-pixel cells of the regular face's
// width, so that every glyph lands at the same subpixel phase
CELL_FONTS :: bit_set[Font_Id]{.Editor, .Editor_Bold, .Editor_Italic}

// How glyphs are fitted to pixels. Every font is placed at quarter pixels along
// its own (unrounded) advances. The editor font's faces are also hinted, snapped
// only vertically, which keeps code's horizontal strokes crisp. Other fonts
// keep their designed shapes unhinted: FreeType's hinter guesses their edges
// (most have no hints of their own) and can close the gap between a bold i's
// dot and its stem
Glyph_Fit :: enum {
	Hinted,   // light hinting
	Unhinted,
}


// How a font id's glyphs are fitted to pixels
glyph_fit :: proc(id: Font_Id) -> Glyph_Fit {
	return id in CELL_FONTS ? .Hinted : .Unhinted
}

// How glyph edges are smoothed: for an LCD's color subpixels (like ClearType),
// or in gray. Auto uses subpixels below 2x scale when the system does
Antialiasing :: enum {
	Auto,
	Subpixel,
	Grayscale,
}

// Cached ttf.Text objects not drawn for this many frames are destroyed
TEXT_CACHE_EVICT_FRAMES :: 120

// System fonts tried, in order, for characters the bundled fonts lack:
// monospace symbols and box drawing first, then symbols and emoji, then other
// scripts. Missing files are skipped (fallback.odin opens them)
when ODIN_OS == .Windows {
	FALLBACK_FONTS := []string {
		"CascadiaMono.ttf", // box drawing, block elements, powerline, braille
		"seguisym.ttf",     // dingbats, arrows, technical and geometric symbols
		"seguiemj.ttf",     // emoji
		"segoeui.ttf",      // Greek, Cyrillic, Arabic, Hebrew, ...
		"msyh.ttc",         // Chinese
		"YuGothM.ttc",      // Japanese
		"malgun.ttf",       // Korean
		"Nirmala.ttc",      // Indic scripts
		"LeelawUI.ttf",     // Thai, Lao, Khmer
		"ebrima.ttf",       // Ethiopic, N'Ko, Tifinagh
		"gadugi.ttf",       // Cherokee, Canadian syllabics
		"himalaya.ttf",     // Tibetan
		"mmrtext.ttf",      // Myanmar
		"seguihis.ttf",     // historic scripts
		"SimsunExtG.ttf",   // rare CJK extensions
	}
} else when ODIN_OS == .Darwin {
	FALLBACK_FONTS := []string {
		"/System/Library/Fonts/Menlo.ttc",
		"/System/Library/Fonts/Apple Symbols.ttf",
		"/System/Library/Fonts/Apple Color Emoji.ttc",
		"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
		"/System/Library/Fonts/PingFang.ttc",
		"/System/Library/Fonts/Hiragino Sans GB.ttc",
		"/System/Library/Fonts/AppleSDGothicNeo.ttc",
	}
} else {
	FALLBACK_FONTS := []string {
		"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
		"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
		"/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf",
		"/usr/share/fonts/noto/NotoSansSymbols2-Regular.ttf",
		"/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
		"/usr/share/fonts/noto/NotoColorEmoji.ttf",
		"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
		"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
		"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
	}
}

Font_Key :: struct {
	id:   Font_Id,
	size: u16,
}

Text_Key :: struct {
	font: ^ttf.Font,
	hash: u64,
	len:  int,
}

Text_Entry :: struct {
	text:      ^ttf.Text,
	last_used: u64,
}

Text_System :: struct {
	engine:         ^ttf.TextEngine,
	fonts:          map[Font_Key]^ttf.Font,
	fallback_sets:  [dynamic]^Fallback_Set, // owned; one for each size and fit
	backing:        map[^ttf.Font]Backing,  // the fonts that needed fallback fonts
	// Each id's font without fallbacks, for asking what it covers itself
	// (TTF_FontHasGlyph on a font with fallbacks also searches them)
	bare:           [Font_Id]^ttf.Font,
	sources:        [Font_Id]Font_Source,
	texts:          map[Text_Key]Text_Entry,
	char_widths:    map[Font_Key]f32,
	cell_pixels:    map[u16]f32, // the editor font's cell at each size, in device pixels
	metrics:        map[Font_Key]Font_Metrics,
	widths:         map[Width_Key]f32,
	frame:          u64,
	// Bumped whenever fonts are reopened, so measurements made with them are stale
	generation:     u64,
	// Text brightness and contrast the glyph coverage is mapped for (text_set_contrast)
	coverage_for:   [2]f32,
	// How fonts are smoothed (text_set_antialiasing), and the system's subpixels
	antialiasing:   Antialiasing,
	cleartype:      bool, // the system draws subpixel text
	subpixel_order: i32,  // 1 (RGB) or 2 (BGR)
	lcd_blend:      bool, // the renderer has the blend modes subpixel text is drawn with
	// Set up (text_init): settings apply whether or not a renderer is attached
	ready:          bool,
}

// The app's fonts and text objects
text_system: Text_System

// Pixels per logical unit
scale: f32

// Called from background threads when something finished that the main loop
// should draw (the installed font scan); set by the app
wake: proc "contextless" (userdata: rawptr)


// --- Setup -------------------------------------------------------------------------

// Sets up text drawing on gfx.renderer, at gfx.scale
text_init :: proc(ts: ^Text_System) -> bool {
	if !ttf.Init() {
		sdl.Log("TTF_Init failed: %s", sdl.GetError())
		return false
	}
	if !text_attach_renderer(ts) do return false

	ts.coverage_for = -1
	ts.cleartype, ts.subpixel_order = system_subpixel()
	ts.sources = {
		.Body           = bundled_sans(500),
		.SemiBold       = bundled_sans(600),
		.Bold           = bundled_sans(700),
		.Icons          = {data = ICON_FONT_DATA},
		.Editor         = bundled_mono(500),
		.Editor_Bold    = bundled_mono(700),
		.Editor_Italic  = bundled_mono(500, italic = true),
		.Md_Regular     = bundled_sans(400),
		.Md_SemiBold    = bundled_sans(600),
		.Md_Bold        = bundled_sans(700),
		.Md_Italic      = bundled_sans(400, italic = true),
		.Md_Bold_Italic = bundled_sans(700, italic = true),
		.Italic         = bundled_sans(500, italic = true),
		.Bold_Italic    = bundled_sans(700, italic = true),
	}
	ts.ready = true
	return true
}


// A bundled face by weight and style
@(private = "file")
bundled_face :: proc(faces: []Font_Face, weight: int, italic: bool) -> Font_Source {
	for f in faces {
		if f.weight == weight && f.italic == italic {
			return f.source
		}
	}
	panic("no such bundled face")
}


@(private = "file")
bundled_sans :: proc(weight: int, italic := false) -> Font_Source {
	return bundled_face(BUNDLED_MD_FACES[:], weight, italic)
}


@(private = "file")
bundled_mono :: proc(weight: int, italic := false) -> Font_Source {
	return bundled_face(BUNDLED_FACES[:], weight, italic)
}


text_destroy :: proc(ts: ^Text_System) {
	text_clear_caches(ts)
	delete(ts.fonts)
	delete(ts.fallback_sets)
	delete(ts.backing)
	fallbacks_stop()

	for font in ts.bare {
		if font != nil do close_font(font)
	}
	for src in ts.sources do delete(src.path)

	delete(ts.texts)
	delete(ts.char_widths)
	delete(ts.cell_pixels)
	delete(ts.metrics)
	delete(ts.widths)
	ttf.DestroyRendererTextEngine(ts.engine)
	ttf.Quit()
	ts.ready = false
}


// Re-rasterizes everything at a new display scale
set_scale :: proc(ts: ^Text_System, display_scale: f32) {
	if display_scale == scale do return

	scale = display_scale
	if ts.ready do text_clear_caches(ts, keep_fallbacks = true)
}


// Drops every font and text object, the fallback fonts too unless they stand in
// until the new ones are open
text_clear_caches :: proc(ts: ^Text_System, keep_fallbacks := false) {
	for _, entry in ts.texts do ttf.DestroyText(entry.text)
	clear(&ts.texts)
	for _, font in ts.fonts do close_font(font)
	clear(&ts.fonts)
	if keep_fallbacks {
		fallbacks_keep(ts)
	} else {
		fallbacks_clear(ts)
	}

	clear(&ts.char_widths)
	clear(&ts.cell_pixels)
	clear(&ts.metrics)
	clear(&ts.widths)
	ts.generation += 1
}


// --- The renderer ------------------------------------------------------------------
// The text engine draws through gfx.renderer, its glyphs in atlas textures. The
// fonts don't depend on the renderer and stay open, following the settings
// while none is attached

// Makes the text engine on gfx.renderer. Fonts are rasterized again if they
// were for blend modes this renderer lacks, or that it has (subpixel text)
text_attach_renderer :: proc(ts: ^Text_System) -> bool {
	ts.engine = ttf.CreateRendererTextEngine(renderer)
	if ts.engine == nil {
		sdl.Log("TTF_CreateRendererTextEngine failed: %s", sdl.GetError())
		return false
	}

	lcd_blend := renderer_has_lcd_blend()
	if lcd_blend != ts.lcd_blend {
		ts.lcd_blend = lcd_blend
		text_clear_caches(ts, keep_fallbacks = true)
	}
	return true
}


// Drops the text engine and every text object drawn through it: before the
// renderer goes, or once its device was reset, which emptied the atlases
text_detach_renderer :: proc(ts: ^Text_System) {
	for _, entry in ts.texts do ttf.DestroyText(entry.text)
	clear(&ts.texts)

	ttf.DestroyRendererTextEngine(ts.engine)
	ts.engine = nil
}


// --- Fonts -------------------------------------------------------------------------

// Sets what glyph coverage is mapped for (see set_coverage): text of the given
// color, with contrast enhanced by `contrast` (0 = none). When that changes,
// the open fonts take the new mapping as they are, as fonts opened from now
// on do: SDL_ttf lays their text objects out again and rasterizes their
// glyphs again, while the sizes measured (ours and Clay's) stay
text_set_contrast :: proc(ts: ^Text_System, c: clay.Color, contrast: f32) {
	if !ts.ready do return

	// Rec. 601 brightness, in tenths so that similar themes share a mapping
	b := math.round((0.30 * c.r + 0.59 * c.g + 0.11 * c.b) / 255 * 10) / 10
	if ts.coverage_for == {b, contrast} do return

	ts.coverage_for = {b, contrast}

	// The renderer's atlas keeps a fallback's glyphs under the font it backs
	// up, dropped only with that font's own glyphs: they go even where its own
	// mapping stays (a bold face, when only the contrast changed)
	for font in ts.backing do _ = ttf.SetFontCoverageTable(font, nil)
	for set in ts.fallback_sets {
		for fallback in set.fonts do set_coverage(ts, fallback)
	}

	// Each font drops its glyphs, and its text objects their layouts
	for _, font in ts.fonts do set_coverage(ts, font)

	// The texts drawn last frame are laid out and their glyphs uploaded now,
	// before a frame draws: the renderer flushes what it queued before each
	// upload, which is slower and holds more memory
	for _, entry in ts.texts {
		if entry.last_used + 1 >= ts.frame do _ = ttf.UpdateText(entry.text)
	}
}


// Sets how glyph edges are smoothed, re-rasterizing everything when that
// changes. Asks the system for its subpixel settings again
text_set_antialiasing :: proc(ts: ^Text_System, aa: Antialiasing) {
	if !ts.ready do return

	cleartype, order := system_subpixel()
	same := aa == ts.antialiasing && cleartype == ts.cleartype && order == ts.subpixel_order
	if same do return

	ts.antialiasing = aa
	ts.cleartype, ts.subpixel_order = cleartype, order
	text_clear_caches(ts, keep_fallbacks = true)
}


// Whether the renderer can draw subpixel text: its two passes need a custom
// blend mode per color channel, which the software renderer lacks
@(private = "file")
renderer_has_lcd_blend :: proc() -> bool {
	texture := sdl.CreateTexture(renderer, .ARGB8888, .STATIC, 1, 1)
	if texture == nil do return false
	defer sdl.DestroyTexture(texture)

	cover := sdl.ComposeCustomBlendMode(.ZERO, .ONE_MINUS_SRC_COLOR, .ADD, .ZERO, .ONE, .ADD)
	return sdl.SetTextureBlendMode(texture, cover)
}


// The subpixel order fonts are rendered for now (ttf.SetFontLCD), 0 for gray.
// At 2x and above gray is as sharp, as on macOS
@(private)
lcd_order :: proc(ts: ^Text_System) -> i32 {
	if !ts.lcd_blend do return 0

	switch ts.antialiasing {
	case .Subpixel:  return ts.subpixel_order
	case .Grayscale: return 0
	case .Auto:      return ts.cleartype && scale < 2 ? ts.subpixel_order : 0
	}
	return 0
}


// Maps a font's glyph coverage to alpha: grayscale DirectWrite's gamma
// correction (as in Windows Terminal's shader, which Zed uses too) after
// enhancing contrast, which DirectWrite does only for dark text but thin light
// text needs as much. Heavier weights get less, so the gaps in bold letters
// (the dot of an i) stay open; lighter ones more
@(private)
set_coverage :: proc(ts: ^Text_System, font: ^ttf.Font) {
	b, contrast := ts.coverage_for[0], ts.coverage_for[1]
	if b < 0 do return

	k := contrast * clamp(f32(700 - ttf.GetFontWeight(font)) / 300, 0, 2)

	// DirectWrite's alpha correction for a gamma of 1.8 (from Windows Terminal,
	// MIT license, Copyright (c) Microsoft Corporation)
	g := [4]f32 {
		0.1469 * 0x10000 / (255 * 255),
		-0.8911 * 0x100 / 255,
		1.4644 * 0x10000 / (255 * 255),
		-0.3234 * 0x100 / 255,
	}

	table: [256]u8
	for &v, i in table {
		a := f32(i) / 255
		a = a * (k + 1) / (a * k + 1)
		a += a * (1 - a) * ((g[0] * b + g[1]) * a + (g[2] * b + g[3]))
		v = u8(math.round(clamp(a, 0, 1) * 255))
	}
	_ = ttf.SetFontCoverageTable(font, &table[0])
}


// Opens a font for drawing: fitted to pixels as `fit` says, smoothed for the
// subpixel order `lcd` (lcd_order). Any thread
@(private)
open_font :: proc(src: Font_Source, size: f32, fit: Glyph_Fit, lcd: i32) -> ^ttf.Font {
	font := open_font_file(src, size)
	if font == nil do return nil

	// Quarter-pixel positions either way (set after the hinting, which resets them)
	switch fit {
	case .Hinted:   ttf.SetFontHinting(font, .LIGHT_SUBPIXEL)
	case .Unhinted: ttf.SetFontHinting(font, .NONE)
	}
	_ = ttf.SetFontSubpixelPositioning(font, true)
	_ = ttf.SetFontLCD(font, lcd)
	return font
}


// How an open font's glyphs are fitted, for the fallback fonts that back it up
@(private)
font_fit :: proc(font: ^ttf.Font) -> Glyph_Fit {
	return ttf.GetFontHinting(font) == .NONE ? .Unhinted : .Hinted
}


@(private = "file")
open_font_file :: proc(src: Font_Source, size: f32) -> ^ttf.Font {
	props := sdl.CreateProperties()
	defer sdl.DestroyProperties(props)

	// From memory or from a file
	if src.data != nil {
		stream := sdl.IOFromConstMem(raw_data(src.data), uint(len(src.data)))
		_ = sdl.SetPointerProperty(props, ttf.PROP_FONT_CREATE_IOSTREAM_POINTER, stream)
		_ = sdl.SetBooleanProperty(props, ttf.PROP_FONT_CREATE_IOSTREAM_AUTOCLOSE_BOOLEAN, true)
	} else {
		path := strings.clone_to_cstring(src.path, context.temp_allocator)
		_ = sdl.SetStringProperty(props, ttf.PROP_FONT_CREATE_FILENAME_STRING, path)
	}
	_ = sdl.SetFloatProperty(props, ttf.PROP_FONT_CREATE_SIZE_FLOAT, size)
	_ = sdl.SetNumberProperty(props, ttf.PROP_FONT_CREATE_FACE_NUMBER, src.face)

	font := open_with(props)
	if font != nil && src.synthetic_italic {
		ttf.SetFontStyle(font, {.ITALIC})
	}
	return font
}


// Points a font id at another font, dropping what was opened from the old one
text_set_source :: proc(ts: ^Text_System, id: Font_Id, src: Font_Source) {
	old := &ts.sources[id]
	same := old.path == src.path &&
	        raw_data(old.data) == raw_data(src.data) &&
	        old.face == src.face &&
	        old.synthetic_italic == src.synthetic_italic
	if same do return

	ts.generation += 1
	close_fonts(ts, id)

	// The other editor faces are laid out in the regular face's cells
	if id == .Editor {
		close_fonts(ts, .Editor_Bold)
		close_fonts(ts, .Editor_Italic)
		clear(&ts.cell_pixels)
	}

	clear(&ts.widths)
	if ts.bare[id] != nil {
		close_font(ts.bare[id])
		ts.bare[id] = nil
	}

	delete(old.path)
	old^ = src
	old.path = strings.clone(src.path)
}


// Closes the fonts opened for an id, with their text objects and what was
// measured with them. Their fallback fonts back others up too, and stay open
@(private = "file")
close_fonts :: proc(ts: ^Text_System, id: Font_Id) {
	stale := make([dynamic]Font_Key, context.temp_allocator)
	for key, font in ts.fonts {
		if key.id != id do continue
		append(&stale, key)

		drop_texts(ts, font)
		delete_key(&ts.backing, font)
		close_font(font)
	}

	for key in stale {
		delete_key(&ts.fonts, key)
		delete_key(&ts.char_widths, key)
		delete_key(&ts.metrics, key)
	}
}


text_get_font :: proc(ts: ^Text_System, id: Font_Id, size: u16) -> ^ttf.Font {
	if ts.engine == nil do return nil

	key := Font_Key{id, size}
	if font, ok := ts.fonts[key]; ok {
		return font
	}

	pixels := f32(size) * scale
	font := open_font(ts.sources[id], pixels, glyph_fit(id), lcd_order(ts))
	if font == nil {
		sdl.Log("opening font %d failed: %s", i32(id), sdl.GetError())
		return nil
	}
	set_coverage(ts, font)

	// Monospace text in whole-pixel cells
	if id in CELL_FONTS {
		_ = ttf.SetFontCellAdvance(font, cell_pixels(ts, size, id == .Editor ? font : nil))
	}

	ts.fonts[key] = font
	return font
}


// How far a cell font's text advances, in device pixels: whole cells, as
// SDL_ttf lays them out (a glyph's advance rounded to cells, at least one; a
// mark none). The inked extent (TTF_GetStringSize) is wider by a glyph's
// overhang, which would push the next piece of a highlighted line away
cell_text_width :: proc(ts: ^Text_System, font: ^ttf.Font, size: u16, s: string) -> f32 {
	cell := cell_pixels(ts, size, nil)
	if cell <= 0 do return 0

	s := without_missing(ts, font, s)
	cells := 0
	for i := 0; i < len(s); {
		// ASCII is a cell a byte
		if s[i] < 0x80 {
			cells += 1
			i += 1
			continue
		}

		r, n := utf8.decode_rune_in_string(s[i:])
		i += n
		cells += rune_cells(font, r, cell)
	}
	return f32(cells) * cell
}


// The cells a character takes in a cell font: its glyph's advance rounded
@(private = "file")
rune_cells :: proc(font: ^ttf.Font, r: rune, cell: f32) -> int {
	minx, maxx, miny, maxy, advance: c.int
	if !ttf.GetGlyphMetrics(font, u32(r), &minx, &maxx, &miny, &maxy, &advance) {
		return 1
	}
	if advance <= 0 do return 0
	return max(int(math.round(f32(advance) / cell)), 1)
}


// The editor font's cell at `size`, in device pixels: the regular face's
// advance, rounded to whole pixels. Measured on `regular` (that face, before it
// is laid out in cells) or the face opened for it
@(private = "file")
cell_pixels :: proc(ts: ^Text_System, size: u16, regular: ^ttf.Font) -> f32 {
	if px, ok := ts.cell_pixels[size]; ok {
		return px
	}

	font := regular != nil ? regular : text_get_font(ts, .Editor, size)
	if font == nil do return 0
	if px, ok := ts.cell_pixels[size]; ok {
		return px // measured while opening the regular face
	}

	// Over many characters, so fractional advances come out exact
	SAMPLE :: "0000000000000000000000000000000000000000000000000000000000000000"
	w, h: i32
	_ = ttf.GetStringSize(font, SAMPLE, len(SAMPLE), &w, &h)
	px := max(math.round(f32(w) / len(SAMPLE)), 1)

	ts.cell_pixels[size] = px
	return px
}


// Whether the font itself has a glyph for `r`, as opposed to one of
// its fallbacks. Fallback glyphs have their own advance, so monospace layouts
// (editor, terminal) draw them separately at their column
font_has_own_glyph :: proc(ts: ^Text_System, id: Font_Id, r: rune) -> bool {
	if r < 0x80 do return true

	if ts.bare[id] == nil {
		ts.bare[id] = open_font_file(ts.sources[id], 12)
		if ts.bare[id] == nil do return true
	}
	return ttf.FontHasGlyph(ts.bare[id], u32(r))
}


// --- Text objects ------------------------------------------------------------------

// A cached ttf.Text for the given string, created if needed
text_get :: proc(ts: ^Text_System, font: ^ttf.Font, s: string) -> ^ttf.Text {
	key := Text_Key{font, hash.fnv64a(transmute([]u8)s), len(s)}
	if entry, ok := &ts.texts[key]; ok {
		entry.last_used = ts.frame
		return entry.text
	}

	ensure_fallbacks(ts, font, s)
	shown := without_missing(ts, font, s)
	text := ttf.CreateText(ts.engine, font, cstring(raw_data(shown)), uint(len(shown)))
	if text == nil do return nil

	// Otherwise SDL_ttf hides leading whitespace, shifting runs that start with a space
	_ = ttf.SetTextWrapWhitespaceVisible(text, true)
	ts.texts[key] = {text, ts.frame}
	return text
}


// Drops a font's text objects
@(private)
drop_texts :: proc(ts: ^Text_System, font: ^ttf.Font) {
	dead := make([dynamic]Text_Key, context.temp_allocator)
	for key, entry in ts.texts {
		if key.font != font do continue
		ttf.DestroyText(entry.text)
		append(&dead, key)
	}
	for key in dead do delete_key(&ts.texts, key)
}


// Evicts text objects that haven't been drawn recently. Scans the cache only
// every 64 frames
text_end_frame :: proc(ts: ^Text_System) {
	ts.frame += 1
	if ts.frame % 64 != 0 do return

	stale := make([dynamic]Text_Key, context.temp_allocator)
	for key, entry in ts.texts {
		if ts.frame - entry.last_used > TEXT_CACHE_EVICT_FRAMES {
			ttf.DestroyText(entry.text)
			append(&stale, key)
		}
	}
	for key in stale do delete_key(&ts.texts, key)
}


// Advance width of one character of a monospace font, in logical pixels: the
// cell for the editor font (whole device pixels), else measured over many
// characters so fractional advances come out exact
text_char_width :: proc(ts: ^Text_System, id: Font_Id, size: u16) -> f32 {
	key := Font_Key{id, size}
	if w, ok := ts.char_widths[key]; ok {
		return w
	}

	font := text_get_font(ts, id, size)
	if font == nil do return 8

	// The editor font's faces advance by whole cells
	width: f32
	if id in CELL_FONTS {
		width = cell_pixels(ts, size, nil) / scale
	} else {
		SAMPLE :: "0000000000000000000000000000000000000000000000000000000000000000"
		w, h: i32
		_ = ttf.GetStringSize(font, SAMPLE, len(SAMPLE), &w, &h)
		width = f32(w) / len(SAMPLE) / scale
	}

	ts.char_widths[key] = width
	return width
}


// --- Measuring proportional text (rendered Markdown) -------------------------------
// In logical pixels. Without a text engine (unit tests) each character is half
// the font size wide

Width_Key :: struct {
	font: Font_Key,
	hash: u64,
	len:  int,
}

// Cached widths are dropped when this many have built up
@(private = "file")
WIDTH_CACHE_MAX :: 1 << 16

// Ascent, descent, height and capitals' height (an H's) of a font, in logical
// pixels
Font_Metrics :: struct {
	ascent, descent, height, cap_height: f32,
}


font_metrics :: proc(ts: ^Text_System, id: Font_Id, size: u16) -> Font_Metrics {
	if ts.engine == nil do return metrics_guess(size)

	key := Font_Key{id, size}
	if m, ok := ts.metrics[key]; ok {
		return m
	}

	font := text_get_font(ts, id, size)
	if font == nil do return metrics_guess(size)

	m := Font_Metrics {
		ascent     = f32(ttf.GetFontAscent(font)) / scale,
		descent    = f32(-ttf.GetFontDescent(font)) / scale,
		height     = f32(ttf.GetFontHeight(font)) / scale,
		cap_height = metrics_guess(size).cap_height,
	}

	// The capitals' height from an H, when the font has one
	minx, maxx, miny, maxy, advance: c.int
	if ttf.GetGlyphMetrics(font, 'H', &minx, &maxx, &miny, &maxy, &advance) {
		m.cap_height = f32(maxy) / scale
	}

	ts.metrics[key] = m
	return m
}


// Metrics for a font that isn't loaded, from its size
@(private = "file")
metrics_guess :: proc(size: u16) -> Font_Metrics {
	s := f32(size)
	return {ascent = s * 0.8, descent = s * 0.25, height = s * 1.05, cap_height = s * 0.7}
}


// The size of `s` (one line) drawn in a font, in device pixels
string_pixels :: proc(ts: ^Text_System, font: ^ttf.Font, s: string) -> [2]i32 {
	ensure_fallbacks(ts, font, s)
	shown := without_missing(ts, font, s)

	w, h: i32
	_ = ttf.GetStringSize(font, cstring(raw_data(shown)), uint(len(shown)), &w, &h)
	return {w, h}
}


// Width of `s` (one line) drawn in a font, cached
text_width :: proc(ts: ^Text_System, id: Font_Id, size: u16, s: string) -> f32 {
	if len(s) == 0 do return 0
	if ts.engine == nil do return f32(strings.rune_count(s)) * f32(size) * 0.5

	key := Width_Key{{id, size}, hash.fnv64a(transmute([]u8)s), len(s)}
	if w, ok := ts.widths[key]; ok {
		return w
	}

	font := text_get_font(ts, id, size)
	if font == nil do return 0

	w := string_pixels(ts, font, s).x
	if len(ts.widths) >= WIDTH_CACHE_MAX do clear(&ts.widths)
	width := f32(w) / scale
	ts.widths[key] = width
	return width
}


// How many bytes of `s` fit in `max_w` (at least one character)
text_fit :: proc(ts: ^Text_System, id: Font_Id, size: u16, s: string, max_w: f32) -> int {
	if len(s) == 0 do return 0

	n := 0

	// Without a text engine, every character is half the font size wide
	if ts.engine == nil {
		cols := max(int(max_w / (f32(size) * 0.5)), 0)
		for _, i in s {
			if cols == 0 do return max(i, first_rune_len(s))
			cols -= 1
		}
		return len(s)
	}

	if font := text_get_font(ts, id, size); font != nil {
		ensure_fallbacks(ts, font, s)
		shown := without_missing(ts, font, s)

		mw: i32
		ml: uint
		max_px := i32(max_w * scale)
		text := cstring(raw_data(shown))
		_ = ttf.MeasureString(font, text, uint(len(shown)), max_px, &mw, &ml)
		n = int(ml)
	}
	return max(n, first_rune_len(s))
}


// The character boundary in `s` nearest to x
text_index_at :: proc(ts: ^Text_System, id: Font_Id, size: u16, s: string, x: f32) -> int {
	if x <= 0 || len(s) == 0 {
		return 0
	}

	i := min(text_fit(ts, id, size, s, x), len(s))
	if text_width(ts, id, size, s[:i]) > x do i = 0 // the first character alone is wider
	if i >= len(s) do return len(s)

	// The nearer edge of the character at i
	_, n := utf8.decode_rune_in_string(s[i:])
	left := text_width(ts, id, size, s[:i])
	right := text_width(ts, id, size, s[:i + n])
	return x - left <= right - x ? i : i + n
}


@(private = "file")
first_rune_len :: proc(s: string) -> int {
	_, n := utf8.decode_rune_in_string(s)
	return n
}


// --- Carets in a line of text ------------------------------------------------------
// Where the text engine puts a one-line string's characters when it draws it
// (text_width is the inked extent, which counts a trailing space short). In
// logical pixels. Without a text engine each character is half the font size.
// The engine's boxes are ink: a character's starts at its ink, a space's where
// it starts

// The x of the character boundary at byte i
text_caret_x :: proc(ts: ^Text_System, id: Font_Id, size: u16, s: string, i: int) -> f32 {
	if i <= 0 || len(s) == 0 {
		return 0
	}
	if ts.engine == nil {
		return f32(strings.rune_count(s[:min(i, len(s))])) * f32(size) * 0.5
	}

	// The end: where one more space would start, as a caret before a space in the
	// text is. The last character's own box would be its ink, which can reach
	// past where the next character starts, and for a space its advance rounded
	// down: a trailing space barely moved the caret
	if i >= len(s) {
		padded := strings.concatenate({s, " "}, context.temp_allocator)
		return text_caret_x(ts, id, size, padded, len(s))
	}

	font := text_get_font(ts, id, size)
	if font == nil do return 0
	text := text_get(ts, font, s)
	if text == nil do return 0

	// The start of the character at i (a space's is where it starts, as it has
	// no ink)
	sub: ttf.SubString
	_ = ttf.GetTextSubString(text, i32(i), &sub)
	return f32(sub.rect.x) / scale
}


// The character boundary nearest to x
text_caret_at :: proc(ts: ^Text_System, id: Font_Id, size: u16, s: string, x: f32) -> int {
	if x <= 0 || len(s) == 0 {
		return 0
	}

	// Without a text engine: the nearest column
	if ts.engine == nil {
		cols := int(x / (f32(size) * 0.5) + 0.5)
		for _, i in s {
			if cols == 0 do return i
			cols -= 1
		}
		return len(s)
	}

	font := text_get_font(ts, id, size)
	if font == nil do return 0
	text := text_get(ts, font, s)
	if text == nil do return 0

	// The character under x, then whichever of its edges is nearer
	sub: ttf.SubString
	px := x * scale
	_ = ttf.GetTextSubStringForPoint(text, i32(px), 0, &sub)
	if px < f32(sub.rect.x) + f32(sub.rect.w) / 2 {
		return int(sub.offset)
	}
	return min(int(sub.offset + sub.length), len(s))
}
