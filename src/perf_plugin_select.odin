package editor

// Perf phases for selecting in a plugin's pane (plugin_select.odin), as the
// Agent pane is laid out: a conversation of Markdown, plain text, code and a
// diff in a scroll above a text area. The mouse drags across them, words and
// lines are selected, the selection extended, scrolled past an edge, copied,
// kept while the plugin streams more in; links, buttons, the menu and the text
// area work beside it. Then a long conversation, all of it selected and drawn
// while it scrolls, and dragged in. With TYPO_PERF_SHOTS set, pictures of a
// selection in a dark and a light theme are written there

import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "plugins"


@(private = "file")
MIXED :: `
local source = "## The plan\n\nSome **bold** words and a [link](https://example.com/sel) " ..
	"with ` + "`code`" + ` in them, long enough to wrap onto more than one line of a pane, as " ..
	"an answer does when it says at some length what was done and why.\n\n" ..
	"- first item\n- second item\n  1. nested one\n\nAfter the list."

typo.ui.register_pane("mixed", {
	title = "Mixed",
	render = function(view)
		local state = view.state
		local log = {}
		if state.more then log[1] = ui.text("a notice above") end

		log[#log + 1] = ui.markdown(source, { id = "md", copy = true })
		log[#log + 1] = ui.column({ id = "user", padding = 8, radius = 6, border = "border",
			copy = "the user's own words" }, { ui.text("A user message in plain text") })
		log[#log + 1] = ui.code("def alpha():\n    return 1\n\nprint(alpha())",
			{ id = "py", lang = "python" })
		log[#log + 1] = ui.diff({ id = "diff", old = "a\nb\nc\n", new = "a\nB\nc\n" })
		log[#log + 1] = ui.row({ gap = 6 }, {
			ui.button({ id = "copy", label = "Copy message", copies = "md" }),
			ui.button({ id = "more", label = "More", on_click = function()
				state.more = 0
				local function grow()
					state.more = state.more + 1
					view:update()
					if state.more < 20 then typo.after(10, grow) end
				end
				grow()
			end }),
		})
		for i = 1, 40 do log[#log + 1] = ui.text("filler " .. i .. " of the conversation") end
		log[#log + 1] = ui.text("reply" .. string.rep(" word", state.more or 0), { id = "reply" })

		return ui.column({ width = "grow", height = "grow" }, {
			ui.scroll({ id = "log", gap = 8, padding = 12, follow = true }, log),
			ui.text("a status line", { style = "small" }),
			ui.textarea({ id = "input", focus = true }),
		})
	end,
})
typo.ui.open_pane("mixed", { focus = true })
`

@(private = "file")
SOURCE_START :: "## The plan\n\nSome **bold** words and a [link](https://example.com/sel) with"

@(private = "file")
SOURCE_END :: "- first item\n- second item\n  1. nested one\n\nAfter the list."

@(private = "file")
PARAGRAPH :: "Some bold words and a link with code in them, long enough to wrap onto more " +
	"than one line of a pane, as an answer does when it says at some length what was done and why."

// From "bold" to the code's second line
@(private = "file")
MIXED_COPY :: "bold words and a link with code in them, long enough to wrap onto more " +
	"than one line of a pane, as an answer does when it says at some length what was done and " +
	"why.\n\n- first item\n- second item\n  1. nested one\n\nAfter the list." +
	"\n\nA user message in plain text\n\ndef alpha():\n    return 1"

@(private = "file")
mixed: struct {
	plugin:   ^plugins.Plugin,
	step:     int,
	since:    int,    // the frame the step began
	copied:   string, // owned; what the last Copy took, or ""
	followed: string, // owned; the link followed, or ""
	plain:    [][4]u8,   // owned; a line's picture before it was selected
	scroll:   f32,    // the scroll's place before a drag past its edge
	theme:    gfx.Theme, // before the pictures
	mouse:    [2]f32,
}


