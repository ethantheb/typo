package editor

// Perf phase for plugins: a pane whose plugin renders a big tree again every
// frame, while another plugin is stuck in a callback that never ends. Frames
// stay within their limit, the UI thread's share of plugin work stays small,
// the pane's `follow` scroll moves with the wheel and its scroll bar while it
// renders (and stays where it was left), and stopping both doesn't wait for
// the stuck one. Then a pane with big diffs, and selecting and copying a
// pane's code with the mouse

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "plugins"


// Renders 200 rows again whenever an answer comes back, so once a frame
@(private = "file")
STORM :: `
typo.ui.register_pane("storm", {
	title = "Storm",
	open = function(view)
		view.state.n = 0
		while true do
			view.state.n = view.state.n + 1
			view:update()
			typo.call("project.root")
		end
	end,
	render = function(view)
		local rows = {}
		for i = 1, 200 do
			rows[i] = ui.row({ gap = 8, align_y = "center" }, {
				ui.text("row " .. i .. " of render " .. view.state.n),
				ui.spacer(),
				ui.button({ id = "b" .. i, label = "Act" }),
			})
		end
		return ui.column({ width = "grow", height = "grow" }, {
			ui.text("render " .. view.state.n, { style = "heading" }),
			ui.scroll({ id = "list", follow = true, gap = 4 }, rows),
			ui.textarea({ id = "box", placeholder = "Type" }),
		})
	end,
})
typo.ui.open_pane("storm", { focus = true })
`

// Never returns from its callback
@(private = "file")
SPIN :: `typo.on("spin", function() local n = 0 while true do n = n + 1 end end)`

// Measured once the pane shows: this many frames, and until it took this many
// renders, however long the plugin's thread waits for a processor
@(private = "file")
STORM_FRAMES :: 150
@(private = "file")
STORM_TREES :: 30
@(private = "file")
STORM_WAIT :: 20 * time.Second

// The longest a render takes on average, in ms: 30 a second
@(private = "file")
STORM_RENDER_LIMIT :: 1000.0 / 30

@(private = "file")
plugin_perf: struct {
	storm, spin: ^plugins.Plugin,
	shown_at:    int,           // the frame the storm's first tree showed, or 0
	shown_t:     time.Tick,
	last_tree:   ^plugins.Tree,
	trees:       int,           // trees the pane took while measured
	measured:    bool,          // the results are in; the scroll's steps follow
	scrolled_at: int,           // the frame the steps began
	left_at:     f32,           // the scroll's position where the wheel left it
	track:       gfx.Rect,      // its scroll bar's track
	mouse:       [2]f32,        // the pointer before the steps
	waited:      int,           // frames a step waited for the wheel's easing
}


phase_plugins :: proc(p: ^Perf, frame: int) -> bool {
	pp := &plugin_perf

	// The two plugins
	if frame == 0 {
		pp^ = {}
		pp.storm = plugins.start_source("storm", STORM)
		pp.spin = plugins.start_source("spin", SPIN)
		append(&plugin_host.list, pp.storm, pp.spin)
		plugins.post_event(pp.spin, "spin", "{}")
		return false
	}

	// Its pane, rendered once a frame
	v := storm_view()
	if pp.shown_at == 0 {
		if v != nil && v.tree != nil {
			pp.shown_at = frame
			pp.shown_t = time.tick_now()
			pp.last_tree = v.tree
			return false
		}
		if frame < 600 do return false

		check(p, "a plugin's pane opens with its tree", false)
		stop_plugins()
		return true
	}

	if v != nil && v.tree != pp.last_tree {
		pp.trees += 1
		pp.last_tree = v.tree
	}
	if frame - pp.shown_at < STORM_FRAMES do return false

	// The results
	if !pp.measured {
		measured_for := time.tick_since(pp.shown_t)
		if pp.trees < STORM_TREES && measured_for < STORM_WAIT {
			return false
		}

		check(p, "a plugin's pane opens with its tree", v != nil && len(v.tree.nodes) > 800)
		check(p, "it renders again and again", pp.trees >= STORM_TREES)
		each := time.duration_milliseconds(measured_for) / f64(max(pp.trees, 1))
		result(p, "a render, asked for to taken, average", each, "ms", STORM_RENDER_LIMIT)
		pp.measured = true
		pp.scrolled_at = frame
		pp.mouse = g.mouse_pos
	}

	// Its scroll, moved while it renders
	if v != nil && !storm_scroll_steps(p, v, frame - pp.scrolled_at) {
		return false
	}
	g.mouse_pos = pp.mouse
	g.mouse_down = false

	// Both stopped
	failed := plugins.failure(pp.spin)
	check(p, "the stuck plugin is still running", failed == "")

	before := time.tick_now()
	stop_plugins()
	result(p, "stopping both plugins", ms_since(before), "ms", 500)
	check(p, "their pane closes", storm_view() == nil)
	return true
}


