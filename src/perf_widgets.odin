package editor

// Perf phase for a plugin pane's smaller widgets (plugin_widgets.odin,
// plugin_view.odin), as the Agent pane uses them: a ring's tooltip holds its
// children and tells the plugin; a click on a row reaches it, and what it opens
// doesn't scroll the row away, while a drag from it selects its text; a button
// shown on a node shows, and copies it, only with the pointer there; a button
// scrolled out of view takes no press; a header's button opens a popup whose
// choices are filtered and chosen with the keys, and a press outside closes it
// without reaching what is under it; a "/" lists the box's choices. With the
// interface's font: text cut to a number of lines never takes more, and a text
// beside a scroll keeps its lines in a pane too short for both

import "core:fmt"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "plugins"


@(private = "file")
WIDGETS :: `
local LONG = "tokenize splits on whitespace; parse copies its tokens, and nothing " ..
	"else in the project reads them before the writer does"

local function row(view, s, i)
	local line = ui.row({ id = "row" .. i, gap = 8, align_y = "center",
		on_click = function()
			s.open = i
			s.clicks = (s.clicks or 0) + 1
			view:update()
		end }, {
		ui.icon("file"), ui.text("Row " .. i), ui.spacer(),
		ui.button({ id = "b" .. i, icon = "close", quiet = true,
			on_click = function() s.pressed = i; view:update() end }),
	})
	if s.open ~= i then
		return line
	end
	return ui.column({}, { line, ui.code("a\nb\nc\nd", { id = "opened" }) })
end

typo.ui.register_pane("widgets", {
	title = string.rep("W", 120),
	render = function(view)
		local s = view.state
		local rows = {}
		for i = 1, 12 do
			rows[i] = ui.column({ id = "cut" .. i, width = 150 + 7 * i }, {
				ui.text(LONG, { style = "small", max_lines = 2 }),
			})
		end
		for i = 1, 40 do
			rows[#rows + 1] = row(view, s, i)
		end
		if s.fill then
			rows = { ui.row({ height = s.fill * 0.4 }, {}) }
		end

		local column = {
			ui.actions({ ui.button({ id = "list", icon = "history", tooltip = "List",
				on_click = function() s.popup = not s.popup; view:update() end }) }),
		}
		if s.popup then
			column[2] = ui.popup({ id = "pop",
				on_close = function() s.popup = false; view:update() end }, {
				ui.textarea({ id = "filter", rows = 1, focus = true, choices = {
					{ value = "a", label = "Alpha", tooltip = "1 min ago", checked = true },
					{ value = "b", label = "Beta", tooltip = "4 h ago" },
					{ value = "c", label = ("i"):rep(120), tooltip = "6 days ago" } },
					on_submit = function(value)
						s.picked, s.popup = value, false
						view:update()
					end }),
			})
		end
		column[#column + 1] = ui.scroll({ id = "log", follow = true,
			max_height = s.fill and s.fill * 0.4 }, rows)
		column[#column + 1] = ui.text(("clicks %d pressed %s picked %s shown %d"):format(
			s.clicks or 0, tostring(s.pressed), tostring(s.picked), s.shown or 0))
		column[#column + 1] = ui.column({ id = "say" }, {
			ui.column({ id = "said", width = "grow" }, { ui.text("Say") }),
			ui.button({ id = "copysay", icon = "copy", quiet = true, copies = "say",
				shown_on = "say" }) })
		column[#column + 1] = ui.column({ id = "para", width = 200 }, { ui.text(LONG) })
		if s.fill then
			column[#column + 1] = ui.row({ height = s.fill * 0.7 }, {})
		end
		column[#column + 1] = ui.textarea({ id = "box", rows = 2, trigger = "/", choices = {
			{ value = "compact", label = "compact" }, { value = "context", label = "context" },
			{ value = "review", label = "review" } } })
		column[#column + 1] = ui.ring({ id = "ring", value = 0.4,
			on_show = function() s.shown = (s.shown or 0) + 1; view:update() end },
			{ ui.column({ id = "tip" }, { ui.text("in the tip") }) })
		return ui.column({ gap = 4 }, column)
	end,
})
typo.on("fill", function(height)
	for _, view in ipairs(typo.ui.views("widgets")) do
		view.state.fill = height
		view:update()
	end
end)
typo.ui.open_pane("widgets", { focus = true })
`

