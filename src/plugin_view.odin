package editor

// A plugin's pane (`Plugin_View`): its body is the UI tree the plugin last
// rendered, declared to Clay each frame with typo's own widgets, so it looks
// and behaves as typo does (docs/plugins.md, Plugin UI). Widget state stays
// here, keyed by the node's id: a text area's text and caret, a scroll's
// place, so typing and scrolling never wait for the plugin. What the user
// does goes to the plugin as UI events (click, submit, change). A pane
// restored from the session waits for its plugin (`plugin` nil until found):
// drawn empty under its saved title, it is closed if the plugin turns out to
// be gone, disabled or broken (plugin_host.odin, plugin_views_frame)

import "core:fmt"
import "core:strings"
import "core:time"

import "buffer"
import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "ipc"
import "plugins"
import "textedit"


PLUGIN_MIN_WIDTH :: 240 // a plugin pane's least width

// Clay's elements and measured words all plugin panes take in a frame: one
// tree at its largest fits (plugins.TREE_MAX_ELEMENTS, TREE_MAX_WORDS); a
// pane past what is left shows a note. Clay's capacities are typo's own plus
// these (main.odin)
PLUGIN_FRAME_ELEMENTS :: plugins.TREE_MAX_ELEMENTS + 4 * plugins.TREE_MAX_NODES
PLUGIN_FRAME_WORDS    :: plugins.TREE_MAX_WORDS + 4_000

// What a plugin's text shows at most where the tree's words don't count it:
// a tooltip (one at a time), and a label (a pane's title, a select's option
// in its menu); each cut, so its words fit in Clay's cache
@(private)
PLUGIN_TIP_MAX :: 1000
@(private)
PLUGIN_LABEL_MAX :: 200

Plugin_View :: struct {
	plugin:  ^plugins.Plugin, // nil while a restored pane waits for its plugin
	name:    string,        // owned; the plugin's name
	id:      u32,           // the view, as the plugin knows it
	kind:    string,        // owned; the plugin's pane kind
	title:   string,        // owned
	state:   string,        // owned; what the plugin keeps with it (panes.set_state), JSON
	opened:  time.Tick,     // when the plugin was told of it (view_open)
	restored: bool,         // from the session
	tree:    ^plugins.Tree, // what the plugin last rendered
	areas:   map[string]^Plugin_Area,   // keys owned
	scrolls: map[string]^Plugin_Scroll, // keys owned
	typing:  string,        // owned; the id of the text area with the keys, or ""
	select:  Code_Selection,
	copy_on: string,        // owned; the code block showing its Copy button, or ""
	asked:   time.Tick,     // when a decision's button last came up
	typed:   time.Tick,     // when a text area last took a key
}

// How long after a decision's button came up, or after typing, it takes no
// answer: an Enter or a press meant for what was there before (a message sent
// with a double Enter) doesn't approve anything
@(private)
DECISION_SETTLE :: 500 * time.Millisecond

// Text selected in a code block or a diff, by the mouse: Copy takes it
Code_Selection :: struct {
	node:     string, // owned; the block's node id, "" for none
	anchor:   Code_Pos,
	caret:    Code_Pos,
	dragging: bool,
	unit:     Select_Unit, // what the press took, and a drag extends by
	pressed:  [2]Code_Pos, // what the press took
}

// What a press selects: a place, the word (a double press) or the line
// (a triple press)
Select_Unit :: enum u8 {
	Char,
	Word,
	Line,
}

// A place in a block: a shown line, a byte in its text
Code_Pos :: struct {
	line, col: int,
}

// How code blocks and diffs are laid out: every line a row this high, below
// the block's top padding, its text after the left padding (a diff's after
// its gutter)
@(private)
CODE_LINE_HEIGHT :: 18
@(private)
CODE_PAD_TOP :: 6
@(private)
CODE_PAD_LEFT :: 8
@(private = "file")
DIFF_GUTTER :: 20

Plugin_Area :: struct {
	area:     Text_Area,
	focused:  bool,   // has had the keys once (a `focus` area takes them when first shown)
	value:    string, // owned; the `value` last set from the tree
	posted:   u64,    // the buffer version whose text went out to on_change (or was set)

	// Browsing its history with Up and Down: the entry shown (-1: none, the
	// draft), the draft from before, and the version the entry was shown in
	browse:   int,
	draft:    string, // owned
	shown_in: u64,
}

Plugin_Scroll :: struct {
	drag:     Maybe(f32),
	at_end:   bool,   // at its end, where the user left it (a `follow` scroll stays there)
	shown:    f32,    // its position as this left it last frame, to notice the user moving it
	revealed: string, // owned; the node its `reveal` last brought into view
}

@(private = "file")
next_view_id: u32


// Opens a new pane of a plugin's kind beside the pane in use (or at the window's
// side `side`) and tells the plugin, which renders it
plugin_pane_open :: proc(p: ^plugins.Plugin, kind: string, side: Side) -> ^Pane {
	v := plugin_view_new(p.name, kind)
	pane := panes_add_plugin(v)
	pane_move(pane, place_for_plugin(pane, side))
	plugin_view_attach(v, p)
	return pane
}


// A view of a plugin's kind, not told to the plugin yet
plugin_view_new :: proc(name, kind: string) -> ^Plugin_View {
	next_view_id += 1
	v := new(Plugin_View)
	v.id = next_view_id
	v.name = strings.clone(name)
	v.kind = strings.clone(kind)
	return v
}


// Tells the plugin of its view, with what it kept with it (a restored pane;
// read from the session, so only if it is JSON)
plugin_view_attach :: proc(v: ^Plugin_View, p: ^plugins.Plugin) {
	v.plugin = p
	v.opened = time.tick_now()

	saved := json_valid(v.state) ? v.state : "null"
	kind := ipc.json_string(v.kind)
	info := fmt.tprintf(`{{"view":%d,"kind":%s,"saved":%s}}`, v.id, kind, saved)
	plugins.post_event(p, "view_open", info)
}


// Where a plugin pane goes: a column beside the editor in use, else beside
// the pane in use, else at the side of the work area
@(private = "file")
place_for_plugin :: proc(pane: ^Pane, side: Side) -> Drop {
	ps := &g.panes
	if ps.root == nil do return {kind = .Fill}

	for q in ([?]^Pane{ps.last_editor, ps.focused}) {
		if q != nil && q != pane && pane_shown(q) {
			return {kind = .Split, target = q, side = side, share = 0.38}
		}
	}
	return {kind = .Edge, side = side, share = 0.38}
}


// The view `p` knows by `id`, if its pane is open (a plugin reaches only its
// own views)
plugin_view_by_id :: proc(p: ^plugins.Plugin, id: u32) -> ^Plugin_View {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.id == id && v.plugin == p {
			return v
		}
	}
	return nil
}


// Takes the plugin's new tree; the old one was last drawn last frame. Text
// areas and scrolls the new tree doesn't have lose their state
plugin_view_set_tree :: proc(v: ^Plugin_View, tree: ^plugins.Tree) {
	if asks_anew(v.tree, tree) do v.asked = time.tick_now()

	plugins.release_tree(v.plugin, v.tree)
	v.tree = tree
	if tree.title != "" do set_string(&v.title, plugin_label(tree.title))

	// The widgets' ids in the new tree; a selection stays while its block does
	kept := make(map[string]bool, context.temp_allocator)
	block_kept := false
	for n in tree.nodes {
		widget := n.kind == .Textarea || n.kind == .Scroll
		if widget do kept[n.id] = true

		is_block := n.kind == .Code || n.kind == .Diff
		if is_block && n.id == v.select.node {
			block_kept = true
		}
	}
	if !block_kept do code_select_clear(v)

	// Gone ones, found first: a map isn't changed while it is walked
	gone := make([dynamic]string, context.temp_allocator)
	for key in v.areas {
		if key not_in kept do append(&gone, key)
	}
	for key in gone {
		if v.typing == key do set_string(&v.typing, "")
		owned, a := delete_key(&v.areas, key)
		area_free(a)
		delete(owned)
	}

	clear(&gone)
	for key in v.scrolls {
		if key not_in kept do append(&gone, key)
	}
	for key in gone {
		owned, s := delete_key(&v.scrolls, key)
		delete(s.revealed)
		free(s)
		delete(owned)
	}
}


// Whether a new tree has a decision's button that couldn't be pressed in the
// old one
@(private = "file")
asks_anew :: proc(old, new: ^plugins.Tree) -> bool {
	before := make(map[string]bool, context.temp_allocator)
	if old != nil {
		for n in old.nodes {
			if decision_button(n) do before[n.id] = true
		}
	}

	for n in new.nodes {
		if decision_button(n) && n.id not_in before {
			return true
		}
	}
	return false
}


@(private = "file")
decision_button :: proc(n: plugins.Node) -> bool {
	return n.kind == .Button && .Decision in n.flags && .Disabled not_in n.flags
}