phase_plugin_select :: proc(p: ^Perf, frame: int) -> bool {
	m := &mixed
	if frame == 0 {
		m^ = {}
		m.mouse = g.mouse_pos
		m.theme = gfx.theme
		m.plugin = plugins.start_source("mixed", MIXED)
		append(&plugin_host.list, m.plugin)
		plugin_copy_hook = record_mixed_copy
		plugin_link_hook = record_mixed_link
		return false
	}

	// Its pane, laid out
	v := plugin_view_of(m.plugin)
	if v == nil || v.tree == nil || len(v.frags) == 0 {
		if frame < 600 do return false

		check(p, "the pane opens with its texts gathered", false)
		mixed_stop()
		return true
	}

	// A step's frames, its presses let go of after a frame
	if m.step == 0 && m.since == 0 {
		m.since = frame
	}
	since := frame - m.since
	if !mixed_step(p, v, since) do return false

	m.step += 1
	m.since = frame + 1
	if m.step <= MIXED_LAST do return false
	mixed_stop()
	return true
}


@(private = "file")
MIXED_LAST :: 17


// A step's frame `since` it began; whether the step is over
@(private = "file")
mixed_step :: proc(p: ^Perf, v: ^Plugin_View, since: int) -> bool {
	m := &mixed

	switch m.step {
	case 0:
		// At the conversation's start, the panes at rest
		scroll := clay.GetScrollContainerData(node_id(v, "log"))
		if scroll.found do scroll.scrollPosition.y = 0
		return since > 30 && !g.animating

	case 1: // a drag across a paragraph, a list, a message and code
		bold := text_spot(v, "bold")
		row := gfx.Rect{bold.x + 4, bold.y - 9, 60, 18}
		switch since {
		case 0: want_frame(p, row)
		case 1:
			m.plain = clone_picture(p.read_back)
			press_at(bold)
		case 3: g.mouse_pos = text_spot(v, "second item", 6)
		case 5: g.mouse_pos = text_spot(v, "return 1", 8)
		case 7: g.mouse_down = false
		case 8: want_frame(p, row)
		case 9:
			check(p, "a press in the text takes the keys from the box", v.typing == "")
			check(p, "the selection is drawn", picture_differs(m.plain, p.read_back))
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "Copy takes the text dragged across", mixed_copied(MIXED_COPY))
			return true
		}

	case 2: // pictures of it
		if shots_dir() == "" do return true
		return mixed_shots(p, v, since)

	case 3: // a word, a line; Shift+press extends
		switch since {
		case 0: press_at(text_spot(v, "enough", 2), clicks = 2)
		case 1: g.mouse_down = false
		case 2:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "a double press selects a word", mixed_copied("enough"))
			press_at(text_spot(v, "enough", 2), clicks = 3)
		case 3: g.mouse_down = false
		case 4:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "a triple press selects a paragraph", mixed_copied(PARAGRAPH))
			press_at(text_spot(v, "After"))
		case 5: g.mouse_down = false
		case 6:
			sdl.SetModState(sdl.KMOD_LSHIFT)
			press_at(text_spot(v, "A user", 6))
		case 7:
			sdl.SetModState({})
			g.mouse_down = false
		case 8:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			extended := mixed_copied("After the list.\n\nA user")
			check(p, "Shift and a press extend the selection", extended)
			return true
		}

	case 4: // a drag backward out of a code block, over the diff's sides
		switch since {
		case 0: press_at(text_spot(v, "return 1", 6))
		case 2: g.mouse_pos = text_spot(v, "plain text", 6)
		case 4: g.mouse_down = false
		case 5:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			back := mixed_copied("text\n\ndef alpha():\n    return")
			check(p, "a drag backward selects as one forward", back)

			press_at(text_spot(v, "print", 0))
		case 7: g.mouse_pos = text_spot(v, "filler 1 ", 6)
		case 8: g.mouse_down = false
		case 9:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			whole := mixed_copied("print(alpha())\n\n a\n-b\n+B\n c\n\nfiller")
			check(p, "a diff within a selection is copied with its signs", whole)
			want_frame(p, diff_line(v))
		case 10:
			delete(m.plain)
			m.plain = clone_picture(p.read_back)
			perf_press(sdl.K_ESCAPE)
		case 11: want_frame(p, diff_line(v))
		case 12:
			drawn := picture_differs(m.plain, p.read_back)
			check(p, "a changed line of a diff is drawn selected", drawn)
			return true
		}

	case 5: // Select all, and Esc
		switch since {
		case 0:
			perf_press_chord(.A, sdl.KMOD_CTRL)
			perf_press_chord(.C, sdl.KMOD_CTRL)
			all := strings.has_prefix(m.copied, "The plan\n\nSome bold")
			all &&= strings.has_suffix(m.copied, "filler 40 of the conversation\n\nreply")
			all &&= !strings.contains(m.copied, "Copy message")
			check(p, "Select all takes the conversation and nothing else", all)
		case 2:
			perf_press(sdl.K_ESCAPE)
			_, _, selected := select_range(v)
			check(p, "Esc lets go of the selection", !selected)
			return true
		}

	case 6: // a link: dragged from, then clicked
		switch since {
		case 0: press_at(text_spot(v, "link"))
		case 2: g.mouse_pos = text_spot(v, "with", 4)
		case 3: g.mouse_down = false
		case 5:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "a drag from a link selects it", mixed_copied("link with"))
			check(p, "a drag from a link doesn't follow it", m.followed == "")
			press_at(text_spot(v, "link", 2))
		case 7:
			check(p, "a link held isn't followed yet", m.followed == "")
			g.mouse_down = false
		case 9:
			followed := m.followed == "https://example.com/sel"
			check(p, "a link is followed once let go of", followed)
			return true
		}

	case 7: // buttons keep the selection; Copy message is the user's to press
		switch since {
		case 0: press_at(text_spot(v, "bold", 1), clicks = 2)
		case 1: g.mouse_down = false
		case 2:
			g.control_input = true
			press_element(v, "copy")
		case 3: g.mouse_down = false
		case 4:
			check(p, "typo ctl's press copies no message", m.copied == "")
			press_element(v, "copy")
		case 5: g.mouse_down = false
		case 6:
			check(p, "a button copies its message's source", mixed_copied_source())
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "a button's press keeps the selection", mixed_copied("bold"))
			return true
		}

	case 8: // the menu over a message
		switch since {
		case 0:
			g.mouse_pos = text_spot(v, "bold")
			g.right_pressed = true
		case 2:
			check(p, "a right-click opens the menu with Copy message", g.menu.count == 4)
			g.control_input = true
			choose_menu_item(3)
		case 4:
			check(p, "typo ctl doesn't choose Copy message", m.copied == "" && g.menu.open)
			choose_menu_item(3)
		case 6:
			check(p, "Copy message copies its source", mixed_copied_source())
			g.mouse_pos = text_spot(v, "A user")
			g.right_pressed = true
		case 8: choose_menu_item(3)
		case 10:
			given := mixed_copied("the user's own words")
			check(p, "a message is copied as its plugin gave it", given)
			g.mouse_pos = text_spot(v, "filler 2 ")
			g.right_pressed = true
		case 12:
			check(p, "text of no message has no Copy message", g.menu.count == 2)
			choose_menu_item(1)
		case 14:
			g.mouse_pos = text_spot(v, "filler 2 ")
			g.right_pressed = true
		case 16:
			g.control_input = true
			choose_menu_item(0)
		case 18:
			check(p, "typo ctl doesn't choose Copy", m.copied == "" && g.menu.open)
			choose_menu_item(0)
		case 20:
			all := strings.has_prefix(m.copied, "The plan")
			check(p, "the menu selects all and copies", all)
			return true
		}

	case 9: // typing goes to the box after a press in the text
		switch since {
		case 0: press_at(text_spot(v, "bold", 1), clicks = 2)
		case 1: g.mouse_down = false
		case 2:
			perf_type("hi")
			check(p, "text typed after a press goes to the box", mixed_box(v) == "hi")
			perf_press_chord(.C, sdl.KMOD_CTRL)
			kept := mixed_copied("bold")
			check(p, "Copy takes the text while the box has no selection", kept)
			perf_press_chord(.A, sdl.KMOD_CTRL)
		case 4:
			_, _, selected := select_range(v)
			a := v.areas["input"]
			boxed := a != nil && a.area.sels[0].anchor != a.area.sels[0].head
			check(p, "Select all takes the box's text while it has some", boxed && !selected)
			perf_press(sdl.K_BACKSPACE)
		case 6:
			check(p, "the box is empty again", mixed_box(v) == "")
			perf_press_chord(.A, sdl.KMOD_CTRL)
			perf_press_chord(.C, sdl.KMOD_CTRL)
			all := strings.has_prefix(m.copied, "The plan")
			check(p, "with the box empty, Select all takes the conversation", all)
			return true
		}

	case 10: // past the scroll's bottom edge
		box, _ := element_rect(node_id(v, "log"))
		scroll := clay.GetScrollContainerData(node_id(v, "log"))
		switch since {
		case 0:
			m.scroll = scroll.scrollPosition.y
			press_at(text_spot(v, "bold"))
		case 2: g.mouse_pos = {box.x + 60, box.y + box.h + 40}
		}
		if since < 4 do return false

		// As far as it takes, a frame's scroll being by its time
		moved := scroll.scrollPosition.y < m.scroll - 100
		if g.mouse_down {
			if !moved && since < 600 {
				return false
			}

			check(p, "a drag past the bottom edge scrolls down", moved)
			g.mouse_down = false
			return false
		}
		perf_press_chord(.C, sdl.KMOD_CTRL)
		far := strings.has_prefix(m.copied, "bold words")
		far &&= strings.contains(m.copied, "filler 3 of the conversation")
		far &&= !strings.contains(m.copied, "a status line")
		check(p, "it selects as far as it scrolled", far)
		return true

	case 11: // and its top edge
		box, _ := element_rect(node_id(v, "log"))
		scroll := clay.GetScrollContainerData(node_id(v, "log"))
		switch since {
		case 0:
			m.scroll = scroll.scrollPosition.y
			press_at({box.x + 60, box.y + box.h / 2})
		case 2: g.mouse_pos = {box.x + 20, box.y - 40}
		}
		if since < 4 do return false

		if g.mouse_down {
			moved := scroll.scrollPosition.y > m.scroll + 50
			if !moved && since < 600 {
				return false
			}

			check(p, "a drag past the top edge scrolls up", moved)
			g.mouse_down = false
			return false
		}

		// Back at the start, laid out there
		if scroll.scrollPosition.y == 0 do return true
		scroll.scrollPosition.y = 0
		return false

	case 12: // more streams in, below and above it
		switch since {
		case 0: press_at(text_spot(v, "first"))
		case 1: g.mouse_pos = text_spot(v, "A user", 6)
		case 2: g.mouse_down = false
		case 3: press_element(v, "more")
		case 4: g.mouse_down = false
		}
		if since < 10 do return false
		if !mixed_grown(v) && since < 600 {
			return false
		}

		check(p, "the conversation grew", mixed_grown(v))
		perf_press_chord(.C, sdl.KMOD_CTRL)
		list :: "first item\n- second item\n  1. nested one\n\nAfter the list.\n\nA user"
		held := mixed_copied("- " + list)
		check(p, "the selection stays on its text while more streams in", held)
		return true

	case 13: // the text area's press takes the selection's place
		switch since {
		case 0: press_element(v, "input")
		case 1: g.mouse_down = false
		case 2:
			_, _, selected := select_range(v)
			let_go := !selected && v.typing == "input"
			check(p, "a press in the box lets go of the selection", let_go)
			return true
		}

	case 14: // a press beside a line's end, and one below the last line
		switch since {
		case 0: press_at(text_spot(v, "After the list", 14) + {150, 0})
		case 2: g.mouse_pos = text_spot(v, "After")
		case 3: g.mouse_down = false
		case 4:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			check(p, "a press right of a line is at its end", mixed_copied("After the list."))
			return true
		}

	case 15: // the cursor over the text
		switch since {
		case 0: g.mouse_pos = text_spot(v, "bold", 2)
		case 2:
			check(p, "text shows the I-beam", current_cursor == .TEXT)
			g.mouse_pos = text_spot(v, "link", 2)
		case 4:
			check(p, "a link shows the hand", current_cursor == .POINTER)
			r, _ := element_rect(node_id(v, "copy"))
			g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
		case 6:
			check(p, "a button shows the arrow", current_cursor == .DEFAULT)
			return true
		}

	case 16: // Shift in the code: words by a double press dragged
		switch since {
		case 0: press_at(text_spot(v, "alpha():", 2), clicks = 2)
		case 2: g.mouse_pos = text_spot(v, "print(", 2)
		case 3: g.mouse_down = false
		case 4:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			words := mixed_copied("alpha():\n    return 1\n\nprint")
			check(p, "a drag after a double press takes whole words", words)
			return true
		}

	case MIXED_LAST: // the scroll bar's press is its own
		box, _ := element_rect(node_id(v, "log"))
		switch since {
		case 0: press_at({box.x + box.w - 4, box.y + box.h / 2})
		case 1: g.mouse_down = false
		case 3:
			perf_press_chord(.C, sdl.KMOD_CTRL)
			kept := mixed_copied("alpha():\n    return 1\n\nprint")
			check(p, "a press on the scroll bar keeps the selection", kept)
			return true
		}
	}
	return false
}


