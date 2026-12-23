package editor

// Perf phase for what a plugin's question can be allowed by (plugin_question.odin),
// in a pane of the window's size, a narrow one, one under a plugin pane's least
// width and one too short. A question longer than its box says there is more below, and what
// allows it is off, takes no click and no Enter, until its end was in view: the
// user's Page Down, Page Up and End scroll it, but not while the box under it has
// text, nor typo ctl's. One
// the pane cuts off, one with a text that has no room, and one whose scrolls the
// frame's clipping leaves out can't be allowed at all. What declines always works

import "core:fmt"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "plugins"


// A question of the kind asked for, and how the last one was answered
@(private = "file")
QUESTIONER :: `
local LONG = string.rep("echo word; ", 400) .. "rm -rf precious"
local KINDS = {
	short = function() return { ui.text("ls", { font = "code" }) } end,
	long = function()
		return { ui.scroll({ id = "asked", max_height = 200 }, {
			ui.text(LONG, { id = "command", font = "code" }) }) }
	end,
	tall = function()
		return { ui.text(string.rep("a line\n", 300), { font = "code" }) }
	end,
	roomless = function(width)
		local beside = ui.column({ width = width - 40 }, {})
		return { ui.row({}, { beside, ui.text("rm -rf precious") }) }
	end,
	wide = function()
		return { ui.row({}, { ui.column({ width = 3000 }, {}), ui.text("rm -rf precious") }) }
	end,
	unclipped = function()
		local parts = {}
		for i = 1, 8 do
			parts[i] = ui.scroll({ max_height = 45 }, { ui.text(LONG, { font = "code" }) })
		end
		return parts
	end,
}
typo.ui.register_pane("questioner", {
	title = "Questioner",
	render = function(view)
		local s = view.state
		local items = { ui.text("answer " .. (s.answer or "none")) }
		if s.kind == "unclipped" then
			local taken = {}
			for i = 1, 45 do
				taken[i] = ui.scroll({ width = 2, height = 2 }, {})
			end
			items[2] = ui.row({ gap = 0 }, taken)
		end
		if KINDS[s.kind] then
			local function answered(answer)
				return function()
					s.answer, s.kind = s.kind .. " " .. answer, nil
					view:update()
				end
			end
			local parts = KINDS[s.kind](s.width)
			table.insert(parts, 1, ui.row({ gap = 6, wrap = true, first = true }, {
				ui.button({ id = "accept", label = "Accept", key = "enter", primary = true,
					decision = true, on_click = answered("accepted") }),
				ui.button({ id = "decline", label = "Decline", decision = true, declines = true,
					on_click = answered("declined") }),
			}))
			items[#items + 1] = ui.column({ id = "question", whole = true, gap = 6 }, parts)
			if s.kind == "long" then
				items[#items + 1] = ui.textarea({ id = "box" })
			end
		end
		return ui.column({ gap = 8 }, items)
	end,
})
typo.on("ask", function(what)
	for _, view in ipairs(typo.ui.views("questioner")) do
		view.state.kind, view.state.width = what.kind, what.width
		view:update()
	end
end)
typo.ui.open_pane("questioner", { focus = true })
`

// The panes' sizes: the window's own, a narrow one, one the body is wider than and
// one too short for a long question
@(private = "file")
Question_Size :: enum {
	Whole,
	Narrow,
	Least,
	Short,
}

@(private = "file")
Question_Case :: struct {
	kind: string,
	size: Question_Size,
	hold: Question_Hold, // what keeps it from being allowed as it shows
}

@(private = "file")
QUESTION_CASES := [?]Question_Case {
	{"short", .Whole, .None},
	{"long", .Whole, .Unseen},
	{"tall", .Whole, .Cut},
	{"wide", .Whole, .Cut},
	{"roomless", .Whole, .Cut},
	{"unclipped", .Whole, .Cut},
	{"short", .Narrow, .None},
	{"long", .Narrow, .Unseen},
	{"tall", .Narrow, .Cut},
	{"roomless", .Narrow, .Cut},
	{"short", .Least, .Cut},
	{"long", .Least, .Cut},
	{"long", .Short, .Cut},
}