// The pane is closing: the plugin is told, the widgets' state goes
plugin_view_destroy :: proc(v: ^Plugin_View) {
	if v.plugin != nil {
		info := fmt.tprintf(`{{"view":%d}}`, v.id)
		plugins.post_event(v.plugin, "view_close", info)
		plugins.release_tree(v.plugin, v.tree)
	}
	if g.menu.open && g.menu.choice.view == v.id && g.menu.choice.plugin == v.plugin {
		menu_close()
	}

	for key, a in v.areas {
		area_free(a)
		delete(key)
	}
	for key, s in v.scrolls {
		delete(s.revealed)
		free(s)
		delete(key)
	}
	delete(v.areas)
	delete(v.scrolls)
	delete(v.name)
	delete(v.kind)
	delete(v.title)
	delete(v.state)
	delete(v.typing)
	delete(v.select.node)
	delete(v.copy_on)
	v^ = {}
}


plugin_view_title :: proc(v: ^Plugin_View) -> string {
	return plugin_label(v.title != "" ? v.title : v.kind)
}


// A plugin's text as a tooltip shows it, cut to PLUGIN_TIP_MAX (temp)
@(private)
plugin_tip :: proc(s: string) -> string {
	if len(s) <= PLUGIN_TIP_MAX do return s
	return fmt.tprintf("%s…", plugins.utf8_cut(s, PLUGIN_TIP_MAX))
}


// A plugin's text as a label shows it, cut to PLUGIN_LABEL_MAX (temp)
@(private)
plugin_label :: proc(s: string) -> string {
	if len(s) <= PLUGIN_LABEL_MAX do return s
	return fmt.tprintf("%s…", plugins.utf8_cut(s, PLUGIN_LABEL_MAX))
}


// --- Per frame ---------------------------------------------------------------------

// Before layout: the mouse selects in code blocks; a text area loses the keys
// to a press outside it or to another pane
plugin_view_frame :: proc(pane: ^Pane, v: ^Plugin_View) {
	code_select_frame(pane, v)
	areas_frame(v)
	if v.typing == "" do return

	pressed := g.mouse_pressed && ui_interactive()
	outside := pressed && !pointer_in(node_id(v, v.typing))
	if g.panes.focused != pane || outside {
		set_string(&v.typing, "")
	}
}


// Keys while the pane is focused: Copy takes the code selected while no text
// area has the keys; else its text area's, if one has them. Enter submits
// (Shift+Enter breaks the line), Esc leaves the box
plugin_view_handle_event :: proc(pane: ^Pane, v: ^Plugin_View, event: ^sdl.Event) -> bool {
	if v.typing == "" && event.type == .KEY_DOWN {
		cmd, bound := command_for_key(event.key)
		if bound && cmd == .Copy && code_select_copy(v) {
			return true
		}
		if event.key.key == sdl.K_ESCAPE && v.select.node != "" {
			code_select_clear(v)
			return true
		}
	}
	if event.type == .KEY_DOWN && key_button_press(v, event.key) {
		return true
	}
	if v.typing == "" do return false
	a, found := v.areas[v.typing]
	if !found do return false

	if event.type == .KEY_DOWN {
		v.typed = time.tick_now()
		shift := event.key.mod & sdl.KMOD_SHIFT != {}
		switch event.key.key {
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if !shift {
				submit_area(v, v.typing, a)
				return true
			}
		case sdl.K_ESCAPE:
			set_string(&v.typing, "")
			return true
		case sdl.K_UP, sdl.K_DOWN:
			if event.key.mod == {} {
				return area_arrow(v, a, event)
			}
		}

		// Shortcuts the box doesn't take go on
		cmd, bound := command_for_key(event.key)
		if bound && cmd not_in FIELD_COMMANDS {
			return false
		}
	}
	return text_area_event(&a.area, event)
}


// Up on a text area's first row, or Down on its last, walks its history if it
// has one; else the caret moves a row
@(private = "file")
area_arrow :: proc(v: ^Plugin_View, a: ^Plugin_Area, event: ^sdl.Event) -> bool {
	up := event.key.key == sdl.K_UP
	first, last := text_area_caret_ends(&a.area)
	n := find_node(v, v.typing)
	at_end := up ? first : last
	if at_end && n != nil && area_browse(n, a, up) {
		return true
	}
	return text_area_event(&a.area, event)
}


// Enter or Esc pressing the first enabled button with that `key`, while no
// text area has the keys or the one that has them is empty (a decision's by
// the user's own key only)
@(private = "file")
key_button_press :: proc(v: ^Plugin_View, key: sdl.KeyboardEvent) -> bool {
	want: plugins.Button_Key
	switch key.key {
	case sdl.K_RETURN, sdl.K_KP_ENTER: want = .Enter
	case sdl.K_ESCAPE:                 want = .Escape
	case:                              return false
	}
	if key.mod & (sdl.KMOD_SHIFT | sdl.KMOD_CTRL | sdl.KMOD_ALT) != {} do return false
	if v.tree == nil do return false

	// Not while typing
	if v.typing != "" {
		a, found := v.areas[v.typing]
		if found && buffer.length(a.area.buf) > 0 {
			return false
		}
	}

	for &n in v.tree.nodes {
		if n.kind != .Button || n.key != want || .Disabled in n.flags {
			continue
		}

		// The key is taken, but a held one presses nothing, nor does typo ctl's
		// or one that goes on from typing press a decision's
		typing := .Decision in n.flags && time.tick_since(v.typed) < DECISION_SETTLE
		if !key.repeat && !typing && button_takes_input(v, &n) {
			button_act(v, &n)
		}
		return true
	}
	return false
}


// Whether this frame's press, or the key being handled, may act on the node:
// a decision's button or select takes only the user's own input, not what
// typo ctl feeds in (keys, type, click, drag)
@(private = "file")
user_input_reaches :: proc(n: ^plugins.Node) -> bool {
	return .Decision not_in n.flags || !g.control_input
}


// Whether a button takes this frame's press or key: a decision's only the
// user's own, once it has shown a moment
@(private = "file")
button_takes_input :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	if !user_input_reaches(n) do return false
	return .Decision not_in n.flags || time.tick_since(v.asked) >= DECISION_SETTLE
}


// Sends the text area's text to the plugin, emptying it unless it keeps it
@(private = "file")
submit_area :: proc(v: ^Plugin_View, id: string, a: ^Plugin_Area) {
	text := text_area_string(&a.area)
	plugins.post_ui(v.plugin, v.id, id, .Submit, text)

	node := find_node(v, id)
	if node == nil || .Keep_Text not_in node.flags {
		text_area_clear(&a.area)
	}
	a.browse = -1
	set_string(&a.draft, "")
}


@(private = "file")
find_node :: proc(v: ^Plugin_View, id: string) -> ^plugins.Node {
	if v.tree == nil do return nil

	for &n in v.tree.nodes {
		if n.id == id do return &n
	}
	return nil
}


// --- Drawing -----------------------------------------------------------------------

// The pane's body: the plugin's tree, or why there is none yet
plugin_view_ui :: proc(pane: ^Pane, v: ^Plugin_View) {
	if v.plugin == nil {
		centered_message("")
		return
	}
	if v.tree == nil || len(v.tree.nodes) == 0 {
		failed := plugins.failure(v.plugin)
		why := plugin_tip(failed)
		centered_message(failed != "" ? fmt.tprintf("The plugin stopped: %s", why) : "")
		return
	}

	// Within the frame's share for plugins, which Clay's capacities have room
	// for (a selection and the Copy button take a few more)
	drawn := &g.plugin_drawn
	extra := code_select_cost(pane, v) + 4
	elements := drawn.elements + v.tree.elements + extra
	words := drawn.words + v.tree.words + extra
	if elements > PLUGIN_FRAME_ELEMENTS || words > PLUGIN_FRAME_WORDS {
		centered_message("Too much to show beside the other plugin panes")
		return
	}
	drawn.elements = elements
	drawn.words = words

	// The pane's width inside a pixel's padding, from its tile (never from
	// the laid out pane, which content too wide would have widened: the room
	// would then keep it wide), and at least what its body is laid out at
	width := max(pane.rect.w - 2, PLUGIN_MIN_WIDTH)
	room: f32 = pane.rect.w > 0 ? width : -1

	root := &v.tree.nodes[0]
	if clay.UI()({
		layout = {sizing = {clay.SizingGrow(), clay.SizingGrow()}},
	}) {
		node_ui(pane, v, root, room, true)
	}
}


// A node's room is the width it has, worked out from the pane's down
// (paddings, a row's siblings), -1 before the pane's first layout. Clay can't
// shrink a label or a word past its width, so whatever would be wider is
// fitted to it before it is declared: long words broken, code lines cut,
// labels of selects and buttons cut with "…". Nothing a tree holds widens
// the pane

// A button's and a select's width beside their label's
@(private = "file")
BUTTON_CHROME :: 24

@(private = "file")
SELECT_CHROME :: 34

// The least room a text in a row keeps before selects and buttons give way;
// with less it is cut to a line
@(private = "file")
ROW_TEXT_LEAST :: 48

