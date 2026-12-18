package editor

import "core:os"
import "core:slice"
import "core:strings"

import "gfx"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"

// Perf phase: Split right and Split down, and the command palette, on a file
// of its own ("the code", opened beside any others) and a terminal. It puts
// back what it found: the panes it added close, the terminal returns right.
//  - The focused pane's header has the split buttons, others don't, nor a
//    pane too narrow for them; every header's close button stays inside it.
//  - Ctrl+\ on the code lists the files; the one chosen opens in a new pane
//    at the code's right, animated. Ctrl+Shift+\ then Esc changes nothing.
//  - The terminal's Split down button starts a terminal under it.
//  - Ctrl+Shift+P lists the commands for the focused pane; typing and Enter
//    run one there; next time it comes first.


@(private = "file")
Split_Step :: enum {
	Header,       // the code focused: its split buttons; Ctrl+\ pressed
	Chosen,       // the files listed to open at its right; one typed and chosen
	Opened,       // the file beside the code; the code narrowed and focused
	Narrow,       // too narrow for the buttons; Ctrl+Shift+\ then Esc
	Cancelled,    // nothing changed; the terminal shown and focused
	Button,       // its Split down button pressed
	Terminal,     // a terminal under it; the palette over the code
	Palette_Run,  // "maximize" typed and run
	Palette_Back, // maximized; the palette again, Enter on its first row
	Done,         // restored
}

@(private = "file")
SPLIT_CODE :: "split_code.odin" // split

@(private = "file")
SPLIT_FILE :: "split_me.txt" // opened in the new pane

@(private = "file")
sp: struct {
	step:     Split_Step,
	mark:     int,  // the frame the step began
	animated: bool, // a transition ran since the step began
	fit:      bool, // every header has fit its pane
	code:     ^Pane,
	terminal: ^Pane,
	opened:   ^Pane, // the file opened beside the code
	added:    ^Pane, // the terminal split off
	count:    int,   // panes open before Esc
	mouse:    [2]f32,
	widened:  bool,  // the code was made wide enough for the buttons
	last:     ^Pane, // the editor files opened beside before the phase
	overlap:  bool,  // the opened pane overlapped the code as they eased
	on_top:   bool,  // and a pointer there was over the opened one only
}


// Gives a pane this width within the row it shares with another
@(private = "file")
set_width :: proc(q: ^Pane, want: f32) {
	leaf := tile_find(g.panes.root, q)
	if leaf == nil || leaf.parent == nil || leaf.parent.axis != .Row {
		return
	}

	span := leaf.parent.rect.w - PANE_GAP
	leaf.parent.ratio = want / span
	if leaf.parent.children[1] == leaf {
		leaf.parent.ratio = 1 - want / span
	}
}


