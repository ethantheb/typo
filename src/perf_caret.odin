package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "buffer"
import "gfx"
import "git"
import "langs"
import "process"
import "term"
import "textedit"
import "uitime"

// Perf phase: the animated caret (gfx/caret_motion.odin) at full strength, at
// 0.3 and at the subtle end. In an editor a key, a far jump (its trail drawn
// between the two places), a click, typing (the caret whole at the text typed
// in the frame of the key, the text showing through its smear) and an undo
// move the caret over frames; the
// command palette's field takes it as the keys go there (typing, Home, End
// and a click moving it there) and gives it back; a terminal takes it, its
// cursor moving with typing's echo but not with output on its own (it jumps
// there). At the subtle end the keys going elsewhere don't animate; typing
// does at every strength. At full strength again: the Git pane's message box
// moves its caret
// as typed; every other field over the panes (go to line, renaming in place,
// a symbol's rename, the recent projects, the settings' search, a text setting
// and a server's field, the find bar) takes the caret while it has the keys,
// the editor's not drawn meanwhile; and 10,000 carets move at once, a result.
// Each move keeps frames coming and comes to rest with the loop free to
// sleep, the caret drawn exactly as with the setting off. Then the setting's
// slider: a press and a drag change the value in effect, saved only when let
// go, a press that doesn't move it changes nothing (in Project scope the
// project doesn't set it), and its keys step it and go to its ends. The
// motion's share of the UI thread is a result. The panes are left as they
// were, at rest


@(private = "file")
Caret_Step :: enum {
	Open,           // a file open, its caret at the start
	Pass,           // the next strength: the file maximized and focused
	Right,          // a key along the row
	Far,            // Ctrl+End: its trail drawn between the two places
	Click,          // a press in the text, then let go
	Type,           // typing
	Undo,           // an editing command
	Palette,        // the keys to the palette's field: the caret travels there
	Field_Type,
	Field_Home,
	Field_End,
	Field_Click,
	Palette_Close,  // Esc: back to the editor
	Terminal,       // the keys to a terminal: to its cursor
	Terminal_Made,  // one made for the phase running, the keys back at the file
	Terminal_Type,  // typing's echo moves it
	Terminal_Clear, // its line cleared (Esc), and a moment for the echo to end
	Terminal_Quiet, // output on its own doesn't
	Terminal_Back,  // the cursor where the shell has it again
	Git,            // a repository's Git pane: its message box
	Git_Type,
	Git_End,
	Fields,         // each field over the panes takes the caret
	Many,           // 10,000 carets moving
	Slider_Open,    // the settings at the trail's slider
	Slider_Press,
	Slider_Drag,
	Slider_Release,
	Slider_Keys,
	Slider_Still,   // a press that doesn't move it, in Project scope
	Done,
	Settle,         // the panes as they were, nothing moving
}

// What a move is expected to do the frame after it
@(private = "file")
Expect :: enum {
	Moves,      // the caret moves, frames keep coming
	Moves_Soon, // within a moment (a terminal's echo)
	In_Place,   // the caret is in its place at once
}

// The fields over the panes, each taking the caret in turn (step_fields)
@(private = "file")
Field_Case :: enum {
	Go_To_Line,
	Rename,         // a pane's name, in its header
	Symbol_Rename,  // a server's rename field
	Projects,       // the recent projects' filter
	Settings,       // the settings' search
	Setting_Text,   // a text setting typed into
	Server_Field,   // a server's field typed into
	Find,
}

@(private = "file")
cs: struct {
	step:       Caret_Step,
	mark:       int, // the frame the step's action was taken in
	since:      time.Tick,
	mouse:      [2]f32,
	release:    int,   // the frame a click's button is let go in
	focused:    ^Pane, // before the phase
	file:       ^Pane,
	terminal:   ^Pane,
	made:       bool,   // the terminal is the phase's own
	repo:       string, // owned; "" without git
	share_max:  f64,    // ms
	quiet:      int,    // the frame the panes were last seen moving (Settle)
	pass:       int,    // into STRENGTHS
	field:      Field_Case,
	stage:      int,    // the field's: opened, focused, checked
	many:       ^Pane,
	many_until: int,    // the frame the carets stop moving
	many_max:   f64,    // ms: the share while 10,000 carets moved

	// The move under way: watched until the caret rests
	watching:   bool,
	name:       string,
	expect:     Expect,
	moved:      bool,
	echo_done:  bool,     // Moves_Soon: the echo's moment is over
	trail:      gfx.Rect, // read back the frame after and at rest: the trail drawn there
	trail_read: [][4]u8,  // owned
	typed:      gfx.Rect, // read back the frame after and at rest: typing_area
	typed_cols: int,      // its width in device pixels
	typed_read: [][4]u8,  // owned
	typed_rest: bool,     // it was asked for at rest
	compare:    gfx.Rect, // read back at rest, then with the setting off: the same
	reading:    int,      // the comparison's step
	with_on:    [][4]u8,  // owned
}

