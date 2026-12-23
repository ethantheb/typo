package editor

// A plugin pane's smaller widgets, beside those of plugin_view.odin: icons, the
// ring and its tooltip, the buttons a pane has in its header, a popup over the
// pane, a text area's list of choices (slash commands, a popup's filtered
// list), and rows and columns that take a click anywhere on them. What the
// pointer is on is found once a frame, before layout (`widgets_frame`), within
// the scrolls that hold it: a widget scrolled out of view takes no press meant
// for what is drawn there

import "core:fmt"
import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "fuzzy"
import "gfx"
import "plugins"


// What a ring's custom element draws
Ring_Draw :: struct {
	amount: f32, // 0 to 1
	color:  clay.Color,
}

RING_THICKNESS :: 0.3 // of its radius

@(private = "file")
RING_SIZE :: 16

@(private = "file")
ICON_SIZE :: 14

// The width a ring's tooltip lays its rows out in
@(private = "file")
RING_TIP_WIDTH :: 280

// Between a ring's tooltip and the ring, and the pane's sides
@(private = "file")
RING_TIP_GAP :: 6
@(private = "file")
RING_TIP_INSET :: 8

// A popup's width unless it gives one, its place under the pane's header, and
// its layer: over the bars a pane has, under the window's popups
@(private = "file")
POPUP_WIDTH :: 340
@(private = "file")
POPUP_INSET :: 8
@(private = "file")
PLUGIN_POPUP_LAYER :: 7

@(private = "file")
CHOICE_HEIGHT :: 28

// Between what a choice's row holds, and its check's size
@(private = "file")
CHOICE_GAP :: 8
@(private = "file")
CHOICE_MARK :: 14

// How far the pointer may move in a press that still clicks a row: further, it
// was a drag
@(private = "file")
CLICK_SLOP :: 4

// The row or column pressed, clicked once the button is let go on it
Row_Press :: struct {
	node: string, // owned, "" for none
	at:   [2]f32,
}

// The list of a text area's choices
Choice_List :: struct {
	matches:   [dynamic]int, // the choices matching the text, best first
	tree:      ^plugins.Tree, // what they were matched in
	version:   Maybe(u64),   // ... and the text's version
	hot:       int,          // the one Enter takes, among the matches
	reveal:    bool,         // the keys moved it: scroll to it
	dismissed: Maybe(u64),   // the text's version Esc hid the list for
	drag:      Maybe(f32),   // its scroll bar's
}


// --- Under the pointer -------------------------------------------------------------

// Before layout: what the pointer is on, a press on a row, and a press outside
// the popup, which closes it
@(private)
widgets_frame :: proc(pane: ^Pane, v: ^Plugin_View) {
	popup := popup_node(v)
	popup_press(pane, v, popup)

	// The popup's own widgets while the pointer is on it
	in_popup := popup != nil && pointer_in(node_id(v, popup.id))
	g.in_plugin_popup = in_popup
	defer g.in_plugin_popup = false

	hit: Widget_Hit
	if ui_interactive() && pointer_over_pane(pane) && v.tree != nil {
		root := in_popup ? popup : &v.tree.nodes[0]
		hit = widget_hit(v, root, EVERYWHERE, "")
	}
	set_changed(&v.hit, hit.widget)
	set_changed(&v.hit_row, hit.row)

	row_press_frame(v, hit)
}


// The widget under the pointer where it shows, by its id ("" for none)
@(private)
widget_under :: proc(v: ^Plugin_View) -> string {
	if v.tree == nil || len(v.tree.nodes) == 0 {
		return ""
	}
	return widget_hit(v, &v.tree.nodes[0], EVERYWHERE, "").widget
}


@(private = "file")
EVERYWHERE :: gfx.Rect{-1e9, -1e9, 2e9, 2e9}


// The widget under the pointer by its id, and the clickable row or column
// around it ("" for none)
@(private = "file")
Widget_Hit :: struct {
	widget: string,
	row:    string,
	follow: string, // the `follow` scroll they are in
}