@(private)
phase_split_and_palette :: proc(p: ^Perf, frame: int) -> bool {
	ps := &g.panes
	f := &g.finder

	if frame == 0 {
		sp = {mouse = g.mouse_pos, fit = true, last = ps.last_editor}
		ps.maximized = nil
		// The terminal under the files, which keep their width
		sp.terminal = first_terminal()
		if sp.terminal == nil do sp.terminal = panes_add_terminal()
		pane_move(sp.terminal, {kind = .Edge, side = .Bottom, share = 0.3})

		// A file to split, beside the others, and one to open, in a fresh index
		_ = os.write_entire_file(path_in_dir(p, SPLIT_CODE), "package split\n")
		_ = os.write_entire_file(path_in_dir(p, SPLIT_FILE), "split\n")
		finder_invalidate()
		finder_ensure_index()

		sp.code = panes_open_file_beside(path_in_dir(p, SPLIT_CODE))
		editor_wait_loaded(sp.code.content.(^Editor))
		next_step(.Header, frame)
		return false
	}

	// Each step once the panes settled and the files are indexed
	if frame == sp.mark + 1 do g.mouse_down = false
	if g.animating {
		sp.animated = true
		if sp.step == .Opened do probe_overlap()
		return false
	}
	if frame < sp.mark + 3 || g.pending != nil || f.indexing {
		return false
	}
	headers_fit()

	switch sp.step {
	case .Header:
		// Wide enough for the buttons, whatever the phases before left open
		if !sp.widened && sp.code.rect.w < PANE_SPLIT_MIN + 40 {
			set_width(sp.code, PANE_SPLIT_MIN + 60)
			sp.widened = true
			next_step(.Header, frame)
			return false
		}

		check(p, "the focused pane has the split buttons", split_buttons_shown(sp.code))
		other := other_shown(sp.code)
		check(p, "other panes don't", other != nil && !split_buttons_shown(other))

		perf_press_chord(.BACKSLASH, sdl.KMOD_LCTRL)
		split, splitting := f.split.?
		listing := f.open && f.source == .Files && splitting
		check(p, "Split right lists the files", listing && split.target == sp.code)
		type_letters(SPLIT_FILE)
		next_step(.Chosen, frame)

	case .Chosen:
		if search_busy(&f.search) do return false

		found := len(f.results) > 0 && strings.has_suffix(f.files[f.results[0].index], SPLIT_FILE)
		check(p, "the file to open is listed", found)
		if !found do return finish(p)

		perf_press(sdl.K_RETURN)
		sp.opened = ps.focused
		next_step(.Opened, frame)

	case .Opened:
		o := sp.opened
		beside := o != nil && o != sp.code && is_editor(o) && pane_shown(o)
		at_right := beside && o.rect.x > sp.code.rect.x && o.rect.y == sp.code.rect.y
		check(p, "the file opens at the code's right", at_right && !f.open)
		check(p, "the split animates", sp.animated)
		if sp.overlap {
			check(p, "where easing panes overlap, the one on top has the pointer", sp.on_top)
		}

		// The code wider than a header's least, narrower than the buttons need
		set_width(sp.code, (PANE_HEADER_MIN + PANE_SPLIT_MIN) / 2)
		pane_focus(sp.code)
		next_step(.Narrow, frame)

	case .Narrow:
		narrow := sp.code.rect.w < PANE_SPLIT_MIN
		check(p, "a narrow pane has no split buttons", narrow && !split_buttons_shown(sp.code))

		// Split down, then Esc
		sp.count = len(ps.open)
		perf_press_chord(.BACKSLASH, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
		split, splitting := f.split.?
		check(p, "Split down lists the files", splitting && split.side == .Bottom)
		perf_press(sdl.K_ESCAPE)
		next_step(.Cancelled, frame)

	case .Cancelled:
		unchanged := !f.open && len(ps.open) == sp.count && ps.focused == sp.code
		check(p, "Esc leaves the panes as they were", unchanged)

		pane_move(sp.terminal, {kind = .Edge, side = .Right, share = 0.35})
		pane_focus(sp.terminal)
		next_step(.Button, frame)

	case .Button:
		press_button(clay.ID("PaneSplitDown", sp.terminal.id))
		next_step(.Terminal, frame)

	case .Terminal:
		a := ps.focused
		added := a != nil && a != sp.terminal && is_terminal(a) && pane_shown(a)
		below := added && a.rect.y > sp.terminal.rect.y && a.rect.x == sp.terminal.rect.x
		check(p, "Split down on a terminal starts one under it", below && sp.animated)
		if added do sp.added = a

		// The palette over the code
		pane_focus(sp.code)
		perf_press_chord(.P, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
		check(p, "Ctrl+Shift+P shows the commands", f.open && f.source == .Commands)
		check(p, "with the editor's", slice.contains(f.commands[:], Command.Save))
		type_letters("maximize")
		next_step(.Palette_Run, frame)

	case .Palette_Run:
		if search_busy(&f.search) do return false

		_, row_shown := element_rect(clay.ID("FinderRow", 0))
		// The top row's index past typo's commands is a plugin's command
		top := len(f.results) > 0 ? f.results[0].index : -1
		first := top >= 0 && top < len(f.commands) && f.commands[top] == .Maximize_Pane
		check(p, "typing finds the command", row_shown && first)

		// "Maximize" in bold, then " pane", with nothing between them
		ts := &gfx.text_system
		name, name_shown := element_rect(clay.ID("PaletteName", 0))
		bold := gfx.text_caret_x(ts, .Bold, FONT_SIZE_UI, "Maximize", 8)
		rest := gfx.text_caret_x(ts, .Body, FONT_SIZE_UI, " pane", 5)
		joined := name_shown && abs(name.w - (bold + rest)) < 4
		check(p, "the name's matched part runs on into the rest", joined)

		perf_press(sdl.K_RETURN)
		next_step(.Palette_Back, frame)

	case .Palette_Back:
		check(p, "Enter runs it on the focused pane", ps.maximized == sp.code && !f.open)

		run_command(.Command_Palette)
		first := len(f.commands) > 0 && f.commands[0] == .Maximize_Pane && f.recent > 0
		check(p, "the command run comes first next time", first)
		for search_busy(&f.search) do search_step(&f.search, "")
		perf_press(sdl.K_RETURN)
		next_step(.Done, frame)

	case .Done:
		check(p, "and runs from there", ps.maximized == nil && !f.open)
		check(p, "every header fits its pane", sp.fit)
		return finish(p)
	}
	return false
}


// Back as the phases after expect: the panes added closed, the terminal at the
// right and focused
@(private = "file")
finish :: proc(p: ^Perf) -> bool {
	for q in ([]^Pane{sp.opened, sp.added, sp.code}) {
		if q != nil && slice.contains(g.panes.open[:], q) {
			pane_close(q, ask = false)
		}
	}
	_ = os.remove(path_in_dir(p, SPLIT_CODE))
	_ = os.remove(path_in_dir(p, SPLIT_FILE))

	// Files open beside the same editor as before
	if slice.contains(g.panes.open[:], sp.last) do g.panes.last_editor = sp.last

	g.panes.maximized = nil
	g.mouse_pos = sp.mouse
	if sp.terminal != nil {
		pane_move(sp.terminal, {kind = .Edge, side = .Right, share = 0.3})
		pane_focus(sp.terminal)
	}
	return true
}


@(private = "file")
next_step :: proc(step: Split_Step, frame: int) {
	sp.step = step
	sp.mark = frame
	sp.animated = false
}


// While the opened pane and the code ease to their places, where they overlap:
// the pointer there is over the one drawn on top (opened after) only
@(private = "file")
probe_overlap :: proc() {
	if sp.opened == nil || sp.opened == sp.code {
		return
	}
	a, has_a := element_rect(pane_id(sp.code))
	b, has_b := element_rect(pane_id(sp.opened))
	if !has_a || !has_b {
		return
	}

	// Their overlap, if any
	x0 := max(a.x, b.x)
	x1 := min(a.x + a.w, b.x + b.w)
	y0 := max(a.y, b.y)
	y1 := min(a.y + a.h, b.y + b.h)
	if x1 - x0 < 2 || y1 - y0 < 2 {
		return
	}

	saved := g.mouse_pos
	defer g.mouse_pos = saved
	g.mouse_pos = {(x0 + x1) / 2, (y0 + y1) / 2}

	on_top := pane_under_pointer() == sp.opened
	on_top &&= pointer_over_pane(sp.opened) && !pointer_over_pane(sp.code)
	sp.on_top = on_top && (sp.on_top || !sp.overlap)
	sp.overlap = true
}


// Whether each shown pane at least a header's least wide has its close button
// inside it
@(private = "file")
headers_fit :: proc() {
	for q in g.panes.open {
		if !q.visible || q.rect.w < PANE_HEADER_MIN {
			continue
		}

		close, shown := element_rect(clay.ID("PaneClose", q.id))
		sp.fit &= shown && close.x + close.w <= q.rect.x + q.rect.w
	}
}


@(private = "file")
split_buttons_shown :: proc(q: ^Pane) -> bool {
	right, right_shown := element_rect(clay.ID("PaneSplitRight", q.id))
	_, down_shown := element_rect(clay.ID("PaneSplitDown", q.id))
	inside := right.x + right.w <= q.rect.x + q.rect.w
	return right_shown && down_shown && inside
}


// Another pane in view, if any
@(private = "file")
other_shown :: proc(q: ^Pane) -> ^Pane {
	for o in g.panes.open {
		if o != q && o.visible {
			return o
		}
	}
	return nil
}


@(private = "file")
first_terminal :: proc() -> ^Pane {
	for q in g.panes.open {
		if is_terminal(q) do return q
	}
	return nil
}


// A press on an element's middle, let go of next frame
@(private = "file")
press_button :: proc(id: clay.ElementId) {
	r, _ := element_rect(id)
	g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
	g.mouse_pressed, g.mouse_down, g.mouse_clicks = true, true, 1
}


// ASCII text typed a letter at a time
@(private = "file")
type_letters :: proc(text: string) {
	for i in 0 ..< len(text) {
		perf_type(text[i:i + 1])
	}
}