// The panes' width and height, 0 for the window's own
@(private = "file")
QUESTION_SIZES := [Question_Size][2]f32 {
	.Whole  = {0, 0},
	.Narrow = {300, 0},
	.Least  = {200, 0},
	.Short  = {0, 130},
}

// The longest a step waits for what it expects: in time, as the window's size
// comes from the system whatever the frames take
@(private = "file")
QUESTION_WAIT :: 5 * time.Second

// Frames given to a press that shouldn't answer, were it taken
@(private = "file")
ANSWER_FRAMES :: 10

@(private = "file")
Question_Step :: enum {
	Size,    // the pane gets the case's width
	Ask,     // the question shows
	Look,    // as it shows
	Enter,   // Enter answers it or not
	Click,   // so does a click
	Box,     // typo ctl's keys don't scroll it, the box has the keys
	Written, // nor do the user's while it has text
	Down,    // empty again: a page down
	Up,      // and back
	Halfway, // scrolled, but not to its end
	End,     // scrolled to its end
	Allow,   // it can be allowed then, with Enter
	Allowed,
	Cut_End, // at its end while the pane cuts it off
	Uncut,   // the window as it was: its end hasn't been in view
	Decline,
}

@(private = "file")
qp: struct {
	plugin:  ^plugins.Plugin,
	size:    [2]i32, // the window's size before
	sidebar: bool,   // whether it showed before
	at:      int,    // the case
	step:    Question_Step,
	since:   int,    // the frame the step began
	began:   time.Tick,
}