// What of a node and those under it the pointer is on, in `shown`: what the
// scrolls around it leave in view
@(private = "file")
widget_hit :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	shown: gfx.Rect,
	row: string,
) -> Widget_Hit {
	shown := shown
	row := row

	#partial switch n.kind {
	case .Actions, .Popup:
		if n != popup_node(v) || !g.in_plugin_popup {
			return {}
		}

	case .Button, .Select, .Textarea, .Code, .Diff:
		return node_under_pointer(v, n, shown) ? {widget = n.id, row = row} : {}

	case .Scroll:
		r, ok := element_rect(node_id(v, n.id))
		if ok do shown = rect_overlap(shown, r)
		if ok && !gfx.rect_contains(shown, g.mouse_pos) || on_latest_button(v, n) {
			return {}
		}

	case .Row, .Column:
		if .Clicks not_in n.flags do break
		if !node_under_pointer(v, n, shown) do return {}
		row = n.id
	}

	// A button floating over them, the first child the pointer is on, else the
	// row itself
	for i in int(n.first) ..< min(int(n.first) + int(n.count), len(v.tree.nodes)) {
		c := &v.tree.nodes[i]
		if c.shown_on != "" && node_under_pointer(v, c, shown) {
			return {widget = c.id, row = row}
		}
	}
	for i in int(n.first) ..< int(n.first) + int(n.count) {
		if i >= len(v.tree.nodes) do break

		hit := widget_hit(v, &v.tree.nodes[i], shown, row)
		if hit == {} do continue

		if n.kind == .Scroll && .Follow in n.flags {
			hit.follow = n.id
		}
		return hit
	}
	return row == n.id && row != "" ? {row = row} : {}
}


@(private = "file")
node_under_pointer :: proc(v: ^Plugin_View, n: ^plugins.Node, shown: gfx.Rect) -> bool {
	r, ok := element_rect(node_id(v, n.id))
	return ok && gfx.rect_contains(rect_overlap(r, shown), g.mouse_pos)
}


// Whether the pointer is on a scroll's Jump to latest button, over its rows
@(private = "file")
on_latest_button :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	s, found := v.scrolls[n.id]
	if !found || s.at_end || .Follow not_in n.flags {
		return false
	}
	return pointer_in(latest_button_id(v, n.id))
}


// Whether the pointer is on a widget where it shows: hovered, and clicked with
// a press
@(private)
widget_hovered :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	return v.hit == n.id && ui_interactive()
}


@(private)
widget_clicked :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	return g.mouse_pressed && widget_hovered(v, n)
}


// Whether the pointer is on a clickable row or column, or a widget in it
@(private)
row_hovered :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	return .Clicks in n.flags && v.hit_row == n.id && ui_interactive()
}


// A press on a clickable row (none of its widgets) clicks it once the button is
// let go there: a drag from it selects instead, a link in it is followed
@(private = "file")
row_press_frame :: proc(v: ^Plugin_View, hit: Widget_Hit) {
	press := &v.row_press
	if g.mouse_pressed {
		pressed := hit.widget == "" ? hit.row : ""
		set_string(&press.node, pressed)
		press.at = g.mouse_pos
	}
	if press.node == "" || g.mouse_down {
		return
	}

	// Let go
	moved := g.mouse_pos - press.at
	still := abs(moved.x) <= CLICK_SLOP && abs(moved.y) <= CLICK_SLOP
	selected := v.select.dragging && (v.select.moved || v.select.link != "")
	if still && !selected && hit.row == press.node {
		plugins.post_ui(v.plugin, v.id, press.node, .Click, "")
		if hit.follow != "" do scroll_hold(v, hit.follow)
	}
	set_string(&press.node, "")
}


@(private = "file")
set_changed :: proc(s: ^string, value: string) {
	if s^ != value do set_string(s, value)
}


// --- Icons, the ring ---------------------------------------------------------------

@(private)
plugin_icon :: proc(name: plugins.Icon_Name) -> gfx.Icon {
	return WIDGET_ICONS[name]
}


@(private = "file")
WIDGET_ICONS := [plugins.Icon_Name]gfx.Icon {
	.None          = .Circle,
	.Alert         = .Alert,
	.Arrow_Down    = .Arrow_Down,
	.Arrow_Right   = .Arrow_Right,
	.Arrow_Up      = .Arrow_Up,
	.Ban           = .Ban,
	.Bot           = .Bot,
	.Brain         = .Brain,
	.Check         = .Check,
	.Chevron_Down  = .Chevron_Down,
	.Chevron_Right = .Chevron_Right,
	.Circle        = .Circle,
	.Circle_Dot    = .Circle_Dot,
	.Circle_X      = .Circle_X,
	.Close         = .Close,
	.Copy          = .Copy,
	.Diff          = .File_Diff,
	.File          = .File_Text,
	.Fold          = .Fold_Horizontal,
	.Folder        = .Folder,
	.Globe         = .Globe,
	.Go_To         = .Go_To,
	.History       = .History,
	.Info          = .Info,
	.List          = .List_Checks,
	.Message       = .Message,
	.Pause         = .Pause,
	.Pencil        = .Pencil,
	.Plus          = .Plus,
	.Question      = .Question,
	.Refresh       = .Refresh,
	.Search        = .Search,
	.Shield        = .Shield,
	.Square        = .Square,
	.Stop          = .Circle_Stop,
	.Terminal      = .Terminal,
	.Trash         = .Trash,
	.Wrench        = .Wrench,
}