// The strengths the moves are made at, in turn
@(private = "file")
STRENGTHS :: [?]f64{1, 0.3, 0}

@(private = "file")
SETTLE_LIMIT :: 2 * time.Second

@(private = "file")
CARET_LINES :: 24

@(private = "file")
CARET_FILE :: "caret.txt"

// The many carets: this many lines, with carets this many columns apart
@(private = "file")
MANY_LINES :: 2500
@(private = "file")
MANY_PER_LINE :: 4
@(private = "file")
MANY_GAP :: 6
@(private = "file")
MANY_FRAMES :: 40


@(private)
phase_caret :: proc(p: ^Perf, frame: int) -> bool {
	// The motion's share of each frame's UI thread time
	share := time.duration_milliseconds(uitime.take(&gfx.caret_ui))
	cs.share_max = max(cs.share_max, share)
	if cs.step == .Many && cs.many_until > 0 {
		cs.many_max = max(cs.many_max, share)
	}

	if frame == 0 {
		caret_begin(p)
		return false
	}
	if frame == cs.release do g.mouse_down = false
	if cs.watching && !watch(p, frame) {
		return false
	}
	if cs.step != .Many && !waited(frame) {
		return false
	}

	switch cs.step {
	case .Open:      step_open(p, frame)
	case .Pass:      step_pass(p, frame)
	case .Right:     step_right(p, frame)
	case .Far:       step_far(p, frame)
	case .Click:     step_click(p, frame)
	case .Type, .Undo:
		step_edit(p, frame)
	case .Palette, .Field_Type, .Field_Home, .Field_End, .Field_Click, .Palette_Close:
		step_palette(p, frame)
	case .Terminal, .Terminal_Made, .Terminal_Type, .Terminal_Clear, .Terminal_Quiet,
	     .Terminal_Back:
		step_terminal(p, frame)
	case .Git, .Git_Type, .Git_End:
		step_git(p, frame)
	case .Fields:
		step_fields(p, frame)
	case .Many:
		step_many(p, frame)
	case .Slider_Open, .Slider_Press, .Slider_Drag, .Slider_Release, .Slider_Keys,
	     .Slider_Still:
		step_slider(p, frame)
	case .Done:
		caret_end(p)
		next(.Settle, frame)
		cs.quiet = frame
	case .Settle:
		return settled(frame)
	}
	return false
}


// The setting on (the user's, so it lasts when the settings are worked out
// again), a file of short lines open and focused
@(private = "file")
caret_begin :: proc(p: ^Perf) {
	cs = {}
	cs.mouse = g.mouse_pos
	cs.focused = g.panes.focused
	g.settings.user.animated_caret = true
	set_strength(STRENGTHS[0])

	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< CARET_LINES do fmt.sbprintf(&sb, "line %d of the caret's file\n", i)
	path := path_in_dir(p, CARET_FILE)
	_ = os.write_entire_file(path, sb.buf[:])

	panes_open_file_beside(path)
	cs.file = pane_loaded(path)
	pane_focus(cs.file)
	g.panes.maximized = cs.file
	if e := focused_editor(); e != nil {
		textedit.set_single_selection(e, {0, 0, -1})
	}
	next(.Open, 0)
}


@(private = "file")
caret_end :: proc(p: ^Perf) {
	result(p, "the caret motion's UI thread share in a frame", cs.share_max, "ms", 0.3)

	// The panes as they were: the phase's own closed, the focus given back
	g.panes.maximized = nil
	if still_open(cs.file) do pane_close(cs.file, ask = false)
	if still_open(cs.many) do pane_close(cs.many, ask = false)
	made_terminal := cs.made && still_open(cs.terminal)
	if made_terminal do pane_close(cs.terminal, ask = false)
	if still_open(cs.focused) do pane_focus(cs.focused)
	g.mouse_pos = cs.mouse
	g.mouse_down = false

	setting_reset(&g.settings.user, .Animated_Caret)
	setting_reset(&g.settings.user, .Caret_Trail)
	settings_changed()

	if cs.repo != "" do _ = os.remove_all(cs.repo)
	delete(cs.with_on)
	delete(cs.trail_read)
	delete(cs.typed_read)
	delete(cs.repo)
	cs = {}
}


// The trail's strength in effect
@(private = "file")
set_strength :: proc(strength: f64) {
	g.settings.user.caret_trail = strength
	settings_resolve(&g.settings)
}


