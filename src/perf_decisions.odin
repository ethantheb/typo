package editor

// Perf phase for decisions only the user makes (plugin_view.odin, control.odin,
// context_menu.odin): a plugin pane's decision select takes no click typo ctl
// makes, the user's press opens it; while its menu is open typo ctl's keys and
// clicks are turned away, and neither its keys nor its pointer move the
// highlight or choose; the user's press chooses. While the pane asks the user
// (a decision's button, as the Agent pane's permission prompt) the requests
// that move input, the focus or the layout are turned away and those that look
// go on; neither typo ctl's Enter nor a click it began before the button
// showed presses it; the user's press and Enter answer it, and requests go
// again. A question (`whole`) shows long lines and answers on as many rows as
// they take; what allows it takes no Enter while it is cut, nor while the pane
// has no room beside other panes to be drawn

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "ipc"
import "plugins"


// A select choosing how it asks, and a button answering when it asks
@(private = "file")
ASKER :: `
local LONG = string.rep("x=1;", 750)
local function question(s, answered)
	return ui.column({ whole = true, gap = 6 }, {
		ui.scroll({ id = "asked", max_height = 200 }, {
			ui.diff({ id = "change", old = "", new = LONG, path = "a.txt" }),
			ui.text(s.question == "cut" and string.rep("a ", 19000) or "short", { id = "said" }),
		}),
		ui.row({ gap = 6, wrap = true, first = true }, {
			ui.button({ id = "accept", label = "Accept", key = "enter", decision = true,
				on_click = answered }),
			ui.button({ id = "always", label = string.rep("Accept all like it ", 20),
				decision = true, on_click = answered }),
			ui.button({ id = "decline", label = "Decline", decision = true, declines = true,
				on_click = answered }),
		}),
	})
end
typo.ui.register_pane("asker", {
	title = "Asker",
	render = function(view)
		local s = view.state
		local items = {
			ui.text("answered " .. (s.answered or 0)),
			ui.text("mode " .. (s.mode or "a")),
			ui.select({ id = "mode", value = s.mode or "a", decision = true,
				options = { { value = "a", label = "Ask" }, { value = "b", label = "Bypass" } },
				on_change = function(value) s.mode = value; view:update() end }),
		}
		if s.asking then
			items[#items + 1] = ui.button({ id = "allow", label = "Allow", key = "enter",
				primary = true, decision = true,
				on_click = function()
					s.answered = (s.answered or 0) + 1
					s.asking = false
					view:update()
				end })
		end
		if s.question then
			items[#items + 1] = question(s, function()
				s.answered = (s.answered or 0) + 1
				s.question = nil
				view:update()
			end)
		end
		return ui.column({ gap = 8 }, items)
	end,
})
typo.on("question", function(what)
	for _, view in ipairs(typo.ui.views("asker")) do
		view.state.question = what.kind
		view:update()
	end
end)
typo.on("ask", function()
	for _, view in ipairs(typo.ui.views("asker")) do
		view.state.asking = true
		view:update()
	end
end)
typo.ui.open_pane("asker", { focus = true })
`

// The longest a step waits for what it expects: in time, as a decision settles
// after one whatever the frames take
@(private = "file")
DECISION_WAIT :: 5 * time.Second

// Frames given input typo ctl made to reach the plugin, were it taken
@(private = "file")
SETTLE_FRAMES :: 10

// The requests a step makes at most
@(private = "file")
MAX_SENT :: 8

@(private = "file")
dp: struct {
	plugin: ^plugins.Plugin,
	step:   int,
	at:     int,                   // the frame the step began
	began:  time.Tick,
	slots:  [MAX_SENT]^ipc.Slot,   // requests made, held as their clients hold them
	cmds:   [MAX_SENT]string,      // what each asked
	hot:    Maybe(int),            // the menu's highlight the user left
}


