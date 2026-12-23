package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:time"
import "core:unicode/utf8"

import clay "../vendor/clay-odin"
import "owned"
import "process"
import "term"
import sdl "../vendor/sdl3"
import ttf "../vendor/sdl3/ttf"
import "gfx"
import "textedit"
import "uitime"

// One terminal: a term.Session (libghostty-vt plus its program, on a pty here
// or in herdr-core: terminal_persist.odin) and the view of it.
//
// Each frame, terminal_frame feeds pending shell output to the terminal and
// refreshes a per-row cache (text runs and background runs with resolved
// colors) for the rows libghostty-vt reports as changed. Drawing only walks
// that cache, so an unchanged terminal costs almost nothing per frame


// Parsing output on the UI thread, per frame: the focused terminal gets its
// own budget; the others share one, shown ones before the shelf's, each at
// least a sliver so none stalls
TERMINAL_PUMP_BUDGET   :: 4 * time.Millisecond
TERMINAL_OTHERS_BUDGET :: 3 * time.Millisecond
TERMINAL_MIN_SLICE     :: 250 * time.Microsecond
TERMINAL_PADDING       :: 8 // logical pixels around the cell grid

// How long quitting waits for the shells to end
SHELLS_END_WAIT :: 3 * time.Second

@(private = "file")
NOT_STARTED :: "Could not start the shell. Press Enter to try again."

// The terminals' share of the UI thread: parsing output and refreshing rows
@(thread_local)
terminal_ui: uitime.Share

// What the frame's terminals other than the focused one have spent parsing
@(private = "file")
others_spent: time.Duration

Terminal :: struct {
	session:     term.Session,
	initialized: bool,
	spawned:     bool,   // a shell has been started at least once
	command:     string, // owned; run in the shell when it first starts
	run:         term.Shell_Command, // owned; if set, runs in its place, `command` shown
	own_command: bool,   // its shell runs a command typo wrote (panes_run_program)
	cwd:         string, // owned; where its shell starts, "" for the project's folder
	origin:      Control_Origin, // whose typo ctl permissions what runs in it has
	persistent:  bool,   // runs in herdr-core, and outlives typo; kept on restart
	why_local:   string, // a constant; why it isn't, where it was to be (persist_title_note)
	address:     string, // owned; the herdr-core terminal to show when first shown
	core_id:     string, // owned; the core that address is on
	let_go_at:   [2]u16, // that terminal's columns and rows when typo let go of it
	has_focus:   bool,   // as the program was last told

	// Shown in titles, e.g. "PowerShell". A fixed buffer: restarting sets it
	// while this frame's render commands may still point at it
	shell_name:  [32]u8,
	shell_len:   int,

	busy:        bool, // output is waiting to be parsed, or a hold to end
	full_redraw: bool, // colors changed: rebuild every row
	rows:        [dynamic]Term_Row, // the grid's, then the row below it while scrolled up
	grid_rows:   int,               // the grid's rows
	cursor:      term.Render_Cursor,
	colors:      term.Render_Colors,
	view:        gfx.Rect, // cell grid area from the last layout
	last_view:   gfx.Rect, // the frame before's, to tell that the pane has settled
	zoom:        int,      // the text's size: steps from 100% in textedit.ZOOM_LEVELS
	cell_w:      f32,
	cell_h:      f32,
	marks:       [dynamic]Term_Mark, // search matches in view, set by find
	selecting:   bool,   // left button went down on the grid and selects text
	reporting:   bool,   // left button went down on the grid and is sent to the program
	last_cell:   [2]int, // cell under the pointer at the last mouse report
	wheel_rest:  f32,    // notches turned too few to scroll yet (a touchpad's fractions)

	// Smooth scrolling through the history: the view sits `scroll_frac` pixels
	// below its first row, drawn shifted up with the row below showing
	scroll_frac:  f32,
	scroll_to:    f64,  // pixels still to scroll, toward newer output when positive
	scroll_glide: bool, // those are a touchpad's: they follow at GLIDE_EASE

	// The history's scroll bar, over the right edge while the pointer is over
	// the terminal or the view is scrolled up
	area:     gfx.Rect,     // the element's rect from the last layout
	bar_drag: Maybe(f32),   // the grab's place in the thumb while dragged

	// What tells the cursor's moves typing's echo from output (cursor_snaps)
	typed_at:   time.Tick, // the last key or text sent to the program
	rows_built: int, // rows rebuilt this frame
}

Term_Run :: struct {
	text:      [2]int, // byte range in Term_Row.text
	col:       int,
	end_col:   int,
	fg:        clay.Color,
	bold:      bool,
	underline: bool,
	strike:    bool,
}