// Whether a pane is still open
@(private = "file")
still_open :: proc(pane: ^Pane) -> bool {
	return pane != nil && slice.contains(g.panes.open[:], pane)
}


// Done once nothing has moved for a few frames (panes easing back, a caret),
// so the phase after starts at rest
@(private = "file")
settled :: proc(frame: int) -> bool {
	busy := g.animating || gfx.carets_moving() || panes_busy() || loads_busy()
	if busy do cs.quiet = frame
	return frame - cs.quiet >= 10 || time.tick_since(cs.since) > 3 * SETTLE_LIMIT
}


@(private = "file")
next :: proc(step: Caret_Step, frame: int) {
	cs.step = step
	cs.mark = frame
	cs.since = time.tick_now()
}


// Whether the step can act: a frame after the last, with nothing moving
@(private = "file")
waited :: proc(frame: int) -> bool {
	if frame < cs.mark + 2 do return false
	return at_rest() || time.tick_since(cs.since) > SETTLE_LIMIT
}


// No caret on its way and nothing else animating: the loop can sleep
@(private = "file")
at_rest :: proc() -> bool {
	return !gfx.carets_moving() && !g.animating
}


// The strength of the moves made now
@(private = "file")
strength :: proc() -> f64 {
	strengths := STRENGTHS
	return strengths[cs.pass]
}


// How a move that is still at the subtle end goes (the keys going
// elsewhere): moving, or in place at once there
@(private = "file")
eased :: proc() -> Expect {
	return strength() > 0 ? .Moves : .In_Place
}


// A check's name: the move's, at the strength in effect
@(private = "file")
label :: proc(what: string) -> string {
	percent := int(math.round(strength() * 100))
	return fmt.tprintf("%s at %d%%: %s", cs.name, percent, what)
}


// Watches a move just made (this frame's action): the frame after, it moves
// as expected; then it comes to rest, drawn as with the setting off
@(private = "file")
watch_move :: proc(name: string, frame: int, expect := Expect.Moves, compare := gfx.Rect{}) {
	cs.watching = true
	cs.name = name
	cs.expect = expect
	cs.moved = false
	cs.echo_done = false
	cs.trail = {}
	cs.typed = {}
	cs.typed_rest = false
	cs.compare = compare
	cs.reading = 0
	cs.mark = frame
	cs.since = time.tick_now()
}


@(private = "file")
watch :: proc(p: ^Perf, frame: int) -> bool {
	since := frame - cs.mark

	// The frame after: moving or not
	if since == 1 {
		moving := gfx.carets_moving()
		#partial switch cs.expect {
		case .Moves:
			check(p, label("the caret moves, frames coming"), moving && g.animating)
		case .In_Place:
			check(p, label("the caret is in place at once"), !moving)
		}
		cs.moved = moving
		if cs.trail != {} {
			delete(cs.trail_read)
			cs.trail_read = slice.clone(p.read_back)
		}
		if cs.typed != {} {
			delete(cs.typed_read)
			cs.typed_read = slice.clone(p.read_back)
		}
	}
	if !watch_echo(p) do return false

	// At rest
	if since < 2 do return false
	if !at_rest() && time.tick_since(cs.since) < SETTLE_LIMIT {
		return false
	}
	if cs.reading == 0 && !cs.typed_rest {
		check(p, label("the caret comes to rest, the loop can sleep"), at_rest())
	}

	// Drawn as with the setting off
	if cs.compare != {} && !compared(p) {
		return false
	}
	if cs.typed != {} && !typed_compared(p) {
		return false
	}

	cs.watching = false
	cs.mark = frame
	return true
}


// A terminal's echo: it moves the caret within a moment. Returns true once
// the moment is over
@(private = "file")
watch_echo :: proc(p: ^Perf) -> bool {
	if cs.echo_done do return true

	if cs.expect == .Moves_Soon {
		cs.moved ||= gfx.carets_moving()
		if !cs.moved && time.tick_since(cs.since) < SETTLE_LIMIT {
			return false
		}
		check(p, label("the caret moves"), cs.moved)
	}

	cs.echo_done = true
	cs.since = time.tick_now()
	return true
}


// Reads the area back at rest, then with the setting off, then compares them;
// with a trail read the frame after the move, reads its place again at rest:
// the trail was drawn there. Returns true once done
@(private = "file")
compared :: proc(p: ^Perf) -> bool {
	switch cs.reading {
	case 0:
		want_frame(p, cs.compare)
	case 1:
		delete(cs.with_on)
		cs.with_on = slice.clone(p.read_back)
		g.settings.animated_caret = false
		want_frame(p, cs.compare)
	case 2:
		g.settings.animated_caret = true
		same := len(cs.with_on) > 0 && slice.equal(cs.with_on, p.read_back)
		check(p, label("at rest it is drawn as without the motion"), same)
		if cs.trail == {} do return true
		want_frame(p, cs.trail)
	case 3:
		read := len(cs.trail_read) > 0 && len(p.read_back) == len(cs.trail_read)
		drawn := read && !slice.equal(cs.trail_read, p.read_back)
		check(p, label("its trail is drawn between the places"), drawn)
		return true
	}
	cs.reading += 1
	return false
}