// An icon or a ring's width, a fixed one unless the node gives one
@(private)
glyph_size :: proc(n: ^plugins.Node) -> f32 {
	if n.width.kind == .Fixed do return n.width.value
	return n.kind == .Ring ? RING_SIZE : ICON_SIZE
}


@(private)
plugin_icon_ui :: proc(v: ^Plugin_View, n: ^plugins.Node) {
	color := n.color != .Default ? theme_color(n.color) : gfx.theme.text_dim
	id := node_id(v, n.id)
	size := glyph_size(n)
	if clay.UI(id)({
		layout = {sizing = {clay.SizingFixed(size), clay.SizingFixed(size)}},
	}) {
		if n.icon != .None do icon(plugin_icon(n.icon), color, u16(size))
	}
	if n.tip != "" do tooltip(id, plugin_tip(n.tip))
}


// The ring; while the pointer rests on it, its children in a tooltip
@(private)
ring_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node) {
	color := n.color != .Default ? theme_color(n.color) : gfx.theme.accent
	id := node_id(v, n.id)
	size := glyph_size(n)

	// A little wider than it is drawn, so it is easy to rest on
	if clay.UI(id)({
		layout = {padding = clay.PaddingAll(4)},
	}) {
		custom_element({}, Ring_Draw{n.amount, color}, size)
	}
	if n.count == 0 do return

	offset, showing := tooltip_showing(id)
	if showing && !v.tip_shown && .Hears_Show in n.flags {
		plugins.post_ui(v.plugin, v.id, n.id, .Show, "")
	}
	v.tip_shown = showing
	if !showing do return

	// Over the ring, once its first frame has measured it
	body := element_rect(pane_id(pane)) or_else gfx.Rect{w = f32(g.window_w)}
	room := min(f32(RING_TIP_WIDTH), body.w - 2 * RING_TIP_INSET)
	if g.tooltip.placed do offset = ring_tip_place(id, body, offset)
	if clay.UI(clay.ID("Tooltip"))(tooltip_box(offset)) {
		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingFixed(room)},
				padding = clay.PaddingAll(10),
				childGap = n.gap,
				layoutDirection = .TopToBottom,
			},
		}) {
			children_ui(pane, v, n, room - 20)
		}
	}
}


// Where a ring's tooltip goes: just above the ring, or below it without the
// room, as a menu opened from it, and within its pane's sides
@(private = "file")
ring_tip_place :: proc(ring: clay.ElementId, pane: gfx.Rect, at: [2]f32) -> [2]f32 {
	r, laid_out := element_rect(ring)
	tip, measured := element_rect(clay.ID("Tooltip"))
	if !laid_out || !measured {
		return at
	}

	left := pane.x + RING_TIP_INSET
	right := max(pane.x + pane.w - RING_TIP_INSET - tip.w, left)
	x := clamp(r.x + r.w / 2 - tip.w / 2, left, right)

	y := r.y - RING_TIP_GAP - tip.h
	if y < RING_TIP_GAP do y = r.y + r.h + RING_TIP_GAP
	return {x, y}
}


// --- The pane's header -------------------------------------------------------------

// The buttons of the tree's `actions`, in the pane's header
@(private)
plugin_actions_ui :: proc(v: ^Plugin_View) {
	actions := node_of_kind(v, .Actions)
	if actions == nil do return

	for &n in node_children(v, actions) {
		if n.kind != .Button || n.icon == .None {
			continue
		}

		id := node_id(v, n.id)
		pressed := icon_button(id, plugin_icon(n.icon), 22, 14, plugin_tip(n.tip))
		if pressed && .Disabled not_in n.flags && !(.Decision in n.flags) {
			plugins.post_ui(v.plugin, v.id, n.id, .Click, "")
		}
	}
}