// The least a label of a select or button is cut to: about "…"
@(private = "file")
LABEL_LEAST :: 12


// A node's element id: the view's and the node's (the perf suite's too)
@(private)
node_id :: proc(v: ^Plugin_View, id: string) -> clay.ElementId {
	return clay.ID(fmt.tprintf("Plugin%d:%s", v.id, id))
}


// Declares a node and those under it
@(private = "file")
node_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32, root := false) {
	switch n.kind {
	case .Column, .Row:
		container_ui(pane, v, n, room, root)
	case .Scroll:
		scroll_ui(pane, v, n, room)
	case .Spacer:
		if clay.UI()({
			layout = {sizing = {node_size(n.width, clay.SizingGrow()), node_size(n.height, {})}},
		}) {}
	case .Divider:
		if clay.UI()({
			layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(1)}},
			backgroundColor = gfx.theme.border,
		}) {}
	case .Text:
		text_ui(pane, v, n, room)
	case .Code:
		if len(n.lines) > 0 {
			lines_ui(pane, v, n, room, false)
		} else {
			code_ui(pane, v, n, room)
		}
	case .Diff:
		lines_ui(pane, v, n, room, true)
	case .Button:
		button_ui(v, n, room)
	case .Select:
		select_ui(v, n, room)
	case .Textarea:
		textarea_ui(pane, v, n)
	}
}


@(private = "file")
container_ui :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	room: f32,
	root: bool,
) {
	height := root ? clay.SizingGrow() : clay.SizingFit()
	config := clay.ElementDeclaration {
		layout = {
			sizing = {node_size(n.width, clay.SizingGrow()), node_size(n.height, height)},
			padding = node_padding(n),
			childGap = n.gap,
			childAlignment = {x = align_x(n.align_x), y = align_y(n.align_y)},
			layoutDirection = n.kind == .Row ? .LeftToRight : .TopToBottom,
		},
		backgroundColor = theme_color(n.background),
		cornerRadius = clay.CornerRadiusAll(f32(n.radius)),
	}
	if n.border != .Default {
		config.border = {color = theme_color(n.border), width = clay.BorderOutside(1)}
	}

	// A row that wraps is a column of its lines
	inner := inner_room(n, room, config.layout.padding)
	wraps := n.kind == .Row && .Wrap in n.flags && inner >= 0
	if wraps do config.layout.layoutDirection = .TopToBottom

	if clay.UI(node_id(v, n.id))(config) {
		children := v.tree.nodes[int(n.first):][:int(n.count)]
		switch {
		case wraps:
			wrapped_row_ui(pane, v, n, children, inner)
		case n.kind == .Row:
			row_ui(pane, v, children, n.gap, inner)
		case:
			children_ui(pane, v, n, inner)
		}
	}
	if n.tip != "" do tooltip(node_id(v, n.id), plugin_tip(n.tip))
}


// A row's children, each given its share of the row's room
@(private = "file")
row_ui :: proc(pane: ^Pane, v: ^Plugin_View, children: []plugins.Node, gap: u16, room: f32) {
	rooms, wants := row_rooms(children, gap, room)
	for &c, i in children {
		// A text with less than its one line is laid out at its share: Clay
		// would size it to that line and squeeze its neighbors to make room.
		// One that fits is left to Clay, which might wrap its last word at a
		// width a hair short of its own sum
		if c.kind != .Text || rooms[i] < 0 || rooms[i] >= wants[i] {
			node_ui(pane, v, &c, rooms[i])
			continue
		}
		if clay.UI()({layout = {sizing = {width = clay.SizingFixed(rooms[i])}}}) {
			node_ui(pane, v, &c, rooms[i])
		}
	}
}


// A row that wraps: its children on as many lines as they need, each line a
// row of its own aligned as the row is
@(private = "file")
wrapped_row_ui :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	children: []plugins.Node,
	room: f32,
) {
	line := clay.LayoutConfig {
		sizing = {clay.SizingGrow(), clay.SizingFit()},
		childGap = n.gap,
		childAlignment = {x = align_x(n.align_x), y = align_y(n.align_y)},
	}

	start := 0
	for start < len(children) {
		end := line_end(children, n.gap, room, start)
		if clay.UI()({layout = line}) {
			row_ui(pane, v, children[start:end], n.gap, room)
		}
		start = end
	}
}


// Where a wrapped row's line that starts at child `start` ends: before the
// first child that doesn't fit beside the ones before it (a text needing
// ROW_TEXT_LEAST of it), after one at least
@(private = "file")
line_end :: proc(children: []plugins.Node, gap: u16, room: f32, start: int) -> int {
	used: f32
	for i in start ..< len(children) {
		want, _, flexible := child_want(&children[i])
		need := flexible ? min(want, ROW_TEXT_LEAST) : want
		if i > start {
			need += f32(gap)
			if used + need > room do return i
		}
		used += need
	}
	return len(children)
}


@(private = "file")
children_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	for i in n.first ..< n.first + n.count {
		node_ui(pane, v, &v.tree.nodes[i], room)
	}
}


// The room inside a container: within its own width if fixed, less its padding
@(private = "file")
inner_room :: proc(n: ^plugins.Node, room: f32, padding: clay.Padding) -> f32 {
	if room < 0 do return -1

	outer := room
	if n.width.kind == .Fixed do outer = min(outer, n.width.value)
	return max(outer - f32(padding.left) - f32(padding.right), 0)
}


// The room each of a row's children has (temp). Buttons and selects take
// their labels' width, cut when the row is too narrow for them all, selects
// first; texts and containers share what is left, a text taking no more
// than its one line needs
@(private)
row_rooms :: proc(
	children: []plugins.Node,
	gap: u16,
	room: f32,
) -> (
	rooms: []f32,
	wants: []f32,
) {
	count := len(children)
	rooms = make([]f32, count, context.temp_allocator)
	wants = make([]f32, count, context.temp_allocator)
	if room < 0 {
		for &r in rooms do r = -1
		return
	}

	// What each wants, and the least it can do with
	least := make([]f32, count, context.temp_allocator)
	flexible := make([]bool, count, context.temp_allocator)
	needed: f32
	for &c, i in children {
		wants[i], least[i], flexible[i] = child_want(&c)
		needed += flexible[i] ? min(wants[i], ROW_TEXT_LEAST) : wants[i]
	}
	avail := max(room - f32(gap) * f32(max(count - 1, 0)), 0)

	// Too narrow: selects give way down to their least, then buttons
	over := needed - avail
	for kind in ([]plugins.Node_Kind{.Select, .Button}) {
		if over <= 0 do break
		over -= give_way(children, kind, wants, least, over)
	}

	// The rest is shared, a child wanting less than an even share taking that
	left := avail
	for want, i in wants {
		if flexible[i] do continue
		rooms[i] = want
		left -= want
	}
	share_room(rooms, wants, flexible, max(left, 0))
	return
}


// What a row's child wants of its room, the least it can be cut to, and
// whether it takes a share of what is left instead
@(private = "file")
child_want :: proc(c: ^plugins.Node) -> (want, least: f32, flexible: bool) {
	if c.width.kind == .Fixed {
		return c.width.value, c.width.value, false
	}

	#partial switch c.kind {
	case .Button:
		w := clay_text_width(c.text, button_font(c), FONT_SIZE_UI) + BUTTON_CHROME
		return w, min(w, BUTTON_CHROME + LABEL_LEAST), false
	case .Select:
		w := clay_text_width(c.text, .Body, FONT_SIZE_UI) + SELECT_CHROME
		return w, min(w, SELECT_CHROME + LABEL_LEAST), false
	case .Spacer:
		return 0, 0, false
	case .Text:
		size, font, _ := text_style(c.style)
		if len(c.spans) > 0 do return rich_width(c, size, font), 0, true
		return clay_text_width(c.text, font, size), 0, true
	}
	return max(f32), 0, true
}


// The width a button or select is laid out at in `room`: its chrome and its
// label as cut to fit
@(private)
control_width :: proc(n: ^plugins.Node, room: f32) -> f32 {
	chrome := n.kind == .Select ? f32(SELECT_CHROME) : f32(BUTTON_CHROME)
	font := n.kind == .Select ? gfx.Font_Id.Body : button_font(n)
	text := fit_label(n.text, label_room(room, chrome), FONT_SIZE_UI, font)
	return clay_text_width(text, font, FONT_SIZE_UI) + chrome
}


@(private = "file")
button_font :: proc(n: ^plugins.Node) -> gfx.Font_Id {
	return .Primary in n.flags ? .SemiBold : .Body
}


// The room a control's label has beside its padding and icon (-1: unknown)
@(private = "file")
label_room :: proc(room, chrome: f32) -> f32 {
	return room < 0 ? -1 : max(room - chrome, 0)
}