// Reads typing_area at rest and compares it with the frame after the key:
// the caret was drawn whole in its place at once, its smear over the
// character typed, which showed through. Returns true once done
@(private = "file")
typed_compared :: proc(p: ^Perf) -> bool {
	if !cs.typed_rest {
		want_frame(p, cs.typed)
		cs.typed_rest = true
		return false
	}

	after := cs.typed_read
	rest := p.read_back
	cols := cs.typed_cols
	read := len(after) > 0 && len(rest) == len(after) && cols > 2 && len(after) % cols == 0
	if !read {
		check(p, label("the caret's place is read back"), false)
		return true
	}

	// The last column is the caret's, there in the frame of the key as at rest
	whole := true
	for row in 0 ..< len(rest) / cols {
		at := row * cols + cols - 1
		whole &&= is_caret_color(after[at]) && is_caret_color(rest[at])
	}
	check(p, label("the caret is drawn whole in its place at once"), whole)

	// The columns before it are the character's, under the smear
	smeared, shows := false, false
	for row in 0 ..< len(rest) / cols {
		first := after[row * cols]
		for col in 0 ..< cols - 2 {
			at := row * cols + col
			smeared ||= after[at] != rest[at]
			shows ||= max_channel_gap(after[at], first) > 24
		}
	}
	check(p, label("its smear is drawn over the character typed"), smeared)
	check(p, label("the character typed shows through it"), shows)
	return true
}


@(private = "file")
is_caret_color :: proc(px: [4]u8) -> bool {
	caret := gfx.theme.caret
	near := abs(f32(px.r) - caret.r) <= 3 && abs(f32(px.g) - caret.g) <= 3
	return near && abs(f32(px.b) - caret.b) <= 3
}


@(private = "file")
max_channel_gap :: proc(a, b: [4]u8) -> int {
	gap := 0
	for i in 0 ..< 3 do gap = max(gap, abs(int(a[i]) - int(b[i])))
	return gap
}


// Where the editor's caret is drawn, with a little around it
@(private = "file")
caret_area :: proc(e: ^Editor) -> gfx.Rect {
	head := e.sels[e.primary].head
	r, ok := e.kind.char_rect(e, head)
	if !ok do return {}
	return {r.x - 6, r.y - 2, 14, r.h + 4}
}


// The middle half of a line just typed in, in whole device pixels: from the
// right of the character typed to a column inside the caret's bar (at least
// two pixels wide). Sets cs.typed_cols
@(private = "file")
typing_area :: proc(e: ^Editor) -> gfx.Rect {
	head := e.sels[e.primary].head
	if head == 0 do return {}
	r, ok := e.kind.char_rect(e, head)
	typed, typed_ok := e.kind.char_rect(e, head - 1)
	if !ok || !typed_ok {
		return {}
	}

	s := gfx.scale
	from := math.floor((typed.x + 0.6 * typed.w) * s)
	caret := math.floor(r.x * s) + 1
	cs.typed_cols = int(caret - from) + 1
	return {(from + 0.5) / s, r.y + r.h / 4, (caret - from + 1.5) / s, r.h / 2}
}


// --- The editor ----------------------------------------------------------------

@(private = "file")
step_open :: proc(p: ^Perf, frame: int) {
	e := focused_editor()
	shown := e != nil && e.shown && e.sels[e.primary].head == 0
	check(p, "the caret's file is open, the caret at its start", shown)
	if !shown {
		next(.Done, frame)
		return
	}
	g.mouse_pos = {e.view.x + e.view.w - 20, e.view.y + e.view.h - 20}
	next(.Right, frame)
}


// The next strength, on the file as the first pass had it: maximized and
// focused, its caret at the start
@(private = "file")
step_pass :: proc(p: ^Perf, frame: int) {
	set_strength(strength())
	g.panes.maximized = cs.file
	pane_focus(cs.file)
	if e := focused_editor(); e != nil {
		textedit.set_single_selection(e, {0, 0, -1})
	}
	next(.Right, frame)
}


@(private = "file")
step_right :: proc(p: ^Perf, frame: int) {
	perf_press(sdl.K_RIGHT)
	watch_move("Right", frame)
	next(.Far, frame)
}


