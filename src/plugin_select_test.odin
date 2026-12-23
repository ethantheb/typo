package editor

import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:testing"

import sdl "../vendor/sdl3"
import "plugins"

// Selecting in a plugin pane without a window (perf_plugin_select.odin has the
// mouse and the drawing): the text a selection copies, where a selection goes
// when a new tree lands, matching what is shown against a node's text, and
// which of the pane's text and its text area takes a key


@(private = "file")
copied: string // owned; what the last copy took


@(private = "file")
keep_copy :: proc(text: string) {
	delete(copied)
	copied = strings.clone(text)
}


// A tree of a scroll holding texts, each named by its id, beside a text area
@(private = "file")
texts_tree :: proc(texts: ..plugins.Node) -> ^plugins.Tree {
	t := fake_tree()
	a := virtual.arena_allocator(&t.arena)

	FIRST :: 3
	nodes := make([]plugins.Node, FIRST + len(texts), a)
	nodes[0] = {kind = .Column, id = "root", first = 1, count = 2}
	nodes[1] = {kind = .Scroll, id = "log", first = FIRST, count = i32(len(texts))}
	nodes[2] = {kind = .Textarea, id = "box"}
	for n, i in texts {
		nodes[FIRST + i] = n
		nodes[FIRST + i].id = strings.clone(n.id, a)
		nodes[FIRST + i].text = strings.clone(n.text, a)
	}
	t.nodes = nodes
	t.texts, t.places = plugins.find_texts(nodes, a)
	return t
}


@(private = "file")
text :: proc(id, s: string) -> plugins.Node {
	return {kind = .Text, id = id, text = s}
}


// What the view's selection would copy, or "" for none (temp)
@(private = "file")
selected_text :: proc(v: ^Plugin_View) -> string {
	from, to, ok := select_range(v)
	return ok ? text_between(v.tree, from, to) : ""
}


@(test)
test_plugin_text_carried :: proc(t: ^testing.T) {
	Case :: struct {
		old, new: string,
		at, want: int, // -1: another text
	}
	cases := []Case {
		{"same", "same", 2, 2},
		{"a reply", "a reply streams", 7, 7},      // more after it
		{"a reply", "Now, a reply", 2, 7},         // more before it
		{"one two three", "one 2 three", 10, 8},   // after a change
		{"one two three", "one 2 three", 6, 4},    // inside it
		{"one two three", "something else", 3, -1},
		{"", "new", 0, 0},
		{"xé", "xè", 3, 3},
		{"abcdeéxfghi", "abcdeèfghi", 7, 5}, // never inside a character
	}
	for c in cases {
		at, ok := text_carried(c.old, c.new, c.at)
		if c.want < 0 {
			testing.expectf(t, !ok, "%q in %q: %d", c.old, c.new, at)
			continue
		}
		testing.expectf(t, ok && at == c.want, "%q in %q: %d", c.old, c.new, at)
	}
}


// A text is shown broken, wrapped or cut: each of its lines finds its bytes
@(test)
test_plugin_shown_matches_text :: proc(t: ^testing.T) {
	Case :: struct {
		text, shown: string,
		cut_lines:   bool,
		at:          int, // a byte of what is shown
		want:        int, // of the text
		ended:       bool,
	}
	cases := []Case {
		{"abcdef gh", "abc\ndef gh", false, 4, 3, false},         // a word broken
		{"one two three", "one two\nthree", false, 8, 8, false},  // a wrap put in
		{"one two   three", "one two\nthree", false, 8, 10, false}, // its spaces dropped
		{"one two   three", "one two\nthree", false, 10, 12, false}, // past them
		{"one\ntwo", "one\ntwo", false, 4, 4, false},
		{"one two three", "one t…", false, 5, 5, false},
		{"one two three", "one t…", false, 8, 5, true},
		{"long line\nnext\nmore", "long\nnex\nmore", true, 5, 10, false},
		{"long line\nnext\nmore", "long\nnex\nmore", true, 9, 15, false},
		{"long line\n\nmore", "lo\n\nmore", true, 4, 11, false}, // an empty line
	}
	for c in cases {
		n := plugins.Node{text = c.text}
		mark := Text_Mark {
			node      = &n,
			shown     = c.shown,
			cut_lines = c.cut_lines,
		}
		at, ended := match_shown(&mark, c.at)
		ok := at == c.want && ended == c.ended
		testing.expectf(t, ok, "%q shown as %q: %d, %v", c.text, c.shown, at, ended)

		// Asked for an earlier place, it starts again
		first, _ := match_shown(&mark, 0)
		testing.expect_value(t, first, 0)
	}

	// The empty lines before a line, which draw nothing
	testing.expect_value(t, empty_lines("a\n\n\nb", 4), 2)
	testing.expect_value(t, empty_lines("a\nb", 2), 0)
	testing.expect_value(t, empty_lines("\nb", 1), 1)
}