// The longest a step waits for what it expects: in time, as a tooltip shows
// after one whatever the frames take
@(private = "file")
WIDGETS_WAIT :: 5 * time.Second

// Frames given to a press that shouldn't reach the plugin, were it taken
@(private = "file")
PRESS_FRAMES :: 10

// Where a row's text starts, past its icon
@(private = "file")
ROW_TEXT_LEFT :: 14 + 8 + 1

@(private = "file")
wp: struct {
	plugin: ^plugins.Plugin,
	step:   int,
	at:     int,       // the frame the step began
	began:  time.Tick,
	row:    gfx.Rect,  // the row clicked, before what it opens
	copied: int,       // presses that copied "Say"
	press:  int,       // the frame the button copying it was pressed, or 0
	para:   f32,       // the text beside the scroll's height, with room for it
}


@(private)
phase_widgets :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		wp = {}
		wp.began = time.tick_now()
		wp.plugin = plugins.start_source("widgets", WIDGETS)
		append(&plugin_host.list, wp.plugin)
		return false
	}

	pane := widgets_pane()
	since := frame - wp.at
	if pane == nil || pane.content.(^Plugin_View).tree == nil {
		return overdue(p, "a plugin's pane of widgets opens")
	}
	v := pane.content.(^Plugin_View)

	switch wp.step {
	case 0:
		// The whole work area, whatever panes earlier phases left
		pane_focus(pane)
		if pane_fill(pane) == .Shared do pane_toggle_maximized()
		shown, _ := element_rect(pane_id(pane))
		if abs(shown.w - work_rect().w) > 1 {
			return overdue(p, "the pane fills the work area")
		}
		if !in_scroll(v, "row40") do return overdue(p, "a follow scroll is at its end")
		check_texts(p, v)
		wp.para = node_rect(v, "para").h

		// Low enough that what it opens would go past the scroll's end
		wp.row = node_rect(v, "row39")
		click_element(node_id(v, "row39"))

	case 1:
		// The title as the frame before drew it, once the pane is at rest
		if since < PRESS_FRAMES {
			title := element_rect(clay.ID("PaneTitle", pane.id)) or_else {}
			want_texts(p, title)
			return false
		}
		if since == PRESS_FRAMES {
			cut := len(p.texts) > 0 && strings.has_suffix(p.texts[0], "…")
			check(p, "a title too long for its pane ends with \"…\"", cut)
		}
		if !status_has(v, "clicks 1") || !laid(v, "opened") {
			return overdue(p, "a click on a row reaches it")
		}

		moved := abs(node_rect(v, "row39").y - wp.row.y)
		check(p, "what a row opens doesn't scroll it away", moved < 1)

		// The last row's button, pushed out below the scroll's end
		button := node_rect(v, "b40")
		log := node_rect(v, "log")
		check(p, "a row below is scrolled out", button.y > log.y + log.h)
		click_element(node_id(v, "b40"))

	case 2:
		if since < PRESS_FRAMES do return false
		check(p, "a button scrolled out of view takes no press", status_has(v, "pressed nil"))

		// From the start of a row's text to past its end
		r := node_rect(v, "row39")
		g.mouse_pos = {r.x + ROW_TEXT_LEFT, r.y + r.h / 2}
		g.mouse_pressed, g.mouse_down, g.mouse_clicks = true, true, 1

	case 3:
		g.mouse_pos.x += 120

	case 4:
		if since < 2 do return false
		g.mouse_down = false

	case 5:
		if since < PRESS_FRAMES do return false
		from, to, selected := select_range(v)
		dragged := selected && text_between(v.tree, from, to) == "Row 39"
		check(p, "a drag from a row that takes a click selects its text", dragged)
		check(p, "... and doesn't click it", status_has(v, "clicks 1 "))
		g.mouse_pos = {}
		wp.copied = 0
		plugin_copy_hook = count_copy

	case 6:
		// A frame for the pointer to have left
		if since < 2 do return false

	case 7:
		if since == 1 {
			check(p, "a button shown on a node is hidden away from it", !laid(v, "copysay"))
			say := node_rect(v, "say")
			g.mouse_pos = {say.x + 4, say.y + say.h / 2}
			return false
		}
		if since < 4 do return false
		check(p, "... and shows with the pointer on it", laid(v, "copysay"))

		// Over the node, which has its whole width
		say, copy := node_rect(v, "say"), node_rect(v, "copysay")
		inside := gfx.rect_contains(say, {copy.x + copy.w / 2, copy.y + copy.h / 2})
		check(p, "... over its corner", inside && copy.x + copy.w > say.x + say.w - 8)
		check(p, "... taking none of its width", node_rect(v, "said").w > say.w - 1)
		click_element(node_id(v, "copysay"))
		wp.press = frame

	case 8:
		if wp.press != 0 {
			if since < 2 do return false
			check(p, "a press on it copies the node", wp.copied == 1)
			wp.press = 0
		}
		ring := node_rect(v, "ring")
		g.mouse_pos = {ring.x + ring.w / 2, ring.y + ring.h / 2}

	case 9:
		if !status_has(v, "shown 1") || !laid(v, "tip") {
			return overdue(p, "a ring's tooltip shows its children")
		}
		if since < PRESS_FRAMES do return false

		// Clear of the ring and what is beside it, inside the pane
		ring, tip := node_rect(v, "ring"), element_rect(clay.ID("Tooltip")) or_else {}
		body := element_rect(pane_id(pane)) or_else {}
		above := tip.y + tip.h <= ring.y && tip.y + tip.h > ring.y - 12
		check(p, "... just above the ring", above)
		check(p, "... within its pane", tip.x >= body.x && tip.x + tip.w <= body.x + body.w)
		click_element(node_id(v, "list"))

	case 10:
		if !laid(v, "pop") do return overdue(p, "a header's button opens a popup")
		if since < 2 do return false

		// Beside a check or a label that is cut, the right edges are one
		right: [3]f32
		for &edge, i in right {
			r := element_rect(choice_tip_id(v, i)) or_else {}
			edge = r.x + r.w
		}
		lined := right[0] > 0 && abs(right[0] - right[1]) < 0.6 && abs(right[2] - right[1]) < 0.6
		check(p, "a popup's choices end at one edge", lined)

		// A label that is cut leaves the list as wide as the popup
		row := element_rect(clay.ID("PluginChoice", 2 + v.id << 12)) or_else {}
		check(p, "... within the popup", row.w > 0 && row.w <= node_rect(v, "pop").w + 0.6)
		perf_type("be")

	case 11:
		a := v.areas["filter"]
		if a == nil || len(a.choices.matches) != 1 {
			return overdue(p, "typing filters a popup's choices")
		}
		perf_press(sdl.K_RETURN)

	case 12:
		if !status_has(v, "picked b") || laid(v, "pop") {
			return overdue(p, "Enter takes a popup's choice")
		}
		click_element(node_id(v, "list"))

	case 13:
		if !laid(v, "pop") do return overdue(p, "the popup opens again")

		// On a row left of the popup
		log, pop := node_rect(v, "log"), node_rect(v, "pop")
		check(p, "the popup leaves some of the pane", pop.x > log.x + 4)
		g.mouse_pos = {log.x + 2, node_rect(v, "row39").y + 4}
		g.mouse_pressed = true

	case 14:
		if laid(v, "pop") do return overdue(p, "a press outside closes a popup")
		if since < PRESS_FRAMES do return false
		check(p, "... and reaches nothing under it", status_has(v, "clicks 1 "))
		click_element(node_id(v, "box"))

	case 15:
		if v.typing != "box" do return overdue(p, "a press gives a text area the keys")
		perf_type("/co")

	case 16:
		a := v.areas["box"]
		_, listed := element_rect(choices_id(v, "box"))
		if !listed || len(a.choices.matches) != 2 {
			return overdue(p, "a \"/\" lists the box's choices")
		}
		perf_press(sdl.K_DOWN)
		perf_press(sdl.K_RETURN)
		text := text_area_string(&a.area)
		check(p, "Enter puts the one chosen in the box", text == "/context ")

		plugins.post_event(wp.plugin, "fill", fmt.tprintf("%.0f", pane.rect.h))

	case 17:
		if laid(v, "row40") do return overdue(p, "the pane is filled")
		if since < PRESS_FRAMES do return false
		kept := node_rect(v, "para").h >= wp.para - 0.5
		check(p, "a text keeps its lines in a pane too short", kept)
		widgets_stop()
		return true
	}
	wp.step += 1
	wp.at = frame
	wp.began = time.tick_now()
	return false
}