@(private)
phase_question :: proc(p: ^Perf, frame: int) -> bool {
	// At the end the window has its size again before the next phase begins
	if frame > 0 && qp.plugin == nil {
		return resized_for_check(p, frame - qp.since) && !g.animating
	}
	if frame == 0 {
		qp = {}
		qp.began = time.tick_now()
		qp.plugin = plugins.start_source("questioner", QUESTIONER)
		qp.size = {g.window_w, g.window_h}
		append(&plugin_host.list, qp.plugin)

		// It would give the panes of its width as the window narrows
		qp.sidebar = g.sidebar_visible
		g.sidebar_visible = false
		return false
	}

	pane := questioner_pane()
	since := frame - qp.since
	if pane == nil || pane.content.(^Plugin_View).tree == nil {
		return late(p, "a plugin's pane with questions opens")
	}
	v := pane.content.(^Plugin_View)
	c := QUESTION_CASES[qp.at]
	name := fmt.tprintf("a %s question in a %v pane", c.kind, c.size)

	switch qp.step {
	case .Size:
		pane_focus(pane)
		if pane_fill(pane) == .Shared do pane_toggle_maximized()

		// The window as large as leaves the pane that size
		want := QUESTION_SIZES[c.size]
		size := qp.size
		if want.x > 0 do size.x = g.window_w - i32(work_rect().w - want.x)
		if want.y > 0 do size.y = g.window_h - i32(work_rect().h - want.y)
		if since == 0 do resize_for_check(size)
		if since < ANSWER_FRAMES || !pane_fills(pane) {
			return late(p, "the pane takes its size")
		}
		wide := want.x == 0 || abs(pane.rect.w - want.x) <= 2
		tall := want.y == 0 || abs(pane.rect.h - want.y) <= 2
		if !wide || !tall {
			return late(p, "the window takes its size")
		}
		asked := fmt.tprintf(`{{"kind":"%s","width":%.0f}}`, c.kind, pane.rect.w)
		plugins.post_event(qp.plugin, "ask", asked)

	case .Ask:
		asked := v.tree.question != 0 && v.question.judged == v.tree.question
		if !asked || v.question.hold == .New {
			return late(p, fmt.tprintf("%s shows", name))
		}
		settled := time.tick_since(v.asked) >= DECISION_SETTLE
		if since < ANSWER_FRAMES || !settled {
			return false
		}
		check(p, fmt.tprintf("%s: %v holds it", name, c.hold), v.question.hold == c.hold)
		want_button(p, v)

	case .Look:
		if since < 1 do return false
		lit := button_lit(p)
		check(p, fmt.tprintf("%s: Accept is drawn on or off", name), lit == (c.hold == .None))
		if c.hold == .Unseen {
			check(p, fmt.tprintf("%s: it says there is more", name), more_said(v))
		}
		pane_focus(pane)
		perf_press(sdl.K_RETURN)

	case .Enter:
		if since < ANSWER_FRAMES do return false
		accepted := answered_with(v, c.kind, "accepted")
		check(p, fmt.tprintf("%s: Enter allows it or not", name), accepted == (c.hold == .None))
		if c.hold == .None {
			return next_case(p, frame)
		}
		click_element(node_id(v, "accept"))

	case .Click:
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: nor does a click", name), !answered_with(v, c.kind, "accepted"))
		if c.kind == "long" && c.hold == .Cut {
			scroll_question(v, 1)
			go_to(.Cut_End, frame)
			return false
		}
		if c.hold != .Unseen {
			click_element(node_id(v, "decline"))
			go_to(.Decline, frame)
			return false
		}
		control_press(sdl.K_PAGEDOWN)
		control_press(sdl.K_END)
		click_element(node_id(v, "box"))

	case .Box:
		if v.typing != "box" {
			return late(p, fmt.tprintf("%s: its box takes the keys", name))
		}
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: typo ctl's keys don't scroll it", name), scrolled(v) == 0)
		perf_type("x")
		perf_press(sdl.K_PAGEDOWN)
		perf_press(sdl.K_END)

	case .Written:
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: nor do keys while writing", name), scrolled(v) == 0)
		perf_press(sdl.K_BACKSPACE)
		perf_press(sdl.K_PAGEDOWN)

	case .Down:
		if since < ANSWER_FRAMES do return false
		box, _ := element_rect(node_id(v, "asked"))
		paged := scrolled(v) > box.h / 2 && scrolled(v) < box.h
		check(p, fmt.tprintf("%s: Page Down scrolls it a page", name), paged)
		perf_press(sdl.K_PAGEUP)

	case .Up:
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: Page Up scrolls it back", name), scrolled(v) == 0)
		scroll_question(v, 0.9)

	case .Halfway:
		if since < ANSWER_FRAMES do return false
		held := v.question.hold == .Unseen && more_said(v)
		check(p, fmt.tprintf("%s: most of it seen isn't all", name), held)
		perf_press(sdl.K_END)

	case .End:
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: its end lets it be allowed", name), v.question.hold == .None)
		command, _ := element_rect(node_id(v, "command"))
		box, _ := element_rect(node_id(v, "asked"))
		in_view := command.y + command.h <= box.y + box.h + 1
		check(p, fmt.tprintf("%s: its end is in view then", name), in_view)

		// Back at its start it stays so
		scroll_question(v, 0)
		want_button(p, v)

	case .Allow:
		if since == 1 {
			check(p, fmt.tprintf("%s: Accept is drawn on then", name), button_lit(p))
		}

		// An Enter soon after typing presses nothing
		if since < 1 || time.tick_since(v.typed) < DECISION_SETTLE {
			return false
		}
		perf_press(sdl.K_RETURN)

	case .Allowed:
		if !answered_with(v, c.kind, "accepted") {
			return late(p, fmt.tprintf("%s: Enter allows it then", name))
		}
		check(p, fmt.tprintf("%s: Enter allows it then", name), true)
		return next_case(p, frame)

	case .Cut_End:
		if since < ANSWER_FRAMES do return false
		check(p, fmt.tprintf("%s: cut at its end too", name), v.question.hold == .Cut)
		scroll_question(v, 0)
		resize_for_check(qp.size)

	case .Uncut:
		if since < ANSWER_FRAMES || !pane_fills(pane) || g.window_w != qp.size.x ||
		   g.window_h != qp.size.y {
			return late(p, "the window has its size again")
		}
		check(p, fmt.tprintf("%s: an end that was cut off wasn't seen", name),
			v.question.hold == .Unseen)
		click_element(node_id(v, "decline"))

	case .Decline:
		if !answered_with(v, c.kind, "declined") {
			return late(p, fmt.tprintf("%s can be declined", name))
		}
		return next_case(p, frame)
	}

	go_to(Question_Step(int(qp.step) + 1), frame)
	return false
}


