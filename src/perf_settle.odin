package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"
import ttf "../vendor/sdl3/ttf"

// Perf phases: scrolling comes to rest smoothly. The text drawn in a view is
// followed from frame to frame (gfx.text_log): everything in view moves by the
// same whole pixels each frame and in one direction, a notch's easing ends
// with its last pixel's step (not with unseen creeping and then a step), and
// nothing moves once it has come to rest


@(private = "file")
SETTLE_FRAMES :: 10 // frames watched after a scroll comes to rest
@(private = "file")
SETTLE_LIMIT :: 600 // frames a scroll may take

@(private = "file")
Settle_Scroll :: enum {
	Notch_Down,
	Notch_Up,
	Touchpad_Down,
	Touchpad_Up,
	Touchpad_Slow, // fractions of a pixel per event, which add up
}

@(private = "file")
EVERY_SCROLL :: bit_set[Settle_Scroll]{
	.Notch_Down,
	.Notch_Up,
	.Touchpad_Down,
	.Touchpad_Up,
	.Touchpad_Slow,
}

// Frames each scroll's input takes
@(private = "file")
SCROLL_INPUT := [Settle_Scroll]int {
	.Notch_Down    = 1,
	.Notch_Up      = 1,
	.Touchpad_Down = 12,
	.Touchpad_Up   = 12,
	.Touchpad_Slow = 90,
}

// A slow touchpad's input per event, in notches, and how far (pixels) its
// 90 events take any view at least
@(private = "file")
SLOW_NOTCHES :: 0.01
@(private = "file")
SLOW_LEAST   :: 3

// A view being scrolled: where its text is drawn, whether it is still
// scrolling, and how to put it somewhere in its middle, at rest
@(private = "file")
Settle_View :: struct {
	name:   string,
	area:   gfx.Rect,
	moving: bool,
	place:  proc(data: rawptr, at: f64),
	data:   rawptr,
}

@(private = "file")
Settle :: struct {
	log:      [dynamic]gfx.Drawn_Text,
	prev:     map[^ttf.Text]f32,
	scroll:   Settle_Scroll,
	scrolls:  bit_set[Settle_Scroll], // the scrolls to try, in order
	start:    int,                    // the frame its input begins, -1 before it is placed
	rested:   int,                    // the frame it came to rest, or 0
	moved:    f32,                    // pixels the text moved since its input began
	failures: [dynamic]string,
}

@(private = "file")
settle: Settle


// Rendered Markdown, a code file and the settings list, scrolled by notches
// and a touchpad
phase_scroll_settle :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	@(static) stage: int
	@(static) waited: int

	if frame == 0 {
		mouse = g.mouse_pos
		stage = 0
		waited = 0
		settle_begin(EVERY_SCROLL)

		path := path_in_dir(p, "settle.md")
		_ = os.write_entire_file(path, transmute([]u8)settle_markdown())
		close_files()
		open_loaded(path)
		return false
	}
	g.dt = 1.0 / 60

	switch stage {
	case 0, 1:
		// An editor: rendered Markdown, then code
		e := focused_editor()
		if e == nil {
			check(p, "an editor is open to scroll", false)
			return settle_end(mouse)
		}

		// Shown at its size (its highlights in), before it scrolls
		waited += 1
		ready := e.shown && !g.animating
		if settle.start < 0 && !ready && waited < 600 {
			return false
		}

		view := Settle_View {
			name   = stage == 0 ? "rendered Markdown" : "code",
			area   = e.view,
			moving = editor_scrolling(e),
			place  = place_editor,
			data   = e,
		}
		if !settle_frame(&view, frame) do return false

		settle_report(p, view.name)
		stage += 1
		if stage == 1 {
			// A code file of its own (the suite's are written by earlier phases)
			code := generate_code(64 << 10)
			defer delete(code)
			path := path_in_dir(p, "settle.odin")
			_ = os.write_entire_file(path, transmute([]u8)code)

			close_files()
			open_loaded(path)
			settle_begin(EVERY_SCROLL)
			waited = 0
		} else {
			// Nothing behind it to follow instead of the list, which shows the
			// keybindings (the longest)
			close_files()
			settings_window_toggle()
			choose_category(.Keybindings)
			waited = 0
		}

	case 2:
		// The settings window opens, then its keybindings scroll by notches
		// and a slow touchpad
		waited += 1
		opening := g.animating || waited < 3
		if opening && waited < 600 {
			return false
		}

		stage = 3
		settle_begin({.Notch_Down, .Notch_Up, .Touchpad_Slow})

	case 3:
		list := clay.ID("SettingsList")
		area, _ := element_rect(list)
		view := Settle_View {
			name   = "the settings list",
			area   = area,
			moving = smooth_scrolling(),
			place  = place_list,
			data   = rawptr(uintptr(list.id)),
		}
		if !settle_frame(&view, frame) do return false

		settle_report(p, view.name)
		settings_window_toggle()
		return settle_end(mouse)
	}
	return false
}