// A label cut ("…") to what Clay lays out within `max_w`; all of it while
// the width isn't known
@(private = "file")
fit_label :: proc(s: string, max_w: f32, size: u16, font: gfx.Font_Id) -> string {
	if max_w < 0 do return s

	room := max(max_w, 1)
	text := fitted_text(s, room, size, font)
	for _ in 0 ..< 4 {
		over := clay_text_width(text, font, size) - max_w
		if over <= 0 || room <= 1 {
			break
		}
		room = max(room - over, 1)
		text = fitted_text(s, room, size, font)
	}

	// Not even a character beside "…": that alone, or nothing
	if clay_text_width(text, font, size) <= max_w do return text
	return clay_text_width("…", font, size) <= max_w ? "…" : ""
}


// Cuts the children of a kind by `over` at most, the widest first: each is
// cut to a width they all keep (none below its least), so a short label
// stays whole while a long one is cut. What they gave
@(private = "file")
give_way :: proc(
	children: []plugins.Node,
	kind: plugins.Node_Kind,
	wants, least: []f32,
	over: f32,
) -> f32 {
	// The widest width that gives enough, or all they can
	widest: f32
	for c, i in children {
		if c.kind == kind do widest = max(widest, wants[i])
	}
	lo, hi: f32 = 0, widest
	for _ in 0 ..< 24 {
		mid := (lo + hi) / 2
		if given_at(children, kind, wants, least, mid) >= over {
			lo = mid
		} else {
			hi = mid
		}
	}

	// Cut to it
	gave: f32
	for c, i in children {
		if c.kind != kind do continue
		cut := max(min(wants[i], lo), least[i])
		gave += wants[i] - cut
		wants[i] = cut
	}
	return gave
}


// What the children of a kind give when cut to `width`
@(private = "file")
given_at :: proc(
	children: []plugins.Node,
	kind: plugins.Node_Kind,
	wants, least: []f32,
	width: f32,
) -> f32 {
	gave: f32
	for c, i in children {
		if c.kind != kind do continue
		gave += wants[i] - max(min(wants[i], width), least[i])
	}
	return gave
}


// Shares `left` among the flexible children: those wanting less than an
// even share take what they want, the others share the rest evenly
@(private = "file")
share_room :: proc(rooms, wants: []f32, flexible: []bool, left: f32) {
	left := left
	open := 0
	for f in flexible {
		if f do open += 1
	}
	settled := make([]bool, len(rooms), context.temp_allocator)

	for open > 0 {
		share := left / f32(open)
		took := false
		for f, i in flexible {
			if !f || settled[i] || wants[i] > share {
				continue
			}
			rooms[i] = wants[i]
			left -= wants[i]
			settled[i] = true
			open -= 1
			took = true
		}
		if took do continue

		// Every one left wants more: an even share each
		for f, i in flexible {
			if f && !settled[i] {
				rooms[i] = share
			}
		}
		return
	}
}


// A column that scrolls; a `follow` one stays at its end as it grows, unless
// the user scrolled it up. Its clipping counts against the frame's row_clip
// budget: past it, it shows what fits without scrolling
@(private = "file")
scroll_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	id := node_id(v, n.id)
	s := widget_scroll(v, n.id)

	// Where the user left it (the wheel and the scroll bar move it between
	// frames), and where following its end takes it
	data := clay.GetScrollContainerData(id)
	if data.found {
		end := data.contentDimensions.height - data.scrollContainerDimensions.height
		if data.scrollPosition.y != s.shown {
			s.at_end = -data.scrollPosition.y >= end - 2
		} else if .Follow in n.flags && s.at_end && end > 0 {
			data.scrollPosition.y = -end
		}
		s.shown = data.scrollPosition.y
		scroll_reveal(v, n, s, data)
	}
	if n.value == "" && s.revealed != "" {
		set_string(&s.revealed, "")
	}

	clips := g.row_clips < ROW_CLIP_BUDGET
	if clips do g.row_clips += 1

	padding := node_padding(n)
	padding.right = max(padding.right, SCROLLBAR_GUTTER)
	if clay.UI(id)({
		layout = {
			sizing = {
				node_size(n.width, clay.SizingGrow()),
				node_size(n.height, clay.SizingGrow()),
			},
			padding = padding,
			childGap = n.gap,
			layoutDirection = .TopToBottom,
		},
		backgroundColor = theme_color(n.background),
		clip = scroll_clip(clips),
	}) {
		children_ui(pane, v, n, inner_room(n, room, padding))
		if clips && .Follow in n.flags && !s.at_end && data.found {
			latest_button(pane, v, n, s, data)
		}
	}
	if clips do list_scrollbar(id, &s.drag, pane_layer(pane))
}


// The space kept above a node a scroll brings into view
@(private = "file")
REVEAL_MARGIN :: 12


// A scroll's `reveal`: the node it names is brought into view once it is laid
// out, each time the name changes; one already in view stays where it is
@(private = "file")
scroll_reveal :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	s: ^Plugin_Scroll,
	data: clay.ScrollContainerData,
) {
	if n.value == "" || n.value == s.revealed {
		return
	}
	r, laid_out := element_rect(node_id(v, n.value))
	box, shown := element_rect(node_id(v, n.id))
	if !laid_out || !shown {
		return
	}
	set_string(&s.revealed, n.value)

	in_view := r.y >= box.y && r.y + r.h <= box.y + box.h
	if in_view do return

	// Its top near the scroll's, as far as the scroll goes
	end := max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
	top := r.y - box.y - data.scrollPosition.y
	at := clamp(top - REVEAL_MARGIN, 0, end)
	data.scrollPosition.y = -at
	s.shown = -at
	s.at_end = at >= end - 2
}


// A button at the foot of a `follow` scroll the user has scrolled up: back
// to its end, which it then follows again
@(private = "file")
latest_button :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	s: ^Plugin_Scroll,
	data: clay.ScrollContainerData,
) {
	id := node_id(v, fmt.tprintf("%s/latest", n.id))
	if clay.UI()({
		floating = {
			attachTo = .Parent,
			attachment = {element = .CenterBottom, parent = .CenterBottom},
			offset = {0, -12},
			zIndex = pane_layer(pane) + 1,
			clipTo = .AttachedParent,
		},
		backgroundColor = gfx.theme.panel,
		cornerRadius = clay.CornerRadiusAll(14),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		if icon_button(id, .Arrow_Down, 28, 16, "Jump to latest") {
			end := data.contentDimensions.height - data.scrollContainerDimensions.height
			data.scrollPosition.y = -max(end, 0)
			s.shown = data.scrollPosition.y
			s.at_end = true
		}
	}
}


// A scroll's clipping, inside its declaration (GetScrollOffset is the open
// element's)
@(private = "file")
scroll_clip :: proc(clips: bool) -> clay.ClipElementConfig {
	if !clips do return {}
	return {vertical = true, childOffset = clay.GetScrollOffset()}
}


// Text wrapped at its parent's width; a word wider than the room it has is
// broken onto lines that fit
@(private = "file")
text_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	if len(n.spans) > 0 && room >= ROW_TEXT_LEAST {
		rich_text_ui(pane, v, n, room)
		return
	}
	size, font, line := text_style(n.style)
	color := text_color(n)

	// Clay wraps only at spaces and line breaks: a long path or line of JSON
	// would widen everything around it past the pane. With too little room to
	// wrap into, its first line is cut instead
	text := n.text
	wrap := clay.TextWrapMode.Words
	switch {
	case room >= 0 && room < ROW_TEXT_LEAST:
		first, _, _ := strings.partition(text, "\n")
		text = fit_label(first, room, size, font)
		wrap = .None
	case room > 0:
		text = break_long_words(text, room, size, font)
		if n.max_lines > 0 {
			text = clamp_lines(text, room, size, font, int(n.max_lines))
		}
	}

	clay.TextDynamic(text, {
		textColor = color,
		fontId = u16(font),
		fontSize = size,
		lineHeight = line,
		wrapMode = wrap,
	})
}


// A text's color: its own, else the text's (dimmed for small text)
@(private)
text_color :: proc(n: ^plugins.Node) -> clay.Color {
	if n.color != .Default do return theme_color(n.color)
	return n.style == .Small ? gfx.theme.text_dim : gfx.theme.text
}


// A text's first `most` lines as Clay wraps them at `room` (temp), the last cut
// with "…" when more follow; the text as it is when it has no more
@(private)
clamp_lines :: proc(text: string, room: f32, size: u16, font: gfx.Font_Id, most: int) -> string {
	space := clay_text_width(" ", font, size)
	lines := make([dynamic]string, context.temp_allocator)

	// Words onto lines as Clay puts them, until one past the most
	rest := text
	wrapping: for source in strings.split_lines_iterator(&rest) {
		start, end := 0, 0
		w: f32
		words := source
		for word in strings.split_iterator(&words, " ") {
			at := int(uintptr(raw_data(word)) - uintptr(raw_data(source)))
			word_w := clay_text_width(word, font, size)
			if end > start && w + space + word_w > room {
				append(&lines, source[start:end])
				if len(lines) > most do break wrapping
				start, w = at, 0
			} else if end > start {
				w += space
			}
			w += word_w
			end = at + len(word)
		}
		append(&lines, source[start:end])
		if len(lines) > most do break
	}
	if len(lines) <= most do return text

	// The last line shown takes what follows it, cut to the room
	joined := fmt.tprintf("%s %s", lines[most - 1], lines[most])
	last := fit_label(joined, room, size, font)
	if !strings.has_suffix(last, "…") {
		last = fit_label(fmt.tprintf("%s…", lines[most - 1]), room, size, font)
	}
	shown := make([]string, most, context.temp_allocator)
	copy(shown, lines[:most - 1])
	shown[most - 1] = last
	return strings.join(shown, "\n", context.temp_allocator)
}