// The storm's `follow` scroll, a step a frame: it follows its end, the wheel
// takes it up and it stays there while rows come, its bar's track drags it,
// and back at its end it follows again. Returns true once done
@(private = "file")
storm_scroll_steps :: proc(p: ^Perf, v: ^Plugin_View, step: int) -> bool {
	pp := &plugin_perf
	list := node_id(v, "list")
	data := clay.GetScrollContainerData(list)
	area, shown := element_rect(list)
	if !data.found || !shown {
		check(p, "a plugin's scroll is laid out", false)
		return true
	}
	end := data.contentDimensions.height - data.scrollContainerDimensions.height
	at := -data.scrollPosition.y

	switch step {
	case 0:
		check(p, "a follow scroll starts at its end", end > 100 && at >= end - 2)

		g.mouse_pos = {area.x + area.w / 2, area.y + area.h / 2}

	case 2:
		// The wheel, up, once Clay has the pointer over it
		g.wheel = {0, 5}
		g.wheel_precise = false

	case 40:
		check(p, "the wheel scrolls a plugin's scroll", at < end - 50)

	case 41:
		// Once it has eased there (the step waits)
		if smooth_scrolling() && pp.waited < 600 {
			pp.waited += 1
			pp.scrolled_at += 1
		}
		pp.left_at = at

	case 81:
		stays := abs(at - pp.left_at) < 1
		check(p, "and it stays where it was left as the plugin renders", stays)

		// A press at its bar's track top
		pp.track, _, _ = scrollbar_geometry(area, .Vertical, f64(at), f64(end))
		g.mouse_pos = {pp.track.x + pp.track.w / 2, pp.track.y + 1}
		g.mouse_pressed, g.mouse_down = true, true

	case 85:
		check(p, "its scroll bar takes it to the top", at < 2)

		// Dragged past the bottom
		g.mouse_pos = {pp.track.x + pp.track.w / 2, pp.track.y + pp.track.h + 20}

	case 89:
		check(p, "and dragged back to its end", at >= end - 2)
		g.mouse_down = false

	case 121:
		check(p, "where it follows again", at >= end - 2)
		return true
	}
	return false
}


@(private = "file")
storm_view :: proc() -> ^Plugin_View {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == plugin_perf.storm {
			return v
		}
	}
	return nil
}


@(private = "file")
stop_plugins :: proc() {
	pp := &plugin_perf
	plugin_stop(pp.storm)
	plugin_stop(pp.spin)
	pp.storm, pp.spin = nil, nil
}


// --- A big diff ----------------------------------------------------------------------

// A transcript (styled Markdown, more than the tree's elements keep styled),
// four rewrites of a thousand lines and a button under them,
// as an agent's permission prompt has: more of Clay's elements and words
// than its defaults hold. Above them a select with as many options as a
// select takes, more than the window's height holds
@(private = "file")
BIG :: `
local function lines(n, tag)
	local out = {}
	for i = 1, n do out[i] = tag .. i .. " = " .. i end
	return table.concat(out, "\n")
end
local talk = {}
for i = 1, 400 do
	talk[i] = "Paragraph **" .. i .. "** of the ` + "`conversation`" + ` so far, with " ..
		"[enough words](https://example.com) to fill a *line or two* of the pane " ..
		"as a reply would."
end
local old, new = lines(1000, "old"), lines(1000, "new")
local options = {}
for i = 1, 64 do options[i] = { value = "v" .. i, label = "Option " .. i } end

typo.ui.register_pane("big", {
	title = "Big",
	render = function(view)
		local s = view.state
		local items = {
			ui.select({ id = "pick", value = s.picked or "v1", options = options,
				on_change = function(value) s.picked = value; view:update() end }),
			ui.markdown(table.concat(talk, "\n\n")),
		}
		if s.picked then table.insert(items, 2, ui.text("picked " .. s.picked)) end
		for i = 1, 4 do
			items[#items + 1] = ui.diff({ old = old, new = new, path = "big.py" })
		end
		items[#items + 1] = ui.button({ id = "allow", label = "Allow", primary = true,
			on_click = function() view.state.allowed = true; view:update() end })
		if view.state.allowed then items[#items + 1] = ui.text("allowed") end
		return ui.scroll({ id = "list", follow = true, gap = 8 }, items)
	end,
})
typo.ui.open_pane("big", { focus = true })
`

@(private = "file")
big_perf: struct {
	plugin:     ^plugins.Plugin,
	shown_at:   int, // the frame its first tree showed, or 0
	allowed_at: int, // the frame the button's click showed, or 0
}


phase_plugin_big_diff :: proc(p: ^Perf, frame: int) -> bool {
	bp := &big_perf
	if frame == 0 {
		bp^ = {}
		bp.plugin = plugins.start_source("big", BIG)
		append(&plugin_host.list, bp.plugin)
		return false
	}

	// Its pane, once drawn
	v := plugin_view_of(bp.plugin)
	if bp.shown_at == 0 {
		if v != nil && v.tree != nil {
			bp.shown_at = frame
			result(p, "its tree's elements", f64(v.tree.elements), "")
			result(p, "its tree's words", f64(v.tree.words), "")
			more := v.tree.elements > CLAY_ELEMENTS
			check(p, "its tree takes more than Clay's default elements", more)

			// More styled paragraphs than the tree's elements take: the oldest
			// lose their styles, the newest keep them
			newest := false
			oldest := false
			for n in v.tree.nodes {
				if strings.has_prefix(n.text, "Paragraph 400 ") do newest = len(n.spans) > 0
				if strings.has_prefix(n.text, "Paragraph 1 ") do oldest = len(n.spans) > 0
			}
			check(p, "the newest styled paragraphs keep their styles", newest && !oldest)
			return false
		}
		if frame < 600 do return false

		check(p, "a big diff's pane opens with its tree", false)
		big_stop()
		return true
	}

	// The button under the diffs, pressed once the scroll has followed it
	since := frame - bp.shown_at
	if since == 10 {
		shown := click_element(node_id(v, "allow"))
		check(p, "the button under the diffs is laid out", shown)
	}
	if since < 12 do return false

	if bp.allowed_at == 0 {
		allowed := v != nil && tree_has_text(v.tree, "allowed")
		if !allowed && since < 300 {
			return false
		}

		check(p, "the button under the diffs takes a click", allowed)
		if !allowed {
			big_stop()
			return true
		}
		bp.allowed_at = frame
		open_select(v, "pick")
		return false
	}

	return big_select_step(p, v, frame - bp.allowed_at)
}