@(test)
test_plugin_copied_text :: proc(t: ^testing.T) {
	code := plugins.Node{kind = .Code, id = "code", text = "if x:\n    y"}
	tree := texts_tree(text("a", "First one"), code, text("b", "Second"))
	defer plugins.tree_destroy(tree)

	whole := text_between(tree, {0, 0}, {2, 6})
	testing.expect_value(t, whole, "First one\n\nif x:\n    y\n\nSecond")
	testing.expect_value(t, text_between(tree, {0, 6}, {1, 5}), "one\n\nif x:")
	testing.expect_value(t, text_between(tree, {1, 6}, {1, 11}), "    y")

	// List items: their markers when more than the item is taken
	tree.texts[0].marker = "•"
	tree.texts[1].marker, tree.texts[1].level, tree.texts[1].before = "2.", 1, .Line
	tree.texts[2].marker, tree.texts[2].before = "☑", .Line
	items := text_between(tree, {0, 0}, {2, 6})
	testing.expect_value(t, items, "- First one\n  2. if x:\n    y\n- [x] Second")
	testing.expect_value(t, text_between(tree, {0, 0}, {0, 5}), "First")
	testing.expect_value(t, text_between(tree, {0, 6}, {2, 3}), "one\n  2. if x:\n    y\n- [x] Sec")
}


@(test)
test_plugin_copied_diff :: proc(t: ^testing.T) {
	lines := []plugins.Code_Line {
		{start = 0, end = 1},
		{start = 2, end = 3, mark = .Removed},
		{start = 4, end = 5, mark = .Added},
		{start = 6, end = 6, mark = .Gap},
		{start = 7, end = 8},
	}
	diff := plugins.Node {
		kind  = .Diff,
		id    = "diff",
		text  = "a\nb\nB\n\nz",
		lines = lines,
		more  = 3,
	}
	tree := texts_tree(text("a", "One"), diff)
	defer plugins.tree_destroy(tree)

	// Its lines alone as they are, without the gap; within more, with signs
	testing.expect_value(t, text_between(tree, {1, 0}, {1, 8}), "a\nb\nB\nz")
	all := text_between(tree, {0, 0}, {1, 8})
	testing.expect_value(t, all, "One\n\n a\n-b\n+B\n...\n z\n...")
	testing.expect_value(t, text_between(tree, {0, 0}, {1, 3}), "One\n\na\nb")
}


// A selection through new trees: kept while text comes after, before and
// inside it, moved in from texts that go, cleared when all of it has gone
@(test)
test_plugin_selection_follows_trees :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p := fake_plugin("follow")
	defer plugins.destroy(p)
	v := plugin_view_new("follow", "k")
	defer {
		plugin_view_destroy(v)
		free(v)
	}
	v.plugin = p

	plugin_view_set_tree(v, texts_tree(text("a", "First"), text("b", "Second"), text("c", "Third")))
	v.select.on = true
	v.select.anchor = {2, 3} // selected backward
	v.select.caret = {0, 2}
	testing.expect_value(t, selected_text(v), "rst\n\nSecond\n\nThi")

	// More below, and in its last text
	plugin_view_set_tree(
		v,
		texts_tree(
			text("a", "First"),
			text("b", "Second"),
			text("c", "Third grows"),
			text("d", "Fourth"),
		),
	)
	testing.expect_value(t, selected_text(v), "rst\n\nSecond\n\nThi")
	testing.expect(t, place_before(v.select.caret, v.select.anchor), "its direction is kept")

	// A text above it, and one whose id its place gave it is named anew
	plugin_view_set_tree(
		v,
		texts_tree(
			text("n", "New"),
			text("moved", "First"),
			text("b", "Second"),
			text("c", "Third grows"),
		),
	)
	testing.expect_value(t, selected_text(v), "rst\n\nSecond\n\nThi")

	// Its first text gone: from the next one still there
	plugin_view_set_tree(
		v,
		texts_tree(text("n", "New"), text("b", "Second"), text("c", "Third grows")),
	)
	testing.expect_value(t, selected_text(v), "Second\n\nThi")

	// Its last one changed into another
	plugin_view_set_tree(v, texts_tree(text("b", "Second"), text("c", "Nothing alike")))
	testing.expect_value(t, selected_text(v), "Second")

	// All gone
	plugin_view_set_tree(v, texts_tree(text("z", "Other")))
	testing.expect(t, !v.select.on)

	// And with no texts at all
	v.select.on = true
	v.select.caret = {0, 5}
	plugin_view_set_tree(v, texts_tree())
	testing.expect(t, !v.select.on)
}


