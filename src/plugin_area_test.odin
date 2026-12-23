package editor

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "fuzzy"
import "plugins"

// A plugin pane's text area through its keys, with a plugin that has no
// thread (what the pane sends it read from its inbox): typing goes out to an
// on_change once a frame, Up and Down walk the history from the first and
// last rows and back to the draft, an edit ends the walk, `value` sets the
// text when it changes, and Enter or Esc press a button with that key while
// the box is empty


@(private = "file")
Area_Fixture :: struct {
	saved_host:    type_of(plugin_host),
	saved_open:    [dynamic]^Pane,
	saved_focused: ^Pane,
	plugin:        ^plugins.Plugin,
	view:          ^Plugin_View,
	pane:          ^Pane,
}


@(private = "file")
fixture_begin :: proc(f: ^Area_Fixture) {
	f.saved_host = plugin_host
	plugin_host = {}
	f.saved_open = g.panes.open
	g.panes.open = {}
	f.saved_focused = g.panes.focused

	f.plugin = fake_plugin("chat")
	append(&plugin_host.list, f.plugin)

	v := new(Plugin_View)
	v.plugin = f.plugin
	v.id = 3
	v.kind = strings.clone("chat")
	v.tree = chat_tree()
	f.view = v
	f.pane = panes_add_plugin(v)
	g.panes.focused = f.pane
	set_string(&v.typing, "box")
}


@(private = "file")
fixture_end :: proc(f: ^Area_Fixture) {
	g.panes.focused = f.saved_focused
	pane_close(f.pane, ask = false)
	delete(g.panes.open)
	g.panes.open = f.saved_open

	plugins.destroy(f.plugin)
	delete(plugin_host.list)
	delete(plugin_host.outs)
	plugin_host = f.saved_host
	fuzzy.destroy()
}


// A column holding a text area with a history and an on_change, and a
// button pressed by Enter
@(private = "file")
chat_tree :: proc() -> ^plugins.Tree {
	t := fake_tree()
	a := virtual.arena_allocator(&t.arena)
	history := make([]string, 2, a)
	history[0] = "first"
	history[1] = "second"

	nodes := make([]plugins.Node, 3, a)
	nodes[0] = {kind = .Column, id = "root", first = 1, count = 2}
	nodes[1] = {kind = .Textarea, id = "box", flags = {.Hears_Change}, history = history}
	nodes[2] = {kind = .Button, id = "ok", text = "Allow", key = .Enter}
	t.nodes = nodes
	return t
}


// The pane's text areas' part of a frame (the rest reads Clay's layout)
@(private = "file")
frame :: proc(f: ^Area_Fixture) {
	areas_frame(f.pane, f.view)
}


@(private = "file")
box_text :: proc(f: ^Area_Fixture) -> string {
	a, found := f.view.areas["box"]
	if !found do return "<no box>"
	return text_area_string(&a.area)
}


@(private = "file")
type_text :: proc(f: ^Area_Fixture, text: string) {
	event := text_event(text)
	_ = plugin_view_handle_event(f.pane, f.view, &event)
}


@(private = "file")
press :: proc(f: ^Area_Fixture, key: sdl.Keycode, mod: sdl.Keymod = {}) -> bool {
	event := key_event(key, mod)
	return plugin_view_handle_event(f.pane, f.view, &event)
}


// The UI events the pane sent its plugin since last asked, as
// "<event> <node> <value>" (temp)
@(private = "file")
sent :: proc(f: ^Area_Fixture) -> []string {
	p := f.plugin
	sync.guard(&p.mutex)

	out := make([dynamic]string, context.temp_allocator)
	kept := make([dynamic]plugins.Message, context.temp_allocator)
	for m in p.inbox {
		u, is_ui := m.(plugins.Msg_Ui)
		if !is_ui {
			append(&kept, m)
			continue
		}
		name := strings.to_lower(fmt.tprint(u.event), context.temp_allocator)
		line := strings.join({name, u.node, u.value}, " ", context.temp_allocator)
		append(&out, line)
		delete(u.node, runtime.heap_allocator())
		delete(u.value, runtime.heap_allocator())
	}
	clear(&p.inbox)
	append(&p.inbox, ..kept[:])
	return out[:]
}