// The select's menu, longer than the window: it fits the window and scrolls
// to its last option, which is chosen
@(private = "file")
big_select_step :: proc(p: ^Perf, v: ^Plugin_View, since: int) -> bool {
	menu := clay.ID("ContextMenu")
	list := clay.ID("ContextMenuList")
	switch since {
	case 3:
		r, shown := element_rect(menu)
		fits := shown && r.y >= 0 && r.y + r.h <= f32(g.window_h)
		check(p, "a select's long menu fits the window", fits)

		data := clay.GetScrollContainerData(list)
		over := data.contentDimensions.height - data.scrollContainerDimensions.height
		check(p, "a select's long menu scrolls", data.found && over > 0)
		if data.found do data.scrollPosition.y = -over

	case 6:
		last := clay.ID("MenuItem", plugins.SELECT_MAX_OPTIONS - 1)
		r, shown := element_rect(last)
		area, _ := element_rect(list)
		inside := shown && r.y >= area.y && r.y + r.h <= area.y + area.h + 1
		check(p, "a select's last option scrolls into view", inside)
		g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
		g.mouse_pressed = shown
	}
	if since < 8 do return false

	picked := v != nil && tree_has_text(v.tree, "picked v64")
	if !picked && since < 300 {
		return false
	}
	check(p, "a select's last option is chosen", picked)
	big_stop()
	return true
}


// Opens the menu of the view's select `id`, as a press on it does
@(private = "file")
open_select :: proc(v: ^Plugin_View, id: string) {
	if v == nil || v.tree == nil {
		return
	}
	for &n in v.tree.nodes {
		if n.kind == .Select && n.id == id {
			open_plugin_menu(v, &n, {20, 20})
		}
	}
}


@(private = "file")
big_stop :: proc() {
	plugin_stop(big_perf.plugin)
	big_perf.plugin = nil
}


// --- Resizing a pane ---------------------------------------------------------------

// Tool cards as the Agent pane has them (a mark, a long bold command, a
// spacer and buttons in a row; output under it), a reply's styled
// Markdown and a prompt's controls, drawn as the window narrows step by step
// and widens again: at every width each card's parts stay within it and the
// pane, its output's box holds its lines, styled text's boxes stay within the
// pane as wide as they were measured, and back at the first width everything
// is where it was. At the first, a click on a link follows it
@(private = "file")
CARDS :: `
local long = "cd \"D:/Shared projects/Work PC/Projects/typo\" && grep -n \"MAX_SHOWN\\|" ..
	"controls_row\\|entry_node\" src/plugins/builtin/agent/init.lua | head -20"
typo.ui.register_pane("cards", {
	title = "Cards",
	render = function(view)
		local log = {}
		for i = 1, 6 do
			local title = i % 2 == 0 and long or ("Edit src/plugins/file" .. i .. ".lua")
			log[#log + 1] = ui.markdown("Paragraph **" .. i .. "** of the reply, with " ..
				"` + "`code spans`" + `, and [the docs](https://example.com/docs) in it, words " ..
				"enough to wrap onto a ~~third~~ second line when the pane is narrow.")
			log[#log + 1] = ui.column({ id = "card" .. i, gap = 6, radius = 6,
				padding = { x = 10, y = 6 }, border = "border" }, {
				ui.row({ id = "head" .. i, gap = 8, align_y = "center" }, {
					ui.text(i == 3 and "×" or "✓", { style = "small" }),
					ui.text(title, { style = "bold" }),
					ui.spacer(),
					ui.button({ id = "open" .. i, label = "Open" }),
					ui.button({ id = "hide" .. i, label = "Hide" }),
				}),
				ui.code("Exit code 1\nD:\\Shared projects\\Work PC\\Projects\\typo\\build\\" ..
					"deps\\luajit.exe: unknown command " .. i, { id = "out" .. i }),
			})
		end
		log[#log + 1] = ui.row({ id = "perm", wrap = true, gap = 6 }, {
			ui.button({ id = "allow", label = "Allow once", primary = true }),
			ui.button({ id = "always", label = "Always allow edits" }),
			ui.button({ id = "reject", label = "Reject" }),
		})
		return ui.column({ width = "grow", height = "grow" }, {
			ui.scroll({ id = "log", gap = 8, padding = 12 }, log),
			ui.column({ id = "hints", gap = 4, padding = 6, radius = 6, border = "border" }, {
				ui.row({ gap = 8, align_y = "center" }, {
					ui.button({ id = "hint1", label = "/compact" }),
					ui.text("Clear the conversation history but keep a summary in context, " ..
						"optionally with instructions for what the summary should keep in " ..
						"mind.\n\nUse it when the context fills, and that option.",
						{ id = "hint_text1", style = "small" }),
				}),
			}),
			ui.textarea({ id = "input", placeholder = "Ask the agent…" }),
			ui.row({ id = "controls", gap = 6, align_y = "center" }, {
				ui.text("Running a command…", { style = "small", color = "accent" }),
				ui.spacer(),
				ui.select({ id = "mode", value = "auto",
					options = { { value = "auto", label = "Auto" } } }),
				ui.select({ id = "model", value = "d",
					options = { { value = "d", label = "Default (recommended)" } } }),
				ui.button({ id = "new", label = "New" }),
				ui.button({ id = "send", label = "Send", primary = true }),
			}),
		})
	end,
})
typo.ui.open_pane("cards", { focus = true })
`

// The window's widths in turn, after the one it had; the last is that one
@(private = "file")
RESIZE_WIDTHS :: [?]i32{900, 700, 560, 460, 380, 320, 460, 700, 0}

@(private = "file")
CARD_COUNT :: 6

@(private = "file")
resize_perf: struct {
	plugin:   ^plugins.Plugin,
	size:     [2]i32, // the window's size before
	step:     int,    // the width being shown, in RESIZE_WIDTHS
	since:    int,    // the frame the step's width was asked for
	settled:  int,    // frames since the window had it
	heights:  [CARD_COUNT]f32, // the cards' heights at the first width
	buttons:  [3]f32,          // the wrapping row's buttons' widths at it
	followed: string,          // the link a click followed (plugin_link_hook)
}