// Whether the pointer is on one of them: a press there takes no keys from a
// text area, and closes no popup (it is the button's to toggle)
@(private)
pointer_on_actions :: proc(v: ^Plugin_View) -> bool {
	actions := node_of_kind(v, .Actions)
	if actions == nil do return false

	for n in node_children(v, actions) {
		if pointer_in(node_id(v, n.id)) do return true
	}
	return false
}


// The root's first child of a kind: where a tree has its actions and popup
@(private = "file")
node_of_kind :: proc(v: ^Plugin_View, kind: plugins.Node_Kind) -> ^plugins.Node {
	if v.tree == nil || len(v.tree.nodes) == 0 {
		return nil
	}
	for &n in node_children(v, &v.tree.nodes[0]) {
		if n.kind == kind do return &n
	}
	return nil
}


@(private = "file")
node_children :: proc(v: ^Plugin_View, n: ^plugins.Node) -> []plugins.Node {
	nodes := v.tree.nodes
	first := clamp(int(n.first), 0, len(nodes))
	return nodes[first:min(first + int(n.count), len(nodes))]
}


// --- A popup -----------------------------------------------------------------------

@(private = "file")
popup_node :: proc(v: ^Plugin_View) -> ^plugins.Node {
	return node_of_kind(v, .Popup)
}


// The view of a pane in view whose popup shows, if any
@(private = "file")
popup_view :: proc() -> (v: ^Plugin_View, popup: ^plugins.Node) {
	for pane in g.panes.open {
		view, is_view := pane.content.(^Plugin_View)
		if !is_view || !pane.visible {
			continue
		}

		popup = popup_node(view)
		if popup != nil do return view, popup
	}
	return nil, nil
}


plugin_popup_showing :: proc() -> bool {
	_, popup := popup_view()
	return popup != nil
}


// Whether a plugin pane's popup is over the pointer, as last laid out
plugin_popup_covers_pointer :: proc() -> bool {
	v, popup := popup_view()
	return popup != nil && pointer_in(node_id(v, popup.id))
}


// Asks the plugin to close its popup, if one shows
@(private)
popup_close :: proc(v: ^Plugin_View) -> bool {
	popup := popup_node(v)
	if popup == nil do return false

	plugins.post_ui(v.plugin, v.id, popup.id, .Close, "")
	return true
}


// A press outside the popup closes it; one in its own pane does only that
@(private = "file")
popup_press :: proc(pane: ^Pane, v: ^Plugin_View, popup: ^plugins.Node) {
	if popup == nil || !(g.mouse_pressed || g.right_pressed) {
		return
	}

	r, laid_out := element_rect(node_id(v, popup.id))
	if !laid_out || gfx.rect_contains(r, g.mouse_pos) || pointer_on_actions(v) {
		return
	}
	popup_close(v)
	if pointer_over_pane(pane) do g.mouse_pressed = false
}


// The popup: a panel at the pane's right, under its header
@(private)
popup_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node) {
	r, laid_out := element_rect(pane_id(pane))
	if !laid_out do return

	want := n.width.kind == .Fixed ? n.width.value : POPUP_WIDTH
	width := min(want, r.w - 2 * POPUP_INSET)
	padding := node_padding(n)

	g.in_plugin_popup = true
	defer g.in_plugin_popup = false
	if clay.UI(node_id(v, n.id))(raised_panel(
		layout = {
			sizing = {width = clay.SizingFixed(width)},
			layoutDirection = .TopToBottom,
			padding = padding,
			childGap = n.gap,
		},
		floating = {
			attachTo = .Root,
			offset = {r.x + r.w - width - POPUP_INSET, r.y + PANE_HEADER_HEIGHT},
			zIndex = PLUGIN_POPUP_LAYER,
		},
	)) {
		children_ui(pane, v, n, width - f32(padding.left) - f32(padding.right))
	}
}


// --- Choices -----------------------------------------------------------------------

// Whether a text area's choices are listed: always without a trigger, else
// while its text is the trigger and the word after it, some match and Esc
// hasn't hidden them
@(private)
choices_listed :: proc(n: ^plugins.Node, a: ^Plugin_Area) -> bool {
	if .Has_Choices not_in n.flags do return false
	if n.trigger == "" do return true

	dismissed, was := a.choices.dismissed.?
	if was && dismissed == a.area.buf.version {
		return false
	}
	_, typed := choice_query(n, a)
	return typed && len(a.choices.matches) > 0
}


