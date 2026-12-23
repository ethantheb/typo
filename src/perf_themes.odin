package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import sdl "../vendor/sdl3"
import "gfx"

// Perf phase: a theme switch draws text as a fresh start in that theme would.
// Glyph coverage is mapped for the theme's text (gfx.text_set_contrast), so a
// theme the theme list shows, before Enter or Esc, maps every open font again,
// fallback fonts included. The window read back then is held to the same
// window once every font is opened anew for that theme, as at startup: from
// dark to light, back, and a text contrast change alone (which keeps a bold
// face's own mapping, not its fallbacks'). Each switch's time is a result


@(private = "file")
Theme_Round :: enum {
	To_Light, // the theme list's light themes: Typo Light
	To_Dark,  // and back to Typo Dark
	Contrast, // the text contrast setting, the theme kept
}

@(private = "file")
ROUND_NAMES := [Theme_Round]string {
	.To_Light = "dark to light",
	.To_Dark  = "light to dark",
	.Contrast = "text contrast",
}

@(private = "file")
Theme_Step :: enum {
	Settle,   // the files loaded and shown; then the settings window opens
	Picker,   // the settings shown: Enter on the theme's row
	Switch,   // the list shown (or no list): the switch, timed
	Timed,    // the switch's frame drawn: its time is a result
	Switched, // shown and still: read back
	Fresh,    // read: every font opened anew for the theme, as at startup
	Compared, // shown and still: read back and compared; the list closes
	Closed,   // the settings window closing
}

@(private = "file")
switch_state: struct {
	round:     Theme_Round,
	step:      Theme_Step,
	mark:      int,     // the frame the step began
	switch_ms: f64,     // the switch's own time, before its frame
	switched:  [][4]u8, // owned; the window read back after the switch

	// As they were before the phase
	before:    string,  // owned; the file focused
	contrast:  f64,
	sidebar:   bool,
}

// Text in every font: the interface's, rendered Markdown's faces, the editor's,
// each with characters only fallback fonts have
@(private = "file")
THEMES_MD :: `# Theme switch ✓

Body text with **bold ✓ 漢字 →**, *italic ✓ →*, ` + "`code ✓ 漢`" + ` and a
[link ✓](https://example.com).

- a list item ✓
- **bold item 漢字**

> A quote ✓ →

` + "```odin" + `
main :: proc() {} // ✓ 漢字 ┌─┐
` + "```" + `

| a ✓ | **b 漢** |
|-----|---------|
| → | ✓ |
`

@(private = "file")
THEMES_CODE :: `package themes

// A comment with box drawing ┌─┐ └─┘ and ✓ → 漢字
main :: proc() {
	s := "a string ✓ 漢字"
	x := 42 + 0x1f
	if x > 1 do return
}
`


@(private)
phase_theme_switch :: proc(p: ^Perf, frame: int) -> bool {
	s := &switch_state
	if frame == 0 {
		theme_switch_begin(p)
		return false
	}

	waited := frame - s.mark
	settled := !g.animating && !gfx.fallbacks_opening(&gfx.text_system)
	still := settled && waited >= 3
	w := &g.settings_window

	switch s.step {
	case .Settle:
		if !still do return false
		if s.round == .Contrast {
			theme_step(.Switch, frame)
			return false
		}
		settings_window_toggle()
		theme_step(.Picker, frame)

	case .Picker:
		if !still do return false
		settings_focus_item(Setting.Theme)
		perf_press(sdl.K_RETURN)
		check(p, "the theme list opens", w.picking && w.picker == .Theme)
		theme_step(.Switch, frame)

	case .Switch:
		if !still do return false

		// What the switch changes, timed on its own; its frame next
		before := gfx.text_system.coverage_for
		t := time.tick_now()
		switch s.round {
		case .To_Light: perf_press(sdl.K_RIGHT)
		case .To_Dark:  perf_press(sdl.K_LEFT)
		case .Contrast:
			g.settings.user.text_contrast = s.contrast + 1
			settings_changed()
		}
		s.switch_ms = ms_since(t)
		changed := gfx.text_system.coverage_for != before
		check(p, fmt.tprintf("%s: glyphs mapped anew", ROUND_NAMES[s.round]), changed)
		theme_step(.Timed, frame)

	case .Timed:
		frame_ms := 0.0
		if n := len(p.frames); n > 0 {
			last := p.frames[n - 1]
			frame_ms = last[.Update] + last[.Render]
		}
		name := fmt.tprintf("%s, and its frame", ROUND_NAMES[s.round])
		result(p, name, s.switch_ms + frame_ms, "ms", theme_switch_limit())
		theme_step(.Switched, frame)

	case .Switched:
		if !still do return false
		want_frame(p, {0, 0, f32(g.window_w), f32(g.window_h)})
		theme_step(.Fresh, frame)

	case .Fresh:
		delete(s.switched)
		s.switched = p.read_back
		p.read_back = nil

		// As text_init and the first apply_settings leave it
		ts := &gfx.text_system
		ts.coverage_for = -1
		gfx.text_clear_caches(ts)
		g.measure_stale = true
		gfx.text_set_contrast(ts, gfx.theme.text, f32(g.settings.text_contrast))
		theme_step(.Compared, frame)

	case .Compared:
		if !still do return false
		if p.read_back == nil {
			want_frame(p, {0, 0, f32(g.window_w), f32(g.window_h)})
			return false
		}

		differ := pixels_differ(s.switched, p.read_back, theme_areas())
		name := fmt.tprintf("%s: drawn as a fresh start", ROUND_NAMES[s.round])
		check(p, name, len(s.switched) > 0 && differ == 0)

		// Esc keeps the theme shown
		if w.picking {
			perf_press(sdl.K_ESCAPE)
			settings_window_toggle()
		}
		theme_step(.Closed, frame)

	case .Closed:
		if !still do return false
		if s.round == .Contrast {
			theme_switch_end()
			return true
		}
		s.round = Theme_Round(int(s.round) + 1)
		theme_step(.Settle, frame)
	}
	return false
}