Term_Bg :: struct {
	col, count: int,
	color:      clay.Color,
}

Term_Row :: struct {
	text:  [dynamic]u8,
	runs:  [dynamic]Term_Run,
	bgs:   [dynamic]Term_Bg,
	cells: [dynamic]rune, // first codepoint per column (0 = blank), for the block cursor
	sel:   [2]int,        // selected columns, inclusive, or {-1, -1}
}


// --- Lifecycle ---------------------------------------------------------------------

// Creates the terminal state; the shell starts on the first frame it is shown,
// once its size is known. It runs in herdr-core if the setting says so and a
// project is open
terminal_init :: proc(t: ^Terminal) -> bool {
	if t.initialized do return true

	t.initialized = term.session_init(&t.session, 80, 24, wake_main_loop, nil)
	t.persistent = persist_new()
	t.origin = new_terminal_origin()
	terminal_apply_theme(t)
	return t.initialized
}


// Frees the terminal, ending its program (a persistent one too: closing its
// pane ends it, one from the session never shown included, once herdr-core
// shows it is typo's). terminal_detach before keeps a persistent one running,
// shown or not
terminal_destroy :: proc(t: ^Terminal) {
	uitime.timed(&terminal_ui)
	if t.initialized {
		term.session_kill(&t.session)
		term.session_destroy(&t.session)
	}
	if t.address != "" {
		persist_kill(t.address, t.core_id) // from the session, never shown
	}
	for &row in t.rows do row_destroy(&row)
	delete(t.rows)
	delete(t.marks)
	delete(t.command)
	shell_command_destroy(t.run)
	delete(t.cwd)
	delete(t.address)
	delete(t.core_id)
	t^ = {}
}


// Lets go of the program without ending it: a persistent terminal goes on in
// herdr-core (quitting, leaving the project); a local shell ends. One from the
// session never shown (initialized all the same: every pane's terminal is)
// forgets its address, so terminal_destroy doesn't end it
terminal_detach :: proc(t: ^Terminal) {
	if t.initialized do term.session_detach(&t.session)

	delete(t.address)
	delete(t.core_id)
	t.address, t.core_id = "", ""
}


// Starts the shell; the first time, running the terminal's command in it if
// it has one. A program that ended is let go of first
terminal_start_shell :: proc(t: ^Terminal) {
	term.session_kill(&t.session)

	// The shell with its program's full path, looked up when the setting
	// changed (settings_resolve): herdr-core and pty_spawn never look for it
	// in a folder. One started here that wasn't found is looked for again on
	// its thread
	setting := g.settings.terminal_shell
	shell := t.persistent ? term.shell_resolved(setting) : term.shell_for_spawn(setting)
	t.shell_len = copy(t.shell_name[:], term.shell_display_name(shell))

	line := shell
	if t.command != "" {
		term.session_print_notice(&t.session, t.command)
		line = command_line(t, shell)
		delete(t.command)
		shell_command_destroy(t.run)
		t.command = ""
		t.run = {}
	}

	started := false
	local := !t.persistent
	if local && !t.spawned {
		persist_note_local(t)
	}
	if t.persistent {
		started, local = persist_start(t, line)
	}
	if local {
		// On a thread: terminal_frame says so if it can't start
		term.session_spawn(
			&t.session,
			line,
			terminal_cwd(t),
			g.settings.bundled_conpty,
			terminal_env(t, ipc_shell_env()),
		)
		started = true
	}
	if !started {
		term.session_print_notice(&t.session, NOT_STARTED)
		term.session_not_started(&t.session)
	}
	t.spawned = true
	t.own_command = false // a shell started again is the user's own
}


// The line starting `shell` running the terminal's command (temp): the
// program typo wrote it for, by its path and its arguments quoted for the
// shell, else the command as given. Only the shell if it can't be written
@(private = "file")
command_line :: proc(t: ^Terminal, shell: string) -> string {
	if t.run.program == "" do return term.shell_running(shell, t.command)

	text, ok := term.shell_command_text(shell, t.run)
	if !ok {
		notice := "Its arguments can't be written for this shell: run it yourself."
		term.session_print_notice(&t.session, notice)
		return shell
	}
	return term.shell_running(shell, text)
}


// A terminal's shell's environment, `base` and for a command typo wrote
// NoDefaultCurrentDirectoryInExePath, so cmd finds what it runs by name on
// PATH only (temp)
terminal_env :: proc(t: ^Terminal, base: []string) -> []string {
	return t.own_command ? process.with_no_cwd_programs(base) : base
}


