package editor

// Selecting and copying a plugin pane's text, as on a web page: one selection
// a pane, across texts, styled texts, code and diffs in reading order
// (plugins.Tree's `texts`), from anywhere to anywhere. A drag selects, a
// double press words, a triple lines, Shift+press extends; a drag past a
// scroll's edge scrolls it. A selection begun in a scroll stays in it (the
// conversation, not the controls beside it). A place is a text of the tree and
// a byte in it, moved to the new tree when one lands (`select_follow`), so the
// selection stays on its text while a reply streams in.
//
// Keys: Copy takes the text area's own selection, else the pane's; Select all
// takes the scroll's whole text while no text area has the keys or the one
// that has them is empty; text typed after a press in the conversation goes to
// the box that had the keys. Where the texts are and what is drawn:
// plugin_select_draw.odin

import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "buffer"
import "plugins"
import "textedit"
import "uitime"


// A place in a tree's texts: which one, and a byte in it
Text_Place :: struct {
	text, at: int,
}

Pane_Selection :: struct {
	on:       bool, // it has a place, though nothing may be selected yet
	anchor:   Text_Place,
	caret:    Text_Place,

	// The press under way
	dragging: bool,
	moved:    bool,          // the pointer left where it was pressed
	from:     [2]f32,        // where that was
	unit:     Select_Unit,   // what the press took, and a drag extends by
	pressed:  [2]Text_Place, // what the press took
	link:     string,        // owned; the link pressed, followed on release
}

// What a press selects: a place, the word (a double press) or the line (a
// triple press: a paragraph, a line of code)
Select_Unit :: enum u8 {
	Char,
	Word,
	Line,
}

// The nodes that show text or lay others out. A press on any other is its own
@(private = "file")
SELECT_THROUGH :: bit_set[plugins.Node_Kind] {
	.Column,
	.Row,
	.Scroll,
	.Spacer,
	.Divider,
	.Text,
	.Code,
	.Diff,
	.Icon,
	.Ring,
}

// The pointer has to leave the press by this much for it to be a drag
@(private = "file")
DRAG_LEAST :: 3


// --- The selection -----------------------------------------------------------------

@(private)
text_node :: proc(t: ^plugins.Tree, text: int) -> ^plugins.Node {
	return &t.nodes[t.texts[text].node]
}


@(private)
place_before :: proc(a, b: Text_Place) -> bool {
	return a.text < b.text || (a.text == b.text && a.at < b.at)
}


// The selection's ends in reading order; ok is false if nothing is selected
@(private)
select_range :: proc(v: ^Plugin_View) -> (from, to: Text_Place, ok: bool) {
	s := &v.select
	if !s.on || v.tree == nil || len(v.tree.texts) == 0 {
		return
	}

	from, to = s.anchor, s.caret
	if place_before(to, from) do from, to = to, from
	return from, to, from != to
}


@(private)
select_clear :: proc(v: ^Plugin_View) {
	delete(v.select.link)
	v.select = {}
}


// Selects all the text of the scroll the selection is in, else of the first
// one with text, else of the pane. Whether there was any
@(private)
select_all_text :: proc(v: ^Plugin_View) -> bool {
	if v.tree == nil || len(v.tree.texts) == 0 {
		return false
	}

	texts := v.tree.texts
	region := v.select.on ? texts[v.select.anchor.text].region : -1
	for text in texts {
		if region >= 0 do break
		region = text.region
	}

	first, last := -1, -1
	for text, i in texts {
		if region >= 0 && text.region != region {
			continue
		}
		if first < 0 do first = i
		last = i
	}

	select_clear(v)
	v.select.on = true
	v.select.anchor = {first, 0}
	v.select.caret = {last, plugins.text_end(text_node(v.tree, last))}
	return true
}


// --- A new tree --------------------------------------------------------------------

// Texts looked for all over the new tree when their node is gone, at most
@(private = "file")
SEARCHES_MAX :: 8

