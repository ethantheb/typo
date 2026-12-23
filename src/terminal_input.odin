package editor

import "core:math"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import "term"
import sdl "../vendor/sdl3"
import "gfx"

// Keyboard and mouse input for a terminal: SDL events mapped to what
// libghostty-vt encodes for the running program


// Keyboard and text input while the terminal has focus. Returns true if used
terminal_handle_event :: proc(t: ^Terminal, event: ^sdl.Event) -> bool {
	s := &t.session
	if event.type == .TEXT_INPUT {
		term.session_input(s, transmute([]u8)string(event.text.text))
		t.typed_at = time.tick_now() // the cursor follows the echo (cursor_snaps)
		return true
	}

	// Keys typo itself handles: the commands set to work in terminals, when
	// they apply; the rest go to the shell
	key := event.key
	if is_modifier_key(key.key) do return true
	cmd, bound := command_for_key(key)
	if bound && cmd in g.settings.terminal_commands && run_command(cmd) {
		return true
	}
	if key.key == sdl.K_F12 do return false // Clay debug view

	// With the shell gone, Enter starts it again. One yet to start gets what
	// is typed once it does
	if !s.running && !s.awaited {
		if key.key == sdl.K_RETURN || key.key == sdl.K_KP_ENTER {
			terminal_start_shell(t)
		}
		return true
	}

	// Clipboard keys
	mods := term_mods(key.mod)
	ctrl, shift := mods & term.MOD_CTRL != {}, mods & term.MOD_SHIFT != {}
	base := base_key(key)
	switch {
	case ctrl && shift && base == sdl.K_V, shift && base == sdl.K_INSERT:
		clip := sdl.GetClipboardText()
		if clip == nil do return true
		defer sdl.free(clip)
		term.session_paste(s, string(cstring(clip)))
		t.typed_at = time.tick_now()
		return true

	case ctrl && shift && base == sdl.K_C:
		copy_selection(s)
		return true

	case ctrl && base == sdl.K_C && term.session_has_selection(s):
		// Like Windows Terminal: Ctrl+C copies a selection, else interrupts
		copy_selection(s)
		term.session_clear_selection(s)
		return true
	}

	k, printable := term_key(key.scancode)
	if k == .Unidentified do return true

	// Plain typing arrives as TEXT_INPUT (which handles keyboard layouts and
	// IME composition); only keys with Ctrl/Alt, or non-text keys, are encoded
	// here. Ctrl+Alt is AltGr on Windows, which also produces text
	alt := mods & term.MOD_ALT != {}
	if printable && (!ctrl && !alt || ctrl && alt) {
		return true
	}

	unshifted := sdl.GetKeyFromScancode(key.scancode, {}, false)
	base_rune := unshifted < 0x110000 ? rune(unshifted) : 0
	term.session_send_key(s, k, mods, key.repeat, base_rune)
	t.typed_at = time.tick_now()
	return true
}


@(private = "file")
copy_selection :: proc(s: ^term.Session) {
	text := term.session_selection_text(s)
	if text != "" {
		_ = sdl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
	}
}


@(private = "file")
term_mods :: proc(m: sdl.Keymod) -> (mods: term.Mods) {
	if m & sdl.KMOD_SHIFT != {} do mods |= term.MOD_SHIFT
	if m & sdl.KMOD_CTRL != {} do mods |= term.MOD_CTRL
	if m & sdl.KMOD_ALT != {} do mods |= term.MOD_ALT
	if m & sdl.KMOD_GUI != {} do mods |= term.MOD_SUPER
	return
}


// Maps a physical key to libghostty-vt's key; `printable` keys produce text
@(private = "file")
term_key :: proc(sc: sdl.Scancode) -> (k: term.Key, printable: bool) {
	#partial switch sc {
	case .A ..= .Z:       return key_in_run(.A, sc, .A), true
	case ._1 ..= ._9:     return key_in_run(.Digit_1, sc, ._1), true
	case ._0:             return .Digit_0, true
	case .SPACE:          return .Space, true
	case .MINUS:          return .Minus, true
	case .EQUALS:         return .Equal, true
	case .LEFTBRACKET:    return .Bracket_Left, true
	case .RIGHTBRACKET:   return .Bracket_Right, true
	case .BACKSLASH:      return .Backslash, true
	case .SEMICOLON:      return .Semicolon, true
	case .APOSTROPHE:     return .Quote, true
	case .GRAVE:          return .Backquote, true
	case .COMMA:          return .Comma, true
	case .PERIOD:         return .Period, true
	case .SLASH:          return .Slash, true
	case .NONUSBACKSLASH: return .Intl_Backslash, true
	case .RETURN:         return .Enter, false
	case .ESCAPE:         return .Escape, false
	case .BACKSPACE:      return .Backspace, false
	case .TAB:            return .Tab, false
	case .INSERT:         return .Insert, false
	case .DELETE:         return .Delete, false
	case .HOME:           return .Home, false
	case .END:            return .End, false
	case .PAGEUP:         return .Page_Up, false
	case .PAGEDOWN:       return .Page_Down, false
	case .UP:             return .Arrow_Up, false
	case .DOWN:           return .Arrow_Down, false
	case .LEFT:           return .Arrow_Left, false
	case .RIGHT:          return .Arrow_Right, false
	case .F1 ..= .F12:    return key_in_run(.F1, sc, .F1), false
	case .KP_ENTER:       return .Numpad_Enter, false
	case .KP_DIVIDE:      return .Numpad_Divide, true
	case .KP_MULTIPLY:    return .Numpad_Multiply, true
	case .KP_MINUS:       return .Numpad_Subtract, true
	case .KP_PLUS:        return .Numpad_Add, true
	case .KP_PERIOD:      return .Numpad_Decimal, true
	case .KP_1 ..= .KP_9: return key_in_run(.Numpad_1, sc, .KP_1), true
	case .KP_0:           return .Numpad_0, true
	}
	return .Unidentified, false
}