@(private)
phase_decisions :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		dp = {}
		dp.began = time.tick_now()
		dp.plugin = plugins.start_source("asker", ASKER)
		append(&plugin_host.list, dp.plugin)
		return false
	}

	pane := asker_pane()
	since := frame - dp.at
	if pane == nil || pane.content.(^Plugin_View).tree == nil {
		return waited(p, "a plugin's pane asking the user opens")
	}
	v := pane.content.(^Plugin_View)

	switch dp.step {
	case 0:
		// typo ctl's click on the decision's select
		if !laid_out(v, "mode") do return waited(p, "a decision's select is laid out")
		check(p, "nothing is asked at first", !user_decides())
		send(0, click_job(node_id(v, "mode")))

	case 1:
		if !answered(0) do return waited(p, "typo ctl's click is answered")
		check(p, "typo ctl's click opens no decision's menu", !g.menu.open)
		release_slots()
		click_element(node_id(v, "mode"))

	case 2:
		// The user's press opened it: typo ctl's keys and click are turned away
		if !g.menu.open do return waited(p, "the user's press opens a decision's menu")
		check(p, "a decision's open menu has the user decide", user_decides())
		dp.hot = g.menu.hot
		send(0, keys_job({"Down", "Down"}))
		send(1, click_job(clay.ID("MenuItem", 1)))

	case 3:
		if !answered(0) || !answered(1) {
			return waited(p, "typo ctl's keys and click are answered")
		}
		check(p, "typo ctl's keys and click are turned away there", turned_away(0, 1))
		release_slots()

		// Its keys and a click under way, as were they let through
		control_keys(sdl.K_DOWN, sdl.K_DOWN)
		check(p, "typo ctl's keys move no decision's highlight", same_highlight())
		begin(0, click_job(clay.ID("MenuItem", 1)))

	case 4:
		if !answered(0) || since < SETTLE_FRAMES {
			return waited(p, "typo ctl's click under way ends")
		}
		check(p, "typo ctl's pointer moves no decision's highlight", same_highlight())
		kept := g.menu.open && !shows(v, "mode b")
		check(p, "typo ctl's press chooses nothing there", kept)
		release_slots()
		click_element(clay.ID("MenuItem", 1))

	case 5:
		if !shows(v, "mode b") do return waited(p, "the user's press chooses")
		plugins.post_event(dp.plugin, "ask", "{}")

	case 6:
		// Asked: what moves input, the focus or the layout is turned away
		if !v.tree.asks || !laid_out(v, "allow") {
			return waited(p, "a decision's button shows")
		}
		check(p, "a decision's button asks the user", user_decides())
		send(0, keys_job({"Enter"}))
		send(1, click_job(node_id(v, "allow")))
		send(2, pane_job("focus", pane))
		move := pane_job("move", pane)
		move.args.edge = "right"
		send(3, move)
		send(4, new_job("ls"))
		send(5, ui_job())
		send(6, new_job("screenshot"))

	case 7:
		for i in 0 ..< 7 {
			if !answered(i) do return waited(p, "requests while it asks are answered")
		}
		check(p, "typo ctl's input, focus and layout wait meanwhile", turned_away(0, 1, 2, 3))
		looked := handed(4) && ok(5) && handed(6)
		check(p, "while ls, ui and screenshot go on", looked)
		release_slots()

		// typo ctl's Enter on the pane that has the keys, as were it let through
		pane_focus(pane)
		control_keys(sdl.K_RETURN)

	case 8:
		if since < SETTLE_FRAMES do return false
		kept := !shows(v, "answered 1") && v.tree.asks
		check(p, "typo ctl's Enter presses no decision's button", kept)

		// A click typo ctl began before the button showed, as under way
		begin(0, click_job(node_id(v, "allow")))

	case 9:
		if !answered(0) || since < SETTLE_FRAMES {
			return waited(p, "typo ctl's click under way ends")
		}
		if !settled(v) do return false

		kept := !shows(v, "answered 1") && v.tree.asks
		check(p, "nor does a click typo ctl began before it", kept)
		release_slots()
		click_element(node_id(v, "allow"))

	case 10:
		// The user's own press and Enter answer it
		if !shows(v, "answered 1") do return waited(p, "the user's press answers it")
		check(p, "the user's press answers it", !user_decides())
		plugins.post_event(dp.plugin, "ask", "{}")

	case 11:
		if !v.tree.asks || !laid_out(v, "allow") {
			return waited(p, "it asks again")
		}
		check(p, "the user's press gave its pane the keys", g.panes.focused == pane)

		// An Enter already on its way as it shows
		perf_press(sdl.K_RETURN)

	case 12:
		if since < SETTLE_FRAMES || !settled(v) {
			return false
		}
		kept := !shows(v, "answered 2") && v.tree.asks
		check(p, "an Enter as it shows answers nothing", kept)
		perf_press(sdl.K_RETURN)

	case 13:
		if !shows(v, "answered 2") do return waited(p, "the user's Enter answers it")
		send(0, pane_job("focus", pane))

	case 14:
		if !answered(0) do return waited(p, "a request once answered is answered")
		check(p, "requests go again once it's answered", ok(0))
		release_slots()
		plugins.post_event(dp.plugin, "question", `{"kind":"whole"}`)

	case 15:
		// A question's long line and long answer, on several rows
		if !shows(v, "short") || since < SETTLE_FRAMES {
			return waited(p, "a question shows")
		}
		change, _ := element_rect(node_id(v, "change"))
		always, _ := element_rect(node_id(v, "always"))
		cell := gfx.text_caret_x(&gfx.text_system, .Editor, FONT_SIZE_SMALL, "0", 1)
		held := (change.h / CODE_LINE_HEIGHT) * (change.w / cell)
		check(p, "a question's long line is on as many rows as it takes", held >= 3000)
		check(p, "a question's long answer is on several lines", always.h > 60)
		within := always.x + always.w <= pane.rect.x + pane.rect.w + 0.5
		check(p, "within the pane", within)

	case 16:
		// Not drawn beside the other panes: Enter answers nothing
		if !settled(v) do return false
		pane_focus(pane)
		v.crowded_out = true
		perf_press(sdl.K_RETURN)
		v.crowded_out = false

	case 17:
		if since < SETTLE_FRAMES do return false
		check(p, "Enter answers no question that isn't drawn", shows(v, "answered 2"))
		plugins.post_event(dp.plugin, "question", `{"kind":"cut"}`)

	case 18:
		if !v.tree.short do return waited(p, "a question too long is cut")
		check(p, "it still asks the user", v.tree.asks)

	case 19:
		if since < SETTLE_FRAMES || !settled(v) {
			return false
		}
		perf_press(sdl.K_RETURN)
		click_element(node_id(v, "accept"))

	case 20:
		if since < SETTLE_FRAMES do return false
		check(p, "what allows a question that is cut can't be pressed", shows(v, "answered 2"))
		click_element(node_id(v, "decline"))

	case 21:
		if !shows(v, "answered 3") do return waited(p, "declining it works")
		decisions_stop()
		return true
	}

	dp.step += 1
	dp.at = frame
	dp.began = time.tick_now()
	return false
}