@(private = "file")
step_far :: proc(p: ^Perf, frame: int) {
	e := focused_editor()
	if e.sels[e.primary].head != 0 {
		textedit.set_single_selection(e, {0, 0, -1})
		watch_move("a caret set by a command", frame)
		return
	}

	// Down the text's left edge: between the first line and the last
	top, top_ok := e.kind.char_rect(e, 0)
	end, end_ok := e.kind.char_rect(e, buffer.length(&e.buf))
	check(p, "the caret's file fits its pane", top_ok && end_ok)
	if !top_ok || !end_ok {
		next(.Done, frame)
		return
	}
	mid := (top.y + end.y + end.h) / 2

	// At full strength the head is there at once, its trail drawn over the
	// way the frame after
	perf_press_chord(.END, sdl.KMOD_LCTRL)
	watch_move("Ctrl+End", frame, compare = caret_area(e))
	if strength() == 1 {
		cs.trail = {top.x - 6, mid - 6, 14, 12}
		want_frame(p, cs.trail)
	}
	next(.Click, frame)
}


@(private = "file")
step_click :: proc(p: ^Perf, frame: int) {
	e := focused_editor()
	line_8 := buffer.line_start(&e.buf, 8)
	r, ok := e.kind.char_rect(e, line_8 + 5)
	if !ok do r = {e.view.x + 100, e.view.y + 100, 8, 20}

	click(frame, {r.x + 1, r.y + r.h / 2})
	watch_move("a click", frame, compare = {r.x - 6, r.y - 2, 14, r.h + 4})
	next(.Type, frame)
}


// Typing, its caret whole at the text typed at once, then an undo
@(private = "file")
step_edit :: proc(p: ^Perf, frame: int) {
	#partial switch cs.step {
	case .Type:
		perf_type("x")
		watch_move("typing", frame)
		cs.typed = typing_area(focused_editor())
		if cs.typed != {} do want_frame(p, cs.typed)
		next(.Undo, frame)

	case .Undo:
		perf_press_chord(.Z, sdl.KMOD_LCTRL)
		watch_move("an undo", frame)
		next(.Palette, frame)
	}
}


// A press at `at`, let go the frame after
@(private = "file")
click :: proc(frame: int, at: [2]f32) {
	g.mouse_pos = at
	g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1
	cs.release = frame + 1
}


// --- The palette's field ---------------------------------------------------------

@(private = "file")
step_palette :: proc(p: ^Perf, frame: int) {
	field, _ := element_rect(clay.ID("FinderInput"))

	#partial switch cs.step {
	case .Palette:
		perf_press_chord(.P, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
		check(p, "the palette opens", g.finder.open)
		watch_move("the palette opening", frame, eased())
		next(.Field_Type, frame)

	case .Field_Type:
		perf_type("se")
		watch_move("typing in a field", frame)
		next(.Field_Home, frame)

	case .Field_Home:
		perf_press(sdl.K_HOME)
		watch_move("Home in a field", frame)
		next(.Field_End, frame)

	case .Field_End:
		perf_press(sdl.K_END)
		watch_move("End in a field", frame, compare = field)
		next(.Field_Click, frame)

	case .Field_Click:
		click(frame, {field.x + 12, field.y + field.h / 2})
		watch_move("a click in a field", frame)
		next(.Palette_Close, frame)

	case .Palette_Close:
		perf_press(sdl.K_ESCAPE)
		check(p, "Esc closes the palette", !g.finder.open)
		watch_move("the palette closing", frame, eased())
		next(.Terminal, frame)
	}
}


// --- A terminal ---------------------------------------------------------------------