// The wrapping row's buttons
@(private = "file")
WRAPPED_BUTTONS :: [3]string{"allow", "always", "reject"}


phase_plugin_resize :: proc(p: ^Perf, frame: int) -> bool {
	rp := &resize_perf
	if frame == 0 {
		rp^ = {}
		rp.plugin = plugins.start_source("cards", CARDS)
		append(&plugin_host.list, rp.plugin)
		rp.size = {g.window_w, g.window_h}
		rp.step = -1
		plugin_link_hook = record_link
		return false
	}

	v := plugin_view_of(rp.plugin)
	pane := pane_of_view(v)
	if pane == nil || v.tree == nil {
		if frame < 600 do return false

		check(p, "the cards' pane opens with its tree", false)
		resize_stop()
		return true
	}

	// Each width once the window has it and the panes stopped easing
	if rp.step >= 0 && !resized_for_check(p, frame - rp.since) {
		return false
	}
	if g.animating && frame - rp.since < 600 {
		rp.settled = 0
		return false
	}
	rp.settled += 1
	switch rp.settled {
	case 12:
		resize_checks(p, v, pane, rp.step)
		if shots_dir() != "" do want_frame(p, pane.rect)
		if rp.step < 0 {
			check(p, "a code span sits on the text's baseline", code_on_baseline(v))
			click_first_link(v)
		}
		return false
	case 13:
		if shots_dir() != "" do save_shot(p, fmt.tprintf("resize_%02d", rp.step + 1))
		if rp.step < 0 {
			g.mouse_pressed = false
			return false
		}
	case 14:
		// Followed once released, a frame after the press
		followed := rp.followed == "https://example.com/docs"
		check(p, "a click on a styled text's link follows it", followed)
	case:
		return false
	}

	// The next width
	widths := RESIZE_WIDTHS
	rp.step += 1
	if rp.step >= len(widths) {
		resize_stop()
		return true
	}
	width := widths[rp.step] != 0 ? widths[rp.step] : rp.size.x
	resize_for_check({width, rp.size.y})
	rp.since = frame
	rp.settled = 0
	return false
}


// At one width: every card's parts within it and the pane, its output's box
// as tall as its two lines, the controls within the pane; at the first width
// and back at it, the cards as tall as each other
@(private = "file")
resize_checks :: proc(p: ^Perf, v: ^Plugin_View, pane: ^Pane, step: int) {
	// A window too narrow for the pane lays its body out at its least width
	rp := &resize_perf
	pr := pane.rect
	pr.w = max(pr.w, PLUGIN_MIN_WIDTH + 2)
	within_pane := true
	within_cards := true
	outputs_hold := true
	same := true
	widths := RESIZE_WIDTHS
	last := step == len(widths) - 1

	for i in 1 ..= CARD_COUNT {
		card, shown := element_rect(node_id(v, fmt.tprintf("card%d", i)))
		if !shown do continue

		within_pane &&= card.x >= pr.x && card.x + card.w <= pr.x + pr.w + 0.5
		for part in ([]string{"head", "open", "hide", "out"}) {
			r, found := element_rect(node_id(v, fmt.tprintf("%s%d", part, i)))
			inside := r.x >= card.x - 0.5 && r.x + r.w <= card.x + card.w + 0.5
			inside &&= r.y >= card.y - 0.5 && r.y + r.h <= card.y + card.h + 0.5
			within_cards &&= found && inside
		}

		out, _ := element_rect(node_id(v, fmt.tprintf("out%d", i)))
		outputs_hold &&= out.h >= 2 * CODE_LINE_HEIGHT

		if step < 0 do rp.heights[i - 1] = card.h
		if last {
			same &&= abs(card.h - rp.heights[i - 1]) < 0.5
		}
	}
	// The controls' buttons and selects at the widths their row gave them:
	// a text beside them doesn't squeeze them
	as_given := controls_as_given(v)

	for id in ([]string{"controls", "send", "model"}) {
		r, found := element_rect(node_id(v, id))
		within_pane &&= found && r.x >= pr.x && r.x + r.w <= pr.x + pr.w + 0.5
	}

	// The wrapping row's buttons, laid out once scrolled to the end, keep
	// their whole labels
	whole := true
	for id, i in WRAPPED_BUTTONS {
		r, found := element_rect(node_id(v, id))
		if !found do continue

		within_pane &&= r.x >= pr.x && r.x + r.w <= pr.x + pr.w + 0.5
		if step < 0 do rp.buttons[i] = r.w
		whole &&= abs(r.w - rp.buttons[i]) < 0.5
	}

	width := pr.w
	styled := styled_boxes_fit(v, pr)
	check(p, fmt.tprintf("%.0f wide: styled text's boxes as measured, in the pane", width), styled)
	check(p, fmt.tprintf("%.0f wide: cards and controls within the pane", width), within_pane)
	check(p, fmt.tprintf("%.0f wide: a card's parts within it", width), within_cards)
	check(p, fmt.tprintf("%.0f wide: an output's box holds its lines", width), outputs_hold)
	check(p, fmt.tprintf("%.0f wide: a wrapping row's labels are whole", width), whole)
	check(p, fmt.tprintf("%.0f wide: a row's controls as wide as it gave them", width), as_given)
	if last {
		check(p, "back at the first width, the cards are as they were", same)
	}
}