@(private = "file")
Follow :: struct {
	old, new: ^plugins.Tree,
	ids:      map[string]int, // temp; the new tree's texts by id, made when needed
	searches: int,
}


// Moves the selection to the same text in a new tree, before the old one goes.
// An end whose text is gone gives way to the nearest text of the selection
// still there; with none it is cleared
@(private)
select_follow :: proc(v: ^Plugin_View, old, new: ^plugins.Tree) {
	s := &v.select
	if !s.on do return
	if old == nil || len(new.texts) == 0 {
		select_clear(v)
		return
	}

	f := Follow {
		old = old,
		new = new,
	}
	backward := place_before(s.caret, s.anchor)
	lo, hi := s.anchor, s.caret
	if backward do lo, hi = hi, lo

	// Its ends, each moving into the selection past texts that are gone
	from, from_ok := place_follow(&f, lo)
	for !from_ok && lo.text < hi.text {
		lo = {lo.text + 1, 0}
		from, from_ok = place_follow(&f, lo)
	}
	to, to_ok := place_follow(&f, hi)
	for !to_ok && hi.text > lo.text {
		hi.text -= 1
		hi.at = plugins.text_end(text_node(old, hi.text))
		to, to_ok = place_follow(&f, hi)
	}
	if !from_ok || !to_ok || place_before(to, from) {
		select_clear(v)
		return
	}
	s.anchor, s.caret = from, to
	if backward do s.anchor, s.caret = to, from

	// What the press under way took
	if !s.dragging do return
	for &place in s.pressed {
		moved, ok := place_follow(&f, place)
		if !ok {
			s.dragging = false
			return
		}
		place = moved
	}
}


// A place of the old tree in the new one: in the node with its id if that
// still holds its text, else in the nearest text just like it
@(private = "file")
place_follow :: proc(f: ^Follow, p: Text_Place) -> (place: Text_Place, ok: bool) {
	node := text_node(f.old, p.text)

	// The node with its id, most often at the same place
	text := -1
	if p.text < len(f.new.texts) && text_node(f.new, p.text).id == node.id {
		text = p.text
	} else {
		if f.ids == nil do f.ids = text_ids(f.new)
		if found, has := f.ids[node.id]; has {
			text = found
		}
	}
	if text >= 0 {
		target := text_node(f.new, text)
		at := text_carried(node.text, target.text, p.at) or_else -1
		if at >= 0 && at <= plugins.text_end(target) {
			return {text, at}, true
		}
	}

	// Its text under another id: nodes without ids of their own are named by
	// their place, which moves when others come before them
	if f.searches >= SEARCHES_MAX do return
	f.searches += 1
	text = -1
	for _, i in f.new.texts {
		if text_node(f.new, i).text != node.text do continue
		if text < 0 || abs(i - p.text) < abs(text - p.text) {
			text = i
		}
	}
	return {text, p.at}, text >= 0
}


// A tree's texts by their nodes' ids (temp)
@(private = "file")
text_ids :: proc(t: ^plugins.Tree) -> map[string]int {
	ids := make(map[string]int, 2 * len(t.texts), context.temp_allocator)
	for _, i in t.texts {
		ids[text_node(t, i).id] = i
	}
	return ids
}


// Where byte `at` of a text is once the text has changed: before the change,
// or as far from the end after it; inside it, where it starts. Not ok if less
// than half of the text is still there, as it is another text then
@(private)
text_carried :: proc(old, new: string, at: int) -> (moved: int, ok: bool) {
	if old == new do return at, true

	// What the two start with, and what they end with after that
	least := min(len(old), len(new))
	head := 0
	for head < least && old[head] == new[head] {
		head += 1
	}
	tail := 0
	for tail < least - head && old[len(old) - 1 - tail] == new[len(new) - 1 - tail] {
		tail += 1
	}
	if head < len(old) && 2 * (head + tail) < len(old) {
		return
	}

	switch {
	case at <= head:
		return at, true
	case len(old) - at <= tail:
		return len(new) - (len(old) - at), true
	}

	// A character's start
	for head > 0 && head < len(new) && new[head] & 0xC0 == 0x80 {
		head -= 1
	}
	return head, true
}