// A switch, and the frame that draws it, may take this long (ms) at 1x scale.
// Every glyph in view is rasterized again, in time with the pixels they cover,
// so the limit grows with the scale's square
@(private = "file")
SWITCH_LIMIT :: 30


// The limit on a theme switch and its frame at the window's scale
@(private)
theme_switch_limit :: proc() -> f64 {
	return SWITCH_LIMIT * f64(gfx.scale * gfx.scale)
}


// The files beside each other in the default theme, the sidebar showing
@(private = "file")
theme_switch_begin :: proc(p: ^Perf) {
	s := &switch_state
	delete(s.switched)
	delete(s.before)
	s^ = {contrast = g.settings.user.text_contrast, sidebar = g.sidebar_visible}
	if e := focused_editor(); e != nil {
		s.before = strings.clone(e.path)
	}

	md := path_in_dir(p, "themes.md")
	code := path_in_dir(p, "themes.odin")
	_ = os.write_entire_file(md, transmute([]u8)string(THEMES_MD))
	_ = os.write_entire_file(code, transmute([]u8)string(THEMES_CODE))

	set_string(&g.settings.user.theme, gfx.DEFAULT_THEME)
	settings_changed()
	g.sidebar_visible = true

	close_files()
	open_loaded(md)
	beside := panes_open_file_beside(code)
	if e, is_editor := beside.content.(^Editor); is_editor {
		editor_wait_loaded(e)
	}
}


// The files closed, the one focused before opened again, the settings as they were
@(private = "file")
theme_switch_end :: proc() {
	s := &switch_state
	delete(s.switched)
	s.switched = nil

	g.settings.user.text_contrast = s.contrast
	set_string(&g.settings.user.theme, gfx.DEFAULT_THEME)
	settings_changed()
	g.sidebar_visible = s.sidebar

	close_files()
	if s.before != "" do open_loaded(s.before)
	delete(s.before)
	s.before = ""
}


// Where the switch shows: the panes and the sidebar beside them (logical pixels)
@(private = "file")
theme_areas :: proc() -> []gfx.Rect {
	areas := make([dynamic]gfx.Rect, context.temp_allocator)
	for pane in g.panes.open {
		if pane.visible do append(&areas, pane.rect)
	}

	work := work_rect()
	if work.x > 0 {
		append(&areas, gfx.Rect{0, work.y, work.x, work.h})
	}
	return areas[:]
}


// The most a channel changes with the order two overlapping glyphs are blended
// in. Kerned letters overlap by a pixel, and SDL_ttf draws a text's glyphs by the
// atlas texture each is in, which depends on what was drawn before: each blend
// rounds to a whole level, so the order moves such a pixel by one
@(private = "file")
BLEND_ROUNDING :: 1


// How many pixels of two read backs of the whole window differ in the areas, by
// more than overlapping glyphs' order can make them, the first few noted
@(private = "file")
pixels_differ :: proc(a, b: [][4]u8, areas: []gfx.Rect) -> int {
	width := int(f32(g.window_w) * gfx.scale)
	height := int(f32(g.window_h) * gfx.scale)
	if len(a) != len(b) || len(a) != width * height {
		return max(len(a), len(b), 1)
	}

	NOTED :: 4
	differ := 0
	for r in areas {
		x0 := clamp(int(r.x * gfx.scale), 0, width)
		y0 := clamp(int(r.y * gfx.scale), 0, height)
		x1 := clamp(int((r.x + r.w) * gfx.scale), 0, width)
		y1 := clamp(int((r.y + r.h) * gfx.scale), 0, height)
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				was, now := a[y * width + x], b[y * width + x]
				if channels_within(was, now, BLEND_ROUNDING) do continue

				differ += 1
				if differ <= NOTED {
					report_note("at %d, %d: %v, then %v", x, y, was, now)
				}
			}
		}
	}
	if differ > 0 do report_note("%d pixels differ", differ)
	return differ
}


@(private = "file")
channels_within :: proc(a, b: [4]u8, most: int) -> bool {
	if a == b do return true

	for c in 0 ..< 4 {
		if abs(int(a[c]) - int(b[c])) > most do return false
	}
	return true
}


@(private = "file")
theme_step :: proc(step: Theme_Step, frame: int) {
	switch_state.step = step
	switch_state.mark = frame
}