// The diff view the phases before opened, scrolled by notches and a touchpad
phase_diff_scroll_settle :: proc(p: ^Perf, frame: int) -> bool {
	@(static) mouse: [2]f32
	_, dv := perf_diff_view()
	if dv == nil || dv.status != .Ready {
		check(p, "the diff is open", false)
		if frame > 0 do return settle_end(mouse) // the text log off again
		return true
	}

	if frame == 0 {
		mouse = g.mouse_pos
		settle_begin(EVERY_SCROLL)
		return false
	}
	g.dt = 1.0 / 60

	// Its editor scrolls it while it edits the file
	scrolling := dv.scroll_y != dv.target_y || dv.glide != 0
	if diff_editing(dv) do scrolling = editor_scrolling(dv.editor)
	view := Settle_View {
		name   = "a diff",
		area   = dv.areas[.Right],
		moving = scrolling,
		place  = place_diff,
		data   = dv,
	}
	if !settle_frame(&view, frame) do return false

	settle_report(p, view.name)
	return settle_end(mouse)
}


@(private = "file")
place_editor :: proc(data: rawptr, at: f64) {
	e := (^Editor)(data)
	y := max_scroll_y(e) * at
	e.scroll_y, e.target_y = y, y
	e.glide = {}
}


@(private = "file")
place_diff :: proc(data: rawptr, at: f64) {
	dv := (^Diff_View)(data)
	y := math.round(f64(diff_max_scroll_y(dv)) * at)
	diff_view_scroll_to(dv, y)
}


@(private = "file")
place_list :: proc(data: rawptr, at: f64) {
	list := clay.GetScrollContainerData({id = u32(uintptr(data))})
	if !list.found do return

	// Where an eased list rests, on a whole pixel (see LIST_PIXEL_BIAS)
	room := max(list.contentDimensions.height - list.scrollContainerDimensions.height, 0)
	scale := gfx.scale
	list.scrollPosition.y = (math.round(-room * f32(at) * scale) + LIST_PIXEL_BIAS) / scale
}


@(private = "file")
settle_begin :: proc(scrolls: bit_set[Settle_Scroll]) {
	gfx.text_log = &settle.log
	settle.scrolls = scrolls
	settle.start = -1
	for s in scrolls {
		settle.scroll = s
		break
	}
}


// One check for a view: every scroll it went through came to rest smoothly
@(private = "file")
settle_report :: proc(p: ^Perf, name: string) {
	for f in settle.failures do report_note("  %s", f)
	check(p, fmt.tprintf("%s comes to rest smoothly", name), len(settle.failures) == 0)

	for f in settle.failures do delete(f)
	clear(&settle.failures)
}


@(private = "file")
settle_end :: proc(mouse: [2]f32) -> bool {
	gfx.text_log = nil
	delete(settle.log)
	delete(settle.prev)
	for f in settle.failures do delete(f)
	delete(settle.failures)
	settle = {}
	g.mouse_pos = mouse
	return true
}