@(private = "file")
expect_sent :: proc(t: ^testing.T, f: ^Area_Fixture, want: ..string, loc := #caller_location) {
	got := sent(f)
	same := len(got) == len(want)
	for line, i in got {
		same &&= line == want[i]
	}
	testing.expectf(t, same, "sent %v, want %v", got, want, loc = loc)
}


@(test)
test_plugin_area_typing_and_history :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)

	// Typing goes out once a frame, with the text so far
	frame(&f)
	expect_sent(t, &f)
	type_text(&f, "d")
	type_text(&f, "r")
	frame(&f)
	expect_sent(t, &f, "change box dr")
	frame(&f)
	expect_sent(t, &f)

	// Up on the only row walks back through the history, and stops at its start
	press(&f, sdl.K_UP)
	testing.expect_value(t, box_text(&f), "second")
	frame(&f)
	press(&f, sdl.K_UP)
	testing.expect_value(t, box_text(&f), "first")
	press(&f, sdl.K_UP)
	testing.expect_value(t, box_text(&f), "first")

	// Down walks forward, then back to the draft, then does nothing
	press(&f, sdl.K_DOWN)
	testing.expect_value(t, box_text(&f), "second")
	press(&f, sdl.K_DOWN)
	testing.expect_value(t, box_text(&f), "dr")
	press(&f, sdl.K_DOWN)
	testing.expect_value(t, box_text(&f), "dr")
	frame(&f)
	_ = sent(&f)

	// An edit to a recalled entry makes it the draft: Down leaves it
	press(&f, sdl.K_UP)
	frame(&f)
	type_text(&f, "!")
	frame(&f)
	press(&f, sdl.K_DOWN)
	testing.expect_value(t, box_text(&f), "second!")

	// Up on a lower row moves the caret up a row, not through the history
	press(&f, sdl.K_RETURN, sdl.KMOD_SHIFT)
	type_text(&f, "x")
	press(&f, sdl.K_UP)
	testing.expect_value(t, box_text(&f), "second!\nx")
	frame(&f)
	_ = sent(&f)

	// Enter submits what is typed and empties the box
	press(&f, sdl.K_RETURN)
	testing.expect_value(t, box_text(&f), "")
	frame(&f)
	expect_sent(t, &f, "submit box second!\nx", "change box ")
}


@(test)
test_plugin_area_value_and_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	box := &f.view.tree.nodes[1]

	// Enter with the box empty presses the Enter button; with text, it submits
	frame(&f)
	testing.expect(t, press(&f, sdl.K_RETURN))
	expect_sent(t, &f, "click ok ")
	type_text(&f, "hi")
	press(&f, sdl.K_RETURN)
	frame(&f)
	expect_sent(t, &f, "submit box hi", "change box ")

	// Without the keys in a text area, Enter presses it too
	set_string(&f.view.typing, "")
	testing.expect(t, press(&f, sdl.K_RETURN))
	expect_sent(t, &f, "click ok ")
	set_string(&f.view.typing, "box")

	// A disabled button isn't pressed: Enter submits the box as it does
	f.view.tree.nodes[2].flags += {.Disabled}
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f, "submit box ")
	f.view.tree.nodes[2].flags -= {.Disabled}

	// A value sets the text when it changes, and only then; the plugin set
	// it, so it doesn't hear it back as a change
	box.value = "/help "
	box.flags += {.Has_Value}
	frame(&f)
	testing.expect_value(t, box_text(&f), "/help ")
	expect_sent(t, &f)
	type_text(&f, "me")
	frame(&f)
	testing.expect_value(t, box_text(&f), "/help me")
	expect_sent(t, &f, "change box /help me")
	box.value = "/review "
	frame(&f)
	testing.expect_value(t, box_text(&f), "/review ")

	// With text in the box, Esc leaves it rather than pressing anything
	f.view.tree.nodes[2].key = .Escape
	press(&f, sdl.K_ESCAPE)
	testing.expect_value(t, f.view.typing, "")
	_ = sent(&f)
	testing.expect(t, press(&f, sdl.K_ESCAPE))
	expect_sent(t, &f, "click ok ")

	// Typing doesn't go out without an on_change
	box.flags -= {.Hears_Change}
	set_string(&f.view.typing, "box")
	type_text(&f, "x")
	frame(&f)
	expect_sent(t, &f)
}