// Whether the pane has settled over the whole work area
@(private = "file")
pane_fills :: proc(pane: ^Pane) -> bool {
	area := work_rect()
	wide := abs(pane.rect.w - area.w) <= 1
	tall := abs(pane.rect.h - area.h) <= 1
	return !g.animating && wide && tall
}


@(private = "file")
go_to :: proc(step: Question_Step, frame: int) {
	qp.step = step
	qp.since = frame + 1
	qp.began = time.tick_now()
}


// The next case, or the phase's end once the window is as it was
@(private = "file")
next_case :: proc(p: ^Perf, frame: int) -> bool {
	qp.at += 1
	go_to(.Size, frame)
	if qp.at == len(QUESTION_CASES) do question_stop()
	return false
}


// Waits for what a step expects: false while there is time, else it fails
// (`what`) and the phase ends
@(private = "file")
late :: proc(p: ^Perf, what: string) -> bool {
	if time.tick_since(qp.began) < QUESTION_WAIT do return false

	check(p, what, false)
	question_stop()
	return false
}


@(private = "file")
question_stop :: proc() {
	g.mouse_pressed = false
	g.sidebar_visible = qp.sidebar
	resize_for_check(qp.size)
	if qp.plugin != nil do plugin_stop(qp.plugin)
	qp.plugin = nil
}


@(private = "file")
questioner_pane :: proc() -> ^Pane {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == qp.plugin && qp.plugin != nil {
			return pane
		}
	}
	return nil
}


// Whether the last question was of that kind and answered so
@(private = "file")
answered_with :: proc(v: ^Plugin_View, kind, answer: string) -> bool {
	want := fmt.tprintf("answer %s %s", kind, answer)
	for n in v.tree.nodes {
		if n.text == want do return true
	}
	return false
}


// Puts the question's scroll at that part of its way
@(private = "file")
scroll_question :: proc(v: ^Plugin_View, part: f32) {
	data := clay.GetScrollContainerData(node_id(v, "asked"))
	if !data.found do return
	over := data.contentDimensions.height - data.scrollContainerDimensions.height
	data.scrollPosition.y = -over * part
}


// How far down the question is scrolled
@(private = "file")
scrolled :: proc(v: ^Plugin_View) -> f32 {
	data := clay.GetScrollContainerData(node_id(v, "asked"))
	return data.found ? -data.scrollPosition.y : 0
}


// A key typo ctl feeds in
@(private = "file")
control_press :: proc(key: sdl.Keycode) {
	event := chord_event({key = key})
	control_key(&event)
}


// Whether the line that says there is more below stands under the question's box,
// within the pane
@(private = "file")
more_said :: proc(v: ^Plugin_View) -> bool {
	line, said := element_rect(question_line_id(v, "asked"))
	box, _ := element_rect(node_id(v, "asked"))
	question, _ := element_rect(node_id(v, "question"))
	below := line.y >= box.y + box.h && line.y + line.h <= question.y + question.h + 1
	return said && line.h > 0 && below
}


// Reads back a part of what accepts, beside its label, for the next frame, the
// pointer off it
@(private = "file")
want_button :: proc(p: ^Perf, v: ^Plugin_View) {
	g.mouse_pos = {}
	r, _ := element_rect(node_id(v, "accept"))
	want_frame(p, {r.x + 5, r.y + r.h / 2 - 2, 3, 4})
}


// Whether the button read back has the accent's fill
@(private = "file")
button_lit :: proc(p: ^Perf) -> bool {
	if len(p.read_back) == 0 do return false

	px := p.read_back[len(p.read_back) / 2]
	accent := gfx.theme.accent
	for i in 0 ..< 3 {
		if abs(f32(px[i]) - accent[i]) > 6 do return false
	}
	return true
}