// Whether the styled pieces of texts with spans were laid out within the
// pane, each that is one piece (not broken over lines) in a box as wide as its
// text is drawn (where its pen ends), not as Clay would measure it
@(private = "file")
styled_boxes_fit :: proc(v: ^Plugin_View, pr: gfx.Rect) -> bool {
	boxes := 0
	for &n in v.tree.nodes {
		size, font, _ := text_style(n.style)
		for span, j in n.spans {
			r, found := element_rect(piece_id(v, &n, j, 0))
			if !found do continue
			boxes += 1
			if r.x < pr.x || r.x + r.w > pr.x + pr.w + 0.5 {
				return false
			}

			// One piece: as wide as drawn
			_, broken := element_rect(piece_id(v, &n, j, 1))
			if broken do continue
			box_font, box_size := piece_font(font, size, span.style)
			text := n.text[span.start:span.end]
			piece := Rich_Piece{start = int(span.start), end = int(span.end), style = span.style}
			left, right := code_pads(n.text, piece)
			pen := text_pen(text, box_font, box_size)
			extra := r.w - left - right - pen

			// Italic text before upright text keeps room for its slant
			slack: f32 = .Italic in span.style ? italic_slack(box_size) : 0
			if abs(extra) > 0.5 && abs(extra - slack) > 0.5 {
				return false
			}
		}
	}
	return boxes > 0
}


// Whether a code span sits on the baseline of the link beside it (the
// cards' first paragraph has both on its first line): where each box puts its
// text's top, and the font's ascent below that
@(private = "file")
code_on_baseline :: proc(v: ^Plugin_View) -> bool {
	ts := &gfx.text_system
	for &n in v.tree.nodes {
		code_at := first_span(n.spans, true)
		link_at := first_span(n.spans, false)
		if code_at < 0 || link_at < 0 {
			continue
		}

		size, font, _ := text_style(n.style)
		code, code_shown := element_rect(piece_id(v, &n, code_at, 0))
		link, link_shown := element_rect(piece_id(v, &n, link_at, 0))
		if !code_shown || !link_shown || abs(code.y - link.y) > 8 {
			continue
		}

		// Each text's top: centered in its box, below the code's top padding
		code_font, code_size := piece_font(font, size, {.Code})
		code_m := gfx.font_metrics(ts, code_font, code_size)
		link_m := gfx.font_metrics(ts, font, size)
		top, bottom := code_shift(font, size, code_font, code_size)
		inner := code.h - f32(top) - f32(bottom)
		code_base := code.y + f32(top) + (inner - code_m.height) / 2 + code_m.ascent
		link_base := link.y + (link.h - link_m.height) / 2 + link_m.ascent
		return abs(code_base - link_base) <= 0.25
	}
	return false
}


// The first code span, or link, of a text's spans; -1 for none
@(private = "file")
first_span :: proc(spans: []plugins.Text_Span, code: bool) -> int {
	for span, j in spans {
		if code ? .Code in span.style : span.url != "" {
			return j
		}
	}
	return -1
}


// Presses the first link of a text with spans
@(private = "file")
click_first_link :: proc(v: ^Plugin_View) {
	for &n in v.tree.nodes {
		for span, j in n.spans {
			if span.url == "" do continue

			g.mouse_clicks = 1
			if click_element(piece_id(v, &n, j, 0)) do return
		}
	}
}


@(private = "file")
record_link :: proc(url: string) {
	delete(resize_perf.followed)
	resize_perf.followed = strings.clone(url)
}


// Whether the row "controls" laid its buttons and selects out at the widths
// row_rooms gave them
@(private = "file")
controls_as_given :: proc(v: ^Plugin_View) -> bool {
	for n in v.tree.nodes {
		if n.id != "controls" do continue

		row, found := element_rect(node_id(v, n.id))
		if !found do return false
		children := v.tree.nodes[n.first:][:n.count]
		rooms, _ := row_rooms(children, n.gap, row.w)
		for &c, i in children {
			if c.kind != .Button && c.kind != .Select {
				continue
			}

			r, shown := element_rect(node_id(v, c.id))
			if !shown || abs(r.w - control_width(&c, rooms[i])) > 0.5 {
				return false
			}
		}
		return true
	}
	return false
}


// The pane showing a plugin view, if any
@(private = "file")
pane_of_view :: proc(v: ^Plugin_View) -> ^Pane {
	if v == nil do return nil
	for pane in g.panes.open {
		pv, is_view := pane.content.(^Plugin_View)
		if is_view && pv == v {
			return pane
		}
	}
	return nil
}


// Where pictures of the pane go while debugging (TYPO_PERF_SHOTS), "" for none
@(private)
shots_dir :: proc() -> string {
	return os.get_env("TYPO_PERF_SHOTS", context.temp_allocator)
}


// Writes the pane's picture read back last frame as a PNG
@(private)
save_shot :: proc(p: ^Perf, name: string) {
	if len(p.read_back) == 0 do return

	w := p.read_area.w
	h := p.read_area.h
	pixels := raw_data(p.read_back)
	surface := sdl.CreateSurfaceFrom(w, h, .RGBA32, pixels, w * 4)
	if surface == nil do return
	defer sdl.DestroySurface(surface)

	path := fmt.tprintf("%s/%s.png", shots_dir(), name)
	_ = sdl.SavePNG(surface, strings.clone_to_cstring(path, context.temp_allocator))
}


@(private = "file")
resize_stop :: proc() {
	plugin_link_hook = nil
	delete(resize_perf.followed)
	resize_perf.followed = ""
	plugin_stop(resize_perf.plugin)
	resize_perf.plugin = nil
	resize_for_check(resize_perf.size)
}


// --- A deep tree -------------------------------------------------------------------

// Scrolls inside scrolls, as deep as a tree goes, each clipping what it holds
@(private = "file")
DEEP :: `
typo.ui.register_pane("deep", {
	title = "Deep",
	render = function(view)
		local node = ui.text("the innermost")
		for i = 1, 62 do
			node = ui.scroll({ id = "s" .. i }, { ui.text("level " .. i), node })
		end
		return node
	end,
})
typo.ui.open_pane("deep", { focus = true })
`

@(private = "file")
DEEP_FRAMES :: 30

@(private = "file")
deep_perf: struct {
	plugin:   ^plugins.Plugin,
	shown_at: int, // the frame its tree showed, or 0
}