@(private = "file")
step_terminal :: proc(p: ^Perf, frame: int) {
	#partial switch cs.step {
	case .Terminal:
		// The keys to a terminal: one shown, or one made first
		g.panes.maximized = nil
		if !still_open(cs.terminal) {
			cs.terminal = nil
			for q in g.panes.open {
				if is_terminal(q) && pane_shown(q) {
					cs.terminal = q
				}
			}
		}
		if cs.terminal == nil {
			terminal_toggle()
			cs.terminal = g.panes.focused
			cs.made = true
			next(.Terminal_Made, frame)
			return
		}
		pane_focus(cs.terminal)
		watch_move("the keys going to a terminal", frame, eased())
		next(.Terminal_Type, frame)

	case .Terminal_Made:
		// Running, then the keys back at the file to come from
		t := focused_terminal()
		running := t != nil && t.initialized && pane_shown(cs.terminal)
		if !running && time.tick_since(cs.since) < 5 * time.Second {
			return
		}
		check(p, "a terminal runs for the caret", running)
		pane_focus(cs.file)
		next(.Terminal, frame)

	case .Terminal_Type:
		t := focused_terminal()
		if t == nil || !t.initialized {
			if time.tick_since(cs.since) < 5 * time.Second do return
			check(p, "a terminal has the keys", false)
			pass_end(frame)
			return
		}
		perf_type("echo caret")
		watch_move("typing in a terminal", frame, .Moves_Soon)
		next(.Terminal_Clear, frame)

	case .Terminal_Clear:
		// The line typed, cleared for the phases after
		perf_press(sdl.K_ESCAPE)
		next(.Terminal_Quiet, frame)

	case .Terminal_Quiet:
		t := focused_terminal()
		if t == nil {
			pass_end(frame)
			return
		}
		if time.tick_since(t.typed_at) < 2 * TERMINAL_ECHO do return

		// Output not typing's echo: the cursor along the row, and back
		s := &t.session
		along := "\x1b[3C"
		term.terminal_vt_write(s.vt, raw_data(along), len(along))
		watch_move("output on its own", frame, .In_Place, t.area)
		next(.Terminal_Back, frame)

	case .Terminal_Back:
		// Where ConPTY, which keeps its own screen, has the cursor
		if t := focused_terminal(); t != nil {
			back := "\x1b[3D"
			term.terminal_vt_write(t.session.vt, raw_data(back), len(back))
		}
		pass_end(frame)
	}
}


// The moves made at one strength: the next, or on at full strength again
@(private = "file")
pass_end :: proc(frame: int) {
	cs.pass += 1
	if cs.pass < len(STRENGTHS) {
		next(.Pass, frame)
		return
	}
	cs.pass = 0
	set_strength(STRENGTHS[0])
	next(.Git, frame)
}


// --- The Git pane's message box -------------------------------------------------------

@(private = "file")
step_git :: proc(p: ^Perf, frame: int) {
	#partial switch cs.step {
	case .Git:
		if cs.repo == "" {
			if process.find_executable("git", context.temp_allocator) == "" {
				next(.Fields, frame)
				return
			}

			// A repository with a file, the Git worker's (the workspace and the
			// project stay, their panes as they are)
			cs.repo = strings.clone(path_in_dir(p, "caret-repo"))
			_ = os.remove_all(cs.repo)
			_ = os.make_directory_all(cs.repo)
			init := []string{"git", "init", "-q", "-b", "main"}
			_, _ = git.run(init, cs.repo, nil, context.temp_allocator)
			file := fmt.tprintf("%s%cnote.txt", cs.repo, os.Path_Separator)
			_ = os.write_entire_file(file, "a note\n")
			git_open_folder(cs.repo)
			next(.Git, frame)
			return
		}

		// Its pane, the message box with the keys
		ready := git_available() && g.git.loaded
		if !ready && time.tick_since(cs.since) < 15 * time.Second {
			return
		}
		check(p, "the caret's repository opens", ready)
		run_command(.Open_Git)
		watch_move("the keys going to the Git pane's message box", frame)
		next(.Git_Type, frame)

	case .Git_Type:
		gp := git_pane()
		gv := gp != nil ? gp.content.(^Git_View) : nil
		check(p, "the message box has the keys", gv != nil && gv.typing)
		if gv == nil || !gv.typing {
			git_caret_end()
			next(.Fields, frame)
			return
		}
		perf_type("ab")
		box, _ := element_rect(clay.ID("GitMessage"))
		watch_move("typing in the message box", frame, compare = box)
		next(.Git_End, frame)

	case .Git_End:
		git_caret_end()
		next(.Fields, frame)
	}
}


// The Git pane closed, the Git worker back on the workspace
@(private = "file")
git_caret_end :: proc() {
	gp := git_pane()
	if gp != nil do pane_close(gp, ask = false)
	git_open_folder(g.project.root)
	if still_open(cs.file) do pane_focus(cs.file)
}


// --- The fields over the panes -----------------------------------------------------

// Each field in turn: opened as its key or the app opens it, it takes the
// keys and the caret (the motion's owner is the field, the editor's caret
// isn't drawn); closed, the keys are back
@(private = "file")
step_fields :: proc(p: ^Perf, frame: int) {
	switch cs.stage {
	case 0:
		g.panes.maximized = cs.file
		pane_focus(cs.file)
		field_open(cs.field)
		cs.stage = 1

	case 1:
		field_focus(cs.field)
		cs.stage = 2

	case 2:
		holder, id := field_of(cs.field)
		name := fmt.tprintf("%v: its field takes the keys and the caret", cs.field)
		claims := gfx.carets_keys_owner() == field_owner(id.id)
		check(p, name, keys_holder() == holder && caret_away() && claims)
		field_close(cs.field)
		cs.stage = 3

	case 3:
		check(p, fmt.tprintf("%v: closed, the keys are back", cs.field), !caret_away())
		cs.stage = 0
		if cs.field == max(Field_Case) {
			many_begin(p)
			next(.Many, frame)
			return
		}
		cs.field += Field_Case(1)
	}
	cs.mark = frame
}