// The editor's font on the code background, its lines as they are (a long
// one cut to the room there is): one text, or a row a line while some is
// selected
@(private = "file")
code_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	color := n.color != .Default ? theme_color(n.color) : gfx.theme.text
	sel := block_selection(v, n)
	room := code_room(n, room)

	if clay.UI(node_id(v, n.id))({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFit()},
			padding = {
				left = CODE_PAD_LEFT,
				right = CODE_PAD_LEFT,
				top = CODE_PAD_TOP,
				bottom = CODE_PAD_TOP,
			},
			layoutDirection = .TopToBottom,
		},
		backgroundColor = gfx.theme.md_code_bg,
		cornerRadius = clay.CornerRadiusAll(4),
		clip = row_clip(),
	}) {
		if sel.ok {
			selected_code_ui(pane, v, n, sel, room, color)
		} else {
			clay.TextDynamic(fit_text(n, room), code_text_config(color))
		}
		copy_button(pane, v, n)
	}
}


// Plain code while some of it is selected: the selected lines near the view a
// row each, as highlighted lines are (selected_rows); the rest of the
// selection a text on the selection's color, the lines before and after it a
// text each. Every line is a row of CODE_LINE_HEIGHT either way
@(private = "file")
selected_code_ui :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	sel: Block_Selection,
	room: f32,
	color: clay.Color,
) {
	lines := code_lines(n)
	config := code_text_config(color)
	lo, hi := selected_rows(pane, v, n, sel)
	end := sel.to.line + 1

	i := 0
	for i < len(lines) {
		// A row
		if i >= lo && i < hi {
			line := lines[i]
			pieces := make([dynamic]Code_Piece, context.temp_allocator)
			append(&pieces, Code_Piece{line.start, line.start + len(line.text), color})
			shown := line
			shown.text = fit_line(line.text, room)
			code_row(n, sel, shown, i, pieces[:])
			i += 1
			continue
		}

		// Lines alike up to the next edge: of their chunk, the selection or the
		// rows
		stop := min((i / SELECT_CHUNK_LINES + 1) * SELECT_CHUNK_LINES, len(lines))
		for edge in ([?]int{sel.from.line, lo, hi, end}) {
			if edge > i do stop = min(stop, edge)
		}
		selected := i >= sel.from.line && i < end
		lines_text(lines[i:stop], room, config, selected)
		i = stop
	}
}


// Plain code's lines in one text at most while it is selected, the rows near
// the view moving by as many: each text keeps its lines as the view moves, so
// Clay measures its words once, not again each frame
@(private = "file")
SELECT_CHUNK_LINES :: 64


// The selected lines of plain code drawn as rows, [lo, hi): those within a
// pane's height of the pane, by last frame's layout (the view may have moved
// since), whole chunks of SELECT_CHUNK_LINES, so a long selection lays out the
// rows that can show. All of them before the block has a place, or without a
// pane
@(private = "file")
selected_rows :: proc(
	pane: ^Pane,
	v: ^Plugin_View,
	n: ^plugins.Node,
	sel: Block_Selection,
) -> (
	lo, hi: int,
) {
	lo = sel.from.line
	hi = sel.to.line + 1
	if pane == nil do return

	r, laid_out := element_rect(node_id(v, n.id))
	if !laid_out do return

	// Where the pane's height above and below it is, in the block's lines
	view := pane.rect
	top := view.y - view.h - r.y - CODE_PAD_TOP
	bottom := view.y + 2 * view.h - r.y - CODE_PAD_TOP
	near_lo := max(int(top / CODE_LINE_HEIGHT) - 1, 0)
	near_hi := max(int(bottom / CODE_LINE_HEIGHT) + 1, 0)

	// Whole chunks
	k := SELECT_CHUNK_LINES
	near_lo = near_lo / k * k
	near_hi = (near_hi + k - 1) / k * k

	lo = clamp(near_lo, sel.from.line, hi)
	hi = clamp(near_hi, lo, hi)
	return
}


// Lines of plain code as one text, if any, on the selection's color if
// `selected`
@(private = "file")
lines_text :: proc(
	lines: []Shown_Line,
	room: f32,
	config: clay.TextElementConfig,
	selected: bool,
) {
	if len(lines) == 0 do return

	text := joined_lines(lines, room)
	if !selected {
		clay.TextDynamic(text, config)
		return
	}
	if clay.UI()({backgroundColor = gfx.theme.selection}) {
		clay.TextDynamic(text, config)
	}
}


// Lines as one text, each cut to the room and an empty one a space, so every
// line is a row of CODE_LINE_HEIGHT as the selected ones are (temp)
@(private = "file")
joined_lines :: proc(lines: []Shown_Line, room: f32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for line, i in lines {
		if i > 0 do strings.write_byte(&sb, '\n')

		text := fit_line(line.text, room)
		strings.write_string(&sb, text != "" ? text : " ")
	}
	return strings.to_string(sb)
}


// The room a block's lines have: its own less its paddings (a diff's gutter).
// Clay measures a text's least width by its longest word even when it wraps
// only at line breaks, so a long line without spaces (JSON) would widen the
// pane unless its block clips, which past ROW_CLIP_BUDGET it doesn't: lines
// are cut to this instead. Negative before the pane's first layout: no limit
@(private = "file")
code_room :: proc(n: ^plugins.Node, room: f32) -> f32 {
	if room < 0 do return -1

	left := f32(n.kind == .Diff ? DIFF_GUTTER : CODE_PAD_LEFT)
	return max(room - left - CODE_PAD_LEFT, 0)
}


// The start of a line that fits `room` (all of it without a limit)
@(private = "file")
fit_line :: proc(text: string, room: f32) -> string {
	if room < 0 do return text

	// The editor font is laid out in cells, none narrower than a digit's
	ts := &gfx.text_system
	cell := gfx.text_caret_x(ts, .Editor, FONT_SIZE_SMALL, "0", 1)
	if f32(len(text)) * cell <= room do return text

	return text[:gfx.text_fit(ts, .Editor, FONT_SIZE_SMALL, text, room)]
}


// Plain code's text with each line cut to `room` (temp when one is)
@(private = "file")
fit_text :: proc(n: ^plugins.Node, room: f32) -> string {
	if room < 0 do return n.text

	lines := code_lines(n)
	cut := false
	for line in lines {
		if len(fit_line(line.text, room)) < len(line.text) {
			cut = true
			break
		}
	}
	if !cut do return n.text

	sb := strings.builder_make(context.temp_allocator)
	for line, i in lines {
		if i > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, fit_line(line.text, room))
	}
	return strings.to_string(sb)
}


// Highlighted code, or a diff (its lines on the diff's backgrounds, a sign in
// the gutter), a line a row and a run a text element: the runs were made on
// the plugin's thread. Long lines are cut to the room there is
@(private = "file")
lines_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node, room: f32, is_diff: bool) {
	room := code_room(n, room)
	sel := block_selection(v, n)
	if clay.UI(node_id(v, n.id))({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFit()},
			padding = {
				top = CODE_PAD_TOP,
				bottom = CODE_PAD_TOP,
				left = is_diff ? 0 : CODE_PAD_LEFT,
				right = CODE_PAD_LEFT,
			},
			layoutDirection = .TopToBottom,
		},
		backgroundColor = gfx.theme.md_code_bg,
		cornerRadius = clay.CornerRadiusAll(4),
		clip = row_clip(),
	}) {
		// No lines: no changes, or a note why they aren't shown
		if len(n.lines) == 0 {
			note := n.text != "" ? n.text : "No changes"
			if clay.UI()({layout = {padding = {left = 8}}}) {
				label(note, gfx.theme.text_faint, FONT_SIZE_SMALL)
			}
		}
		for line, i in n.lines {
			line_ui(n, sel, line, i, is_diff, room)
		}
		if n.more > 0 {
			if clay.UI()({layout = {padding = {left = 8, top = 4}}}) {
				more := fmt.tprintf("… %d more lines", n.more)
				label(more, gfx.theme.text_faint, FONT_SIZE_SMALL)
			}
		}
		if !is_diff do copy_button(pane, v, n)
	}
}