// Pictures of the pane with its selection in a dark and a light theme, and
// back; whether that is done
@(private = "file")
mixed_shots :: proc(p: ^Perf, v: ^Plugin_View, since: int) -> bool {
	area := gfx.Rect{0, 0, f32(g.window_w), f32(g.window_h)}
	switch since {
	case 0:
		// On through the diff
		for _, i in v.tree.texts {
			n := text_node(v.tree, i)
			if n.id == "diff" do v.select.caret = {i, plugins.text_end(n)}
		}
		gfx.theme = gfx.theme_by_name("typo-dark")
	case 20: want_frame(p, area)
	case 21:
		save_shot(p, "select_dark")
		gfx.theme = gfx.theme_by_name("typo-light")
	case 41: want_frame(p, area)
	case 42:
		save_shot(p, "select_light")
		gfx.theme = mixed.theme
	case 60: return true
	}
	return false
}


// Where a text drawn last frame shows byte `skip` of `needle`, from what was
// gathered of it: a little into the character there
@(private = "file")
text_spot :: proc(v: ^Plugin_View, needle: string, skip := 0) -> [2]f32 {
	for f in v.frags {
		text := text_node(v.tree, f.text).text
		found := strings.index(text[f.start:f.end], needle)
		if found < 0 {
			// Its pieces are apart where its style changes: the one it starts in
			whole := strings.index(text, needle)
			if whole < 0 || whole + skip < f.start || whole + skip > f.end {
				continue
			}
			found = whole - f.start
		}

		ts := &gfx.text_system
		at := found + skip
		x := gfx.text_caret_x(ts, f.font, f.size, text[f.start:f.end], at)
		return {f.rect.x + x + 0.5, f.rect.y + f.rect.h / 2}
	}
	return {-1, -1}
}


