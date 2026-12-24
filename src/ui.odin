package editor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"

// Small component layer on top of Clay: labels, buttons, icons, text fields,
// tooltips, modal popups and message boxes


FONT_SIZE_UI          :: 14
FONT_SIZE_SMALL       :: 12
FONT_SIZE_COUNT       :: 11 // a count beside a status bar item's name
UI_LINE_HEIGHT        :: 20
PARAGRAPH_LINE_HEIGHT :: 17


// Clay keeps data for each clipping element it has seen lately, in a store of
// about 100 (fixed in the library); past it, it errors. Clipping that only
// stops a row's text running past its end takes from a budget per frame (well
// under the store, as a changed list's old rows linger a frame), and goes
// without once it is spent: the text then runs on, but Clay never errors.
// Scroll lists and other clipping that layout needs don't take from it
ROW_CLIP_BUDGET :: 40


// The perf suite's: rows go without clipping, as once the budget is spent
@(private)
row_clips_off: bool


// A row's clipping (horizontal), while the frame's budget lasts
row_clip :: proc() -> clay.ClipElementConfig {
	if row_clips_off || g.row_clips >= ROW_CLIP_BUDGET {
		return {}
	}

	g.row_clips += 1
	return {horizontal = true}
}


// An element's bounds from the last layout
element_rect :: proc(id: clay.ElementId) -> (r: gfx.Rect, ok: bool) {
	data := clay.GetElementData(id)
	b := data.boundingBox
	return {b.x, b.y, b.width, b.height}, bool(data.found)
}


// Hit-tests the current mouse position against an element's last layout.
// Unlike clay.Hovered() this sees a click that arrives together with a move
pointer_in :: proc(id: clay.ElementId) -> bool {
	r, ok := element_rect(id)
	return ok && gfx.rect_contains(r, g.mouse_pos)
}


// Whether UI may react to the pointer: a popup's own controls always may
// (g.in_modal is set while they are built), the rest only while no popup covers
// the window. The settings window's option list sits at the side and leaves the
// window usable outside it. The find bar covers what is under it (it can reach
// past a narrow pane). The sidebar reacts only while it shows, where the panes'
// area doesn't cover it. Nothing else reacts while the sidebar's edge is dragged.
// `through_cards` asks as if no hover, tooltip or list by the caret were there
// (the wheel, see wheel_takes)
ui_interactive :: proc(through_cards := false) -> bool {
	switch {
	case g.dialog.open, g.menu.open, g.lsp.popup.open: return g.in_popup
	case g.zoom_popup.open:                           return g.in_popup
	case through_cards:
	case lsp_hover_covers_pointer():                  return g.in_popup
	case lsp_completion_covers_pointer():             return g.in_popup
	case lsp_rename_covers_pointer():                 return g.in_popup
	case tooltip_covers_pointer():                    return false
	}

	switch {
	case project_picker_covers_pointer():             return g.in_project_picker
	case plugin_popup_covers_pointer():               return g.in_plugin_popup
	case g.sidebar_size.dragging:                     return false
	case g.in_sidebar && !pointer_on_sidebar():       return false
	case g.in_modal:                                  return true
	case g.finder.open:                               return false
	case settings_window_docked():                    return !pointer_in(clay.ID("Settings"))
	case g.settings_window.open:                      return false
	case goto_line_covers_pointer():                  return g.in_goto_bar
	case find_bar_covers_pointer():                   return g.in_find_bar
	case g.in_pane != nil:                            return pointer_over_pane(g.in_pane)
	}
	return true
}


// The element was clicked this frame. `within` is the scroll area it sits in,
// so rows scrolled out of view don't take clicks
clicked :: proc(id: clay.ElementId, within := clay.ElementId{}) -> bool {
	return g.mouse_pressed &&
	       ui_interactive() &&
	       pointer_in(id) &&
	       (within.id == 0 || pointer_in(within))
}


text_config :: proc(
	color := gfx.theme.text,
	size: u16 = FONT_SIZE_UI,
	font := gfx.Font_Id.Body,
) -> clay.TextElementConfig {
	return {
		textColor = color,
		fontId = u16(font),
		fontSize = size,
		lineHeight = UI_LINE_HEIGHT,
		wrapMode = .None,
	}
}