// --- The mouse ---------------------------------------------------------------------

// Whether a press or a drag is under way: frames go on, as it may scroll
plugin_selecting :: proc(v: ^Plugin_View) -> bool {
	return v.select.dragging
}


// Before layout: presses and drags in the pane's text
@(private)
plugin_select_frame :: proc(pane: ^Pane, v: ^Plugin_View) {
	uitime.timed(&plugins.ui_share)
	if v.tree == nil || len(v.tree.nodes) == 0 {
		return
	}

	s := &v.select
	if s.dragging && !g.mouse_down {
		select_release(v)
	}

	dividing := g.panes.divider.tile != nil || g.panes.drag.pane != nil
	interactive := ui_interactive() && pointer_over_pane(pane) && !dividing
	if g.mouse_pressed && interactive {
		select_press(v)
	}

	if s.dragging && g.mouse_down {
		select_drag(v)
	}
}


// A press in the pane's body: beside a control it begins a selection where the
// pointer is, or extends the one there is (Shift)
@(private = "file")
select_press :: proc(v: ^Plugin_View) {
	if !pointer_in(node_id(v, v.tree.nodes[0].id)) do return

	// A control's own press. A text area takes the pane's selection's place, a
	// button or a scroll bar leaves it
	kind, on_control := control_under(v)
	if on_control {
		if kind == .Textarea do select_clear(v)
		return
	}
	region := region_under(v)
	if on_scrollbar(v, region) do return

	s := &v.select
	place, found := place_at(v, g.mouse_pos, region)
	if !found {
		select_clear(v)
		return
	}

	// Extending it from where it began, within the same scroll
	shift := sdl.GetModState() & sdl.KMOD_SHIFT != {}
	texts := v.tree.texts
	if shift && s.on && texts[s.anchor.text].region == texts[place.text].region {
		s.caret = place
		s.pressed = {s.anchor, s.anchor}
		s.unit = .Char
		s.dragging, s.moved = true, true
		return
	}

	select_clear(v)
	s.on = true
	s.dragging = true
	s.from = g.mouse_pos
	switch {
	case g.mouse_clicks >= 3: s.unit = .Line
	case g.mouse_clicks == 2: s.unit = .Word
	case:                     s.unit = .Char
	}
	s.pressed = unit_around(v.tree, place, s.unit)
	s.anchor, s.caret = s.pressed[0], s.pressed[1]
}


// A link's press: it is followed when released, unless it was dragged from
// (that selects its text). After the press began a selection, so a press that
// something else took follows nothing
@(private)
select_link_press :: proc(v: ^Plugin_View, url: string) {
	s := &v.select
	if !s.dragging || s.moved || s.unit != .Char {
		return
	}
	set_string(&s.link, url)
}


@(private = "file")
select_release :: proc(v: ^Plugin_View) {
	s := &v.select
	s.dragging = false
	if s.link == "" do return

	if !s.moved do open_plugin_link(s.link)
	set_string(&s.link, "")
}