// What has the keys in a field, and its element
@(private = "file")
field_of :: proc(f: Field_Case) -> (Keys_Holder, clay.ElementId) {
	switch f {
	case .Go_To_Line:    return .Goto_Line, clay.ID("GotoField")
	case .Rename:        return .Rename, clay.ID("RenameField")
	case .Symbol_Rename: return .Lsp_Rename, clay.ID("SymbolRenameField")
	case .Projects:      return .Project_Picker, clay.ID("ProjectPickerFilter")
	case .Settings:      return .Settings, clay.ID("SettingsSearch")
	case .Setting_Text:  return .Settings, clay.ID("SettingField", u32(Setting.Terminal_Shell))
	case .Server_Field:  return .Settings, clay.ID("ServerField", u32(langs.Server_Field.Path))
	case .Find:          return .Find, clay.ID("FindField")
	}
	return .None, {}
}


@(private = "file")
field_open :: proc(f: Field_Case) {
	switch f {
	case .Go_To_Line:
		perf_press_chord(.G, sdl.KMOD_LCTRL)
	case .Rename:
		if e := focused_editor(); e != nil {
			rename_start_file(e.path, .Title, cs.file)
		}
	case .Symbol_Rename:
		symbol_rename_open()
	case .Projects:
		perf_press_chord(.R, sdl.KMOD_LCTRL)
	case .Settings, .Setting_Text, .Server_Field:
		settings_window_toggle()
	case .Find:
		perf_press_chord(.F, sdl.KMOD_LCTRL)
	}
}


// The settings' fields typed into: their row focused, then Enter
@(private = "file")
field_focus :: proc(f: Field_Case) {
	#partial switch f {
	case .Setting_Text:
		settings_focus_item(Setting.Terminal_Shell)
		perf_press(sdl.K_RETURN)
	case .Server_Field:
		rows := server_rows()
		if len(rows) > 0 {
			open_server_page(rows[0].name)
			perf_press(sdl.K_RETURN)
		}
	}
}


@(private = "file")
field_close :: proc(f: Field_Case) {
	#partial switch f {
	case .Settings:
		settings_window_toggle()
	case .Setting_Text, .Server_Field:
		perf_press(sdl.K_ESCAPE)
		settings_window_toggle()
	case:
		perf_press(sdl.K_ESCAPE)
	}
}


// A server's rename field over the file's first word, as its answer opens it
// (lsp_rename.odin's open_field)
@(private = "file")
symbol_rename_open :: proc() {
	e := focused_editor()
	if e == nil do return

	sr := &g.lsp.rename
	sr.editor = e
	line_edit_set(&sr.field, "line", 0, 4)
	sr.open = true
	sr.lo, sr.hi = 0, 4
	sr.version = e.buf.version
	sr.opened = g.frame
}


// --- Many carets --------------------------------------------------------------------

// A file of MANY_LINES lines, a caret every MANY_GAP columns on each
@(private = "file")
many_begin :: proc(p: ^Perf) {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< MANY_LINES {
		fmt.sbprintf(&sb, "line %d of the file with many carets\n", i)
	}
	path := path_in_dir(p, "carets_many.txt")
	_ = os.write_entire_file(path, sb.buf[:])

	panes_open_file_beside(path)
	cs.many = pane_loaded(path)
	pane_focus(cs.many)
	g.panes.maximized = cs.many
	cs.many_until = 0
}


// Right every frame at all of them, then Esc back to one
@(private = "file")
step_many :: proc(p: ^Perf, frame: int) {
	e := focused_editor()
	if e == nil || cs.many == nil || e != cs.many.content.(^Editor) {
		check(p, "the file with many carets is open", false)
		next(.Slider_Open, frame)
		return
	}

	// The carets, once the pane rests
	if cs.many_until == 0 {
		if !at_rest() && time.tick_since(cs.since) < SETTLE_LIMIT {
			return
		}
		clear(&e.sels)
		for line in 0 ..< MANY_LINES {
			start := buffer.line_start(&e.buf, line)
			for k in 0 ..< MANY_PER_LINE {
				at := start + k * MANY_GAP
				append(&e.sels, Selection{at, at, -1})
			}
		}
		e.primary = 0
		check(p, "10,000 carets", len(e.sels) == MANY_LINES * MANY_PER_LINE)
		cs.many_until = frame + MANY_FRAMES
		return
	}

	if frame < cs.many_until {
		perf_press(sdl.K_RIGHT)
		return
	}

	result(p, "the caret motion's UI thread share, 10,000 carets moving", cs.many_max, "ms", 0.3)
	perf_press(sdl.K_ESCAPE)
	g.panes.maximized = nil
	pane_close(cs.many, ask = false)
	cs.many = nil
	if still_open(cs.file) do pane_focus(cs.file)
	next(.Slider_Open, frame)
}