@(private = "file")
line_ui :: proc(
	n: ^plugins.Node,
	sel: Block_Selection,
	line: plugins.Code_Line,
	index: int,
	is_diff: bool,
	room: f32,
) {
	config := code_text_config(gfx.theme.text)

	// Its background and sign
	bg: clay.Color
	sign := " "
	#partial switch line.mark {
	case .Added:
		bg, sign = gfx.theme.diff_added, "+"
	case .Removed:
		bg, sign = gfx.theme.diff_removed, "-"
	}

	if clay.UI()({
		layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(CODE_LINE_HEIGHT)}},
		backgroundColor = bg,
	}) {
		if line.mark == .Gap {
			config.textColor = gfx.theme.text_faint
			clay.TextDynamic("   ⋯", config)
			return
		}
		if is_diff {
			gutter := clay.LayoutConfig {
				sizing = {width = clay.SizingFixed(DIFF_GUTTER)},
				padding = {left = 6},
			}
			if clay.UI()({layout = gutter}) {
				config.textColor = gfx.theme.text_faint
				clay.TextDynamic(sign, config)
			}
		}

		// Its runs, if they are the node's (a tree comes from a plugin), else
		// its text
		pieces := make([dynamic]Code_Piece, context.temp_allocator)
		for run in plugins.line_runs(n, line) {
			if run.start > run.end || int(run.end) > len(n.text) {
				continue
			}
			piece := Code_Piece{int(run.start), int(run.end), gfx.theme.syntax[run.hl]}
			append(&pieces, piece)
		}
		if len(pieces) == 0 {
			append(&pieces, Code_Piece{int(line.start), int(line.end), gfx.theme.text})
		}
		text := fit_line(plugins.line_text(n, line), room)
		shown := Shown_Line{text, int(line.start), false}
		code_pieces_ui(n, sel, shown, index, pieces[:])
	}
}


// A line of plain code while some of it is selected: a row as highlighted
// lines have
@(private = "file")
code_row :: proc(
	n: ^plugins.Node,
	sel: Block_Selection,
	line: Shown_Line,
	index: int,
	pieces: []Code_Piece,
) {
	if clay.UI()({
		layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(CODE_LINE_HEIGHT)}},
	}) {
		code_pieces_ui(n, sel, line, index, pieces)
	}
}


// Bytes [start, end) of a block's text in one color
@(private = "file")
Code_Piece :: struct {
	start, end: int,
	color:      clay.Color,
}


// A line's text in pieces of a color, what is selected of it on the
// selection's color (and a space after it where the selection goes on to the
// next line)
@(private = "file")
code_pieces_ui :: proc(
	n: ^plugins.Node,
	sel: Block_Selection,
	line: Shown_Line,
	index: int,
	pieces: []Code_Piece,
) {
	config := code_text_config(gfx.theme.text)
	if len(line.text) == 0 && !line_selected(sel, index) {
		clay.TextDynamic(" ", config)
		return
	}

	// What is selected of it, in the block's text, within what shows of it (a
	// long line is cut)
	lo, hi, past_end := line_selection(sel, line, index)
	line_end := line.start + len(line.text)
	lo = min(lo, line_end)
	hi = min(hi, line_end)

	// Before the selection, in it, after it
	pieces_within(n, pieces, line.start, lo, config)
	if hi > lo || past_end {
		if clay.UI()({backgroundColor = gfx.theme.selection}) {
			pieces_within(n, pieces, lo, hi, config)
			if past_end do clay.TextDynamic(" ", config)
		}
	}
	pieces_within(n, pieces, hi, line_end, config)
}


// The parts of `pieces` within bytes [from, to) of the block's text
@(private = "file")
pieces_within :: proc(
	n: ^plugins.Node,
	pieces: []Code_Piece,
	from, to: int,
	config: clay.TextElementConfig,
) {
	if from >= to do return

	config := config
	for p in pieces {
		start := max(p.start, from)
		end := min(p.end, to)
		if start >= end || end > len(n.text) {
			continue
		}

		config.textColor = p.color
		clay.TextDynamic(n.text[start:end], config)
	}
}


@(private = "file")
code_text_config :: proc(color: clay.Color) -> clay.TextElementConfig {
	return {
		textColor = color,
		fontId = u16(gfx.Font_Id.Editor),
		fontSize = FONT_SIZE_SMALL,
		lineHeight = CODE_LINE_HEIGHT,
		wrapMode = .Newlines,
	}
}


// A code block's Copy button, at its top right while the pointer is over it
@(private = "file")
copy_button :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node) {
	if v.copy_on != n.id do return

	id := copy_button_id(v, n.id)
	if clay.UI()({
		floating = {
			attachTo = .Parent,
			attachment = {element = .RightTop, parent = .RightTop},
			offset = {-4, 4},
			zIndex = pane_layer(pane) + 1,
			clipTo = .AttachedParent,
		},
		backgroundColor = gfx.theme.md_code_bg,
		cornerRadius = clay.CornerRadiusAll(6),
	}) {
		if icon_button(id, .Copy, 24, 14, "Copy") {
			copy_text(n.text)
		}
	}
}


@(private)
copy_button_id :: proc(v: ^Plugin_View, block: string) -> clay.ElementId {
	return node_id(v, fmt.tprintf("%s/copy", block))
}


// --- Selecting in code -------------------------------------------------------------

// A line a block shows: its text, where it starts in the block's text, and
// whether it stands for lines not shown (a diff's gap)
@(private = "file")
Shown_Line :: struct {
	text:  string,
	start: int,
	gap:   bool,
}


// The lines a code block or diff shows (temp): its highlighted lines, or its
// text's lines
@(private = "file")
code_lines :: proc(n: ^plugins.Node) -> []Shown_Line {
	out := make([dynamic]Shown_Line, context.temp_allocator)

	// Highlighted lines, or a diff's (none: a note, nothing to select)
	if len(n.lines) > 0 || n.kind == .Diff {
		for line in n.lines {
			text := plugins.line_text(n, line)
			append(&out, Shown_Line{text, int(line.start), line.mark == .Gap})
		}
		return out[:]
	}

	// Plain code: its text, a line at each line break
	start := 0
	for i in 0 ..= len(n.text) {
		if i == len(n.text) || n.text[i] == '\n' {
			append(&out, Shown_Line{n.text[start:i], start, false})
			start = i + 1
		}
	}
	return out[:]
}


// The mouse in code blocks: a press selects (a double press a word, a triple
// a line), a drag extends it; a press elsewhere in the pane drops it. The
// block under the pointer shows its Copy button
@(private = "file")
code_select_frame :: proc(pane: ^Pane, v: ^Plugin_View) {
	s := &v.select
	interactive := ui_interactive() && pointer_over_pane(pane)
	hit, over := code_hit(v)
	over = over && interactive

	// The Copy button shows where the block's top is in view
	copy_on := ""
	if over && hit.node.kind == .Code {
		top := gfx.Rect{hit.rect.x, hit.rect.y, hit.rect.w, 32}
		if rect_within(top, hit.shown) do copy_on = hit.node.id
	}
	if copy_on != v.copy_on do set_string(&v.copy_on, copy_on)

	// A press
	if g.mouse_pressed && interactive {
		on_copy := over && pointer_in(copy_button_id(v, hit.node.id))
		switch {
		case on_copy:
		case over:
			code_select_press(v, hit)
		case:
			code_select_clear(v)
		}
	}

	// A drag
	if !s.dragging do return
	if !g.mouse_down {
		s.dragging = false
		return
	}
	n := find_node(v, s.node)
	r, found := element_rect(node_id(v, s.node))
	if n == nil || !found {
		s.dragging = false
		return
	}
	code_select_drag(s, n, code_pos_at(n, r, g.mouse_pos))
}


// A press in a block: the selection starts there, a word or a line for a
// double or triple press
@(private = "file")
code_select_press :: proc(v: ^Plugin_View, hit: Code_Hit) {
	s := &v.select
	set_string(&s.node, hit.node.id)
	s.dragging = true

	switch {
	case g.mouse_clicks >= 3: s.unit = .Line
	case g.mouse_clicks == 2: s.unit = .Word
	case:                     s.unit = .Char
	}

	pos := code_pos_at(hit.node, hit.rect, g.mouse_pos)
	s.pressed = unit_at(hit.node, pos, s.unit)
	s.anchor = s.pressed[0]
	s.caret = s.pressed[1]
}


// The pointer dragged to `pos`: the selection covers what was pressed and the
// unit (character, word or line) at `pos`
@(private = "file")
code_select_drag :: proc(s: ^Code_Selection, n: ^plugins.Node, pos: Code_Pos) {
	at := unit_at(n, pos, s.unit)
	if pos_before(at[0], s.pressed[0]) {
		s.anchor = s.pressed[1]
		s.caret = at[0]
	} else {
		s.anchor = s.pressed[0]
		s.caret = at[1]
	}
}


// The character place, word or line at `pos`, from its start to its end
@(private = "file")
unit_at :: proc(n: ^plugins.Node, pos: Code_Pos, unit: Select_Unit) -> [2]Code_Pos {
	lines := code_lines(n)
	if unit == .Char || pos.line >= len(lines) {
		return {pos, pos}
	}
	text := lines[pos.line].text

	if unit == .Line do return {{pos.line, 0}, {pos.line, len(text)}}
	start, end := textedit.word_bounds(text, min(pos.col, len(text)))
	return {{pos.line, start}, {pos.line, end}}
}