// The pointer dragged: the selection covers what was pressed and what is under
// the pointer, by the press's unit. Past the edge of the scroll it is in, the
// scroll moves, faster further out
@(private = "file")
select_drag :: proc(v: ^Plugin_View) {
	s := &v.select
	away := g.mouse_pos - s.from
	if !s.moved && abs(away.x) + abs(away.y) < DRAG_LEAST {
		return
	}
	s.moved = true

	// The scroll it is in, or the pane's body
	region := v.tree.texts[s.anchor.text].region
	area_node := &v.tree.nodes[max(region, 0)]
	area, shown := element_rect(node_id(v, area_node.id))
	if !shown do return

	pos := g.mouse_pos
	past := pos.y < area.y ? pos.y - area.y : max(pos.y - (area.y + area.h), 0)
	if past != 0 && region >= 0 {
		scroll_by(node_id(v, area_node.id), past * DRAG_SCROLL_SPEED * g.dt)
	}

	// Within the area, so a place past its edge is that of its last line
	pos.y = clamp(pos.y, area.y + 1, max(area.y + area.h - 1, area.y + 1))
	place, found := place_at(v, pos, region)
	if !found do return

	at := unit_around(v.tree, place, s.unit)
	if place_before(at[0], s.pressed[0]) {
		s.anchor, s.caret = s.pressed[1], at[0]
	} else {
		s.anchor, s.caret = s.pressed[0], at[1]
	}
}


@(private = "file")
scroll_by :: proc(id: clay.ElementId, by: f32) {
	data := clay.GetScrollContainerData(id)
	if !data.found do return

	end := max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
	data.scrollPosition.y = clamp(data.scrollPosition.y - by, -end, 0)
}


// The place, word or line at a place, from its start to its end
@(private)
unit_around :: proc(t: ^plugins.Tree, p: Text_Place, unit: Select_Unit) -> [2]Text_Place {
	n := text_node(t, p.text)
	text := n.text[:plugins.text_end(n)]
	lo, hi := p.at, p.at

	switch unit {
	case .Char:
	case .Word:
		lo, hi = textedit.word_bounds(text, p.at)
	case .Line:
		for lo > 0 && text[lo - 1] != '\n' {
			lo -= 1
		}
		for hi < len(text) && text[hi] != '\n' {
			hi += 1
		}
	}
	return {{p.text, lo}, {p.text, hi}}
}


// The control under the pointer where it shows: one of its own nodes, a popup,
// a text area's choices, or a button floating over a scroll or a code block
@(private = "file")
control_under :: proc(v: ^Plugin_View) -> (kind: plugins.Node_Kind, ok: bool) {
	return control_at(v, widget_under(v))
}


// control_under, given the widget there
@(private = "file")
control_at :: proc(v: ^Plugin_View, widget: string) -> (kind: plugins.Node_Kind, ok: bool) {
	if plugin_popup_covers_pointer() do return .Popup, true
	if v.typing != "" && pointer_in(choices_id(v, v.typing)) {
		return .Textarea, true
	}

	n := find_node(v, widget)
	if n != nil && n.kind not_in SELECT_THROUGH {
		return n.kind, true
	}
	return .Button, on_floating_button(v)
}


// Whether the pointer is on a button typo shows over the text: a code block's
// Copy, a scroll's Jump to latest
@(private = "file")
on_floating_button :: proc(v: ^Plugin_View) -> bool {
	if v.copy_on != "" && pointer_in(copy_button_id(v, v.copy_on)) {
		return true
	}
	for id in v.scrolls {
		if pointer_in(latest_button_id(v, id)) do return true
	}
	return false
}


// The outermost scroll with text under the pointer, or -1
@(private = "file")
region_under :: proc(v: ^Plugin_View) -> i32 {
	seen: i32 = -1
	for text in v.tree.texts {
		if text.region == seen do continue

		seen = text.region
		if seen >= 0 && pointer_in(node_id(v, v.tree.nodes[seen].id)) {
			return seen
		}
	}
	return -1
}


// Whether the pointer is on a scroll's bar, or where it would be
@(private = "file")
on_scrollbar :: proc(v: ^Plugin_View, region: i32) -> bool {
	if region < 0 do return false

	id := node_id(v, v.tree.nodes[region].id)
	r, shown := element_rect(id)
	data := clay.GetScrollContainerData(id)
	scrolls := data.contentDimensions.height > data.scrollContainerDimensions.height
	return shown && data.found && scrolls && g.mouse_pos.x > r.x + r.w - SCROLLBAR_GUTTER
}