// Copy, Select all and typing go to the pane's text or to its text area
@(test)
test_plugin_selection_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	defer {
		delete(copied)
		copied = ""
		plugin_copy_hook = nil
	}
	plugin_copy_hook = keep_copy
	saved := g.settings.bindings
	defer g.settings.bindings = saved
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	p := fake_plugin("keys")
	defer plugins.destroy(p)
	v := plugin_view_new("keys", "k")
	defer {
		plugin_view_destroy(v)
		free(v)
	}
	v.plugin = p
	plugin_view_set_tree(v, texts_tree(text("a", "First"), text("b", "Second")))
	areas_frame(nil, v)
	area := &v.areas["box"].area

	// The box has the keys and is empty: Select all and Copy are the pane's
	set_string(&v.typing, "box")
	testing.expect(t, chord(v, .A))
	testing.expect(t, chord(v, .C))
	testing.expect_value(t, copied, "First\n\nSecond")

	// It has text: Select all is the box's, Copy still the pane's
	text_area_set(area, "mine")
	testing.expect(t, !chord(v, .A))
	keep_copy("")
	testing.expect(t, chord(v, .C))
	testing.expect_value(t, copied, "First\n\nSecond")

	// Text selected in it: Copy is the box's, and the pane's selection goes
	area.sels[0] = {0, 4, -1}
	testing.expect(t, !chord(v, .C))
	select_follow_box(v)
	testing.expect(t, !v.select.on)
	testing.expect_value(t, v.box, "box")

	// The keys away from it: Select all is the pane's, text typed gives the box
	// the keys without replacing what it had selected
	set_string(&v.typing, "")
	testing.expect(t, chord(v, .A))
	event := text_event("x")
	testing.expect(t, !plugin_select_event(v, &event), "the box takes the text")
	testing.expect_value(t, v.typing, "box")
	testing.expect_value(t, area.sels[0].anchor, area.sels[0].head)

	// Esc lets go of the selection once no box has the keys
	set_string(&v.typing, "")
	esc := key_event(sdl.K_ESCAPE)
	testing.expect(t, plugin_select_event(v, &esc))
	testing.expect(t, !plugin_select_event(v, &esc))
}


@(private = "file")
chord :: proc(v: ^Plugin_View, key: sdl.Scancode) -> bool {
	event := scancode_event(key, sdl.KMOD_LCTRL)
	return plugin_select_event(v, &event)
}


// A button's copy: the text its node has for it, else what the node shows, by
// the user's own press only
@(test)
test_plugin_button_copy :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.control_input
	defer {
		delete(copied)
		copied = ""
		plugin_copy_hook = nil
		g.control_input = saved
	}
	plugin_copy_hook = keep_copy

	given := text("given", "shown")
	given.copy = "the *source*\x00"
	v := Plugin_View {
		tree = texts_tree(given, text("plain", "as shown")),
	}
	defer plugins.tree_destroy(v.tree)

	button := plugins.Node{kind = .Button, id = "copy", copies = "given"}
	g.control_input = true
	button_copy(&v, &button)
	testing.expect_value(t, copied, "")

	g.control_input = false
	button_copy(&v, &button)
	testing.expect_value(t, copied, "the *source*")

	button.copies = "plain"
	button_copy(&v, &button)
	testing.expect_value(t, copied, "as shown")

	// The scroll holding both, and a node that isn't there
	button.copies = "log"
	button_copy(&v, &button)
	testing.expect_value(t, copied, "shown\n\nas shown")
	button.copies = "gone"
	button_copy(&v, &button)
	testing.expect_value(t, copied, "shown\n\nas shown")
}