// The place of the diff's added line's one character
@(private = "file")
diff_line :: proc(v: ^Plugin_View) -> gfx.Rect {
	for f in v.frags {
		n := text_node(v.tree, f.text)
		if n.id == "diff" && n.text[f.start:f.end] == "B" {
			return f.rect
		}
	}
	return {}
}


@(private = "file")
press_at :: proc(pos: [2]f32, clicks := 1) {
	g.mouse_pos = pos
	g.mouse_pressed = true
	g.mouse_down = true
	g.mouse_clicks = clicks
}


@(private = "file")
press_element :: proc(v: ^Plugin_View, id: string) {
	r, _ := element_rect(node_id(v, id))
	press_at({r.x + r.w / 2, r.y + r.h / 2})
}


@(private = "file")
choose_menu_item :: proc(i: u32) {
	g.mouse_clicks = 1
	_ = click_element(clay.ID("MenuItem", i))
}


// Whether the last Copy took this; what it took is then forgotten
@(private = "file")
mixed_copied :: proc(want: string) -> bool {
	ok := mixed.copied == want
	if !ok do report_copy(want, mixed.copied)
	record_mixed_copy("")
	return ok
}


@(private = "file")
report_copy :: proc(want, got: string) {
	sdl.Log("want %.*s", i32(len(want)), raw_data(want))
	sdl.Log("copied %.*s", i32(min(len(got), 300)), raw_data(got))
}