// Text cut to two lines takes no more at any width, and one with just its own
// width isn't cut
@(private = "file")
check_texts :: proc(p: ^Perf, v: ^Plugin_View) {
	_, _, line := text_style(.Small)
	within := true
	for i in 1 ..= 12 {
		if node_rect(v, fmt.tprintf("cut%d", i)).h > 2 * f32(line) + 0.5 {
			within = false
		}
	}
	check(p, "a text cut to two lines takes two", within)

	whole := true
	for text in ([]string{"Plan 4/4", "+5", "exit 1", "Read 3 files, searched twice"}) {
		for style in ([]plugins.Text_Style{.Body, .Small, .Bold}) {
			size, font, _ := text_style(style)
			if fit_label(text, clay_text_width(text, font, size), size, font) != text {
				whole = false
			}
		}
	}
	check(p, "a text given its own width isn't cut", whole)
}


// --- Helpers -----------------------------------------------------------------------

// Waits for what a step expects: false while there is time, else it fails
// (`what`) and the phase ends
@(private = "file")
overdue :: proc(p: ^Perf, what: string) -> bool {
	if time.tick_since(wp.began) < WIDGETS_WAIT do return false

	check(p, what, false)
	widgets_stop()
	return true
}


@(private = "file")
widgets_stop :: proc() {
	if wp.plugin != nil do plugin_stop(wp.plugin)
	plugin_copy_hook = nil
	g.mouse_down = false
	wp = {}
}


@(private = "file")
count_copy :: proc(text: string) {
	if text == "Say" do wp.copied += 1
}


@(private = "file")
widgets_pane :: proc() -> ^Pane {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == wp.plugin && wp.plugin != nil {
			return pane
		}
	}
	return nil
}


@(private = "file")
node_rect :: proc(v: ^Plugin_View, id: string) -> gfx.Rect {
	r, _ := element_rect(node_id(v, id))
	return r
}


@(private = "file")
laid :: proc(v: ^Plugin_View, id: string) -> bool {
	_, found := element_rect(node_id(v, id))
	return found
}


// Whether a node is whole within the scroll
@(private = "file")
in_scroll :: proc(v: ^Plugin_View, id: string) -> bool {
	if !laid(v, id) do return false
	r, log := node_rect(v, id), node_rect(v, "log")
	return r.y >= log.y && r.y + r.h <= log.y + log.h + 0.5
}


// Whether the pane's line of what reached the plugin has `part`
@(private = "file")
status_has :: proc(v: ^Plugin_View, part: string) -> bool {
	for n in v.tree.nodes {
		if strings.has_prefix(n.text, "clicks ") && strings.contains(n.text, part) {
			return true
		}
	}
	return false
}