label :: proc(
	s: string,
	color := gfx.theme.text,
	size: u16 = FONT_SIZE_UI,
	font := gfx.Font_Id.Body,
) {
	clay.TextDynamic(s, text_config(color, size, font))
}


// Text cut to fit `max_w` (logical pixels), ending in "…" where it was cut;
// all of it while the width isn't known (0) or it fits (temp)
fitted_text :: proc(s: string, max_w: f32, size: u16, font := gfx.Font_Id.Body) -> string {
	ts := &gfx.text_system
	if max_w <= 0 || gfx.text_fit(ts, font, size, s, max_w) >= len(s) {
		return s
	}

	room := max_w - gfx.text_width(ts, font, size, "…")
	n := gfx.text_fit(ts, font, size, s, room)
	return strings.concatenate({strings.trim_right_space(s[:n]), "…"}, context.temp_allocator)
}


// Text cut to fit `max_w` (logical pixels) with "…" in its middle where it was
// cut, so a path shows both where it starts and its file's name; all of it
// while the width isn't known (0) or it fits (temp)
fitted_middle :: proc(s: string, max_w: f32, size: u16, font := gfx.Font_Id.Body) -> string {
	if max_w <= 0 || text_fit_prefix(s, max_w, size, font) >= len(s) {
		return s
	}

	// The start takes up to half the room, the end what is left
	ts := &gfx.text_system
	room := max_w - gfx.text_width(ts, font, size, "…")
	head := text_fit_prefix(s, room / 2, size, font)
	left := room - gfx.text_width(ts, font, size, s[:head])

	tail := len(s)
	for tail > head {
		_, n := utf8.decode_last_rune_in_string(s[:tail])
		if gfx.text_width(ts, font, size, s[tail - n:]) > left do break
		tail -= n
	}
	return strings.concatenate({s[:head], "…", s[tail:]}, context.temp_allocator)
}