// The cursor over the pane's text: the I-beam, wherever a drag goes too, a
// hand over a link. Not ok where neither applies
plugin_text_cursor :: proc() -> (cursor: sdl.SystemCursor, ok: bool) {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if !is_view || v.tree == nil || !pane_live(pane) {
			continue
		}

		if v.select.dragging && v.select.moved {
			return .TEXT, true
		}
		if !ui_interactive() || !pointer_over_pane(pane) {
			continue
		}

		// A row that takes a click looks like one, though a drag from it selects
		f := frag_under(v, g.mouse_pos)
		_, on_control := control_at(v, v.hit)
		if f == nil || on_control || v.hit_row != "" {
			return
		}
		return frag_link(v, f) ? .POINTER : .TEXT, true
	}
	return
}


// Whether a fragment is a link's
@(private = "file")
frag_link :: proc(v: ^Plugin_View, f: ^Text_Frag) -> bool {
	text, ok := frag_text(v, f)
	if !ok do return false

	for span in text_node(v.tree, text).spans {
		if span.url != "" && f.start >= int(span.start) && f.start < int(span.end) {
			return true
		}
	}
	return false
}


// --- Keys --------------------------------------------------------------------------

// The keys the pane's selection takes, before its text area and buttons. A
// text area with the keys keeps Copy while it has a selection of its own, and
// Select all while it has text; text typed or pasted while none has them goes
// to the one that had them last
@(private)
plugin_select_event :: proc(v: ^Plugin_View, event: ^sdl.Event) -> bool {
	typing, has_area := v.areas[v.typing]
	if v.typing == "" do has_area = false

	if event.type == .TEXT_INPUT {
		if !has_area do box_take_keys(v)
		return false
	}
	if event.type != .KEY_DOWN do return false

	if event.key.key == sdl.K_ESCAPE && !has_area {
		_, _, selected := select_range(v)
		if selected do select_clear(v)
		return selected
	}

	cmd, bound := command_for_key(event.key)
	if !bound do return false
	#partial switch cmd {
	case .Copy:
		if has_area && area_selection(&typing.area) {
			return false
		}
		return plugin_select_copy(v)
	case .Select_All:
		if has_area && buffer.length(typing.area.buf) > 0 {
			return false
		}
		return select_all_text(v)
	case .Paste:
		if !has_area do box_take_keys(v)
	}
	return false
}


// Gives the keys to the text area that had them last, else the one that takes
// them when it first shows. What it had selected is let go, so typing doesn't
// replace it
@(private = "file")
box_take_keys :: proc(v: ^Plugin_View) {
	if v.tree == nil do return

	box: ^plugins.Node
	for &n in v.tree.nodes {
		if n.kind != .Textarea do continue

		if n.id == v.box {
			box = &n
			break
		}
		if box == nil && .Focus in n.flags {
			box = &n
		}
	}
	if box == nil do return
	a, found := v.areas[box.id]
	if !found do return

	set_string(&v.typing, box.id)
	v.typed = time.tick_now()
	head := a.area.sels[a.area.primary].head
	textedit.set_single_selection(&a.area, {head, head, -1})
}


@(private = "file")
area_selection :: proc(ta: ^Text_Area) -> bool {
	for s in ta.sels {
		if s.anchor != s.head do return true
	}
	return false
}


// Once a frame: the box with the keys is the one text typed later goes back
// to, and a selection made in it takes the pane's place
@(private)
select_follow_box :: proc(v: ^Plugin_View) {
	if v.typing == "" do return
	if v.box != v.typing do set_string(&v.box, v.typing)

	a, found := v.areas[v.typing]
	if found && v.select.on && area_selection(&a.area) {
		select_clear(v)
	}
}


// --- Copying -----------------------------------------------------------------------

// Stands in for the clipboard when set (tests, the perf suite)
plugin_copy_hook: proc(text: string)