// Frees a command's strings
shell_command_destroy :: proc(c: term.Shell_Command) {
	delete(c.program)
	owned.delete_all(c.args)
	delete(c.words)
}


// Where a terminal's shell starts: its own folder, else the project's, else
// (an empty window) the user's home folder, not typo's own (the system folder)
terminal_cwd :: proc(t: ^Terminal) -> string {
	if t.cwd != "" do return t.cwd
	if g.workspace.root != "" do return g.workspace.root

	home, _ := os.user_home_dir(context.temp_allocator)
	return home
}


// Pins or unpins a terminal, asking first if a program runs in it (the
// unsaved-changes flow), as its shell restarts
terminal_ask_repin :: proc(p: ^Pane, pinned: bool) {
	resolve_unsaved({}, Repinning{p, pinned})
}


// Restarts a terminal pinned (in herdr-core) or here: its shell ends and a new
// one starts in its place. One from the session not shown yet ends in
// herdr-core, and one not started yet starts as asked when shown
terminal_repin :: proc(p: ^Pane, pinned: bool) {
	t := p.content.(^Terminal)
	if t.address != "" {
		persist_kill(t.address, t.core_id)
		delete(t.address)
		delete(t.core_id)
		t.address, t.core_id = "", ""
	}

	t.persistent = pinned
	if t.initialized do terminal_restart(t)
	pane_show(p)
}


terminal_restart :: proc(t: ^Terminal) {
	term.session_kill(&t.session)
	term.session_print_notice(&t.session, "Restarting…")
	terminal_start_shell(t)
}


terminal_title :: proc(t: ^Terminal) -> string {
	return t.shell_len > 0 ? string(t.shell_name[:t.shell_len]) : "Terminal"
}


// Terminal colors follow the editor theme
terminal_apply_theme :: proc(t: ^Terminal) {
	if !t.initialized do return

	palette: [256]term.Color_Rgb
	term.color_palette_default(&palette[0])
	for c, i in gfx.theme.ansi do palette[i] = to_rgb(c)
	fg, bg, cursor := to_rgb(gfx.theme.text), to_rgb(gfx.theme.bg), to_rgb(gfx.theme.caret)

	vt := t.session.vt
	term.terminal_set(vt, .Color_Palette, &palette)
	term.terminal_set(vt, .Color_Foreground, &fg)
	term.terminal_set(vt, .Color_Background, &bg)
	term.terminal_set(vt, .Color_Cursor, &cursor)
	t.full_redraw = true
}


@(private = "file")
to_rgb :: proc(c: clay.Color) -> term.Color_Rgb {
	return {u8(c.r), u8(c.g), u8(c.b)}
}


@(private = "file")
to_color :: proc(c: term.Color_Rgb) -> clay.Color {
	return {f32(c.r), f32(c.g), f32(c.b), 255}
}


// --- Per frame ---------------------------------------------------------------------

// Before the frame's terminals: their shared parsing budget starts again
terminals_frame_begin :: proc() {
	others_spent = 0
}