// The pane is drawn, its scrolls clipping as deep as the frame's budget lets
// them. The phase's own checks see to it that Clay had no error
phase_plugin_deep :: proc(p: ^Perf, frame: int) -> bool {
	dp := &deep_perf
	if frame == 0 {
		dp^ = {}
		dp.plugin = plugins.start_source("deep", DEEP)
		append(&plugin_host.list, dp.plugin)
		return false
	}

	v := plugin_view_of(dp.plugin)
	shown := v != nil && v.tree != nil
	if !shown {
		if frame < 600 do return false
		check(p, "the deep pane opens with its tree", false)
		plugin_stop(dp.plugin)
		return true
	}

	if dp.shown_at == 0 do dp.shown_at = frame
	if frame - dp.shown_at < DEEP_FRAMES do return false

	check(p, "the deep pane opens with its tree", len(v.tree.nodes) > 120)
	check(p, "its scrolls clip as deep as the budget goes", g.row_clips >= ROW_CLIP_BUDGET)
	plugin_stop(dp.plugin)
	dp.plugin = nil
	return true
}


// --- Reveal and the latest ---------------------------------------------------------

// A long `follow` scroll whose plugin, from a timer, asks it to reveal an
// early row: the row comes into view, a button to jump to the latest shows,
// and its click goes back to the end, which the scroll follows again
@(private = "file")
REVEAL :: `
typo.ui.register_pane("reveal", {
	title = "Reveal",
	open = function(view)
		typo.after(200, function()
			view.state.reveal = "r3"
			view:update()
		end)
	end,
	render = function(view)
		local rows = {}
		for i = 1, 80 do rows[i] = ui.row({ id = "r" .. i }, { ui.text("row " .. i) }) end
		local list = ui.scroll({ id = "log", follow = true, gap = 4, padding = 12,
			reveal = view.state.reveal }, rows)
		return ui.column({ width = "grow", height = "grow" }, { list })
	end,
})
typo.ui.open_pane("reveal", { focus = true })
`

@(private = "file")
reveal_perf: struct {
	plugin:     ^plugins.Plugin,
	step:       int,
	since:      int, // the frame the step began
}


phase_plugin_reveal :: proc(p: ^Perf, frame: int) -> bool {
	rp := &reveal_perf
	if frame == 0 {
		rp^ = {}
		rp.plugin = plugins.start_source("reveal", REVEAL)
		append(&plugin_host.list, rp.plugin)
		return false
	}

	v := plugin_view_of(rp.plugin)
	if v == nil || v.tree == nil {
		if frame < 600 do return false
		check(p, "the reveal pane opens with its tree", false)
		reveal_stop()
		return true
	}
	box, _ := element_rect(node_id(v, "log"))
	latest := node_id(v, "log/latest")
	since := frame - rp.since

	switch rp.step {
	case 0: // following its end, before the timer asks for the early row
		last, laid_out := element_rect(node_id(v, "r80"))
		if !laid_out || !within_box(last, box) {
			if !scroll_reveals(v, "r3") do return false
		}
		check(p, "a follow scroll starts at its end", within_box(last, box))
		rp.step = 3

	case 3: // until the timer asks for the early row
		if !scroll_reveals(v, "r3") && frame < 900 {
			return false
		}
		rp.step, rp.since = 1, frame

	case 1: // the row brought into view, and the button to the latest
		if since < 10 do return false

		row, _ := element_rect(node_id(v, "r3"))
		check(p, "a scroll's reveal brings its node into view", within_box(row, box))
		shown := click_element(latest)
		check(p, "a scrolled up follow scroll shows a jump to the latest", shown)
		rp.step, rp.since = 2, frame

	case 2: // back at the end, without the button
		if since < 10 do return false

		last, _ := element_rect(node_id(v, "r80"))
		check(p, "the jump to the latest goes to the end", within_box(last, box))
		_, shown := element_rect(latest)
		check(p, "at the end, the jump to the latest goes", !shown)
		check(p, "the editor font's pieces measure whole cells", cells_measure())
		reveal_stop()
		return true
	}
	return false
}


// Whether Clay measures the editor font's text by its cells, not its ink: a
// highlighted line's pieces then sit side by side
@(private = "file")
cells_measure :: proc() -> bool {
	config := clay.TextElementConfig {
		fontId   = u16(gfx.Font_Id.Editor),
		fontSize = FONT_SIZE_SMALL,
	}
	one := clay_measure(".", &config)
	for s in ([]string{" entry", "uid", "y,", "j", "a…"}) {
		cells := f32(strings.rune_count(s))
		if abs(clay_measure(s, &config) - cells * one) > 0.01 {
			return false
		}
	}
	return one > 0
}


@(private = "file")
clay_measure :: proc(s: string, config: ^clay.TextElementConfig) -> f32 {
	slice := clay.StringSlice{length = i32(len(s)), chars = raw_data(s)}
	return measure_text(slice, config, nil).width
}


// Whether the view's scroll `log` asks to reveal a node
@(private = "file")
scroll_reveals :: proc(v: ^Plugin_View, id: string) -> bool {
	for n in v.tree.nodes {
		if n.kind == .Scroll && n.value == id {
			return true
		}
	}
	return false
}


@(private = "file")
within_box :: proc(r, box: gfx.Rect) -> bool {
	return r.h > 0 && r.y >= box.y - 0.5 && r.y + r.h <= box.y + box.h + 0.5
}


@(private = "file")
reveal_stop :: proc() {
	plugin_stop(reveal_perf.plugin)
	reveal_perf.plugin = nil
}


// --- A selection across big blocks -------------------------------------------------