// Puts text on the clipboard, which takes no NUL
@(private)
plugin_copy_text :: proc(text: string) {
	clean, _ := strings.remove_all(text, "\x00", context.temp_allocator)
	if plugin_copy_hook != nil {
		plugin_copy_hook(clean)
		return
	}
	_ = sdl.SetClipboardText(strings.clone_to_cstring(clean, context.temp_allocator))
}


// Copies the pane's selection; false if nothing is selected
@(private)
plugin_select_copy :: proc(v: ^Plugin_View) -> bool {
	from, to, ok := select_range(v)
	if !ok do return false

	plugin_copy_text(text_between(v.tree, from, to))
	return true
}


// A button's `copy` text, or the text of the node it `copies`, onto the
// clipboard: only by the user's own press, as it is the plugin's text
@(private)
button_copy :: proc(v: ^Plugin_View, n: ^plugins.Node) {
	if g.control_input do return
	if n.copy == "" && n.copies == "" {
		return
	}

	id := n.copy != "" ? n.id : n.copies
	if text, ok := node_copy_text(v.tree, id); ok {
		plugin_copy_text(text)
	}
}


// What copies a node: its `copy` text, else all it shows (temp)
@(private)
node_copy_text :: proc(t: ^plugins.Tree, id: string) -> (text: string, ok: bool) {
	for n, i in t.nodes[:len(t.places)] {
		if n.id != id do continue
		if n.copy != "" do return n.copy, true

		first, last := max(int), -1
		texts_under(t, i, &first, &last)
		if last < 0 do return

		end := plugins.text_end(text_node(t, last))
		return text_between(t, {first, 0}, {last, end}), true
	}
	return
}


// The first and last of the texts at nodes[at] and under it
@(private = "file")
texts_under :: proc(t: ^plugins.Tree, at: int, first, last: ^int) {
	if text := int(t.places[at]); text >= 0 {
		first^ = min(first^, text)
		last^ = max(last^, text)
	}
	n := &t.nodes[at]
	for i in n.first ..< n.first + n.count {
		texts_under(t, int(i), first, last)
	}
}


// The text from one place to another, as it reads (temp): paragraphs apart,
// list items with their markers, code as it is, lines as they were before
// they were wrapped. A selection within one text is just that text; a diff
// that is only part of a selection has its signs
@(private)
text_between :: proc(t: ^plugins.Tree, from, to: Text_Place) -> string {
	sb := strings.builder_make(context.temp_allocator)
	several := from.text != to.text

	for i in from.text ..= to.text {
		n := text_node(t, i)
		text := &t.texts[i]
		end := plugins.text_end(n)
		lo := i == from.text ? min(from.at, end) : 0
		hi := i == to.text ? min(to.at, end) : end
		if lo >= hi do continue

		if strings.builder_len(sb) > 0 {
			switch text.before {
			case .Paragraph: strings.write_string(&sb, "\n\n")
			case .Line:      strings.write_string(&sb, "\n")
			case .Space:     strings.write_string(&sb, " ")
			}
		}
		if several && lo == 0 && text.marker != "" {
			for _ in 0 ..< text.level do strings.write_string(&sb, "  ")
			strings.write_string(&sb, plain_marker(text.marker))
			strings.write_byte(&sb, ' ')
		}

		if n.kind == .Diff {
			write_diff(&sb, n, lo, hi, signs = several && lo == 0 && hi == end)
		} else {
			strings.write_string(&sb, plugins.original_text(n, lo, hi))
		}
	}
	return strings.to_string(sb)
}


// A list item's marker as it is typed
@(private = "file")
plain_marker :: proc(marker: string) -> string {
	switch marker {
	case "•": return "-"
	case "☐": return "- [ ]"
	case "☑": return "- [x]"
	}
	return marker
}