// Parses pending output, and while visible, sizes the grid to its element,
// handles the mouse and refreshes the row cache (not while a repaint is half
// parsed: the screen of before stays until it is whole). `wheel` tells whether
// the wheel can reach it (wheel_takes)
terminal_frame :: proc(
	t: ^Terminal,
	element: clay.ElementId,
	visible, interactive, wheel: bool,
) {
	uitime.timed(&terminal_ui)
	s := &t.session

	// The output, within this terminal's part of the frame's budget
	focused := focused_terminal() == t
	budget := TERMINAL_PUMP_BUDGET
	if !focused {
		left := TERMINAL_OTHERS_BUDGET - others_spent
		budget = visible ? max(left, TERMINAL_MIN_SLICE) : TERMINAL_MIN_SLICE
	}
	pump_start := time.tick_now()
	pump := term.session_pump(s, budget)
	if !focused && visible {
		others_spent += time.tick_since(pump_start)
	}

	t.busy = pump.busy
	if pump.failed {
		term.session_print_notice(s, NOT_STARTED)
	} else if pump.ended {
		term.session_print_notice(s, fmt.tprintf("%s Press Enter to restart.", pump.notice))
	} else if pump.notice != "" {
		term.session_print_notice(s, pump.notice)
	}

	// Programs that asked for focus reports hear when the keys come and go
	window_focused := sdl.GetWindowFlags(g.window) & {.INPUT_FOCUS} != {}
	has_focus := focused_terminal() == t && window_focused
	if has_focus != t.has_focus {
		t.has_focus = has_focus
		term.session_focus(s, has_focus)
	}
	if !visible do return

	zoom := textedit.zoom_factor(t.zoom)
	t.cell_w = editor_char_width(zoom)
	t.cell_h = f32(editor_line_height(zoom))
	if t.scroll_frac >= t.cell_h do t.scroll_frac = 0

	if r, ok := element_rect(element); ok {
		t.area = r
		t.view = {
			r.x + TERMINAL_PADDING,
			r.y + TERMINAL_PADDING / 2,
			r.w - TERMINAL_PADDING * 2,
			r.h - TERMINAL_PADDING,
		}

		// While panes move, the grid keeps its size until they settle, so the
		// shell isn't sent a resize every frame
		if !g.animating || !t.spawned {
			cols := u16(max(t.view.w / t.cell_w, 2))
			rows := u16(max(t.view.h / t.cell_h, 1))
			term.session_resize(s, cols, rows, u32(t.cell_w * gfx.scale), u32(t.cell_h * gfx.scale))
		}

		// A size waiting for a pinned terminal's repaint is taken with time
		if term.session_settling(s) do t.busy = true

		// The shell starts once the real size is known, so it never sees 80x24.
		// A pinned one waits for its pane to settle too (the same grid two
		// frames running), so herdr-core paints it once, at the size it keeps:
		// a repaint reflowed to another width splits its long lines
		settled := t.view == t.last_view
		t.last_view = t.view
		if !t.spawned {
			looked_up := !term.shell_pending(g.settings.terminal_shell)
			if looked_up && (settled || !t.persistent) {
				terminal_start_shell(t)
			} else {
				wake_main_loop(nil) // another frame, to see it settled or looked up
			}
		}
	}

	if interactive do terminal_mouse(t, element)
	terminal_wheel(t, element, wheel)
	terminal_scroll(t)

	// A repaint shows once whole, all of it
	t.rows_built = 0
	if pump.repainting {
		t.full_redraw = true
		return
	}
	update_rows(t)
}


// Moves the view through the history by this frame's part of the scrolling
// still to go: whole rows scroll the grid, the rest shifts it up within its
// first row. At the bottom it rests on whole rows, so new output lines up
@(private = "file")
terminal_scroll :: proc(t: ^Terminal) {
	// The offset changes without the view moving too: a full history drops its
	// oldest row for each new one. Typing snaps the view to the bottom, where
	// it rests on whole rows
	s := &t.session
	offset, at_bottom := term.session_view_offset(s)

	if t.scroll_to != 0 {
		rate: f64 = t.scroll_glide ? GLIDE_EASE : SCROLL_EASE
		step := glide_take(&t.scroll_to, g.settings.terminal_smooth, rate)
		frac := f64(t.scroll_frac) + step
		rows := int(math.floor(frac / f64(t.cell_h) + 1e-6)) // 19.9999 of 20 is a row
		frac = max(frac - f64(rows) * f64(t.cell_h), 0)

		if rows != 0 {
			term.session_scroll(s, rows)
			before := offset
			offset, at_bottom = term.session_view_offset(s)

			// Stopped at the top or the bottom
			if int(offset) - int(before) != rows {
				frac = 0
				t.scroll_to = 0
			}
		}
		t.scroll_frac = f32(frac)
	}

	if at_bottom {
		t.scroll_frac = 0
		if t.scroll_to > 0 do t.scroll_to = 0
	}
}


// --- Scroll bar --------------------------------------------------------------------

// Track and thumb of the history's scroll bar, in pixels of rows: the view's
// place is its first row's plus scroll_frac. ok = false when it doesn't show:
// no history (a full-screen program's screen has none), or the pointer away
// and the view at the bottom
terminal_scrollbar :: proc(t: ^Terminal) -> (track, thumb: gfx.Rect, ok: bool) {
	if t.cell_h <= 0 do return

	total, offset, shown := term.session_rows(&t.session)
	if total <= shown do return

	at_bottom := offset + shown >= total
	hovered := gfx.rect_contains(t.area, g.mouse_pos)
	if at_bottom && !hovered && t.bar_drag == nil {
		return
	}

	scroll := f64(offset) * f64(t.cell_h) + f64(t.scroll_frac)
	max_scroll := f64(total - shown) * f64(t.cell_h)
	area := t.area
	area.y, area.h = t.view.y, f32(shown) * t.cell_h
	return scrollbar_geometry(area, .Vertical, scroll, max_scroll)
}