@(private = "file")
pos_before :: proc(a, b: Code_Pos) -> bool {
	return a.line < b.line || (a.line == b.line && a.col < b.col)
}


@(private = "file")
code_select_clear :: proc(v: ^Plugin_View) {
	set_string(&v.select.node, "")
	v.select.dragging = false
}


// Copies the selected code; false if nothing is selected
@(private = "file")
code_select_copy :: proc(v: ^Plugin_View) -> bool {
	n := find_node(v, v.select.node)
	if n == nil do return false
	from, to, ok := code_select_range(v, n)
	if !ok do return false

	lines := code_lines(n)
	sb := strings.builder_make(context.temp_allocator)
	for i in from.line ..= to.line {
		line := lines[i]
		if line.gap do continue

		lo := i == from.line ? from.col : 0
		hi := i == to.line ? to.col : len(line.text)
		if i > from.line do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, line.text[lo:hi])
	}
	copy_text(strings.to_string(sb))
	return true
}


// Stands in for the clipboard when set (the perf suite)
code_copy_hook: proc(text: string)


@(private = "file")
copy_text :: proc(text: string) {
	if code_copy_hook != nil {
		code_copy_hook(text)
		return
	}
	_ = sdl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
}


// The selection in `n`, first place first, kept within its lines; ok is
// false if `n` has none or it is empty
@(private = "file")
code_select_range :: proc(v: ^Plugin_View, n: ^plugins.Node) -> (from, to: Code_Pos, ok: bool) {
	s := &v.select
	if s.node == "" || s.node != n.id {
		return
	}

	lines := code_lines(n)
	if len(lines) == 0 do return
	from = clamp_pos(s.anchor, lines)
	to = clamp_pos(s.caret, lines)

	if pos_before(to, from) do from, to = to, from
	return from, to, from != to
}


@(private = "file")
clamp_pos :: proc(pos: Code_Pos, lines: []Shown_Line) -> Code_Pos {
	line := clamp(pos.line, 0, len(lines) - 1)
	return {line, clamp(pos.col, 0, len(lines[line].text))}
}


// A block's selection, worked out once a frame for all its lines: finding it
// takes the block's lines
@(private = "file")
Block_Selection :: struct {
	from, to: Code_Pos,
	ok:       bool,
}


@(private = "file")
block_selection :: proc(v: ^Plugin_View, n: ^plugins.Node) -> Block_Selection {
	from, to, ok := code_select_range(v, n)
	return {from, to, ok}
}


// Whether line `index` has some of the selection, or its line break
@(private = "file")
line_selected :: proc(sel: Block_Selection, index: int) -> bool {
	return sel.ok && index >= sel.from.line && index <= sel.to.line
}


// What is selected of a line, as bytes [lo, hi) of the block's text, and
// whether the selection goes on past its end. Nothing selected: lo = hi at
// the line's end
@(private = "file")
line_selection :: proc(
	sel: Block_Selection,
	line: Shown_Line,
	index: int,
) -> (
	lo, hi: int,
	past_end: bool,
) {
	line_end := line.start + len(line.text)
	from, to := sel.from, sel.to
	if !sel.ok || line.gap || index < from.line || index > to.line {
		return line_end, line_end, false
	}

	lo = index == from.line ? line.start + from.col : line.start
	hi = index == to.line ? line.start + to.col : line_end
	return lo, hi, index < to.line
}


// The lines of the view's selection, for the frame's element budget: each
// selected line drawn as a row takes a few more elements (a diff's and
// highlighted code's all; plain code's near the view, and a text or two
// around them)
@(private)
code_select_cost :: proc(pane: ^Pane, v: ^Plugin_View) -> int {
	n := find_node(v, v.select.node)
	if n == nil do return 0
	from, to, ok := code_select_range(v, n)
	if !ok do return 0

	if len(n.lines) > 0 do return 3 * (to.line - from.line + 1)

	// Its rows, and its texts (a chunk's or less, each on a box if selected)
	lo, hi := selected_rows(pane, v, n, {from, to, true})
	texts := len(code_lines(n)) / SELECT_CHUNK_LINES + 5
	return 3 * (hi - lo) + 2 * texts
}


// The code block or diff under the pointer, where it is in view (within the
// scrolls holding it)
@(private = "file")
Code_Hit :: struct {
	node:  ^plugins.Node,
	rect:  gfx.Rect, // the whole block
	shown: gfx.Rect, // what is in view of it
}


@(private = "file")
code_hit :: proc(v: ^Plugin_View) -> (hit: Code_Hit, found: bool) {
	if v.tree == nil || len(v.tree.nodes) == 0 {
		return
	}

	everywhere := gfx.Rect{-1e9, -1e9, 2e9, 2e9}
	return code_hit_in(v, &v.tree.nodes[0], everywhere)
}


@(private = "file")
code_hit_in :: proc(
	v: ^Plugin_View,
	n: ^plugins.Node,
	shown: gfx.Rect,
) -> (
	hit: Code_Hit,
	found: bool,
) {
	shown := shown

	#partial switch n.kind {
	case .Code, .Diff:
		r, ok := element_rect(node_id(v, n.id))
		if !ok do return
		visible := rect_overlap(r, shown)
		if !gfx.rect_contains(visible, g.mouse_pos) do return
		return {n, r, visible}, true
	case .Scroll:
		if r, ok := element_rect(node_id(v, n.id)); ok {
			shown = rect_overlap(shown, r)
		}
	}

	for i in n.first ..< n.first + n.count {
		if int(i) >= len(v.tree.nodes) do break
		hit, found = code_hit_in(v, &v.tree.nodes[i], shown)
		if found do return
	}
	return
}


// The place in a block at `pos`, from its rect: lines are rows of
// CODE_LINE_HEIGHT, their text after the padding (or a diff's gutter)
@(private = "file")
code_pos_at :: proc(n: ^plugins.Node, r: gfx.Rect, pos: [2]f32) -> Code_Pos {
	lines := code_lines(n)
	if len(lines) == 0 do return {}

	row := int((pos.y - r.y - CODE_PAD_TOP) / CODE_LINE_HEIGHT)
	if pos.y < r.y + CODE_PAD_TOP do return {0, 0}
	if row >= len(lines) {
		last := len(lines) - 1
		return {last, len(lines[last].text)}
	}

	left := f32(n.kind == .Diff ? DIFF_GUTTER : CODE_PAD_LEFT)
	text := lines[row].text
	x := pos.x - r.x - left
	col := gfx.text_caret_at(&gfx.text_system, .Editor, FONT_SIZE_SMALL, text, x)
	return {row, col}
}


@(private = "file")
rect_overlap :: proc(a, b: gfx.Rect) -> gfx.Rect {
	x := max(a.x, b.x)
	y := max(a.y, b.y)
	right := min(a.x + a.w, b.x + b.w)
	bottom := min(a.y + a.h, b.y + b.h)
	return {x, y, max(right - x, 0), max(bottom - y, 0)}
}


// Whether `a` is all inside `b`
@(private = "file")
rect_within :: proc(a, b: gfx.Rect) -> bool {
	inside_x := a.x >= b.x && a.x + a.w <= b.x + b.w
	return inside_x && a.y >= b.y && a.y + a.h <= b.y + b.h
}


// A button with the chosen option's label and a chevron; a click opens typo's
// menu of the options there, the choice going to the plugin as a change
@(private = "file")
select_ui :: proc(v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	id := node_id(v, n.id)
	enabled := .Disabled not_in n.flags && len(n.options) > 0
	hovered := enabled && ui_interactive() && pointer_in(id)
	open := g.menu.open && g.menu.choice.view == v.id && g.menu.choice.node == n.id

	bg := gfx.theme.panel
	if hovered || open {
		bg = gfx.mix(bg, gfx.theme.text_bright, 0.12)
	}
	fg := enabled ? gfx.theme.text : gfx.theme.text_faint

	if clay.UI(id)({
		layout = {
			sizing = {
				node_size(n.width, clay.SizingFit()),
				node_size(n.height, clay.SizingFixed(28)),
			},
			padding = {left = 10, right = 6},
			childGap = 4,
			childAlignment = {y = .Center},
		},
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(6),
		border = {color = gfx.theme.border, width = clay.BorderOutside(1)},
	}) {
		text := fit_label(n.text, label_room(room, SELECT_CHROME), FONT_SIZE_UI, .Body)
		label(text, fg, FONT_SIZE_UI)
		icon(.Chevron_Down, gfx.theme.text_dim, 14)
	}
	if n.tip != "" && !open {
		tooltip(id, plugin_tip(n.tip))
	}

	if enabled && clicked(id) && user_input_reaches(n) {
		rect, _ := element_rect(id)
		listed := menu_select(n)
		open_plugin_menu(v, &listed, {rect.x, rect.y + rect.h + 2})
	}
}