@(private = "file")
mixed_copied_source :: proc() -> bool {
	ok := strings.has_prefix(mixed.copied, SOURCE_START)
	ok &&= strings.has_suffix(mixed.copied, SOURCE_END)
	record_mixed_copy("")
	return ok
}


@(private = "file")
record_mixed_copy :: proc(text: string) {
	delete(mixed.copied)
	mixed.copied = strings.clone(text)
}


@(private = "file")
record_mixed_link :: proc(url: string) {
	delete(mixed.followed)
	mixed.followed = strings.clone(url)
}


@(private = "file")
mixed_box :: proc(v: ^Plugin_View) -> string {
	a := v.areas["input"]
	return a != nil ? text_area_string(&a.area) : ""
}


// Whether all that streams in is there
@(private = "file")
mixed_grown :: proc(v: ^Plugin_View) -> bool {
	for n in v.tree.nodes {
		if n.id == "reply" {
			return strings.count(n.text, " word") >= 20
		}
	}
	return false
}


@(private = "file")
clone_picture :: proc(pixels: [][4]u8) -> [][4]u8 {
	out := make([][4]u8, len(pixels))
	copy(out, pixels)
	return out
}


// Whether most of two pictures of one place differ
@(private = "file")
picture_differs :: proc(a, b: [][4]u8) -> bool {
	if len(a) != len(b) || len(a) == 0 {
		return false
	}

	differ := 0
	for i in 0 ..< len(a) {
		if a[i] != b[i] do differ += 1
	}
	return differ > len(a) / 3
}


