package editor


import "core:math"

import clay "../vendor/clay-odin"
import "gfx"

// Scroll bars: a thumb along the right edge of a scrolling area, or its bottom
// edge for sideways scrolling. Dragging it scrolls; clicking the track jumps
// there. The editor draws its own in draw_editor; Clay scroll containers get
// one from list_scrollbar. The geometry and dragging are gfx's (gfx/scrollbar.odin)


SCROLLBAR_WIDTH     :: 12
SCROLLBAR_MIN_THUMB :: 28

// Right padding a scrolling list leaves for its bar, a little wider than the bar
// so the thumb stays clear of a selected row's outline
SCROLLBAR_GUTTER :: SCROLLBAR_WIDTH + 6


// Track and thumb for `area` scrolled by `scroll` out of `max_scroll` along an
// axis (the content is max_scroll plus the area): the track runs along the
// area's right edge, or its bottom edge sideways. ok = false when nothing scrolls
scrollbar_geometry :: proc(
	area: gfx.Rect,
	axis: gfx.Axis,
	scroll, max_scroll: f64,
) -> (track, thumb: gfx.Rect, ok: bool) {
	page := f64(axis == .Vertical ? area.h : area.w)

	track = {area.x + area.w - SCROLLBAR_WIDTH, area.y, SCROLLBAR_WIDTH, area.h}
	if axis == .Horizontal {
		track = {area.x, area.y + area.h - SCROLLBAR_WIDTH, area.w, SCROLLBAR_WIDTH}
	}

	thumb, ok = gfx.scrollbar_thumb(track, axis, scroll, max_scroll, page, SCROLLBAR_MIN_THUMB)
	return track, thumb, ok
}


// Pressing and dragging a bar with the app's pointer. `drag` holds the grab
// offset within the thumb while dragging. Returns the scroll position to show
// while it owns the mouse
scrollbar_mouse :: proc(
	drag: ^Maybe(f32),
	track, thumb: gfx.Rect,
	axis: gfx.Axis,
	max_scroll: f64,
) -> (scroll: f64, active: bool) {
	pointer := gfx.Pointer_State{g.mouse_pos, g.mouse_pressed, g.mouse_down}
	return gfx.scrollbar_drag(drag, track, thumb, track, axis, max_scroll, pointer)
}


// A scroll bar over the right edge of a Clay scroll container, which should
// leave SCROLLBAR_GUTTER of padding there for it. Declare it after the
// container; `drag` is kept per container; `layer` is the floating zIndex of
// what holds the list (a pane's, a popup's), and its thumb floats one above,
// so it never shows over what covers the list. A list in something that fades
// (the sidebar) gives its overlay as `fade`, as floating elements don't take
// their parents'. Works from last frame's layout
list_scrollbar :: proc(
	list: clay.ElementId,
	drag: ^Maybe(f32),
	layer: i16,
	fade: Maybe(clay.Color) = nil,
) {
	wheel_scroll_list(list)

	data := clay.GetScrollContainerData(list)
	area, ok := element_rect(list)
	if !data.found || !ok {
		return
	}

	max_scroll := f64(data.contentDimensions.height - data.scrollContainerDimensions.height)
	scroll := f64(-data.scrollPosition.y)
	track, thumb, scrolls := scrollbar_geometry(area, .Vertical, scroll, max_scroll)
	if !scrolls {
		drag^ = nil
		return
	}

	// Dragging. A drag under way keeps the pointer wherever it goes, out of the
	// pane or popup holding the list too
	interactive := ui_interactive()
	if interactive || drag^ != nil {
		if to, active := scrollbar_mouse(drag, track, thumb, .Vertical, max_scroll); active {
			data.scrollPosition.y = -f32(to)
			_, thumb, _ = scrollbar_geometry(area, .Vertical, to, max_scroll)
		}
	}

	// The thumb
	hovered := interactive && gfx.rect_contains(track, g.mouse_pos)
	r, color := gfx.scrollbar_thumb_look(thumb, .Vertical, drag^ != nil || hovered)
	thumb_box := clay.ElementDeclaration {
		layout = {sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)}},
		backgroundColor = color,
		cornerRadius = clay.CornerRadiusAll(r.w / 2),
		floating = {
			attachTo = .ElementWithId,
			parentId = list.id,
			offset = {r.x - area.x, r.y - area.y},
			zIndex = layer + 1,
			pointerCaptureMode = .Passthrough,
			clipTo = .AttachedParent, // cut off with the list, as in a narrow pane
		},
	}
	if overlay, fades := fade.?; fades {
		thumb_box.overlayColor = overlay
		thumb_box.transition = transition({.OverlayColor})
	}
	if clay.UI(clay.ID("ListThumb", list.id))(thumb_box) {}
}


