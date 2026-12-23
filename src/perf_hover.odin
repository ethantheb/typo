package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "langs"
import "textedit"

// A perf phase for scrolling with things that show under the pointer: a wheel
// gesture goes on to the text it began over, whatever comes under the pointer,
// and no hover or tooltip opens during it, or after it until the pointer moves.
// Every scroll is held to the distance its input asked for


// How long a gesture goes on: past the fake server's slow hover, and past the
// end of its long one
@(private = "file")
SCROLL_FOR :: 700 * time.Millisecond

// How long nothing may show for: past the hover's and the tooltip's delays
@(private = "file")
STILL_FOR :: 1000 * time.Millisecond

@(private = "file")
SCROLL_WAIT :: 5 * time.Second

@(private = "file")
Hover_Step :: enum {
	Open,       // the server has the file
	Ask,        // the pointer rests on a word; its hover is asked for
	Scroll,     // the text scrolls as the answer comes
	Still,      // the pointer hasn't moved
	Moved,      // it moved onto a word with a long hover
	Onto_Card,  // the pointer goes onto it
	Card,       // the wheel scrolls it, past its end
	Off_Card,   // back on the word, the wheel brings the card onto the pointer
	Short,      // the pointer goes onto a hover with nothing to scroll
	Short_Card, // the wheel goes to the text under it
	Page,       // a hover, then Page Down under a still pointer
	Page_Still,
	Bar,        // the scroll bar dragged, let go of over the text
	Bar_Still,
	List,       // the completion list scrolls onto the pointer
	List_Scroll,
	Settings,   // tooltips in a list that scrolls
	Tip_Scroll,
	Tip_Still,
	Tip_Moved,
}

@(private = "file")
hover_perf: struct {
	step:    Hover_Step,
	since:   time.Tick, // when the step began
	feeding: time.Tick, // when its wheel input began
	fed_at:  time.Tick, // the last of it
	notches: f64,       // fed in this step
	precise: bool,      // a touchpad's round, after the wheel's
	from:    f64,       // where the text was
	text:    [2]f32,    // the word the scroll bar's drag ends over
	shown:   bool,      // a hover or a tooltip showed during the step
	mouse:   [2]f32,
}