// --- The trail's slider ----------------------------------------------------------

@(private = "file")
step_slider :: proc(p: ^Perf, frame: int) {
	w := &g.settings_window
	track, laid_out := element_rect(slider_id(.Caret_Trail))

	#partial switch cs.step {
	case .Slider_Open:
		if !w.open {
			settings_window_toggle()
			return
		}
		settings_focus_item(Setting.Caret_Trail)
		next(.Slider_Press, frame)

	case .Slider_Press:
		check(p, "the trail's slider is shown", laid_out)
		if !laid_out {
			slider_end()
			next(.Done, frame)
			return
		}
		g.mouse_pos = track_at(track, 0.25)
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1
		next(.Slider_Drag, frame)

	case .Slider_Drag:
		check(p, "a press on the slider's track holds it", w.slider_drag == Setting.Caret_Trail)
		check(p, "and takes it there, in effect", abs(g.settings.caret_trail - 0.25) < 0.011)
		check(p, "but not saved while held", saved_trail() != 0.25)
		g.mouse_pos = track_at(track, 0.75) + {0, 60} // off the row: still held
		next(.Slider_Release, frame)

	case .Slider_Release:
		if g.mouse_down {
			check(p, "dragging the slider moves it", abs(g.settings.caret_trail - 0.75) < 0.011)
			check(p, "still not saved while held", saved_trail() != 0.75)
			g.mouse_down = false
			return
		}
		saved := saved_trail() == 0.75
		if !saved && time.tick_since(cs.since) < SETTLE_LIMIT {
			return
		}
		check(p, "letting the slider go saves it", saved && w.slider_drag == nil)
		next(.Slider_Keys, frame)

	case .Slider_Keys:
		perf_press(sdl.K_RIGHT)
		right := abs(g.settings.caret_trail - 0.8) < 0.001
		perf_press(sdl.K_HOME)
		home := g.settings.caret_trail == 0
		perf_press(sdl.K_END)
		end := g.settings.caret_trail == 1
		check(p, "Right steps the slider, Home and End go to its ends", right && home && end)

		// In Project scope, its row shown again
		set_scope(.Project)
		settings_focus_item(Setting.Caret_Trail)
		cs.stage = 0
		next(.Slider_Still, frame)

	case .Slider_Still:
		slider_still(p, frame, track, laid_out)
	}
}


// In Project scope, a press where the thumb is and End at its end: the
// project doesn't set the trail
@(private = "file")
slider_still :: proc(p: ^Perf, frame: int, track: gfx.Rect, laid_out: bool) {
	w := &g.settings_window
	project_sets := Setting.Caret_Trail in g.settings.project.set

	switch cs.stage {
	case 0:
		check(p, "the slider shows in Project scope", laid_out)
		g.mouse_pos = track_at(track, f32(g.settings.caret_trail))
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1
		cs.release = frame + 2
		cs.stage = 1

	case 1:
		if g.mouse_down || w.slider_drag != nil {
			return
		}
		check(p, "a press that doesn't move the slider changes nothing", !project_sets)
		perf_press(sdl.K_END)
		project_sets = Setting.Caret_Trail in g.settings.project.set
		check(p, "nor do its keys at its end", !project_sets)

		set_scope(.User)
		slider_end()
		cs.stage = 0
		next(.Done, frame)
	}
}


// The settings closed and the trail's default saved
@(private = "file")
slider_end :: proc() {
	if g.settings_window.open do settings_window_toggle()
	setting_reset(&g.settings.user, .Caret_Trail)
	settings_changed()
}


// The trail as settings.toml has it; -1 without it
@(private = "file")
saved_trail :: proc() -> f64 {
	data, err := os.read_entire_file(g.settings.path, context.temp_allocator)
	if err != nil do return -1

	for line in strings.split_lines(string(data), context.temp_allocator) {
		key, _, value := strings.partition(line, "=")
		if strings.trim_space(key) != "caret_trail" do continue

		v, parsed := strconv.parse_f64(strings.trim_space(value))
		return parsed ? v : -1
	}
	return -1
}


// The place `along` (0..1) a slider's track `r` takes its thumb to
@(private = "file")
track_at :: proc(r: gfx.Rect, along: f32) -> [2]f32 {
	inner := r.w - 2 * SLIDER_THUMB
	return {r.x + SLIDER_THUMB + inner * along, r.y + r.h / 2}
}