// Scrolls a list so its row `index` is in view: rows `row_h` tall, after `pad`
// at the list's top (its padding, shown again above the first row). `scroll`
// is the list's data, as last laid out
list_reveal_row :: proc(
	scroll: clay.ScrollContainerData,
	index: int,
	row_h: f32,
	pad: f32 = 0,
) {
	if !scroll.found do return

	// scrollPosition is negative: content offset upward
	top := pad + f32(index) * row_h
	view := scroll.scrollContainerDimensions.height
	if top - pad < -scroll.scrollPosition.y {
		scroll.scrollPosition.y = -(top - pad)
	} else if top + row_h > -scroll.scrollPosition.y + view {
		scroll.scrollPosition.y = -(top + row_h - view)
	}
}


// --- Wheel scrolling ---------------------------------------------------------------

// The wheel scrolls the list under the pointer, out of the Clay scroll containers
// declared with wheel_scroll_list. Clay's own wheel handling isn't used: it gives
// the wheel to any clipping element under the pointer, such as a horizontally
// clipped input box in a list, which then drops vertical scrolling. With smooth
// scrolling on, the list eases to where the wheel takes it, like the editor

@(private = "file")
WHEEL_STEP :: 30 // pixels per wheel notch

@(private = "file")
MAX_WHEEL_LISTS :: 16

// How long after a fraction of a notch the wheel still counts as a touchpad's
WHEEL_PRECISE_HOLD :: 500 * 1_000_000

// A touchpad's events come about every 16 ms; each is spread over about that
// long, so the motion is even at any frame rate and still follows the fingers
GLIDE_EASE :: 60

// An easing list rests a hair past a whole pixel: Clay adds the scroll to each
// row's place in floats, and rows on a half pixel would otherwise round one
// way or the other from frame to frame
@(private)
LIST_PIXEL_BIAS :: 1.0 / 64

@(private = "file")
Smooth_Scroll :: struct {
	id:     u32,
	target: f32,
	at:     f32,  // where the easing is, shown rounded to whole pixels
	shown:  f32,  // the position last set, to notice when something else moves it
	glide:  bool, // a touchpad moved it: it follows at GLIDE_EASE
}

// Where a list that eased came to rest: drawn on a whole pixel, its target
// may be between two, which the next wheel input goes on from (a slow
// touchpad's fractions of a pixel add up)
@(private = "file")
Scroll_Rest :: struct {
	id:     u32,
	shown:  f32, // the position it rests at, to notice when something else moves it
	target: f32,
}

@(private = "file")
smooth: struct {
	lists:    [MAX_WHEEL_LISTS]u32, // declared this frame
	n_lists:  int,
	moving:   [MAX_WHEEL_LISTS]Smooth_Scroll,
	n_moving: int,
	rests:    [MAX_WHEEL_LISTS]Scroll_Rest,
	n_rests:  int,
}


// Lets the wheel scroll a Clay scroll container; call while declaring it
wheel_scroll_list :: proc(id: clay.ElementId) {
	for x in smooth.lists[:smooth.n_lists] {
		if x == id.id do return
	}

	if smooth.n_lists < MAX_WHEEL_LISTS {
		smooth.lists[smooth.n_lists] = id.id
		smooth.n_lists += 1
	}
}


// This frame's wheel in notches, a touchpad's times its speed setting
wheel_amount :: proc(touchpad_speed: f64) -> [2]f32 {
	return g.wheel_precise ? g.wheel * f32(touchpad_speed) : g.wheel
}


// Whether a list is still easing toward its target
smooth_scrolling :: proc() -> bool {
	return smooth.n_moving > 0
}


// The part of the way a touchpad's scrolling goes this frame (independent of
// the frame rate)
glide_step :: proc(rate: f64 = GLIDE_EASE) -> f64 {
	return 1 - math.exp(-f64(clamp(g.dt, 0, 1.0 / 30)) * rate)
}


// Takes this frame's part of the scrolling still to go: a touchpad's at
// GLIDE_EASE, a notch's at SCROLL_EASE. All of it with smooth scrolling off
// (the pane kind's setting) or once little is left
glide_take :: proc(pending: ^f64, smooth: bool, rate: f64 = GLIDE_EASE) -> f64 {
	if !smooth || abs(pending^) < 0.25 {
		step := pending^
		pending^ = 0
		return step
	}

	step := pending^ * glide_step(rate)
	pending^ -= step
	return step
}


@(private = "file")
scroll_data :: proc(id: u32) -> clay.ScrollContainerData {
	return clay.GetScrollContainerData(clay.ElementId{id = id})
}