phase_hover_scroll :: proc(p: ^Perf, frame: int) -> bool {
	hp := &hover_perf
	h := &g.lsp.hover
	if frame == 0 {
		sb := strings.builder_make(context.temp_allocator)
		for i in 0 ..< 250 {
			fmt.sbprintf(&sb, "value_%d := slow_hover + long_hover\n", i)
		}
		_ = os.write_entire_file(path_in_dir(p, "hover.odin"), strings.to_string(sb))
		open_loaded(path_in_dir(p, "hover.odin"))
		hp^ = {mouse = g.mouse_pos}
		hover_step(.Open)
		return false
	}

	e := focused_editor()
	passed := time.tick_since(hp.since)
	hp.shown |= hover_shown() || g.tooltip.shown

	#partial switch hp.step {
	case .Open:
		if !hover_server_ready(e) && passed < SCROLL_WAIT {
			return false
		}
		check(p, "the server has the file to hover in", hover_server_ready(e))
		if !hover_server_ready(e) do return true

		textedit.scroll_to(e, 100 * e.kind.scroll_step(e))
		hover_step(.Ask)

	case .Ask:
		if passed < 100 * time.Millisecond do return false
		point_at_word(e, "slow_hover")
		asked := h.open && h.request != 0
		if !asked && passed < SCROLL_WAIT {
			return false
		}
		check(p, "resting on a word asks for its hover", asked)
		hover_step(.Scroll)

	case .Scroll:
		if hover_feed(-1) || editor_scrolling(e) {
			return false
		}
		check_scrolled(p, "a scroll with a hover asked for", e, -1)
		check(p, "no hover opens during it", !hp.shown)
		hover_step(.Still)

	case .Still:
		if passed < STILL_FOR do return false
		check(p, "nor after it, the pointer still", !hp.shown)
		hover_step(.Moved)

	case .Moved:
		point_at_word(e, "long_hover")
		if !hover_scrolls() && passed < SCROLL_WAIT {
			return false
		}
		check(p, "a move and a rest open a hover again", hover_scrolls())
		if !hover_scrolls() do return hover_perf_end()

		card, _ := element_rect(clay.ID("LspHover"))
		g.mouse_pos = {card.x + card.w / 2, card.y + card.h / 2}
		hover_step(.Onto_Card)

	case .Onto_Card:
		if passed < 400 * time.Millisecond do return false
		hover_step(.Card)

	case .Card:
		if hover_feed(-1) || smooth_scrolling() {
			return false
		}
		data := clay.GetScrollContainerData(clay.ID("LspHoverBody"))
		end := data.contentDimensions.height - data.scrollContainerDimensions.height
		at_end := data.found && end > 0 && -data.scrollPosition.y >= end - 1
		check(p, "the wheel scrolls a hover the pointer is on, to its end", h.open && at_end)
		check(p, "and not the text after that", hover_text_at(e) == hp.from)
		hover_step(.Off_Card)
		point_at_word(e, "long_hover")

	case .Off_Card:
		if passed < 100 * time.Millisecond do return false
		if hover_feed(1) || editor_scrolling(e) {
			return false
		}
		check_scrolled(p, "a scroll bringing the hover onto the pointer", e, 1)
		check(p, "the hover closes", !h.open)

		// The touchpad's round, then the rest
		if !hp.precise {
			hp.precise = true
			hover_step(.Ask)
		} else {
			hp.precise = false
			hover_step(.Short)
		}

	case .Short:
		if passed < 100 * time.Millisecond do return false
		point_at_word(e, "slow_hover")
		card, placed := element_rect(clay.ID("LspHover"))
		if (!hover_shown() || !placed) && passed < SCROLL_WAIT {
			return false
		}
		g.mouse_pos = {card.x + card.w / 2, card.y + card.h / 2}
		hover_step(.Short_Card)

	case .Short_Card:
		if hp.fed_at == {} {
			if passed < 400 * time.Millisecond do return false
			check(p, "a short hover stays with the pointer on it", hover_shown())
		}
		if hover_feed(-1) || editor_scrolling(e) {
			return false
		}
		check_scrolled(p, "a scroll begun on a hover with nothing to scroll", e, -1)
		check(p, "it closes", !h.open)
		hover_step(.Page)

	case .Page:
		if passed < 100 * time.Millisecond do return false
		point_at_word(e, "long_hover")
		if !hover_shown() && passed < SCROLL_WAIT {
			return false
		}
		perf_press(sdl.K_PAGEDOWN)
		hover_step(.Page_Still)
		hp.shown = false

	case .Page_Still:
		if passed < STILL_FOR do return false
		check(p, "Page Down opens no hover under a still pointer", !hp.shown)

		// A press on the scroll bar's track, dragged onto the text
		point_at_word(e, "long_hover")
		hp.text = g.mouse_pos
		track, _, _ := editor_scrollbar(e, .Vertical)
		g.mouse_pos = {track.x + track.w / 2, track.y + track.h / 2}
		g.mouse_pressed, g.mouse_down = true, true
		hover_step(.Bar)

	case .Bar:
		if passed < 100 * time.Millisecond do return false
		g.mouse_pos = hp.text
		if passed < 200 * time.Millisecond do return false
		g.mouse_down = false
		hover_step(.Bar_Still)

	case .Bar_Still:
		if passed < STILL_FOR do return false
		check(p, "dragging the scroll bar opens no hover", !hp.shown && e.scroll_y > 0)

		// A word typed in the middle of the view: the completion list
		line, _ := text_line_at(e, e.scroll_y + f64(e.view.h) / 2)
		_, at := textedit.line_span(e, line)
		textedit.set_single_selection(e, {at, at, -1})
		editor_text_input(e, " ")
		editor_text_input(e, "v")
		hover_step(.List)

	case .List:
		list, listed := element_rect(clay.ID("CompletionList"))
		if !listed && passed < SCROLL_WAIT {
			return false
		}
		check(p, "typing opens the completion list", listed)

		// Above it, where the scroll takes it
		g.mouse_pos = {list.x + list.w / 2, list.y - 60}
		hover_step(.List_Scroll)

	case .List_Scroll:
		if passed < 50 * time.Millisecond do return false
		if hover_feed(-1) || editor_scrolling(e) {
			return false
		}
		check_scrolled(p, "a scroll bringing the completion list onto the pointer", e, -1)
		lsp_completion_close()
		settings_window_toggle()
		hover_step(.Settings)

	case .Settings:
		if passed < 300 * time.Millisecond do return false
		g.settings_window.category = .Language_Servers
		if passed < 600 * time.Millisecond do return false
		point_at_server(nth = 0)
		hover_step(.Tip_Scroll)

	case .Tip_Scroll:
		if hover_feed(-0.5) || smooth_scrolling() {
			return false
		}
		data := clay.GetScrollContainerData(clay.ID("SettingsList"))
		check(p, "the settings scroll", data.found && data.scrollPosition.y < -20)
		check(p, "no tooltip shows as a list scrolls", !hp.shown)

		hover_step(.Tip_Still)

	case .Tip_Still:
		if passed < STILL_FOR do return false
		check(p, "nor after it, the pointer still", !hp.shown)
		point_at_server(nth = 1)
		hover_step(.Tip_Moved)

	case .Tip_Moved:
		if !g.tooltip.shown && passed < SCROLL_WAIT {
			return false
		}
		check(p, "a move and a rest show one again", g.tooltip.shown)
		settings_window_toggle()
		return hover_perf_end()
	}
	return false
}