// One frame of a view's scrolls: what the last frame drew against the one
// before, then this frame's input. Returns true once the last has rested
@(private = "file")
settle_frame :: proc(v: ^Settle_View, frame: int) -> bool {
	s := &settle
	g.mouse_pos = {v.area.x + v.area.w / 2, v.area.y + v.area.h / 2}
	down := s.scroll != .Notch_Up && s.scroll != .Touchpad_Up
	inputs := SCROLL_INPUT[s.scroll]

	// Start: the view a third of the way down, at rest
	if s.start < 0 {
		v.place(v.data, down ? 0.3 : 0.4)
		s.start = frame + 3
		s.rested = 0
		s.moved = 0
		clear(&s.log)
		clear(&s.prev)
		return false
	}

	// How far the text the last frame drew moved, and whether it moved together
	lo, hi, count := settle_moves(v.area)
	if frame > s.start && count > 0 {
		moved := lo != 0 || hi != 0
		if lo != hi {
			settle_fail(v, "text moved %.0f and %.0f px in one frame", lo, hi)
		}
		if down ? hi > 0 : lo < 0 {
			settle_fail(v, "text moved against the scroll (%.0f px)", down ? hi : lo)
		}
		if s.rested > 0 && moved {
			settle_fail(v, "text moved %.0f px after coming to rest", lo)
		}
		s.moved += lo

		// A notch's easing ends with the pixel step that brings it there. A
		// slow touchpad's rests between its events
		notch := s.scroll == .Notch_Down || s.scroll == .Notch_Up
		input_done := frame >= s.start + inputs
		if !v.moving && s.rested == 0 && input_done {
			s.rested = frame
			if notch && !moved {
				settle_fail(v, "the scroll came to rest without a step")
			}
		}
	}

	// The input
	sign: f32 = down ? -1 : 1
	in_input := frame >= s.start && frame < s.start + inputs
	switch s.scroll {
	case .Notch_Down, .Notch_Up:
		if in_input {
			g.wheel = {0, sign}
			g.wheel_precise = false
		}
	case .Touchpad_Down, .Touchpad_Up:
		if in_input {
			g.wheel = {0, sign * 0.25}
			g.wheel_precise = true
		}
	case .Touchpad_Slow:
		if in_input {
			g.wheel = {0, sign * SLOW_NOTCHES}
			g.wheel_precise = true
		}
	}

	// Until it has rested a while
	if frame <= s.start + max(inputs, 12) do return false
	if s.rested == 0 {
		if frame < s.start + SETTLE_LIMIT do return false
		settle_fail(v, "the scroll never came to rest")
	} else if frame < s.rested + SETTLE_FRAMES {
		return false
	}

	// A slow touchpad's fractions of a pixel add up
	if s.scroll == .Touchpad_Slow && abs(s.moved) < SLOW_LEAST {
		settle_fail(v, "a slow touchpad moved it %.0f px", abs(s.moved))
	}

	// The next scroll
	for next := int(s.scroll) + 1; next <= int(max(Settle_Scroll)); next += 1 {
		if Settle_Scroll(next) in s.scrolls {
			s.scroll = Settle_Scroll(next)
			s.start = -1
			return false
		}
	}
	return true
}


// The least and most the texts drawn once in the area in both of the last two
// frames moved (pixels), and how many there were
@(private = "file")
settle_moves :: proc(area: gfx.Rect) -> (lo, hi: f32, count: int) {
	s := &settle
	drawn := make(map[^ttf.Text]f32, context.temp_allocator)
	twice := make(map[^ttf.Text]bool, context.temp_allocator)

	// Text drawn twice in a frame (the same word) can't be followed
	scale := gfx.scale
	for d in s.log {
		if !gfx.rect_contains(area, {d.x / scale, d.y / scale}) do continue
		if d.text in drawn do twice[d.text] = true
		drawn[d.text] = d.y
	}

	lo, hi = max(f32), min(f32)
	for t, y in drawn {
		if t in twice do continue

		before := s.prev[t] or_continue
		lo = min(lo, y - before)
		hi = max(hi, y - before)
		count += 1
	}

	clear(&s.log)
	clear(&s.prev)
	for t, y in drawn {
		if t not_in twice do s.prev[t] = y
	}
	return
}


@(private = "file")
settle_fail :: proc(v: ^Settle_View, format: string, args: ..any) {
	what := fmt.tprintf(format, ..args)
	append(&settle.failures, fmt.aprintf("%s, %v: %s", v.name, settle.scroll, what))
}


// A Markdown file with every kind of line: headings, wrapped paragraphs,
// lists, quotes, code blocks, tables and rules
@(private = "file")
settle_markdown :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 60 {
		fmt.sbprintf(&sb, "# Section %d\n\n", i)
		fmt.sbprintf(&sb, "## Part %d.1\n\n", i)
		strings.write_string(
			&sb,
			"A paragraph long enough to wrap onto a second row in the column, with " +
			"*emphasis*, **strong text**, `inline code` and a [link](http://x.y) in it, " +
			"and then some more words so that it wraps once more.\n\n",
		)
		strings.write_string(&sb, "- one item\n- another item\n  - nested item\n\n")
		strings.write_string(&sb, "> A quote\n> over two lines\n\n")
		strings.write_string(&sb, "```odin\nmain :: proc() {\n\tfmt.println(\"hi\")\n}\n```\n\n")
		strings.write_string(&sb, "| Name | Value |\n|---|---:|\n| one | 1 |\n| two | 22 |\n\n")
		strings.write_string(&sb, "---\n\n")
		fmt.sbprintf(&sb, "### Small heading %d\n\nShort line.\n\n", i)
	}
	return strings.to_string(sb)
}