// Bytes [lo, hi) of a diff's text, without the gaps between its changes, or
// all of it with each line's sign
@(private = "file")
write_diff :: proc(sb: ^strings.Builder, n: ^plugins.Node, lo, hi: int, signs: bool) {
	wrote := false
	for line in n.lines {
		start := max(int(line.start), lo)
		end := min(int(line.end), hi)
		outside := start > end || (line.mark == .Gap && !signs)
		if outside do continue

		if wrote do strings.write_byte(sb, '\n')
		wrote = true
		if signs {
			#partial switch line.mark {
			case .Added:   strings.write_byte(sb, '+')
			case .Removed: strings.write_byte(sb, '-')
			case .Gap:     strings.write_string(sb, "...")
			case:          strings.write_byte(sb, ' ')
			}
		}
		strings.write_string(sb, plugins.original_text(n, start, end))
	}
	if signs && n.more > 0 {
		strings.write_string(sb, "\n...")
	}
}


// --- The menu ----------------------------------------------------------------------

@(private = "file")
TEXT_ITEMS := [?]Menu_Item {
	{label = "Copy",         icon = .Copy,       cmd = .Plugin_Copy,       command = .Copy},
	{label = "Select all",   icon = .Select_All, cmd = .Plugin_Select_All, command = .Select_All},
	{separator = true},
	{label = "Copy message", icon = .Clipboard,  cmd = .Plugin_Copy_Node},
}


// A right-click in a plugin pane, off its controls: the menu to copy its
// selection, select its text, or copy the message under the pointer (the
// innermost node with a `copy` text). Whether it opened
plugin_text_menu :: proc(pane: ^Pane) -> bool {
	v, is_view := pane.content.(^Plugin_View)
	if !is_view || v.tree == nil || len(v.tree.texts) == 0 {
		return false
	}
	if !pane_live(pane) || !pointer_over_pane(pane) {
		return false
	}
	if !pointer_in(node_id(v, v.tree.nodes[0].id)) do return false
	if _, on_control := control_under(v); on_control {
		return false
	}

	_, _, selected := select_range(v)
	message := message_under(v, 0)
	items := TEXT_ITEMS
	items[0].disabled = !selected
	count := message != nil ? len(items) : 2

	pane_focus(pane)
	menu_open(items[:count], "", pane, .Title)
	g.menu.choice.plugin = v.plugin
	g.menu.choice.view = v.id
	g.menu.choice.decision = true // only the user's own press copies
	if message != nil do g.menu.choice.node = strings.clone(message.id)
	return true
}


// The innermost node with a `copy` text under the pointer, at nodes[at] or
// under it
@(private = "file")
message_under :: proc(v: ^Plugin_View, at: int) -> ^plugins.Node {
	n := &v.tree.nodes[at]
	if n.kind == .Scroll && !pointer_in(node_id(v, n.id)) {
		return nil
	}
	for i in n.first ..< n.first + n.count {
		if found := message_under(v, int(i)); found != nil {
			return found
		}
	}
	if n.copy == "" || n.kind not_in SELECT_THROUGH {
		return nil
	}

	// A text has no element of its own, only the lines it drew
	if n.kind == .Text {
		f := frag_under(v, g.mouse_pos)
		if f == nil do return nil
		text, ok := frag_text(v, f)
		return ok && text_node(v.tree, text) == n ? n : nil
	}
	return pointer_in(node_id(v, n.id)) ? n : nil
}


// An item of that menu, on the view it was opened on if it is still open
plugin_text_menu_run :: proc(cmd: Menu_Command) {
	c := &g.menu.choice
	v := plugin_view_by_id(c.plugin, c.view)
	if v == nil || v.tree == nil {
		return
	}

	#partial switch cmd {
	case .Plugin_Copy:
		plugin_select_copy(v)
	case .Plugin_Select_All:
		select_all_text(v)
	case .Plugin_Copy_Node:
		if text, ok := node_copy_text(v.tree, c.node); ok {
			plugin_copy_text(text)
		}
	}
}