// The choices a slash lists, by the box's text and keys: filtered as typed,
// Down and Enter put one in the box (Tab too), Esc hides them until the text
// changes, a choice typed whole is sent by Enter, and any other text has none
@(test)
test_plugin_area_choices :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	box := &f.view.tree.nodes[1]
	options := [?]plugins.Option {
		{value = "compact", label = "/compact"},
		{value = "context", label = "/context"},
		{value = "review", label = "/review"},
	}
	box.options = options[:]
	box.trigger = "/"
	box.flags += {.Has_Choices}
	box.flags -= {.Hears_Change}
	a := f.view.areas["box"]
	if a == nil {
		frame(&f)
		a = f.view.areas["box"]
	}

	// Nothing until the slash; Up and Down keep their meaning
	testing.expect(t, !choices_listed(box, a))
	type_text(&f, "/")
	frame(&f)
	testing.expect(t, choices_listed(box, a))
	testing.expect_value(t, len(a.choices.matches), 3)

	// Filtered, the second taken with Down and Enter
	type_text(&f, "co")
	frame(&f)
	testing.expect_value(t, len(a.choices.matches), 2)
	press(&f, sdl.K_DOWN)
	testing.expect(t, press(&f, sdl.K_RETURN))
	testing.expect_value(t, box_text(&f), "/context ")
	expect_sent(t, &f)
	frame(&f)
	testing.expect(t, !choices_listed(box, a))

	// Enter then sends the box
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f, "submit box /context ")

	// Typed whole, Enter sends it; Esc hides the list, not the box's keys
	type_text(&f, "/review")
	press(&f, sdl.K_ESCAPE)
	testing.expect_value(t, f.view.typing, "box")
	testing.expect(t, !choices_listed(box, a))
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f, "submit box /review")
	type_text(&f, "/review")
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f, "submit box /review")
}


// A popup's filtered list: it takes the keys as it shows, Enter submits the
// choice (its value, not what was typed), Esc asks the plugin to close it, and
// the box that had the keys gets them back
@(test)
test_plugin_popup_list :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	v := f.view
	frame(&f)

	options := [?]plugins.Option {
		{value = "s1", label = "Fix the parser"},
		{value = "s2", label = "Write the docs"},
	}
	plugin_view_set_tree(v, popup_tree(options[:]))
	frame(&f)
	set_string(&v.typed_before, v.typing)
	set_string(&v.typing, "filter")
	testing.expect(t, plugin_popup_showing() == f.pane.visible)

	type_text(&f, "docs")
	testing.expect(t, press(&f, sdl.K_RETURN))
	expect_sent(t, &f, "submit filter s2")
	testing.expect(t, press(&f, sdl.K_ESCAPE))
	expect_sent(t, &f, "close popup ")

	// Nothing matches: Enter does nothing
	type_text(&f, "zzz")
	testing.expect(t, press(&f, sdl.K_RETURN))
	expect_sent(t, &f)

	plugin_view_set_tree(v, chat_tree())
	testing.expect_value(t, v.typing, "box")
}


// The chat with a popup over it holding a filtered list
@(private = "file")
popup_tree :: proc(options: []plugins.Option) -> ^plugins.Tree {
	t := fake_tree()
	nodes := make([]plugins.Node, 4, virtual.arena_allocator(&t.arena))
	nodes[0] = {kind = .Column, id = "root", first = 1, count = 2}
	nodes[1] = {kind = .Textarea, id = "box"}
	nodes[2] = {kind = .Popup, id = "popup", first = 3, count = 1}
	nodes[3] = {kind = .Textarea, id = "filter", flags = {.Has_Choices}, options = options}
	t.nodes = nodes
	return t
}