// Pressing and dragging the scroll bar, which moves the view at once. Returns
// true while it owns the mouse
terminal_scrollbar_mouse :: proc(t: ^Terminal) -> bool {
	track, thumb, ok := terminal_scrollbar(t)
	if !ok {
		t.bar_drag = nil
		return false
	}

	total, offset, shown := term.session_rows(&t.session)
	max_scroll := f64(total - shown) * f64(t.cell_h)
	to, active := scrollbar_mouse(&t.bar_drag, track, thumb, .Vertical, max_scroll)
	if !active do return false

	// Whole rows scroll the grid, the rest shifts it within its first row
	row := int(to / f64(t.cell_h))
	term.session_scroll(&t.session, row - int(offset))
	t.scroll_frac = f32(to - f64(row) * f64(t.cell_h))
	t.scroll_to = 0
	return true
}


// The thumb, brighter while hovered or dragged
@(private = "file")
draw_terminal_scrollbar :: proc(t: ^Terminal, scale: f32) {
	track, thumb, ok := terminal_scrollbar(t)
	if !ok do return

	hot := t.bar_drag != nil || gfx.rect_contains(track, g.mouse_pos)
	r, c := gfx.scrollbar_thumb_look(thumb, .Vertical, hot)

	b := clay.BoundingBox{r.x * scale, r.y * scale, r.w * scale, r.h * scale}
	radius := b.width / 2
	gfx.fill_rounded_rect(b, {radius, radius, radius, radius}, c)
}


@(private = "file")
update_rows :: proc(t: ^Terminal) {
	s := &t.session

	// While a program holds the screen its last whole frame stays; frames keep
	// coming so a hold that never ends runs out
	if term.session_capture(s) do t.busy = true

	t.cursor = term.init_sized(term.Render_Cursor)
	term.render_state_get(s.render, .Cursor, &t.cursor)
	t.colors = term.init_sized(term.Render_Colors)
	term.render_state_get(s.render, .Colors, &t.colors)

	// As many cached rows as the grid has, and the row below it if captured
	grid: u16
	term.render_state_get(s.render, .Rows, &grid)
	overscan: term.Render_Overscan
	term.render_state_get(s.render, .Overscan, &overscan)
	t.grid_rows = int(grid)

	n := int(grid) + int(overscan.below)
	for len(t.rows) > n {
		row_destroy(&t.rows[len(t.rows) - 1])
		pop(&t.rows)
	}
	resized := len(t.rows) < n
	for len(t.rows) < n do append(&t.rows, Term_Row{})

	dirty: term.Render_Dirty
	term.render_state_get(s.render, .Dirty, &dirty)
	full := dirty == .Full || t.full_redraw || resized
	if dirty == .False && !full {
		return
	}

	// Rebuild the rows that changed
	term.render_state_get(s.render, .Row_Iterator, &s.row_iter)
	for y := 0; term.render_state_row_iterator_next(s.row_iter) && y < len(t.rows); y += 1 {
		row_dirty: bool
		term.render_state_row_get(s.row_iter, .Dirty, &row_dirty)
		if full || row_dirty {
			build_row(t, &t.rows[y])
			t.rows_built += 1
		}
	}

	term.render_state_clean(s.render)
	t.full_redraw = false
}


@(private = "file")
row_destroy :: proc(row: ^Term_Row) {
	delete(row.text)
	delete(row.runs)
	delete(row.bgs)
	delete(row.cells)
}