// Whether the pane's decision takes an answer by now
@(private = "file")
settled :: proc(v: ^Plugin_View) -> bool {
	return time.tick_since(v.asked) >= DECISION_SETTLE
}


// Waits for what a step expects: false while there is time, else it fails
// (`what`) and the phase ends
@(private = "file")
waited :: proc(p: ^Perf, what: string) -> bool {
	if time.tick_since(dp.began) < DECISION_WAIT do return false

	check(p, what, false)
	decisions_stop()
	return true
}


// Ends the phase: its requests are dropped, the menu closed and the plugin
// stopped, so later phases get none of them
@(private = "file")
decisions_stop :: proc() {
	drop_requests()
	release_slots()
	if g.menu.open do menu_close()
	if dp.plugin != nil do plugin_stop(dp.plugin)
	dp = {}
}


// The asking plugin's pane, if open
@(private = "file")
asker_pane :: proc() -> ^Pane {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == dp.plugin && dp.plugin != nil {
			return pane
		}
	}
	return nil
}


// Whether the view's node `id` was laid out
@(private = "file")
laid_out :: proc(v: ^Plugin_View, id: string) -> bool {
	_, found := element_rect(node_id(v, id))
	return found
}


// Whether the view's tree has a node with exactly this text
@(private = "file")
shows :: proc(v: ^Plugin_View, text: string) -> bool {
	for n in v.tree.nodes {
		if n.text == text do return true
	}
	return false
}


// Whether the menu's highlight is where the user left it
@(private = "file")
same_highlight :: proc() -> bool {
	now, lit := g.menu.hot.?
	was, was_lit := dp.hot.?
	return lit == was_lit && now == was
}


// Keys as typo ctl's keys feed them, past the checks its requests meet
@(private = "file")
control_keys :: proc(keys: ..sdl.Keycode) {
	for key in keys {
		event := chord_event({key = key})
		control_key(&event)
	}
}


// --- Requests, as control_answer queues them ---------------------------------------