// A path cut to fit `max_w` as fitted_middle does, its file's name whole where it
// fits: what goes is the end of its folders (temp)
fitted_path :: proc(s: string, max_w: f32, size: u16, font := gfx.Font_Id.Body) -> string {
	if max_w <= 0 || clay_text_width(s, font, size) <= max_w {
		return s
	}
	slash := strings.last_index_any(s, `/\`)
	if slash < 0 do return fitted_middle(s, max_w, size, font)

	name := s[slash:]
	cut := strings.concatenate({"…", name}, context.temp_allocator)
	room := max_w - clay_text_width(cut, font, size)
	if room < 0 do return fitted_middle(name[1:], max_w, size, font)

	// As much of the start as Clay finds room for
	head := text_fit_prefix(s[:slash], room, size, font)
	for head > 0 && clay_text_width(s[:head], font, size) > room {
		_, last := utf8.decode_last_rune_in_string(s[:head])
		head -= last
	}
	return strings.concatenate({s[:head], cut}, context.temp_allocator)
}


// A label in a smaller font beside text of `beside`'s size, in a row centred
// vertically, with its baseline on that text's: a line's text is centred in
// its line box, which puts a smaller font's baseline higher, so it moves down
// by the difference (top padding moves a centred child down by half of it)
label_on_baseline :: proc(
	s: string,
	color: clay.Color,
	size, beside: u16,
	font := gfx.Font_Id.Body,
) {
	ts := &gfx.text_system
	own := gfx.font_metrics(ts, font, size)
	other := gfx.font_metrics(ts, font, beside)
	drop := (other.ascent - other.height / 2) - (own.ascent - own.height / 2)

	padding := u16(max(math.round(2 * drop), 0))
	if clay.UI()({layout = {padding = {top = padding}}}) {
		label(s, color, size, font)
	}
}


// A count beside a status bar item's name, smaller, on the name's baseline
count_label :: proc(n: int, color: clay.Color) {
	label_on_baseline(fmt.tprintf("%d", n), color, FONT_SIZE_COUNT, FONT_SIZE_SMALL)
}


// Small text that wraps at word boundaries to fit its container. With `max_w`
// (the container's width), a word wider than it (a path) is broken to fit too
paragraph :: proc(s: string, color := gfx.theme.text, max_w: f32 = 0) {
	config := text_config(color, FONT_SIZE_SMALL)
	config.lineHeight = PARAGRAPH_LINE_HEIGHT
	config.wrapMode = .Words

	text := max_w > 0 ? break_long_words(s, max_w, FONT_SIZE_SMALL) : s
	clay.TextDynamic(text, config)
}


// Text with each word wider than `max_w` broken into lines that fit, so that
// wrapping it at words keeps it within `max_w`; Clay only breaks lines at
// spaces and line breaks (temp when anything was broken)
break_long_words :: proc(s: string, max_w: f32, size: u16, font := gfx.Font_Id.Body) -> string {
	if max_w <= 0 || !has_long_word(s, max_w, size, font) {
		return s
	}

	sb := strings.builder_make(context.temp_allocator)
	rest := s
	for len(rest) > 0 {
		end := strings.index_any(rest, " \n")
		if end < 0 do end = len(rest)

		// The word, in pieces that fit as Clay measures them, each measured on
		// its own: a long word costs what its pieces do
		word := rest[:end]
		for {
			n := word_piece(word, max_w, size, font)
			if n >= len(word) do break

			strings.write_string(&sb, word[:n])
			strings.write_byte(&sb, '\n')
			word = word[n:]
		}
		strings.write_string(&sb, word)

		// The space or line break after it
		if end < len(rest) do strings.write_byte(&sb, rest[end])
		rest = rest[min(end + 1, len(rest)):]
	}
	return strings.to_string(sb)
}


// The bytes of a word that fit in `max_w` as Clay measures them: at least its
// first character, whole, when not even that fits
@(private = "file")
word_piece :: proc(word: string, max_w: f32, size: u16, font: gfx.Font_Id) -> int {
	_, first := utf8.decode_rune_in_string(word)
	n := text_fit_prefix(word, max_w, size, font)
	for n > first && clay_text_width(word[:n], font, size) > max_w {
		_, last := utf8.decode_last_rune_in_string(word[:n])
		n -= last
	}
	return max(n, first)
}


// The bytes of `s` that fit in `max_w` as gfx.text_fit finds them (at least
// its first character), measuring a window of `s` at a time, doubled while all
// of it fits: what fits of a long text costs what fits, not the whole text
@(private)
text_fit_prefix :: proc(s: string, max_w: f32, size: u16, font: gfx.Font_Id) -> int {
	ts := &gfx.text_system
	window := max(int(16 * max_w / f32(max(size, 1))), 64)
	for {
		// The window, ending where a character starts
		end := min(window, len(s))
		for end > 0 && end < len(s) && s[end] & 0xC0 == 0x80 {
			end -= 1
		}

		n := gfx.text_fit(ts, font, size, s[:end], max_w)
		if n < end || end == len(s) {
			return n
		}
		window *= 2
	}
}


// Whether a word of `s` (between spaces and line breaks) is wider than `max_w`.
// No character is wider than the font's size, so a short word isn't measured
@(private = "file")
has_long_word :: proc(s: string, max_w: f32, size: u16, font: gfx.Font_Id) -> bool {
	rest := s
	for len(rest) > 0 {
		end := strings.index_any(rest, " \n")
		if end < 0 do end = len(rest)

		word := rest[:end]
		short := f32(len(word)) * f32(size) <= max_w
		if !short && clay_text_width(word, font, size) > max_w {
			return true
		}
		rest = rest[min(end + 1, len(rest)):]
	}
	return false
}


spacer_x :: proc(width: f32) {
	if clay.UI()({layout = {sizing = {clay.SizingFixed(width), clay.SizingFixed(1)}}}) {}
}


// Takes up the free space in a row, pushing what follows to the right
push_right :: proc() {
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow()}}}) {}
}


// --- Buttons -----------------------------------------------------------------------

// Small text button with hover feedback. Returns true when clicked. `within`
// is the scroll area it sits in, if any
button :: proc(
	id: clay.ElementId,
	s: string,
	tip := "",
	shortcut := "",
	within := clay.ElementId{},
) -> bool {
	if clay.UI(id)({
		layout = {
			padding = {left = 6, right = 6, top = 2, bottom = 2},
			childAlignment = {y = .Center},
		},
		backgroundColor = clay.Hovered() ? gfx.theme.hover : {},
		cornerRadius = clay.CornerRadiusAll(3),
	}) {
		label(s, clay.Hovered() ? gfx.theme.text_bright : gfx.theme.text_dim, FONT_SIZE_SMALL)
	}

	if tip != "" do tooltip(id, tip, shortcut)
	return clicked(id, within)
}


// Square button showing an icon, brightened on hover
icon_button :: proc(
	id: clay.ElementId,
	kind: gfx.Icon,
	size: f32 = 24,
	icon_size: u16 = 16,
	tip := "",
	shortcut := "",
	badge: Maybe(gfx.Icon_Badge) = nil,
) -> bool {
	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFixed(size), clay.SizingFixed(size)},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = clay.Hovered() ? gfx.theme.hover : {},
		cornerRadius = clay.CornerRadiusAll(size / 4),
	}) {
		icon(kind, clay.Hovered() ? gfx.theme.text : gfx.theme.text_dim, icon_size, badge)
	}

	if tip != "" do tooltip(id, tip, shortcut)
	return clicked(id)
}


// What a spinner's custom element draws
Spinner_Draw :: struct {
	turn: f32, // how far round it is, 0 to 1
}

SPINNER_TURN      :: 900_000_000 // ns; a turn of a spinner
SPINNER_THICKNESS :: 0.28        // of its radius


// Says that something is under way, in a square button's place: a ring turning.
// Keeps frames coming while it is laid out
spinner :: proc(id: clay.ElementId, size, ring: f32) {
	g.animating = true
	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingFixed(size), clay.SizingFixed(size)},
			childAlignment = {x = .Center, y = .Center},
		},
	}) {
		turn := f32(sdl.GetTicksNS() % SPINNER_TURN) / SPINNER_TURN
		custom_element({}, Spinner_Draw{turn}, ring)
	}
}


// A list row's inset from each side of its list, and its padding at the right
LIST_ROW_INSET :: 6
LIST_ROW_RIGHT :: 4


// A row of a sidebar list, inset from the list's left and right sides, with a
// rounded highlight while selected, or hovered where the pointer may act (as
// clicked does). Use as: if list_row(...) { contents }
@(deferred_none = close_row)
list_row :: proc(
	id: clay.ElementId,
	selected: bool,
	height: f32,
	left: u16,
	gap: u16 = 2,
	insets: [2]u16 = {LIST_ROW_INSET, LIST_ROW_INSET},
) -> bool {
	return open_list_row(id, selected, height, left, gap, insets)
}


// Opens a row's two elements, which close_row closes: for list_row and rows
// made from it
@(private)
open_list_row :: proc(
	id: clay.ElementId,
	selected: bool,
	height: f32,
	left, gap: u16,
	insets: [2]u16,
) -> bool {
	// The inset
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = insets[0], right = insets[1]},
		},
	})

	// The row
	clay._OpenElementWithId(id)
	background: clay.Color
	if selected {
		background = gfx.theme.selected
	} else if clay.Hovered() && ui_interactive() {
		background = gfx.theme.hover
	}
	clay.ConfigureOpenElement({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(height)},
			padding = {left = left, right = LIST_ROW_RIGHT},
			childGap = gap,
			childAlignment = {y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(5),
	})
	return true
}


// Closes the two elements a row (list_row, setting_row) leaves open for its
// contents
@(private)
close_row :: proc() {
	clay._CloseElement()
	clay._CloseElement()
}


// --- Icons -------------------------------------------------------------------------

// What a Clay custom element asks the renderer to draw
Custom_Data :: union {
	gfx.Icon_Data,
	^Editor,
	^Terminal,
	Field_Draw,
	^Text_Area,
	Diff_Draw,
	Caption_Glyph,
	Slider_Draw,
	Ring_Draw,
	Spinner_Draw,
}


// An icon, with a badge on its top right corner if given
icon :: proc(
	kind: gfx.Icon,
	color: clay.Color,
	size: u16 = 16,
	badge: Maybe(gfx.Icon_Badge) = nil,
) {
	data := gfx.Icon_Data{kind = kind, color = color, size = size, badge = badge}
	custom_element({}, data, f32(size))
}


// An element the renderer draws itself (see render_clay_commands): a square of
// `size`, or filling the space available if 0
custom_element :: proc(id: clay.ElementId, data: Custom_Data, size: f32 = 0) {
	sizing := clay.Sizing{clay.SizingGrow(), clay.SizingGrow()}
	if size > 0 {
		sizing = {clay.SizingFixed(size), clay.SizingFixed(size)}
	}

	// The data only has to outlive this frame's render pass
	config := clay.ElementDeclaration{
		layout = {sizing = sizing},
		custom = {customData = new_clone(data, context.temp_allocator)},
	}

	if id.id == 0 {
		if clay.UI()(config) {}
	} else {
		if clay.UI(id)(config) {}
	}
}


// --- Modal popups ------------------------------------------------------------------

// The floating layer of popups over the panes: modal, modal_at (see Stacking
// in CLAUDE.md)
POPUP_LAYER :: 100


// A panel centered over a dimmed window. Use as: if modal(...) { contents }
@(deferred_none = end_modal)
modal :: proc(
	id: clay.ElementId,
	width: f32,
	height: clay.SizingAxis,
	top: u16,
	padding: clay.Padding,
	gap: u16,
) -> bool {
	g.in_modal = true

	// The backdrop
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {
			sizing = {clay.SizingFixed(f32(g.window_w)), clay.SizingFixed(f32(g.window_h))},
			childAlignment = {x = .Center},
			padding = {top = top},
		},
		backgroundColor = gfx.theme.backdrop,
		floating = {attachTo = .Root, zIndex = POPUP_LAYER},
	})

	// The panel
	clay._OpenElementWithId(id)
	clay.ConfigureOpenElement({
		layout = {
			sizing = {clay.SizingFixed(min(width, f32(g.window_w) - 32)), height},
			layoutDirection = .TopToBottom,
			padding = padding,
			childGap = gap,
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(8),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	})
	return true
}


// A panel at `r` over a backdrop of the given color. Moving or resizing the
// panel, or changing the backdrop color, animates (see transition). Its children
// are laid out left to right, clipped to the panel as it moves. Size them to
// `r` (fixed, not grow): Clay grows a clipping element's children to their
// content, so a growing page would never fit the panel and its lists would
// never scroll. A `modal` backdrop takes the pointer from the window behind it;
// otherwise the pointer passes through and ui_interactive decides what may react
@(deferred_none = end_modal)
modal_at :: proc(
	id: clay.ElementId,
	r: gfx.Rect,
	backdrop: clay.Color,
	modal: bool,
) -> bool {
	g.in_modal = true

	// The backdrop
	clay._OpenElementWithId(clay.ID("Backdrop", id.id))
	clay.ConfigureOpenElement({
		layout = {
			sizing = {clay.SizingFixed(f32(g.window_w)), clay.SizingFixed(f32(g.window_h))},
			padding = {left = u16(max(r.x, 0)), top = u16(max(r.y, 0))},
		},
		backgroundColor = backdrop,
		floating = {
			attachTo = .Root,
			zIndex = POPUP_LAYER,
			pointerCaptureMode = modal ? .Capture : .Passthrough,
		},
		transition = transition({.BackgroundColor}),
	})

	// The panel
	clay._OpenElementWithId(id)
	clay.ConfigureOpenElement({
		layout = {sizing = {clay.SizingFixed(r.w), clay.SizingFixed(r.h)}},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(8),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		clip = {horizontal = true, vertical = true},
		transition = transition(clay.TransitionPropertyBoundingBox),
	})
	return true
}


@(private = "file")
end_modal :: proc() {
	clay._CloseElement()
	clay._CloseElement()
	g.in_modal = false
}


// A panel raised over what it floats on (a menu, a popup, a pane's bar): the
// panel's color, rounded, with a border outside, fading in as it appears. Use
// as: if clay.UI(id)(raised_panel(layout = {...}, floating = {...})) { contents }
raised_panel :: proc(
	layout: clay.LayoutConfig,
	floating: clay.FloatingElementConfig,
) -> clay.ElementDeclaration {
	return {
		layout = layout,
		backgroundColor = gfx.theme.panel,
		overlayColor = clear_overlay(gfx.theme.panel),
		cornerRadius = clay.CornerRadiusAll(8),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		floating = floating,
		transition = transition({.OverlayColor}, .Fade, 0.12),
	}
}


// A click landed outside the popup. Ignored on the frame it opened, when the
// panel has no layout yet and the opening click may still be "pressed"
clicked_outside :: proc(panel: clay.ElementId, opened_frame: u64) -> bool {
	return g.mouse_pressed && opened_frame != g.frame && !pointer_in(panel)
}


// --- Tooltips ----------------------------------------------------------------------

// tooltip() goes right after the element it describes. When the pointer has
// rested on it for TOOLTIP_DELAY the tip appears at the pointer: below it, or
// above when there is no room, and shifted to stay in the window. Long text
// wraps; a tip taller than the window is cut at its edges. A click hides it
// until the pointer leaves, and scrolling what is under the pointer until it
// moves again (tips_held).
//
// A `hoverable` tip (a commit's message) stays while the pointer moves onto it,
// crossing what lies between within TOOLTIP_GRACE, and scrolls with the wheel
// there. Its caller keeps calling tooltip() while `tooltip_held` says so, even
// with the pointer off the element

TOOLTIP_DELAY :: 500_000_000 // ns
TOOLTIP_GRACE :: 300_000_000 // ns; how long a hoverable tip waits for the pointer

TOOLTIP_PAD_X  :: 8
TOOLTIP_PAD_Y  :: 4
TOOLTIP_GAP    :: 10 // between the text and the shortcut
TOOLTIP_MAX_WIDTH :: 460 // longer text (a commit's message) wraps
TOOLTIP_BELOW  :: 20 // from the pointer down to a tip below it, clear of the arrow
TOOLTIP_ABOVE  :: 6  // from the pointer up to a tip above it
TOOLTIP_MARGIN :: 4  // from the window's edges

// Where a tip is laid out on its first frame, before Clay has measured it
TOOLTIP_OUT_OF_SIGHT :: [2]f32{-10_000, -10_000}

Tooltip_State :: struct {
	id:         u32,    // element being hovered, or 0
	since:      u64,    // when hovering it began
	seen:       bool,   // a tooltip() call matched the pointer this frame
	suppressed: bool,   // clicked; stay hidden until the pointer leaves
	shown:      bool,   // the tip is showing, anchored at `at`
	placed:     bool,   // measured by Clay and placed (not out of sight)
	at:         [2]f32, // where the pointer was when it appeared
	hoverable:  bool,   // stays while the pointer is on it
	left_at:    u64,    // ns; when the pointer left a hoverable tip's element and it, or 0
}


tooltip :: proc(id: clay.ElementId, text: string, shortcut := "", hoverable := false) {
	offset, showing := tooltip_showing(id, hoverable)
	if !showing do return
	max_size := tooltip_max_size()

	// The width the text wraps in
	ts := &gfx.text_system
	text_w := max_size.x - 2 * TOOLTIP_PAD_X
	if shortcut != "" {
		text_w -= gfx.text_width(ts, .Body, FONT_SIZE_SMALL, shortcut) + TOOLTIP_GAP
	}
	wrapped := break_long_words(text, text_w, FONT_SIZE_SMALL)
	text_cfg := text_config(gfx.theme.text, FONT_SIZE_SMALL)
	text_cfg.wrapMode = .Words

	if clay.UI(clay.ID("Tooltip"))(tooltip_box(offset, hoverable)) {
		// Each tip scrolls on its own, from the top
		body := clay.ID("TooltipBody", id.id)
		if hoverable do wheel_scroll_list(body)
		if clay.UI(body)({
			layout = {
				sizing = {
					clay.SizingFit({max = max_size.x}),
					clay.SizingFit({max = max_size.y}),
				},
				padding = {
					left = TOOLTIP_PAD_X,
					right = TOOLTIP_PAD_X,
					top = TOOLTIP_PAD_Y,
					bottom = TOOLTIP_PAD_Y,
				},
				childGap = TOOLTIP_GAP,
				childAlignment = {y = .Center},
			},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			clay.TextDynamic(wrapped, text_cfg)
			if shortcut != "" do label(shortcut, gfx.theme.text_dim, FONT_SIZE_SMALL)
		}
	}
}


// The most a tip takes: the window's size, less its margins
@(private = "file")
tooltip_max_size :: proc() -> [2]f32 {
	w := min(f32(TOOLTIP_MAX_WIDTH), f32(g.window_w) - 2 * TOOLTIP_MARGIN)
	return {w, max(f32(g.window_h) - 2 * TOOLTIP_MARGIN, 0)}
}


// The box of the tip showing, its caller's to fill
tooltip_box :: proc(offset: [2]f32, hoverable := false) -> clay.ElementDeclaration {
	max_size := tooltip_max_size()
	return {
		layout = {
			sizing = {
				clay.SizingFit({max = max_size.x}),
				clay.SizingFit({max = max_size.y}),
			},
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(5),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
		floating = {
			attachTo = .Root,
			offset = offset,
			zIndex = 300,
			pointerCaptureMode = hoverable ? .Capture : .Passthrough,
		},
	}
}


// Whether an element's tip shows this frame, the pointer having rested on it,
// and where: its caller then declares the box ("Tooltip", tooltip_box)
tooltip_showing :: proc(
	id: clay.ElementId,
	hoverable := false,
) -> (
	offset: [2]f32,
	showing: bool,
) {
	if tips_held() do return

	t := &g.tooltip
	now := sdl.GetTicksNS()

	// A hoverable tip stays while the pointer is on it, or on its way there
	mine := hoverable && t.id == id.id && t.shown
	on_element := ui_interactive() && pointer_in(id)
	on_tip := mine && tooltip_covers_pointer()
	if mine && (on_element || on_tip) {
		t.left_at = 0
	} else if mine && t.left_at == 0 {
		t.left_at = now
	}
	held := mine && t.left_at != 0 && now - t.left_at < TOOLTIP_GRACE
	if !on_element && !on_tip && !held {
		return
	}

	// Another element's hoverable tip keeps the pointer while it crosses here;
	// once its grace is over, its element stops calling and it goes
	if t.id != id.id && t.hoverable && t.shown {
		return
	}

	// Hovered: shown once the delay passed, unless clicked
	t.seen = true
	if t.id != id.id do t^ = {id = id.id, since = now, seen = true}
	t.hoverable = hoverable
	if g.mouse_down || g.mouse_pressed {
		t.suppressed = true
	}
	if t.suppressed || now - t.since < TOOLTIP_DELAY {
		return
	}

	// It stays where it appeared. Its first frame lays it out out of sight, so
	// Clay measures it; from then on it is placed by that size
	first := !t.shown
	if first {
		t.shown = true
		t.at = g.mouse_pos
	}

	offset = TOOLTIP_OUT_OF_SIGHT
	if size, measured := element_rect(clay.ID("Tooltip")); measured && !first {
		offset = tooltip_place(t.at, {size.w, size.h})
		t.placed = true
	}
	return offset, true
}


// Whether `id`'s hoverable tip is showing: its caller keeps calling tooltip()
// with the pointer off the element, so the tip can stay
tooltip_held :: proc(id: clay.ElementId) -> bool {
	t := &g.tooltip
	return t.id == id.id && t.hoverable && t.shown
}


// Whether the pointer is on a hoverable tip, which then takes it from what is
// under it
tooltip_covers_pointer :: proc() -> bool {
	t := &g.tooltip
	return t.hoverable && t.placed && pointer_in(clay.ID("Tooltip"))
}


// Where a tip of `size` goes for the pointer at `at`: below it, else above it,
// kept inside the window
@(private = "file")
tooltip_place :: proc(at, size: [2]f32) -> [2]f32 {
	window_w := f32(g.window_w)
	window_h := f32(g.window_h)

	y := at.y + TOOLTIP_BELOW
	if y + size.y > window_h - TOOLTIP_MARGIN {
		y = at.y - TOOLTIP_ABOVE - size.y
	}

	// The far edges it may reach, unless it is wider or taller than the window
	right := max(window_w - size.x - TOOLTIP_MARGIN, TOOLTIP_MARGIN)
	bottom := max(window_h - size.y - TOOLTIP_MARGIN, TOOLTIP_MARGIN)
	return {clamp(at.x, TOOLTIP_MARGIN, right), clamp(y, TOOLTIP_MARGIN, bottom)}
}


tooltip_begin_frame :: proc() {
	g.tooltip.seen = false
}


tooltip_end_frame :: proc() {
	if !g.tooltip.seen do g.tooltip = {}
}


// A tooltip is waiting for its delay to pass, or to be placed once Clay has
// measured it; keep drawing so it can appear
tooltip_pending :: proc() -> bool {
	t := &g.tooltip
	if t.id == 0 || t.suppressed {
		return false
	}

	waiting := sdl.GetTicksNS() - t.since < TOOLTIP_DELAY + 50_000_000
	leaving := t.left_at != 0
	return waiting || leaving || (t.shown && !t.placed)
}


// --- Animation ---------------------------------------------------------------------

// Clay transitions animate an element when its layout changes between frames:
// position, size, colors. Children are laid out within its animated bounds.
// Elements with a transition need a fixed id (not an automatic or loop one).
//
// Exit transitions (exit.setFinalState) aren't used: Clay keeps drawing an
// exiting subtree from the frame it was last declared in, and that frame's
// strings and custom data live in the temp allocator, which is reset. To
// animate something closing, keep declaring it at its closed size until
// element_at says it got there

TRANSITION_SECONDS :: 0.2

// How an element appears (an enter transition):
//   Fade: from its background color. Needs .OverlayColor in the properties, a
//         background, and overlayColor = clear_overlay(background).
//   Clear: from a transparent background. Needs .BackgroundColor.
//   From_Left/From_Right: offset by its own width to that side. Positions are
//         on screen, so this suits elements whose parent stays put.
Enter :: enum {
	None,
	Fade,
	Clear,
	From_Left,
	From_Right,
}


transition :: proc(
	properties: clay.TransitionPropertyFlags,
	enter := Enter.None,
	duration: f32 = TRANSITION_SECONDS,
) -> clay.TransitionElementConfig {
	config := clay.TransitionElementConfig {
		handler    = ease_out,
		duration   = duration,
		properties = properties,
	}

	switch enter {
	case .None:
	case .Fade:       config.enter.setInitialState = enter_fade
	case .Clear:      config.enter.setInitialState = enter_clear
	case .From_Left:  config.enter.setInitialState = enter_from_left
	case .From_Right: config.enter.setInitialState = enter_from_right
	}
	return config
}


// The resting overlay of an element that fades in (Enter.Fade): its background
// color, fully transparent, so only the alpha changes as it fades
clear_overlay :: proc(background: clay.Color) -> clay.Color {
	return {background.r, background.g, background.b, 0}
}


// An overlay of the window's color: at 0 what it covers shows as it is, at 255
// it is hidden in the window (a pane fading in, the sidebar fading out)
window_overlay :: proc(alpha: f32 = 0) -> clay.Color {
	c := gfx.theme.panel
	c.a = alpha
	return c
}


// Whether an element's last layout put it at `r`: an animation toward r is done
element_at :: proc(id: clay.ElementId, r: gfx.Rect) -> bool {
	e, ok := element_rect(id)
	return ok &&
	       abs(e.x - r.x) < 0.5 &&
	       abs(e.y - r.y) < 0.5 &&
	       abs(e.w - r.w) < 0.5 &&
	       abs(e.h - r.h) < 0.5
}


// Clay's ease-out, noting that a transition is still running so the frame loop
// keeps drawing (g.animating, cleared as each layout begins)
@(private)
ease_out :: proc "c" (args: clay.TransitionCallbackArguments) -> bool {
	done := clay.EaseOut(args)
	if !done do g.animating = true
	return done
}


@(private = "file")
enter_fade :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.overlayColor = target.backgroundColor
	start.overlayColor.a = 255
	return start
}


@(private = "file")
enter_clear :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.backgroundColor.a = 0
	return start
}


@(private = "file")
enter_from_left :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.boundingBox.x -= target.boundingBox.width
	return start
}


@(private = "file")
enter_from_right :: proc "c" (
	target: clay.TransitionData,
	properties: clay.TransitionPropertyFlags,
) -> clay.TransitionData {
	start := target
	start.boundingBox.x += target.boundingBox.width
	return start
}