// What the choices are filtered by, and whether the text asks for them
@(private = "file")
choice_query :: proc(n: ^plugins.Node, a: ^Plugin_Area) -> (query: string, ok: bool) {
	text := text_area_string(&a.area)
	if n.trigger == "" do return strings.trim_space(text), true

	if !strings.has_prefix(text, n.trigger) do return "", false
	query = text[len(n.trigger):]
	return query, strings.index_any(query, " \t\r\n") < 0
}


@(private = "file")
Scored_Choice :: struct {
	index: int,
	score: f32,
}


@(private = "file")
better_choice :: proc(a, b: Scored_Choice) -> bool {
	return a.score > b.score
}


// Matches the choices against the text, when either changed
@(private)
choices_sync :: proc(v: ^Plugin_View, n: ^plugins.Node, a: ^Plugin_Area) {
	if .Has_Choices not_in n.flags do return

	list := &a.choices
	version, matched := list.version.?
	same_text := matched && version == a.area.buf.version
	if same_text && list.tree == v.tree {
		return
	}

	list.tree = v.tree
	list.version = a.area.buf.version
	clear(&list.matches)

	// Typing starts at the best match again; a new tree leaves the choice
	if !same_text do list.hot = 0
	query, ok := choice_query(n, a)
	if !ok do return

	scored := make([dynamic]Scored_Choice, 0, len(n.options), context.temp_allocator)
	for o, i in n.options {
		score, fits := query == "" ? f32(0) : f32(-1), query == ""
		if !fits do score, fits = fuzzy.score(query, o.label)
		if fits do append(&scored, Scored_Choice{i, score})
	}
	slice.stable_sort_by(scored[:], better_choice)

	for s in scored do append(&list.matches, s.index)
	list.hot = clamp(list.hot, 0, max(len(list.matches) - 1, 0))
}


// Keys while choices are listed: Up and Down move through them, Enter and Tab
// take one, Esc hides them. False for any other, and for Enter on a choice
// typed whole
@(private)
choices_key :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	a: ^Plugin_Area,
	key: sdl.KeyboardEvent,
) -> bool {
	choices_sync(v, n, a)
	if !choices_listed(n, a) do return false

	list := &a.choices
	count := len(list.matches)
	switch key.key {
	case sdl.K_UP, sdl.K_DOWN:
		if count == 0 do return true
		step := key.key == sdl.K_UP ? count - 1 : 1
		list.hot = (list.hot + step) % count
		list.reveal = true

	case sdl.K_TAB, sdl.K_RETURN, sdl.K_KP_ENTER:
		if key.mod & sdl.KMOD_SHIFT != {} do return false
		if count == 0 do return true

		// The whole name is there already: Enter sends it
		choice := n.options[list.matches[list.hot]]
		query, _ := choice_query(n, a)
		whole := n.trigger != "" && query == choice.value
		if whole && key.key != sdl.K_TAB {
			return false
		}
		choice_take(v, n, a, choice)

	case sdl.K_ESCAPE:
		if n.trigger == "" do return false
		list.dismissed = a.area.buf.version

	case:
		return false
	}
	return true
}


// Takes a choice: in the box after its trigger, or submitted
@(private = "file")
choice_take :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	a: ^Plugin_Area,
	choice: plugins.Option,
) {
	if n.trigger == "" {
		plugins.post_ui(v.plugin, v.id, n.id, .Submit, choice.value)
		return
	}

	text := strings.concatenate({n.trigger, choice.value, " "}, context.temp_allocator)
	area_show(a, text)
	set_string(&v.typing, n.id)
}


@(private)
choices_id :: proc(v: ^Plugin_View, area: string) -> clay.ElementId {
	return node_id(v, strings.concatenate({area, "/choices"}, context.temp_allocator))
}