// The same value can be set again once the plugin stopped giving it (a queued
// message edited twice)
@(test)
test_plugin_area_value_again :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	box := &f.view.tree.nodes[1]

	box.value = "later"
	box.flags += {.Has_Value}
	frame(&f)
	press(&f, sdl.K_RETURN)
	testing.expect_value(t, box_text(&f), "")

	box.value = ""
	box.flags -= {.Has_Value}
	frame(&f)
	testing.expect_value(t, box_text(&f), "")
	box.value = "later"
	box.flags += {.Has_Value}
	frame(&f)
	testing.expect_value(t, box_text(&f), "later")
}


// A message sent with a double Enter, or a held one, doesn't answer the prompt
// that comes up: a decision's button takes no key as it shows, nor just after
// typing; a held key presses no button at all. The user's Enter after that does
@(test)
test_plugin_decision_takes_no_stray_enter :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Area_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	v := f.view

	// Sent with Enter, the prompt shows at once, and Enter again
	v.tree.nodes[2].flags += {.Disabled}
	frame(&f)
	type_text(&f, "hi")
	press(&f, sdl.K_RETURN)
	prompt := chat_tree()
	prompt.nodes[2].flags += {.Decision}
	plugin_view_set_tree(v, prompt)
	frame(&f)
	_ = sent(&f)
	testing.expect(t, press(&f, sdl.K_RETURN), "the key wasn't taken")
	expect_sent(t, &f)

	// Nothing typed lately, but it shows only now
	v.typed = time.tick_add(time.tick_now(), -time.Second)
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f)

	// Shown a while, but typed into just now
	v.asked = v.typed
	v.typed = time.tick_now()
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f)

	// Rested, but the key is held
	v.typed = v.asked
	held := key_event(sdl.K_RETURN)
	held.key.repeat = true
	testing.expect(t, plugin_view_handle_event(f.pane, v, &held))
	expect_sent(t, &f)

	// The same tree again isn't a new question; the user's Enter answers it
	again := chat_tree()
	again.nodes[2].flags += {.Decision}
	plugin_view_set_tree(v, again)
	press(&f, sdl.K_RETURN)
	expect_sent(t, &f, "click ok ")

	// A held key presses no other button either
	v.tree.nodes[2].flags -= {.Decision}
	_ = plugin_view_handle_event(f.pane, v, &held)
	expect_sent(t, &f)
}


// A text's max_lines: the lines as wrapped at the room, the last cut with "…"
// when more follow (without a font, a character is half the size wide)
@(test)
test_plugin_text_clamp_lines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SIZE :: 10 // 5 wide a character, so 10 characters in 50

	text := "one two three four five six"
	testing.expect_value(t, clamp_lines(text, 55, SIZE, .Body, 3), text)

	two := clamp_lines(text, 50, SIZE, .Body, 2)
	first, _, last := strings.partition(two, "\n")
	testing.expect_value(t, first, "one two")
	testing.expectf(t, strings.has_prefix(last, "three"), "last line %q", last)
	testing.expectf(t, strings.has_suffix(last, "…"), "last line %q", last)
	testing.expect(t, clay_text_width(last, .Body, SIZE) <= 50)

	// A line break counts as a line; the last shown is marked though it fits
	testing.expect_value(t, clamp_lines("a\nb\nc", 50, SIZE, .Body, 2), "a\nb…")
	testing.expect_value(t, clamp_lines("a\nb", 50, SIZE, .Body, 2), "a\nb")

	// Clay takes the space after a word along when it wraps: three lines here,
	// though two words would fit one
	cut := clamp_lines("aaa bbb ccc d", 35, SIZE, .Body, 2)
	testing.expect_value(t, cut, "aaa\nbbb cc…")
}