// The select as its menu lists it: each option's label and tooltip cut, as
// the tree's words don't count them
@(private)
menu_select :: proc(n: ^plugins.Node) -> plugins.Node {
	options := make([]plugins.Option, len(n.options), context.temp_allocator)
	for o, i in n.options {
		options[i] = o
		options[i].label = plugin_label(o.label)
		options[i].tip = plugin_tip(o.tip)
	}

	listed := n^
	listed.options = options
	return listed
}


@(private = "file")
button_ui :: proc(v: ^Plugin_View, n: ^plugins.Node, room: f32) {
	id := node_id(v, n.id)
	enabled := .Disabled not_in n.flags
	hovered := enabled && ui_interactive() && pointer_in(id)
	primary := .Primary in n.flags
	bg, fg := button_colors(primary, enabled, hovered)

	config := clay.ElementDeclaration {
		layout = {
			sizing = {
				node_size(n.width, clay.SizingFit()),
				node_size(n.height, clay.SizingFixed(28)),
			},
			padding = {left = 12, right = 12},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(6),
	}
	if !primary {
		config.border = {color = gfx.theme.border, width = clay.BorderOutside(1)}
	}

	if clay.UI(id)(config) {
		font := button_font(n)
		text := fit_label(n.text, label_room(room, BUTTON_CHROME), FONT_SIZE_UI, font)
		label(text, fg, FONT_SIZE_UI, font)
	}
	// Its tooltip, with the key that presses it
	shortcut := KEY_NAMES[n.key]
	if n.tip != "" || shortcut != "" {
		tooltip(id, plugin_tip(n.tip != "" ? n.tip : n.text), shortcut)
	}
	if enabled && clicked(id) && button_takes_input(v, n) {
		button_act(v, n)
	}
}


// A button's fill and label: the accent's for the primary one, faint while
// disabled, lighter under the pointer
@(private)
button_colors :: proc(primary, enabled, hovered: bool) -> (bg, fg: clay.Color) {
	t := &gfx.theme
	switch {
	case !enabled:
		return t.hover, t.text_faint
	case primary:
		return hovered ? t.accent_hover : t.accent, t.on_accent
	case hovered:
		return gfx.mix(t.panel, t.text_bright, 0.12), t.text
	}
	return t.panel, t.text
}


// The names of the keys a button may have, as tooltips show them
@(private = "file")
KEY_NAMES := [plugins.Button_Key]string {
	.None   = "",
	.Enter  = "Enter",
	.Escape = "Esc",
}


// What a button does: submits its text area, else a click goes to the plugin
@(private = "file")
button_act :: proc(v: ^Plugin_View, n: ^plugins.Node) {
	if a, found := v.areas[n.submits]; found {
		submit_area(v, n.submits, a)
		set_string(&v.typing, n.submits) // the keys stay in the box
	} else {
		plugins.post_ui(v.plugin, v.id, n.id, .Click, "")
	}
}


@(private = "file")
textarea_ui :: proc(pane: ^Pane, v: ^Plugin_View, n: ^plugins.Node) {
	id := node_id(v, n.id)
	a := widget_area(v, n.id)

	// A `focus` area takes the keys when it first shows, in the focused pane
	if .Focus in n.flags && !a.focused && g.panes.focused == pane {
		set_string(&v.typing, n.id)
	}
	if clicked(id) do set_string(&v.typing, n.id)

	typing := v.typing == n.id && g.panes.focused == pane
	if typing do a.focused = true
	text_area(id, &a.area, n.text, typing)
}


// The tree's text areas and their plugin, once a frame before layout
@(private)
areas_frame :: proc(v: ^Plugin_View) {
	if v.tree == nil do return

	for &n in v.tree.nodes {
		if n.kind == .Textarea {
			area_sync(v, &n, widget_area(v, n.id))
		}
	}
}


// A text area and its plugin: a new `value` sets its text, an edit leaves
// the history entry shown, and typing goes out to an on_change once a frame
@(private = "file")
area_sync :: proc(v: ^Plugin_View, n: ^plugins.Node, a: ^Plugin_Area) {
	// A value set is the plugin's own: not sent back as a change
	if .Has_Value in n.flags && n.value != a.value {
		set_string(&a.value, n.value)
		area_show(a, n.value)
		a.browse = -1
		a.posted = a.area.buf.version
	}

	version := a.area.buf.version
	if a.browse >= 0 && version != a.shown_in {
		a.browse = -1
	}
	if version != a.posted {
		a.posted = version
		if .Hears_Change in n.flags {
			text := text_area_string(&a.area)
			plugins.post_ui(v.plugin, v.id, n.id, .Change, text)
		}
	}
}


// Shows text in a text area as typo set it, the caret at its end
@(private = "file")
area_show :: proc(a: ^Plugin_Area, text: string) {
	text_area_set(&a.area, text)
	a.area.reveal = true
}


// Up on a text area's first row, Down on its last (keys that left the caret
// where it was): the history's older entry, or the newer one and past the
// newest the draft from before. Whether the key took one
@(private = "file")
area_browse :: proc(n: ^plugins.Node, a: ^Plugin_Area, up: bool) -> bool {
	count := len(n.history)
	if count == 0 do return false

	switch {
	case up && a.browse < 0:
		set_string(&a.draft, text_area_string(&a.area))
		a.browse = count - 1
	case up && a.browse > 0:
		a.browse -= 1
	case !up && a.browse >= 0:
		a.browse += 1
	case:
		return false
	}

	if a.browse >= count {
		a.browse = -1
		area_show(a, a.draft)
		return true
	}
	area_show(a, n.history[a.browse])
	a.shown_in = a.area.buf.version
	return true
}


// --- Widget state ------------------------------------------------------------------

@(private = "file")
widget_area :: proc(v: ^Plugin_View, id: string) -> ^Plugin_Area {
	a, found := v.areas[id]
	if found do return a

	a = new(Plugin_Area)
	text_area_init(&a.area)
	a.area.wrap = true // a message box: long lines wrap, rows scroll
	a.browse = -1
	v.areas[strings.clone(id)] = a
	return a
}


@(private = "file")
area_free :: proc(a: ^Plugin_Area) {
	text_area_destroy(&a.area)
	delete(a.value)
	delete(a.draft)
	free(a)
}


@(private = "file")
widget_scroll :: proc(v: ^Plugin_View, id: string) -> ^Plugin_Scroll {
	s, found := v.scrolls[id]
	if found do return s

	s = new(Plugin_Scroll)
	s.at_end = true
	v.scrolls[strings.clone(id)] = s
	return s
}


// --- Props to Clay -----------------------------------------------------------------

@(private = "file")
node_size :: proc(s: plugins.Size, fallback: clay.SizingAxis) -> clay.SizingAxis {
	switch s.kind {
	case .Default: return fallback
	case .Fit:     return clay.SizingFit()
	case .Grow:    return clay.SizingGrow()
	case .Fixed:   return clay.SizingFixed(s.value)
	}
	return fallback
}


@(private = "file")
node_padding :: proc(n: ^plugins.Node) -> clay.Padding {
	return {left = n.padding[0], right = n.padding[1], top = n.padding[2], bottom = n.padding[3]}
}


@(private = "file")
align_x :: proc(a: plugins.Align) -> clay.LayoutAlignmentX {
	switch a {
	case .Start:  return .Left
	case .Center: return .Center
	case .End:    return .Right
	}
	return .Left
}


@(private = "file")
align_y :: proc(a: plugins.Align) -> clay.LayoutAlignmentY {
	switch a {
	case .Start:  return .Top
	case .Center: return .Center
	case .End:    return .Bottom
	}
	return .Top
}


// A text style's size, font and line height
@(private)
text_style :: proc(style: plugins.Text_Style) -> (size: u16, font: gfx.Font_Id, line: u16) {
	switch style {
	case .Body:    return FONT_SIZE_UI, .Body, UI_LINE_HEIGHT
	case .Small:   return FONT_SIZE_SMALL, .Body, 17
	case .Heading: return FONT_SIZE_UI + 2, .SemiBold, 22
	case .Bold:    return FONT_SIZE_UI, .SemiBold, UI_LINE_HEIGHT
	}
	return FONT_SIZE_UI, .Body, UI_LINE_HEIGHT
}


// A theme color by its name; none (transparent) for the default
@(private = "file")
theme_color :: proc(c: plugins.Color) -> clay.Color {
	t := &gfx.theme
	switch c {
	case .Default:         return {}
	case .Text:            return t.text
	case .Text_Dim:        return t.text_dim
	case .Text_Faint:      return t.text_faint
	case .Text_Bright:     return t.text_bright
	case .Accent:          return t.accent
	case .Error:           return t.error
	case .Panel:           return t.panel
	case .Background:      return t.bg
	case .Hover:           return t.hover
	case .Selected:        return t.selected
	case .Border:          return t.border
	case .Code_Background: return t.md_code_bg
	case .Added:           return t.git_added
	case .Removed:         return t.git_deleted
	case .Modified:        return t.git_modified
	}
	return {}
}