@(private = "file")
mixed_stop :: proc() {
	plugin_stop(mixed.plugin)
	plugin_copy_hook = nil
	plugin_link_hook = nil
	sdl.SetModState({})
	g.mouse_pos = mixed.mouse
	g.mouse_down = false
	gfx.theme = mixed.theme
	delete(mixed.copied)
	delete(mixed.followed)
	delete(mixed.plain)
	mixed = {}
}


// --- A long conversation -----------------------------------------------------------

// As much as a tree holds, about: answers with styled text, lists and code
@(private = "file")
LONG :: `
typo.ui.register_pane("long", {
	title = "Long",
	render = function(view)
		local log = {}
		for i = 1, 130 do
			log[#log + 1] = ui.markdown("Answer " .. i .. " with **bold**, ` + "`code`" + ` and " ..
				"[a link](https://example.com), and then enough words after them that it wraps " ..
				"onto a second line of its pane.\n\n- one\n- two\n\n` + "```" + `python\n" ..
				"x = " .. i .. "\nprint(x)\n` + "```" + `", { id = "m" .. i, copy = true })
		end
		return ui.column({ width = "grow", height = "grow" }, {
			ui.scroll({ id = "log", gap = 8, padding = 12 }, log),
		})
	end,
})
typo.ui.open_pane("long", { focus = true })
`

@(private = "file")
LONG_FRAMES :: 90

@(private = "file")
long: struct {
	plugin:   ^plugins.Plugin,
	shown_at: int,
	mouse:    [2]f32,
	copied:   int, // bytes the Copy took
}


// All of it selected and drawn while it scrolls, then a drag held past its
// edge: each frame finds the pointer's place, scrolls and draws
phase_plugin_select_long :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		long = {}
		long.mouse = g.mouse_pos
		long.plugin = plugins.start_source("long", LONG)
		append(&plugin_host.list, long.plugin)
		plugin_copy_hook = record_long_copy
		return false
	}

	v := plugin_view_of(long.plugin)
	if long.shown_at == 0 {
		if v != nil && len(v.frags) > 0 {
			long.shown_at = frame
			return false
		}
		if frame < 600 do return false

		check(p, "the long conversation opens", false)
		long_stop()
		return true
	}

	since := frame - long.shown_at
	scroll := clay.GetScrollContainerData(node_id(v, "log"))
	box, _ := element_rect(node_id(v, "log"))
	switch {
	case since == 1:
		check(p, "it holds a long conversation", len(v.tree.nodes) > 1_000)
		perf_press_chord(.A, sdl.KMOD_CTRL)
	case since < LONG_FRAMES:
		if scroll.found do scroll.scrollPosition.y = -f32(since) * 60
	case since == LONG_FRAMES:
		check(p, "only the texts in view are gathered", len(v.frags) < 400)
		perf_press_chord(.C, sdl.KMOD_CTRL)
		check(p, "Copy takes all of it", long.copied > 130 * 120)
		press_at({box.x + 60, box.y + box.h / 2})
	case since == LONG_FRAMES + 2:
		g.mouse_pos = {box.x + 60, box.y + box.h + 60}
	case since >= 2 * LONG_FRAMES:
		// As far as it takes, a frame's scroll being by its time
		from, to, ok := select_range(v)
		far := ok && to.text > from.text + 20
		if !far && since < 900 {
			return false
		}

		check(p, "the drag selected as it scrolled", far)
		long_stop()
		return true
	}
	return false
}


@(private = "file")
record_long_copy :: proc(text: string) {
	long.copied = len(text)
}


@(private = "file")
long_stop :: proc() {
	plugin_stop(long.plugin)
	plugin_copy_hook = nil
	g.mouse_pos = long.mouse
	g.mouse_down = false
	long = {}
}