// Reads one row from the render state into its cache: background runs, and
// text runs that each share a color and font. Blank cells extend the current
// run as spaces; a wide (2-cell) character, or one drawn by a fallback font,
// gets a run of its own so its advance can't shift the cells after it, and so
// does one drawn as shapes (gfx.is_box_glyph). With letter spacing every
// character does
@(private = "file")
build_row :: proc(t: ^Terminal, row: ^Term_Row) {
	s := &t.session
	clear(&row.text)
	clear(&row.runs)
	clear(&row.bgs)
	clear(&row.cells)

	sel := term.init_sized(term.Row_Selection)
	row.sel = {-1, -1}
	has_sel := term.render_state_row_get(s.row_iter, .Selection, &sel) == .Success
	if has_sel do row.sel = {int(sel.start_x), int(sel.end_x)}

	default_fg, default_bg := to_color(t.colors.foreground), to_color(t.colors.background)
	term.render_state_row_get(s.row_iter, .Cells, &s.cells)

	open := false // the last run may still be extended
	for col := 0; term.render_state_row_cells_next(s.cells); col += 1 {
		raw: term.Cell
		term.render_state_row_cells_get(s.cells, .Raw, &raw)
		wide: term.Cell_Wide
		term.cell_get(raw, .Wide, &wide)
		if wide == .Spacer_Tail || wide == .Spacer_Head {
			append(&row.cells, 0)
			continue
		}
		cells := wide == .Wide ? 2 : 1

		// Its style and colors
		style: term.Style
		has_style: bool
		term.render_state_row_cells_get(s.cells, .Has_Styling, &has_style)
		if has_style do term.render_state_row_cells_get(s.cells, .Style, &style)
		attrs := style.flags

		fg_rgb, bg_rgb: term.Color_Rgb
		has_fg := term.render_state_row_cells_get(s.cells, .Fg_Color, &fg_rgb) == .Success
		has_bg := term.render_state_row_cells_get(s.cells, .Bg_Color, &bg_rgb) == .Success
		fg := has_fg ? to_color(fg_rgb) : default_fg
		bg := has_bg ? to_color(bg_rgb) : default_bg
		if attrs.inverse {
			fg, bg = bg, fg
			has_bg = true
		}
		if attrs.faint do fg.a = 140

		// The background extends the last run of its color, or starts one
		if has_bg {
			last := len(row.bgs) - 1
			extends := last >= 0 &&
			           row.bgs[last].col + row.bgs[last].count == col &&
			           row.bgs[last].color == bg
			if extends {
				row.bgs[last].count += cells
			} else {
				append(&row.bgs, Term_Bg{col, cells, bg})
			}
		}

		n: u32
		term.render_state_row_cells_get(s.cells, .Graphemes_Len, &n)
		if n == 0 || attrs.invisible {
			append(&row.cells, 0)

			// A blank continues the open run as a space (spaces draw nothing,
			// so the run's color doesn't matter for them)
			if open {
				r := &row.runs[len(row.runs) - 1]
				if r.end_col == col {
					append(&row.text, ' ')
					r.text[1] = len(row.text)
					r.end_col += 1
				}
			}
			continue
		}

		// Its codepoints
		cps_buf: [8]u32
		cps := cps_buf[:]
		if n > len(cps_buf) do cps = make([]u32, n, context.temp_allocator)
		graphemes := term.Codepoint_Buffer{raw_data(cps), uint(len(cps)), 0}
		term.render_state_row_cells_get(s.cells, .Graphemes_Buf, &graphemes)
		append(&row.cells, rune(cps[0]))

		// The open run takes it if it looks the same, else a new run starts
		bold, underline, strike := attrs.bold, attrs.underline != 0, attrs.strikethrough
		solo := cells == 2 ||
		        g.settings.letter_spacing != 0 ||
		        gfx.is_box_glyph(rune(cps[0])) ||
		        !gfx.font_has_own_glyph(&gfx.text_system, .Editor, rune(cps[0]))
		if open {
			r := &row.runs[len(row.runs) - 1]
			open = r.end_col == col &&
			       r.fg == fg &&
			       r.bold == bold &&
			       r.underline == underline &&
			       r.strike == strike &&
			       !solo
		}
		if !open {
			append(
				&row.runs,
				Term_Run {
					text = {len(row.text), len(row.text)},
					col = col,
					end_col = col,
					fg = fg,
					bold = bold,
					underline = underline,
					strike = strike,
				},
			)
		}

		r := &row.runs[len(row.runs) - 1]
		for cp in cps[:n] {
			bytes, size := utf8.encode_rune(rune(cp))
			append(&row.text, ..bytes[:size])
		}
		r.text[1] = len(row.text)
		r.end_col = col + cells
		open = !solo
	}
}


// --- Drawing -----------------------------------------------------------------------