// A plain block of 2,000 lines (a command's long output, within a tree's
// words) and a diff of 500 lines a side, each drawn selected from its first
// line to its last for a while: a frame works out a block's selection once,
// not once a line
@(private = "file")
BIG_BLOCKS :: `
local out, old, new = {}, {}, {}
for i = 1, 2000 do out[i] = "output line " .. i .. " of a long log" end
for i = 1, 500 do
	old[i] = "value_" .. i .. " = " .. i
	new[i] = i % 3 == 0 and ("value_" .. i .. " = " .. (i * 2)) or old[i]
end
typo.ui.register_pane("blocks", {
	title = "Blocks",
	render = function(view)
		return ui.scroll({ id = "log", gap = 8, padding = 12 }, {
			ui.code(table.concat(out, "\n"), { id = "plain" }),
			ui.diff({ id = "diff", old = table.concat(old, "\n"), new = table.concat(new, "\n") }),
		})
	end,
})
typo.ui.open_pane("blocks", { focus = true })
`

// Frames each block is drawn selected
@(private = "file")
SELECT_BIG_FRAMES :: 60

@(private = "file")
select_big: struct {
	plugin:   ^plugins.Plugin,
	shown_at: int,
}


phase_plugin_select_big :: proc(p: ^Perf, frame: int) -> bool {
	sb := &select_big
	if frame == 0 {
		sb^ = {}
		sb.plugin = plugins.start_source("blocks", BIG_BLOCKS)
		append(&plugin_host.list, sb.plugin)
		return false
	}

	// Its pane, once drawn
	v := plugin_view_of(sb.plugin)
	if sb.shown_at == 0 {
		if v != nil && v.tree != nil {
			sb.shown_at = frame
			select_all_of(v, "plain")
			return false
		}
		if frame < 600 do return false

		check(p, "the big blocks' pane opens with its tree", false)
		select_big_stop()
		return true
	}

	// The plain block selected, then the diff; scrolled each frame, so each
	// frame lays it out again
	since := frame - sb.shown_at
	scroll := clay.GetScrollContainerData(node_id(v, "log"))
	if scroll.found do scroll.scrollPosition.y = -f32(since % 20) * 40

	// Drawn: laid out, not the pane's note that it is too much to show
	switch since {
	case SELECT_BIG_FRAMES:
		_, drawn := element_rect(node_id(v, "plain"))
		check(p, "the plain block is drawn selected", drawn && block_selected(v, "plain"))
		select_all_of(v, "diff")
		return false
	case 2 * SELECT_BIG_FRAMES:
		_, drawn := element_rect(node_id(v, "diff"))
		check(p, "the diff is drawn selected", drawn && block_selected(v, "diff"))
		select_big_stop()
		return true
	}
	return false
}


// Selects a block of the view from its first line to its last
@(private = "file")
select_all_of :: proc(v: ^Plugin_View, id: string) {
	for _, i in v.tree.texts {
		n := text_node(v.tree, i)
		if n.id != id do continue

		select_clear(v)
		v.select.on = true
		v.select.anchor = {i, 0}
		v.select.caret = {i, plugins.text_end(n)}
	}
}


// Whether the view's selection is within a block
@(private = "file")
block_selected :: proc(v: ^Plugin_View, id: string) -> bool {
	from, to, ok := select_range(v)
	return ok && from.text == to.text && text_node(v.tree, from.text).id == id
}


@(private = "file")
select_big_stop :: proc() {
	plugin_stop(select_big.plugin)
	select_big.plugin = nil
}


// --- Selecting code ----------------------------------------------------------------

// A highlighted block and a plain one above a text area that takes the keys
// when it shows, as the Agent pane has; below them a long word (a line of
// JSON) in a paragraph and in a row's title, and more code blocks with it
// than the frame's clips are for, as a long conversation has
@(private = "file")
SNIPPETS :: `
local long = string.rep("{\"key\":\"value\"},", 60)
typo.ui.register_pane("snips", {
	title = "Snippets",
	render = function(view)
		local log = {
			ui.code("alpha beta\ngamma delta\nlast line", { id = "py", lang = "python" }),
			ui.code("plain one\nplain two", { id = "plain" }),
			ui.code("if x:\n\tpass\t# done", { id = "tabbed" }),
			ui.markdown("The result: " .. long .. " and after it"),
			ui.row({ gap = 8 }, {
				ui.text(long, { style = "bold" }),
				ui.spacer(),
				ui.button({ id = "show", label = "Show" }),
			}),
		}
		for i = 1, 50 do
			log[#log + 1] = ui.code("short\n" .. long, { lang = i % 2 == 0 and "json" or nil })
		end
		return ui.column({ id = "root", width = "grow", height = "grow" }, {
			ui.scroll({ id = "log", gap = 8, padding = 12 }, log),
			ui.textarea({ id = "input", focus = true }),
		})
	end,
})
typo.ui.open_pane("snips", { focus = true })
`

@(private = "file")
snip_perf: struct {
	plugin:   ^plugins.Plugin,
	shown_at: int,    // the frame its blocks were laid out, or 0
	copied:   string, // owned; what the last Copy took
}


phase_plugin_code_select :: proc(p: ^Perf, frame: int) -> bool {
	sp := &snip_perf
	if frame == 0 {
		sp^ = {}
		sp.plugin = plugins.start_source("snips", SNIPPETS)
		append(&plugin_host.list, sp.plugin)
		plugin_copy_hook = record_copy
		return false
	}

	// Its blocks, once laid out
	v := plugin_view_of(sp.plugin)
	if sp.shown_at == 0 {
		if v != nil && v.tree != nil {
			_, laid_out := element_rect(node_id(v, "py"))
			if laid_out {
				sp.shown_at = frame
				return false
			}
		}
		if frame < 600 do return false

		check(p, "a pane's code blocks are laid out", false)
		snip_stop()
		return true
	}

	if snip_step(p, v, frame - sp.shown_at) do return false
	snip_stop()
	return true
}