// The choices, a row each in a list of CHOICE_ROWS at most, those out of view
// a space
@(private)
choices_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, a: ^Plugin_Area, room: f32) {
	list := &a.choices
	count := len(list.matches)
	if count == 0 {
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingFixed(CHOICE_HEIGHT)},
				padding = {left = 8},
				childAlignment = {y = .Center},
			},
		}) {
			label(plugin_label(n.tip), gfx.theme.text_faint, FONT_SIZE_SMALL)
		}
		return
	}

	id := choices_id(v, n.id)
	data := clay.GetScrollContainerData(id)
	if list.reveal {
		list_reveal_row(data, list.hot, CHOICE_HEIGHT)
		list.reveal = false
	}

	// The rows in view
	rows := min(count, plugins.CHOICE_ROWS)
	first := 0
	if data.found {
		first = clamp(int(-data.scrollPosition.y / CHOICE_HEIGHT), 0, count - rows)
	}
	last := min(first + rows + 1, count)
	gutter: f32 = count > rows ? SCROLLBAR_GUTTER : 0

	// One checked gives them all a column for the mark
	marks := false
	for o in n.options do marks |= o.checked

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(f32(rows) * CHOICE_HEIGHT)},
			layoutDirection = .TopToBottom,
			padding = {right = u16(gutter)},
		},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		choice_space(first)
		for row in first ..< last {
			choice_row(v, n, a, row, room < 0 ? -1 : room - gutter, marks)
		}
		choice_space(count - last)
	}

	layer: i16 = g.in_plugin_popup ? PLUGIN_POPUP_LAYER : pane_layer(pane)
	list_scrollbar(id, &list.drag, layer)
}


@(private = "file")
choice_space :: proc(rows: int) {
	if rows <= 0 do return
	if clay.UI()({
		layout = {sizing = {height = clay.SizingFixed(f32(rows) * CHOICE_HEIGHT)}},
	}) {}
}


// A choice: its label, then its tooltip, at the right in a popup's list, else
// after the label; with `marks`, a column at the right for the check of the one
// in effect
@(private = "file")
choice_row :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	a: ^Plugin_Area,
	row: int,
	room: f32,
	marks: bool,
) {
	choice := n.options[a.choices.matches[row]]
	list := choices_id(v, n.id)
	id := clay.ID("PluginChoice", u32(row) + v.id << 12)
	hot := row == a.choices.hot
	hovered := ui_interactive() && pointer_in(id) && pointer_in(list)

	background: clay.Color
	if hot {
		background = gfx.theme.selected
	} else if hovered {
		background = gfx.theme.hover
	}

	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(CHOICE_HEIGHT)},
			padding = {left = CHOICE_GAP, right = CHOICE_GAP},
			childGap = CHOICE_GAP,
			childAlignment = {y = .Center},
		},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(5),
	}) {
		// The label has what the tooltip leaves, or the tooltip what it leaves,
		// with the gaps between what the row holds
		aside := n.trigger == ""
		left := room - (aside ? 4 : 3) * CHOICE_GAP
		if marks do left -= CHOICE_MARK + CHOICE_GAP
		left = max(left, 0)
		tip_w := clay_text_width(choice.tip, .Body, FONT_SIZE_SMALL)
		label_w := aside && choice.tip != "" ? max(left - tip_w, 0) : left
		if room < 0 do label_w, left = -1, -1

		name := fmt.tprintf("%s%s", n.trigger, choice.label)
		text := fit_label(name, label_w, FONT_SIZE_SIDEBAR, .Body)
		label(text, hot ? gfx.theme.text_bright : gfx.theme.text, FONT_SIZE_SIDEBAR)
		if aside {
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow()}}}) {}
		}

		tip := choice.tip
		if !aside && room >= 0 {
			used := clay_text_width(text, .Body, FONT_SIZE_SIDEBAR)
			tip = fit_label(tip, max(left - used, 0), FONT_SIZE_SMALL, .Body)
		}
		if tip != "" {
			w := clay_text_width(tip, .Body, FONT_SIZE_SMALL)
			if clay.UI(choice_tip_id(v, row))({layout = {sizing = {width = clay.SizingFixed(w)}}}) {
				color := hot ? gfx.theme.text_dim : gfx.theme.text_faint
				label(tip, color, FONT_SIZE_SMALL)
			}
		}
		if marks {
			if clay.UI()({
				layout = {
					sizing = {clay.SizingFixed(CHOICE_MARK), clay.SizingFixed(CHOICE_MARK)},
				},
			}) {
				if choice.checked do icon(.Check, gfx.theme.accent_text, CHOICE_MARK)
			}
		}
	}

	if clicked(id, list) do choice_take(v, n, a, choice)
}


// The element of a choice's tooltip, by its row
@(private)
choice_tip_id :: proc(v: ^Plugin_View, row: int) -> clay.ElementId {
	return clay.ID("PluginChoiceTip", u32(row) + v.id << 12)
}


// --- State -------------------------------------------------------------------------

@(private)
widgets_destroy :: proc(v: ^Plugin_View) {
	delete(v.hit)
	delete(v.hit_row)
	delete(v.row_press.node)
	delete(v.typed_before)
}