draw_terminal :: proc(t: ^Terminal, b: clay.BoundingBox, scale: f32) {
	if t.cell_w <= 0 do return

	size := editor_font_size(textedit.zoom_factor(t.zoom))
	font := gfx.text_get_font(&gfx.text_system, .Editor, size)
	if font == nil do return
	bold_font := gfx.text_get_font(&gfx.text_system, .Editor_Bold, size)
	if bold_font == nil do bold_font = font

	// The cursor goes through the caret motion while it has the keys, which
	// draws it on its way where the terminal is drawn, past the grid's clip
	moves := cursor_moves(t)
	if moves do gfx.carets_begin(terminal_carets(t))
	gfx.push_clip_box(b)

	ox, oy := t.view.x * scale, (t.view.y - t.scroll_frac) * scale
	adv, lh := t.cell_w * scale, t.cell_h * scale
	text_dy := math.round((lh - f32(ttf.GetFontHeight(font))) / 2)
	line_w := max(math.round(scale), 1)
	box_line := gfx.box_line_width(.Editor, font, adv)
	boxes: gfx.Box_Batch

	for &row, y in t.rows {
		ry := math.round(oy + f32(y) * lh)
		ry2 := math.round(oy + f32(y + 1) * lh)

		// Backgrounds, then the selection
		for bg in row.bgs {
			x := term_cell_x(ox, adv, bg.col)
			gfx.fill_rect(x, ry, term_cell_x(ox, adv, bg.col + bg.count) - x, ry2 - ry, bg.color)
		}
		for m in t.marks {
			if m.row != y do continue

			x := term_cell_x(ox, adv, m.first)
			mark_w := term_cell_x(ox, adv, m.last + 1) - x
			gfx.fill_rect(x, ry, mark_w, ry2 - ry, gfx.theme.find_match)
		}
		if row.sel[0] >= 0 {
			x := term_cell_x(ox, adv, row.sel[0])
			sel_w := term_cell_x(ox, adv, row.sel[1] + 1) - x
			gfx.fill_rect(x, ry, sel_w, ry2 - ry, gfx.theme.selection)
		}

		// Text, and the characters drawn as shapes filling their cells
		for run in row.runs {
			x := term_cell_x(ox, adv, run.col)
			text := string(row.text[run.text[0]:run.text[1]])
			if r, is_box := gfx.box_glyph_in(text); is_box {
				w := term_cell_x(ox, adv, run.end_col) - x
				gfx.box_batch_add(&boxes, r, x, ry, w, ry2 - ry, box_line, run.fg)
				continue
			}

			run_font := run.bold ? bold_font : font
			gfx.draw_text(gfx.text_get(&gfx.text_system, run_font, text), x, ry + text_dy, run.fg)
		}
		gfx.box_batch_draw(&boxes)

		// Their lines
		for run in row.runs {
			x := term_cell_x(ox, adv, run.col)
			w := term_cell_x(ox, adv, run.end_col) - x
			if run.underline do gfx.fill_rect(x, ry2 - 2 * line_w, w, line_w, run.fg)
			if run.strike do gfx.fill_rect(x, math.round((ry + ry2) / 2), w, line_w, run.fg)
		}
	}

	draw_cursor(t, font, ox, oy, adv, lh, text_dy, line_w, box_line, moves)
	gfx.pop_clip()
	if moves do gfx.carets_end()

	draw_terminal_scrollbar(t, scale)
}


// The x of a column's left edge
@(private = "file")
term_cell_x :: proc(ox, adv: f32, col: int) -> f32 {
	return math.round(ox + f32(col) * adv)
}


// Whether the cursor goes through the caret motion: the setting is on and
// the terminal has the keys
@(private = "file")
cursor_moves :: proc(t: ^Terminal) -> bool {
	return g.settings.animated_caret && focused_terminal() == t && keys_holder() == .Pane
}