// A drag over lines of the highlighted block, Copy; a double press on a word
// of the plain one, Copy, and one dragged up a line, which takes whole words;
// the Copy button of the block under the pointer. Whether there are steps to
// come
@(private = "file")
snip_step :: proc(p: ^Perf, v: ^Plugin_View, since: int) -> bool {
	sp := &snip_perf
	py, _ := element_rect(node_id(v, "py"))
	plain, _ := element_rect(node_id(v, "plain"))

	switch since {
	case 2:
		at := code_point(py, 0, "", 0)
		g.mouse_pos, g.mouse_pressed, g.mouse_down, g.mouse_clicks = at, true, true, 1
	case 4:
		g.mouse_pos = code_point(py, 1, "gamma delta", 5)
	case 6:
		g.mouse_down = false
	case 7:
		check(p, "a press in a code block takes the keys from the text area", v.typing == "")
		perf_press_chord(.C, sdl.KMOD_CTRL)
		check(p, "Copy takes the code dragged over", sp.copied == "alpha beta\ngamma")

	case 8:
		at := code_point(plain, 1, "plain two", 7)
		g.mouse_pos, g.mouse_pressed, g.mouse_down, g.mouse_clicks = at, true, true, 2
	case 9:
		g.mouse_down = false
	case 10:
		perf_press_chord(.C, sdl.KMOD_CTRL)
		check(p, "a double press in code selects a word", sp.copied == "two")

	case 11:
		at := code_point(plain, 1, "plain two", 7)
		g.mouse_pos, g.mouse_pressed, g.mouse_down, g.mouse_clicks = at, true, true, 2
	case 12:
		g.mouse_pos = code_point(plain, 0, "plain one", 7)
	case 13:
		g.mouse_down = false
	case 14:
		perf_press_chord(.C, sdl.KMOD_CTRL)
		check(p, "a drag after a double press takes whole words", sp.copied == "one\nplain two")

	case 15:
		g.mouse_pos = {py.x + py.w / 2, py.y + py.h / 2}
	case 17:
		r, shown := element_rect(copy_button_id(v, "py"))
		check(p, "the code block under the pointer shows its Copy button", shown)
		g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
		g.mouse_pressed, g.mouse_down, g.mouse_clicks = shown, shown, 1
	case 18:
		g.mouse_down = false
	case 19:
		whole := sp.copied == "alpha beta\ngamma delta\nlast line"
		check(p, "a code block's Copy button copies all of it", whole)

		// A message much wider than the box
		if a, found := v.areas["input"]; found {
			text_area_set(&a.area, strings.repeat("a long message ", 40, context.temp_allocator))
		}
	case 22:
		snip_wrap_checks(p, v)

		// The Copy button of code with tabs: typo ctl's press, then the user's
		tabbed, _ := element_rect(node_id(v, "tabbed"))
		g.mouse_pos = {tabbed.x + tabbed.w / 2, tabbed.y + tabbed.h / 2}
	case 24:
		record_copy("")
		g.control_input = true
		press_copy_button(v, "tabbed")
	case 25:
		g.mouse_down = false
	case 26:
		check(p, "typo ctl's press on a Copy button copies nothing", sp.copied == "")
		press_copy_button(v, "tabbed")
	case 27:
		g.mouse_down = false
	case 28:
		tabs := sp.copied == "if x:\n\tpass\t# done"
		check(p, "copied code has the tabs it was given with", tabs)
		return false
	}
	return true
}


@(private = "file")
press_copy_button :: proc(v: ^Plugin_View, block: string) {
	r, shown := element_rect(copy_button_id(v, block))
	g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
	g.mouse_pressed, g.mouse_down, g.mouse_clicks = shown, shown, 1
}


// The text box holding a long message: it wraps onto rows within the pane,
// never scrolled sideways. Nothing widens the pane's content past the pane
@(private = "file")
snip_wrap_checks :: proc(p: ^Perf, v: ^Plugin_View) {
	pane_rect: gfx.Rect
	for pane in g.panes.open {
		if pane.content == v do pane_rect, _ = element_rect(pane_id(pane))
	}
	root, _ := element_rect(node_id(v, "root"))
	fits := root.x + root.w <= pane_rect.x + pane_rect.w + 0.5
	check(p, "long words and lines don't widen a plugin's pane", fits)

	a, found := v.areas["input"]
	check(p, "the pane's text box is there", found)
	if !found do return

	rows := area_rows(&a.area)
	check(p, "a long message wraps onto rows", len(rows) > 3)
	check(p, "a wrapped message isn't scrolled sideways", a.area.scroll_x == 0)

	box, _ := element_rect(node_id(v, "input"))
	right := pane_rect.x + pane_rect.w + 0.5
	inside := box.x >= pane_rect.x && box.x + box.w <= right
	check(p, "the text box stays within the pane", inside)
}


// Where line `line` of a code block shows byte `col` of the line's `text`
@(private = "file")
code_point :: proc(r: gfx.Rect, line: int, text: string, col: int) -> [2]f32 {
	x := gfx.text_caret_x(&gfx.text_system, .Editor, FONT_SIZE_SMALL, text, col)
	y := CODE_PAD_TOP + CODE_LINE_HEIGHT * (f32(line) + 0.5)
	return {r.x + CODE_PAD_LEFT + x + 1, r.y + y}
}


@(private = "file")
record_copy :: proc(text: string) {
	delete(snip_perf.copied)
	snip_perf.copied = strings.clone(text)
}


@(private = "file")
snip_stop :: proc() {
	plugin_stop(snip_perf.plugin)
	plugin_copy_hook = nil
	delete(snip_perf.copied)
	snip_perf = {}
}


// The pane of a plugin's view, if one is open
@(private)
plugin_view_of :: proc(p: ^plugins.Plugin) -> ^Plugin_View {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == p {
			return v
		}
	}
	return nil
}


@(private = "file")
tree_has_text :: proc(t: ^plugins.Tree, text: string) -> bool {
	if t == nil do return false
	for n in t.nodes {
		if n.text == text do return true
	}
	return false
}