@(private = "file")
hover_perf_end :: proc() -> bool {
	g.mouse_pos = hover_perf.mouse
	g.mouse_down = false
	return true
}


@(private = "file")
hover_step :: proc(step: Hover_Step) {
	hp := &hover_perf
	hp.step = step
	hp.since = time.tick_now()
	hp.fed_at = {}
	hp.notches = 0
	hp.shown = false

	e := focused_editor()
	if e != nil do hp.from = hover_text_at(e)
}


// Where the text is scrolled to once all its input has gone
@(private = "file")
hover_text_at :: proc(e: ^Editor) -> f64 {
	return e.target_y + e.glide.y
}


@(private = "file")
hover_server_ready :: proc(e: ^Editor) -> bool {
	return e != nil && langs.client_with(&e.lsp, .Hover) != nil
}


// Whether a hover shows (not only asked for)
@(private = "file")
hover_shown :: proc() -> bool {
	h := &g.lsp.hover
	return h.open && (h.text != "" || h.message != "")
}


// Whether a hover shows with more than it has room for
@(private = "file")
hover_scrolls :: proc() -> bool {
	data := clay.GetScrollContainerData(clay.ID("LspHoverBody"))
	taller := data.found && data.contentDimensions.height > data.scrollContainerDimensions.height
	return hover_shown() && taller
}


// The wheel's input for the time a gesture takes: a notch at a time, or a
// touchpad's quarters. True until the last of it
@(private = "file")
hover_feed :: proc(dir: f32) -> bool {
	hp := &hover_perf
	if hp.fed_at == {} do hp.feeding = time.tick_now()
	if time.tick_since(hp.feeding) > SCROLL_FOR do return false

	every := hp.precise ? 16 * time.Millisecond : 80 * time.Millisecond
	if hp.fed_at != {} && time.tick_since(hp.fed_at) < every {
		return true
	}

	amount := hp.precise ? dir * 0.25 : dir
	g.wheel = {0, amount}
	g.wheel_precise = hp.precise
	hp.notches += f64(abs(amount))
	hp.fed_at = time.tick_now()
	return true
}


// Checks the text went as far as this step's input
@(private = "file")
check_scrolled :: proc(p: ^Perf, name: string, e: ^Editor, dir: f64) {
	hp := &hover_perf
	want := hp.notches * f64(g.settings.scroll_lines) * e.kind.scroll_step(e)
	went := (hover_text_at(e) - hp.from) * -dir
	pad := hp.precise ? "a touchpad" : "a wheel"
	check(p, fmt.tprintf("%s, %s: the text goes all the way", name, pad), abs(went - want) < 1)
}


// Puts the pointer on `word` in the line in the middle of the view
@(private = "file")
point_at_word :: proc(e: ^Editor, word: string) {
	line, _ := text_line_at(e, e.scroll_y + f64(e.view.h) / 2)
	text, start := textedit.line_text(e, line)
	at := strings.index(text, word)
	if at < 0 do return

	r, ok := e.kind.char_rect(e, start + at + 1)
	if ok do g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
}


// Puts the pointer on the name of the nth server in view in the settings
@(private = "file")
point_at_server :: proc(nth: int) {
	list, _ := element_rect(clay.ID("SettingsList"))
	left := nth
	for row in 0 ..< 60 {
		r, ok := element_rect(item_text_id(Server_Item(row)))
		at := [2]f32{r.x + 20, r.y + r.h / 2}
		if !ok || !gfx.rect_contains(list, at) {
			continue
		}

		if left == 0 {
			g.mouse_pos = at
			return
		}
		left -= 1
	}
}