// Whether request `i` was answered
@(private = "file")
answered :: proc(i: int) -> bool {
	slot := dp.slots[i]
	if slot == nil do return false
	return ipc.slot_reply(slot).json != "" || ipc.slot_data(slot) != nil
}


// Whether request `i` was answered as done
@(private = "file")
ok :: proc(i: int) -> bool {
	return ipc.slot_reply(dp.slots[i]).status == .Ok
}


// Whether request `i` was answered as done, with what the UI thread hands over
@(private = "file")
handed :: proc(i: int) -> bool {
	return ok(i) && ipc.slot_data(dp.slots[i]) != nil
}


// Whether the requests were turned away as the user is asked something
@(private = "file")
turned_away :: proc(requests: ..int) -> bool {
	for i in requests {
		reply := ipc.slot_reply(dp.slots[i])
		if !strings.contains(reply.json, "asking the user") do return false
	}
	return true
}


// Lets go of the requests made, as their clients do once answered, freeing
// what the UI thread handed over as their connections' threads do
@(private = "file")
release_slots :: proc() {
	for &slot, i in dp.slots {
		if slot == nil do continue

		data := ipc.slot_data(slot)
		if data != nil {
			switch dp.cmds[i] {
			case "ls":
				ls_encode((^Ls_Data)(data))
			case "screenshot":
				sdl.DestroySurface((^sdl.Surface)(data))
			}
		}
		ipc.slot_release(slot)
		slot = nil
	}
}


// Drops the phase's requests still queued or under way
@(private = "file")
drop_requests :: proc() {
	ours := make([dynamic]^Control_Job, context.temp_allocator)

	sync.lock(&jobs.mutex)
	kept := 0
	for job in jobs.queue {
		if is_ours(job) {
			append(&ours, job)
		} else {
			jobs.queue[kept] = job
			kept += 1
		}
	}
	resize(&jobs.queue, kept)
	sync.unlock(&jobs.mutex)

	if jobs.active != nil && is_ours(jobs.active) {
		append(&ours, jobs.active)
	}
	for job in ours do job_done(job)
}


@(private = "file")
is_ours :: proc(job: ^Control_Job) -> bool {
	return slice.contains(dp.slots[:], job.slot)
}


// A request for the UI thread; the phase holds its slot as a client would
@(private = "file")
new_job :: proc(cmd: string) -> ^Control_Job {
	job := new(Control_Job)
	job.args.cmd = cmd
	job.start = time.tick_now()
	job.slot = ipc.slot_new()
	return job
}


// Queues a request as request `i`
@(private = "file")
send :: proc(i: int, job: ^Control_Job) {
	dp.slots[i] = job.slot
	dp.cmds[i] = job.args.cmd

	sync.guard(&jobs.mutex)
	append(&jobs.queue, job)
}


// Request `i` under way, as one begun before this frame
@(private = "file")
begin :: proc(i: int, job: ^Control_Job) {
	dp.slots[i] = job.slot
	dp.cmds[i] = job.args.cmd
	job.frame = g.frame
	jobs.active = job
}


// typo ctl click at the element's center
@(private = "file")
click_job :: proc(id: clay.ElementId) -> ^Control_Job {
	job := new_job("click")
	r, _ := element_rect(id)
	x, y := r.x + r.w / 2, r.y + r.h / 2
	a := virtual.arena_allocator(&job.arena)
	job.args.target = fmt.aprintf("%.1f,%.1f", x, y, allocator = a)
	return job
}


// typo ctl keys
@(private = "file")
keys_job :: proc(keys: []string) -> ^Control_Job {
	job := new_job("keys")
	job.args.keys = slice.clone(keys, virtual.arena_allocator(&job.arena))
	return job
}


// typo ctl ui Main: changes nothing
@(private = "file")
ui_job :: proc() -> ^Control_Job {
	job := new_job("ui")
	job.args.ids = slice.clone([]string{"Main"}, virtual.arena_allocator(&job.arena))
	return job
}


// A pane command (focus, move) on the pane
@(private = "file")
pane_job :: proc(cmd: string, pane: ^Pane) -> ^Control_Job {
	job := new_job(cmd)
	a := virtual.arena_allocator(&job.arena)
	job.args.pane = fmt.aprintf("p%d", pane.id, allocator = a)
	return job
}