// The key for `sc` in a run of keys in the same order in both enums, where
// scancode `first_sc` is key `first`
@(private = "file")
key_in_run :: proc(first: term.Key, sc, first_sc: sdl.Scancode) -> term.Key {
	return term.Key(int(first) + int(sc) - int(first_sc))
}


// Mouse over the cell grid: selection, and mouse reporting for programs that
// ask for it (vim, htop, ...). Holding Shift selects text even while a program
// has mouse reporting on
terminal_mouse :: proc(t: ^Terminal, element: clay.ElementId) {
	s := &t.session
	rel := g.mouse_pos - {t.view.x, t.view.y}
	px := rel * gfx.scale
	col := int(math.floor(rel.x / t.cell_w))
	row := int(math.floor((rel.y + t.scroll_frac) / t.cell_h)) // the grid is drawn shifted up by it
	inside := pointer_in(element)
	mods := term_mods(sdl.GetModState())
	report := s.running && mods & term.MOD_SHIFT == {} && term.session_mouse_tracking(s)
	now := sdl.GetTicksNS()

	// The scroll bar takes its presses and drags
	if !t.selecting && !t.reporting && terminal_scrollbar_mouse(t) {
		return
	}

	// A press selects, or is sent to the program
	if g.mouse_pressed && inside {
		if report {
			t.reporting = true
			term.session_send_mouse(s, .Press, .Left, mods, px, true)
		} else {
			t.selecting = true
			term.session_select_event(s, .Press, col, row, {f64(px.x), f64(px.y)}, now)
		}
		t.last_cell = {col, row}
	}

	// Dragging, releasing and moving
	moved := [2]int{col, row} != t.last_cell
	switch {
	case t.selecting && g.mouse_down:
		if moved do term.session_select_event(s, .Drag, col, row, {f64(px.x), f64(px.y)}, now)

	case t.selecting:
		term.session_select_event(s, .Release, col, row, {f64(px.x), f64(px.y)}, now)
		t.selecting = false

	case t.reporting && !g.mouse_down:
		term.session_send_mouse(s, .Release, .Left, mods, px, false)
		t.reporting = false

	case report && inside && moved:
		// Motion with the button held, or hovering (any-event tracking)
		term.session_send_mouse(s, .Motion, t.reporting ? .Left : .Unknown, mods, px, t.reporting)
	}
	t.last_cell = {col, row}
}


// The wheel scrolls the history smoothly, the terminal_lines setting a notch
// (see terminal_scroll); a touchpad's follows the fingers. A full-screen
// program gets it instead
terminal_wheel :: proc(t: ^Terminal, element: clay.ElementId, reach: bool) {
	over := pointer_in(element)
	if !over do t.wheel_rest = 0
	if !wheel_takes(rawptr(t), reach, over) || g.wheel.y == 0 {
		return
	}

	s := &t.session
	px := (g.mouse_pos - {t.view.x, t.view.y}) * gfx.scale
	mods := term_mods(sdl.GetModState())
	report := s.running && mods & term.MOD_SHIFT == {} && term.session_mouse_tracking(s)

	notches := wheel_amount(g.settings.terminal_touchpad).y
	lines := f32(g.settings.terminal_lines)
	full_screen := s.running && term.session_full_screen(s)
	if !report && !full_screen {
		t.scroll_to -= f64(notches * lines * t.cell_h)
		t.scroll_glide = g.wheel_precise
		return
	}

	steps := program_wheel_steps(&t.wheel_rest, notches, report, lines)
	if steps == 0 do return

	if report {
		for _ in 0 ..< abs(steps) {
			term.session_send_mouse(s, .Press, steps > 0 ? .Four : .Five, mods, px, t.reporting)
		}
	} else {
		term.session_send_arrows(s, steps > 0, abs(steps))
	}
}


// The steps a full-screen program gets for this frame's notches, toward newer
// output when positive. One without the mouse (less, man) gets arrow keys,
// `lines` a notch. One reporting the mouse gets a wheel click per notch, a
// touchpad's too, as Windows Terminal sends them: the program decides how far
// a click goes. A touchpad's fractions add up across frames in `rest`
program_wheel_steps :: proc(rest: ^f32, notches: f32, report: bool, lines: f32) -> int {
	if rest^ * notches < 0 do rest^ = 0
	rest^ += notches

	per_notch := report ? 1 : lines
	steps := whole_steps(rest^ * per_notch)
	rest^ -= f32(steps) / per_notch
	return steps
}


// The whole steps in an amount, toward zero; the margin keeps a float's
// 2.9999 from losing a step
@(private = "file")
whole_steps :: proc(amount: f32) -> int {
	margin: f32 = amount > 0 ? 0.001 : -0.001
	return int(amount + margin)
}