// Applies the wheel to Clay's scroll containers (in place of
// clay.UpdateScrollContainers) and moves easing lists along
update_scroll_containers :: proc() {
	lists := smooth.lists
	n := smooth.n_lists
	smooth.n_lists = 0

	// Something else moving a list (its scroll bar, keyboard focus) ends its easing
	for i := 0; i < smooth.n_moving; {
		m := smooth.moving[i]
		data := scroll_data(m.id)
		if !data.found || data.scrollPosition.y != m.shown {
			smooth.n_moving -= 1
			smooth.moving[i] = smooth.moving[smooth.n_moving]
		} else {
			i += 1
		}
	}

	// The wheel. Of the lists under the pointer, the last declared is the one on top
	target: u32
	before: f32
	if g.wheel != {} {
		for i := n - 1; i >= 0; i -= 1 {
			if !clay.PointerOver({id = lists[i]}) do continue

			if data := scroll_data(lists[i]); data.found {
				target, before = lists[i], data.scrollPosition.y
				per_notch := WHEEL_STEP * f32(g.settings.scroll_lines) / WHEEL_LINES
				step := wheel_amount(g.settings.touchpad_speed) * per_notch
				if data.config.vertical do data.scrollPosition.y += step.y
				if data.config.horizontal do data.scrollPosition.x += step.x
			}
			break
		}
	}

	// Keeps every container's position within its content
	clay.UpdateScrollContainers(false, {}, g.dt)
	if !g.settings.smooth_scroll {
		smooth.n_moving = 0
		return
	}

	// With smooth scrolling, the list the wheel moved goes back and eases there
	if data := scroll_data(target); target != 0 && data.found && data.scrollPosition.y != before {
		m: ^Smooth_Scroll
		for &x in smooth.moving[:smooth.n_moving] {
			if x.id == target do m = &x
		}
		if m == nil && smooth.n_moving < MAX_WHEEL_LISTS {
			m = &smooth.moving[smooth.n_moving]
			smooth.n_moving += 1
			m^ = {id = target, target = take_rest(target, before), at = before}
		}
		if m != nil {
			m.target += data.scrollPosition.y - before
			m.glide = g.wheel_precise
			data.scrollPosition.y = before
			m.shown = before
		}
	}

	// Ease the lists along
	for i := 0; i < smooth.n_moving; {
		m := &smooth.moving[i]
		t := f32(m.glide ? glide_step() : scroll_ease_step())
		data := scroll_data(m.id)

		// UpdateScrollContainers drops a list that wasn't declared last frame
		if !data.found {
			smooth.n_moving -= 1
			smooth.moving[i] = smooth.moving[smooth.n_moving]
			continue
		}

		lowest := -max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
		m.target = clamp(m.target, lowest, 0)

		// Rows move together, by whole pixels, easing to the target's pixel and
		// resting once they are drawn there
		scale := max(gfx.scale, 0.01)
		goal_px := max(math.round(m.target * scale), math.ceil(lowest * scale))
		goal := goal_px / scale
		m.at += (goal - m.at) * t
		done := math.round(m.at * scale) == goal_px
		if done do m.at = goal

		y := clamp((math.round(m.at * scale) + LIST_PIXEL_BIAS) / scale, lowest, 0)
		data.scrollPosition.y = y
		m.shown = y

		if done {
			keep_rest({id = m.id, shown = y, target = m.target})
			smooth.n_moving -= 1
			smooth.moving[i] = smooth.moving[smooth.n_moving]
		} else {
			i += 1
		}
	}
}


// Where a list's easing came to rest, kept for the next wheel input
@(private = "file")
keep_rest :: proc(rest: Scroll_Rest) {
	for &r in smooth.rests[:smooth.n_rests] {
		if r.id == rest.id {
			r = rest
			return
		}
	}

	// The oldest goes when all are taken
	if smooth.n_rests == MAX_WHEEL_LISTS {
		copy(smooth.rests[:], smooth.rests[1:])
		smooth.n_rests -= 1
	}
	smooth.rests[smooth.n_rests] = rest
	smooth.n_rests += 1
}


// The position wheel input on a list goes on from: where its last easing was
// headed, if it still rests where that left it, else where it is (`at`)
@(private = "file")
take_rest :: proc(id: u32, at: f32) -> f32 {
	for r, i in smooth.rests[:smooth.n_rests] {
		if r.id != id do continue

		smooth.n_rests -= 1
		smooth.rests[i] = smooth.rests[smooth.n_rests]
		return r.shown == at ? r.target : at
	}
	return at
}