// The cursor; `box_line` is the line width of characters drawn as shapes,
// `moves` says it goes through the caret motion
@(private = "file")
draw_cursor :: proc(
	t: ^Terminal,
	font: ^ttf.Font,
	ox, oy, adv, lh, text_dy, line_w, box_line: f32,
	moves: bool,
) {
	c := t.cursor
	if !c.visible || !c.viewport_has_value || int(c.viewport_y) >= len(t.rows) {
		return
	}

	// While the keys are in a field over the panes, the one cursor is there
	if focused_terminal() == t && caret_away() {
		return
	}

	// Its cell, two wide on a wide character
	col := int(c.viewport_x)
	if c.wide_tail && col > 0 {
		col -= 1
	}
	row := &t.rows[c.viewport_y]
	glyph := col < len(row.cells) ? row.cells[col] : 0
	blank_after := col + 1 < len(row.cells) && glyph != 0 && row.cells[col + 1] == 0
	cells := blank_after && is_wide_rune(glyph) ? 2 : 1

	x := math.round(ox + f32(col) * adv)
	y := math.round(oy + f32(c.viewport_y) * lh)
	w := math.round(ox + f32(col + cells) * adv) - x
	h := math.round(oy + f32(c.viewport_y + 1) * lh) - y
	color := t.colors.cursor_has_value ? to_color(t.colors.cursor) : gfx.theme.caret

	// Steady: programs asking for a blinking cursor get it shown always
	style := c.visual_style
	if focused_terminal() != t do style = .Block_Hollow

	// The caret motion draws it while it is on its way
	if moves && style != .Block_Hollow {
		cursor := gfx.Caret{at = cursor_place(t, col), box = {x, y, w, h}, color = color}
		switch style {
		case .Bar:
			cursor.box, cursor.radius = gfx.caret_bar(x, y, h, gfx.scale)
		case .Underline:
			cursor.box = {x, y + h - 2 * line_w, w, 2 * line_w}
		case .Block, .Block_Hollow:
			if glyph != 0 && !gfx.is_box_glyph(glyph) {
				buf, n := utf8.encode_rune(glyph)
				cursor.glyph = gfx.text_get(&gfx.text_system, font, string(buf[:n]))
				cursor.glyph_at = {x, y + text_dy}
				cursor.glyph_color = to_color(t.colors.background)
			}
		}

		if gfx.caret_moves(cursor) do return
	}

	switch style {
	case .Block:
		gfx.fill_rect(x, y, w, h, color)
		if gfx.is_box_glyph(glyph) {
			gfx.draw_box_glyph(glyph, x, y, w, h, box_line, to_color(t.colors.background))
		} else if glyph != 0 {
			buf, n := utf8.encode_rune(glyph)
			text := gfx.text_get(&gfx.text_system, font, string(buf[:n]))
			gfx.draw_text(text, x, y + text_dy, to_color(t.colors.background))
		}

	case .Bar:
		gfx.draw_caret(x, y, h, gfx.scale, color)

	case .Underline:
		gfx.fill_rect(x, y + h - 2 * line_w, w, 2 * line_w, color)

	case .Block_Hollow:
		gfx.fill_rect(x, y, w, line_w, color)
		gfx.fill_rect(x, y + h - line_w, w, line_w, color)
		gfx.fill_rect(x, y, line_w, h, color)
		gfx.fill_rect(x + w - line_w, y, line_w, h, color)
	}
}


// Output that isn't typing's echo, or that rebuilt more rows than this, makes
// the cursor jump rather than move: the screen scrolled under it, or a program
// redrew it
TERMINAL_ECHO      :: 300 * time.Millisecond
TERMINAL_ECHO_ROWS :: 3


// The cursor's place in the terminal's text: its row in the history and column,
// so scrolling through the history doesn't move it
@(private = "file")
cursor_place :: proc(t: ^Terminal, col: int) -> int {
	_, offset, _ := term.session_rows(&t.session)
	row := int(offset) + int(t.cursor.viewport_y)
	return row << 16 | col
}


// The focused terminal's cursor as a caret owner this frame, while it has the
// keys. Its grid lays it out: the cells' size and the grid's columns and rows
// (the pane resizes it once it settles)
@(private = "file")
terminal_carets :: proc(t: ^Terminal) -> gfx.Caret_Owner {
	scale := gfx.scale
	area := t.area
	s := &t.session
	layout := gfx.caret_layout(t.cell_w, t.cell_h, scale, f32(s.cols), f32(s.rows))

	c := t.cursor
	return {
		id     = u64(uintptr(t)),
		keys   = true,
		count  = 1,
		at     = cursor_place(t, int(c.viewport_x)),
		typing = true,
		snap   = cursor_snaps(t),
		layout = layout,
		origin = {t.view.x * scale, t.view.y * scale},
		clip   = {area.x * scale, area.y * scale, area.w * scale, area.h * scale},
		cell   = t.cell_w * scale,
	}
}


// Whether the cursor jumps this frame rather than move: it follows typing's
// echo only, not output on its own, the screen scrolling or a program
// redrawing it, so streaming output doesn't keep frames coming
@(private)
cursor_snaps :: proc(t: ^Terminal) -> bool {
	echo := t.typed_at != {} && time.tick_since(t.typed_at) < TERMINAL_ECHO
	return !echo || t.rows_built > TERMINAL_ECHO_ROWS
}


// Rough East Asian Wide / emoji test, used only to size the block cursor
@(private = "file")
is_wide_rune :: proc(r: rune) -> bool {
	if r < 0x1100 do return false

	return r <= 0x115F ||
	       (r >= 0x2E80 && r <= 0xA4CF) ||
	       (r >= 0xAC00 && r <= 0xD7A3) ||
	       (r >= 0xF900 && r <= 0xFAFF) ||
	       (r >= 0xFE30 && r <= 0xFE4F) ||
	       (r >= 0xFF00 && r <= 0xFF60) ||
	       (r >= 0xFFE0 && r <= 0xFFE6) ||
	       (r >= 0x1F300 && r <= 0x1FAFF) ||
	       (r >= 0x20000 && r <= 0x3FFFD)
}
