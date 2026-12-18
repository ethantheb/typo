package plugins

// A view's UI as the plugin described it: the Lua tables its render returned,
// flattened on the plugin's thread into an array the UI thread declares to
// Clay each frame (plugin_view.odin). A node's children are contiguous; its
// strings live in the tree's arena. Colors are theme names and text has
// styles, not sizes and colors, so themes and fonts apply to plugins. A tree
// is kept within what the UI thread can lay out every frame: at most
// TREE_MAX_NODES nodes, TREE_MAX_DEPTH deep, TREE_MAX_TEXT of text,
// TREE_MAX_RUNS highlighted lines and runs, its ids unique and short (ID_MAX,
// no "/") and its text cleaned of what fonts can't draw. Markdown is expanded
// here into the nodes it shows, and code and diffs are highlighted here
// (code.odin, markdown.odin): the UI thread lexes and parses nothing

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"

import lua "../../vendor/luajit"
import "../syntax"


// The most nodes a tree holds (each is one to three of Clay's elements, of
// the 8192 a frame has); past it the rest is cut
TREE_MAX_NODES :: 2_000

// The deepest a tree goes; deeper nodes are cut (a table holding itself stops here)
TREE_MAX_DEPTH :: 64

// The most bytes of text a tree holds (texts, labels, tooltips); past it texts are empty
TREE_MAX_TEXT :: 1024 * 1024

// The most lines and runs of highlighted code and diffs a tree draws (each is
// one of Clay's elements); past it code is drawn plain and diffs are cut
TREE_MAX_RUNS :: 4_000

// A text with spans is laid out a line at a time by the UI thread: it takes
// at most a line per RICH_LINE_BYTES of its text and one per line break (an
// estimate its elements are counted by). Lines past it, in a pane too narrow
// for them, are drawn as plain wrapped text
RICH_LINE_BYTES :: 24

// The most lines a code block or diff draws; the rest are counted ("… N more
// lines")
NODE_MAX_LINES :: 500

// The most of Clay's elements a tree's nodes and lines take (an estimate,
// `node_cost`), and the most words of text it measures (Clay caches each
// word's width). Past either, later nodes lose their lines, then their text.
// Nodes left bare still take a few elements each, so a tree draws at most
// TREE_MAX_ELEMENTS + 4 * TREE_MAX_NODES (plugin_view.odin's frame budget)
TREE_MAX_ELEMENTS :: 16_000
TREE_MAX_WORDS    :: 20_000

// The most options a select lists
SELECT_MAX_OPTIONS :: 64

// The most bytes of a view's title kept
TITLE_MAX :: 256

// The longest id a node keeps, its own or the one its `submits` or `reveal`
// names (the UI thread hashes ids every frame)
ID_MAX :: 128

// The most of a name field read (a kind, a color, a language, a path)
@(private = "file")
NAME_MAX :: 1024

// The most entries of a text area's history kept, the newest
TEXTAREA_HISTORY_MAX :: 100

// Tabs in a text go to the next of every TAB_WIDTH columns
@(private = "file")
TAB_WIDTH :: 4

Tree :: struct {
	arena:    virtual.Arena,
	nodes:    []Node, // the root first
	title:    string, // the view's title ("" keeps the one shown)
	elements: int,    // Clay's elements it takes, about (node_cost)
	words:    int,    // the words of text Clay measures for it
	asks:     bool,   // it shows a decision's button: the user is asked something
}

Node_Kind :: enum u8 {
	Column,
	Row,
	Scroll,   // a column that scrolls when its children don't fit
	Spacer,   // takes the room left
	Divider,  // a line across
	Text,     // wraps at its parent's width
	Code,     // the editor's font, kept as it is; highlighted when it has `lines`
	Button,
	Textarea, // a Text_Area; Enter submits, Shift+Enter breaks the line
	Diff,     // `lines` removed and added, highlighted
	Select,   // a button showing the chosen option's label, opening a menu of `options`
}

Size_Kind :: enum u8 {
	Default, // what the node kind takes
	Fit,
	Grow,
	Fixed,
}

Size :: struct {
	kind:  Size_Kind,
	value: f32, // Fixed's
}

Align :: enum u8 {
	Start,
	Center,
	End,
}

Text_Style :: enum u8 {
	Body,
	Small,
	Heading,
	Bold,
}

// Theme colors by name
Color :: enum u8 {
	Default,
	Text,
	Text_Dim,
	Text_Faint,
	Text_Bright,
	Accent,
	Error,
	Panel,
	Background,
	Hover,
	Selected,
	Border,
	Code_Background,
	Added,
	Removed,
	Modified,
}

Node_Flag :: enum u8 {
	Disabled,
	Primary,    // a button in the accent color
	Keep_Text,  // a text area keeps its text when submitted
	Focus,      // a text area takes the keys when it first shows
	Follow,     // a scroll stays at its end as what it holds grows, unless scrolled up
	Wrap,       // a row puts its children on more lines when they don't fit on one
	Has_Value,  // a text area's `value` was given: its text is set when it changes
	Hears_Change, // it has an on_change (a text area posts its text as typed)
	Decision,   // a button or select only the user's own input acts on, not typo ctl's
}

// The key that presses a button (`key`) while no text area has the keys, or
// the one that has them is empty
Button_Key :: enum u8 {
	None,
	Enter,
	Escape,
}

Node :: struct {
	kind:       Node_Kind,
	id:         string, // the plugin's, or its place ("1.2.3"); unique in the tree
	first:      i32,    // children: nodes[first:][:count]
	count:      i32,
	width:      Size,
	height:     Size,
	padding:    [4]u16, // left, right, top, bottom
	gap:        u16,
	radius:     u8,
	align_x:    Align,
	align_y:    Align,
	color:      Color,  // text
	background: Color,
	border:     Color,
	style:      Text_Style,
	flags:      bit_set[Node_Flag],
	text:       string, // a text's, a code block's, a button's label, a text area's placeholder
	tip:        string, // a tooltip
	submits:    string, // a button's: the id of the text area it submits
	lines:      []Code_Line, // a highlighted code block's or a diff's
	runs:       []Run,
	more:       i32,         // its lines not drawn (NODE_MAX_LINES)
	options:    []Option,    // a select's
	value:      string,      // a select's value, a text area's text to set, a scroll's reveal
	history:    []string,    // a text area's earlier messages, oldest first (Up recalls)
	key:        Button_Key,  // a button's
	max_lines:  u16,         // a text's most lines shown, the last cut with "…" (0: all)
	spans:      []Text_Span, // a text's styled stretches and links, in order
}

// What a stretch of a text is drawn as
Span_Style :: enum u8 {
	Bold,
	Italic,
	Strike,
	Code, // the editor's font on the code background
}

Span_Styles :: bit_set[Span_Style; u8]

// A stretch of a text's bytes in some styles, or a link (Markdown's inline
// spans): the UI thread wraps such a text itself, a piece per style
Text_Span :: struct {
	start, end: u32,
	style:      Span_Styles,
	url:        string, // a link's destination ("" for none)
}

// A select's option
Option :: struct {
	value: string,
	label: string,
	tip:   string,
}


tree_destroy :: proc(t: ^Tree) {
	if t == nil do return

	virtual.arena_destroy(&t.arena)
	free(t, runtime.heap_allocator())
}


// --- Building ----------------------------------------------------------------------

// Why a tree was cut
@(private = "file")
Cut :: enum u8 {
	Nodes,
	Depth,
	Text,
	Runs,
	Elements,
	Words,
}

@(private = "file")
Builder :: struct {
	L:         ^lua.State,
	view:      u32,
	nodes:     [dynamic]Node,   // in the tree's arena
	handlers:  c.int,           // stack index of the view's new handler table
	text:      int,             // bytes of text so far
	runs:      int,             // highlighted lines and runs so far
	ids:       map[string]bool, // temp; the ids so far
	duplicate: string,          // temp; the first id the plugin used twice
	unnamed:   [Node_Kind]int,  // the widgets keeping state that have no id, by kind
	cut:       bit_set[Cut],
}

// The widgets whose state the UI thread keeps by their id (a text area's
// text, a scroll's place, a select's menu)
@(private = "file")
STATEFUL :: bit_set[Node_Kind]{.Textarea, .Scroll, .Select}

// The widgets that may be a decision: a button answering what the user is
// asked, a select choosing what only they may (how an agent asks before acting)
@(private = "file")
DECIDES :: bit_set[Node_Kind]{.Button, .Select}


// Flattens the node at `idx` (and those under it) for `view`; the view's
// handlers replace typo._handlers[view]. Returns the tree, what was wrong with
// it ("" if nothing) and whether it was cut. From a C function only: a Lua
// error while reading the plugin's tables (a metamethod's, the hook's, memory)
// frees the tree and goes on up
@(private)
tree_build :: proc(
	L: ^lua.State,
	view: u32,
	idx: c.int,
	title: string,
) -> (
	t: ^Tree,
	problem: string,
	cut: bool,
) {
	idx := absolute(L, idx)
	lua.L_checkstack(L, 4, "out of stack")

	// The Lua side runs in a protected call of its own
	b := Builder{L = L, view = view}
	lua.pushcclosure(L, build_protected, 0)
	lua.pushvalue(L, idx)
	lua.pushlightuserdata(L, &b)

	t = new(Tree, runtime.heap_allocator())
	if virtual.arena_init_growing(&t.arena) != nil {
		free(t, runtime.heap_allocator())
		lua.pop(L, 3)
		return nil, "a view's tree: out of memory", false
	}
	a := virtual.arena_allocator(&t.arena)
	b.nodes = make([dynamic]Node, 0, 64, a)
	b.ids = make(map[string]bool, context.temp_allocator)

	if lua.pcall(L, 2, 0, 0) != 0 {
		tree_destroy(t)
		lua.error(L)
	}

	t.nodes = b.nodes[:]
	t.title = utf8_cut(clean_text(title_line(title), a), TITLE_MAX)
	t.elements, t.words = keep_drawable(&b)
	t.asks = asks_user(t.nodes)
	return t, tree_problem(&b), b.cut != {}
}


// Whether the nodes show a decision's button the user can press: they are
// asked something (typo ctl's requests are turned away meanwhile)
@(private = "file")
asks_user :: proc(nodes: []Node) -> bool {
	for n in nodes {
		pressable := n.kind == .Button && .Disabled not_in n.flags
		if pressable && .Decision in n.flags {
			return true
		}
	}
	return false
}


// A view's title as a pane's header shows it: its first line, at most
// TITLE_MAX bytes of it (cut again once cleaned, which can lengthen it)
@(private = "file")
title_line :: proc(title: string) -> string {
	line := title
	if end := strings.index_any(line, "\r\n"); end >= 0 {
		line = line[:end]
	}
	return utf8_cut(line, TITLE_MAX)
}


@(private = "file")
build_protected :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	b := (^Builder)(lua.touserdata(L, 2))

	// The nodes, into the arena; the handlers, into a new table
	lua.newtable(L)
	b.handlers = lua.gettop(L)
	append(&b.nodes, Node{})
	fill_node(b, 1, 0, "", 0)

	// typo._handlers[view] = the new handlers
	lua.getglobal(L, "typo")
	lua.getfield(L, -1, "_handlers")
	lua.pushinteger(L, lua.Integer(b.view))
	lua.pushvalue(L, b.handlers)
	lua.settable(L, -3)
	return 0
}


// What was wrong with a tree (temp), or ""
@(private = "file")
tree_problem :: proc(b: ^Builder) -> string {
	parts: [dynamic]string
	parts.allocator = context.temp_allocator

	if .Nodes in b.cut {
		append(&parts, fmt.tprintf("cut at %d nodes", TREE_MAX_NODES))
	}
	if .Depth in b.cut {
		append(&parts, fmt.tprintf("cut %d deep", TREE_MAX_DEPTH))
	}
	if .Text in b.cut {
		append(&parts, fmt.tprintf("cut at %d KB of text", TREE_MAX_TEXT / 1024))
	}
	if .Runs in b.cut {
		append(&parts, fmt.tprintf("highlighting cut at %d lines and runs", TREE_MAX_RUNS))
	}
	if .Elements in b.cut {
		append(&parts, fmt.tprintf("lines cut at %d elements", TREE_MAX_ELEMENTS))
	}
	if .Words in b.cut {
		append(&parts, fmt.tprintf("text cut at %d words", TREE_MAX_WORDS))
	}
	if b.duplicate != "" {
		append(&parts, fmt.tprintf("the id %q is used more than once", b.duplicate))
	}
	unnamed := 0
	for kind in STATEFUL do unnamed += b.unnamed[kind]
	if unnamed > 0 {
		why := "text areas, scrolls or selects without an id: %d (their state goes " +
			"by their order among those of their kind)"
		append(&parts, fmt.tprintf(why, unnamed))
	}
	if len(parts) == 0 do return ""

	joined := strings.join(parts[:], ", ", context.temp_allocator)
	return fmt.tprintf("a view's tree: %s", joined)
}


// Fills nodes[at] from the table at `idx`, then its children after the nodes
// so far
@(private = "file")
fill_node :: proc(b: ^Builder, idx: c.int, at: int, place: string, depth: int) {
	L := b.L
	lua.L_checkstack(L, 4, "out of stack")
	a := b.nodes.allocator
	n: Node

	// What it is, and its id: the plugin's, or one it is given
	kind_name := field_string(L, idx, "kind")
	n.kind = node_kind(kind_name)
	id := field_id(L, idx, "id")
	if id == "" do id = unnamed_id(b, n.kind, place)
	n.id = unique_id(b, id, at)

	// Layout and look
	n.width = field_size(L, idx, "width")
	n.height = field_size(L, idx, "height")
	n.padding = field_padding(L, idx)
	n.gap = u16(clamp(field_number(L, idx, "gap"), 0, 1000))
	n.radius = u8(clamp(field_number(L, idx, "radius"), 0, 255))
	n.align_x = align_of(field_string(L, idx, "align_x"))
	n.align_y = align_of(field_string(L, idx, "align_y"))
	n.color = color_of(field_string(L, idx, "color"))
	n.background = color_of(field_string(L, idx, "background"))
	n.border = color_of(field_string(L, idx, "border"))
	n.style = style_of(field_string(L, idx, "style"))
	n.text = field_text(b, idx, text_key(n.kind))
	n.tip = field_text(b, idx, "tooltip")
	n.submits = strings.clone(field_id(L, idx, "submits"), a)

	// What the kind makes of its fields: Markdown becomes the nodes it shows
	switch {
	case kind_name == "markdown":
		fill_markdown(b, &n, at, depth)
		return
	case n.kind == .Code:
		lang := syntax.language_for_name(field_string(L, idx, "lang"))
		if lang != .None do highlight(b, &n, code_highlight(n.text, lang, a))
	case n.kind == .Diff:
		fill_diff(b, idx, &n)
	case n.kind == .Select:
		fill_select(b, idx, &n)
	case n.kind == .Textarea:
		fill_textarea(b, idx, &n)
	case n.kind == .Text:
		n.max_lines = u16(clamp(field_number(L, idx, "max_lines"), 0, 1000))
	case n.kind == .Button:
		n.key = key_of(field_string(L, idx, "key"))
	case n.kind == .Scroll:
		n.value = strings.clone(field_id(L, idx, "reveal"), a)
	}

	// Flags
	if field_bool(L, idx, "disabled") do n.flags += {.Disabled}
	if field_bool(L, idx, "primary") do n.flags += {.Primary}
	if field_bool(L, idx, "keep_text") do n.flags += {.Keep_Text}
	if field_bool(L, idx, "focus") do n.flags += {.Focus}
	if field_bool(L, idx, "follow") do n.flags += {.Follow}
	if n.kind == .Row && field_bool(L, idx, "wrap") {
		n.flags += {.Wrap}
	}
	if n.kind in DECIDES && field_bool(L, idx, "decision") {
		n.flags += {.Decision}
	}

	// Its handlers, by id and event (a text area's typing goes out only to
	// one that hears it)
	add_handler(b, idx, "on_click", n.id, .Click)
	add_handler(b, idx, "on_submit", n.id, .Submit)
	if add_handler(b, idx, "on_change", n.id, .Change) {
		n.flags += {.Hears_Change}
	}

	// Its children, in a run of their own, within the depth and the nodes left
	first, count := reserve(b, &n, at, int(lua.objlen(L, idx)), depth)

	// A child that isn't a node keeps its place as an empty spacer, with an id
	// of its own as every node has
	for i in 0 ..< count {
		at := first + i
		under := child_place(place, i + 1)
		lua.rawgeti(L, idx, c.int(i + 1))
		if lua.type(L, -1) == .TABLE {
			fill_node(b, lua.gettop(L), at, under, depth + 1)
		} else {
			spacer := Node{kind = .Spacer, width = {.Fixed, 0}}
			spacer.id = unique_id(b, under, at)
			b.nodes[at] = spacer
		}
		lua.pop(L, 1)
	}
}


// --- Nodes the host makes ----------------------------------------------------------

// Highlighted lines and runs for a code block or a diff: at most
// NODE_MAX_LINES lines, within the tree's TREE_MAX_RUNS. Past it the runs go
// (drawn plain), then a diff's lines past it
@(private = "file")
highlight :: proc(b: ^Builder, n: ^Node, code: Code) {
	n.text = code.text
	lines := code.lines[:]
	runs := code.runs[:]

	// The lines drawn, and the runs they have
	if len(lines) > NODE_MAX_LINES {
		n.more = i32(len(lines) - NODE_MAX_LINES)
		lines = lines[:NODE_MAX_LINES]
		last := lines[len(lines) - 1]
		runs = runs[:last.first + last.count]
	}

	if b.runs + len(lines) + len(runs) > TREE_MAX_RUNS {
		b.cut += {.Runs}
		runs = nil
		for &line in lines {
			line.first = 0
			line.count = 0
		}
		if n.kind == .Code {
			lines = nil
			n.more = 0 // drawn whole, plain
		} else {
			keep := clamp(TREE_MAX_RUNS - b.runs, 0, len(lines))
			n.more += i32(len(lines) - keep)
			lines = lines[:keep]
		}
	}
	b.runs += len(lines) + len(runs)
	n.lines = lines
	n.runs = runs
}


// What a node takes of Clay's elements (about: a few for the node, a row, a
// gutter and a text or more per line) and words measured. Generous, so a
// tree's estimate stays above what plugin_view.odin declares
@(private)
node_cost :: proc(n: ^Node) -> (elements, words: int) {
	elements = 4
	if len(n.spans) > 0 {
		// A row a line, and a piece a line and two a span, each a text in a
		// box with a line through it at most; the rest plain or "…"
		rows := rich_rows(n)
		spans := len(n.spans)
		elements += 1 + 4 * rows + 6 * spans
		return elements, words_in(n.text) + rows + 2 * spans + 2
	}
	if len(n.lines) == 0 {
		return elements, words_in(n.text)
	}

	for line in n.lines {
		runs := line_runs(n, line)
		elements += 3 + max(len(runs), 1)
		words += 1 // the sign or gap
		if len(runs) == 0 {
			words += words_in(line_text(n, line))
		}
		for run in runs {
			if run.start <= run.end && int(run.end) <= len(n.text) {
				words += words_in(n.text[run.start:run.end])
			}
		}
	}
	if n.more > 0 {
		elements += 2
		words += 4
	}
	return
}


// The most lines the UI thread lays a text with spans out on itself
rich_rows :: proc(n: ^Node) -> int {
	return len(n.text) / RICH_LINE_BYTES + strings.count(n.text, "\n") + 1
}


// A line's runs, or none if they aren't the node's
line_runs :: proc(n: ^Node, line: Code_Line) -> []Run {
	if int(line.first) + int(line.count) > len(n.runs) do return nil
	return n.runs[line.first:][:line.count]
}


// A line's text, or "" if it isn't in the node's
line_text :: proc(n: ^Node, line: Code_Line) -> string {
	if line.start > line.end || int(line.end) > len(n.text) {
		return ""
	}
	return n.text[line.start:line.end]
}


// The words Clay measures in a text: it breaks at spaces and line breaks
@(private = "file")
words_in :: proc(s: string) -> int {
	if s == "" do return 0

	count := 1
	for i in 0 ..< len(s) {
		if s[i] == ' ' || s[i] == '\n' {
			count += 1
		}
	}
	return count
}


// Keeps the tree within TREE_MAX_ELEMENTS and TREE_MAX_WORDS: past the
// elements, texts lose their spans (drawn plain) if even nodes without their
// lines are too many, then nodes their lines (shown as their text, or a note);
// past the words, nodes lose their text. Returns what it takes
@(private = "file")
keep_drawable :: proc(b: ^Builder) -> (elements, words: int) {
	// What the tree takes with no node's lines: texts' spans go from the
	// first while it is too much, so what is newest, at the end, keeps them
	least := 0
	for &n in b.nodes {
		least += bare_cost(&n)
	}
	for &n in b.nodes {
		if least <= TREE_MAX_ELEMENTS do break
		if len(n.spans) == 0 do continue

		before := bare_cost(&n)
		n.spans = nil
		least += bare_cost(&n) - before
		b.cut += {.Elements}
	}

	// Lines, from the first, while the whole tree still fits
	for &n in b.nodes {
		if len(n.lines) == 0 do continue

		e, _ := node_cost(&n)
		bare := bare_cost(&n)
		if least - bare + e > TREE_MAX_ELEMENTS {
			b.cut += {.Elements}
			drop_lines(&n)
			continue
		}
		least += e - bare
	}

	// Text, from the first, within the words
	for &n in b.nodes {
		e, w := node_cost(&n)
		if w > 0 && words + w > TREE_MAX_WORDS {
			b.cut += {.Words}
			n.text = ""
			n.spans = nil
			n.lines = nil
			n.runs = nil
			n.more = 0
			e, w = node_cost(&n)
		}
		elements += e
		words += w
	}
	return
}


// What a node takes without its lines
@(private = "file")
bare_cost :: proc(n: ^Node) -> int {
	bare := n^
	if len(bare.lines) > 0 do drop_lines(&bare)
	e, _ := node_cost(&bare)
	return e
}


// A code block drawn plain, a diff as a note that it isn't shown
@(private = "file")
drop_lines :: proc(n: ^Node) {
	n.lines = nil
	n.runs = nil
	n.more = 0
	if n.kind == .Diff do n.text = DIFF_NOT_SHOWN
}


// What a diff shows instead of lines it can't
DIFF_NOT_SHOWN :: "The diff is too large to show here"


// A diff of the `old` and `new` texts, highlighted for `path`'s language
@(private = "file")
fill_diff :: proc(b: ^Builder, idx: c.int, n: ^Node) {
	a := b.nodes.allocator

	// Both sides or none: a side cut to "" would show as all of it removed
	room := TREE_MAX_TEXT - b.text
	if field_len(b.L, idx, "old") + field_len(b.L, idx, "new") > room {
		b.cut += {.Text}
		n.text = DIFF_NOT_SHOWN
		return
	}

	old := field_text(b, idx, "old")
	new := field_text(b, idx, "new")
	lang := syntax.language_for_path(field_string(b.L, idx, "path"))
	highlight(b, n, code_diff(old, new, lang, a))
}


// The length of a string field, 0 if it isn't one
@(private = "file")
field_len :: proc(L: ^lua.State, idx: c.int, key: cstring) -> int {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)
	if lua.type(L, -1) != .STRING do return 0
	return len(lua_string(L, -1))
}


// A select's options ({value, label, tooltip}, at most SELECT_MAX_OPTIONS) and
// the chosen one, whose label it shows
@(private = "file")
fill_select :: proc(b: ^Builder, idx: c.int, n: ^Node) {
	L := b.L
	a := b.nodes.allocator
	n.value = field_text(b, idx, "value", exact = true)

	lua.getfield(L, idx, "options")
	defer lua.pop(L, 1)
	if lua.type(L, -1) != .TABLE do return

	list := lua.gettop(L)
	count := min(int(lua.objlen(L, list)), SELECT_MAX_OPTIONS)
	options := make([dynamic]Option, 0, count, a)
	for i in 1 ..= count {
		lua.rawgeti(L, list, c.int(i))
		if lua.type(L, -1) == .TABLE {
			item := lua.gettop(L)
			o := Option {
				value = field_text(b, item, "value", exact = true),
				label = field_text(b, item, "label"),
				tip   = field_text(b, item, "tooltip"),
			}
			if o.label == "" do o.label = clean_text(o.value, a)
			append(&options, o)
		}
		lua.pop(L, 1)
	}
	n.options = options[:]

	for o in n.options {
		if o.value == n.value do n.text = o.label
	}
	if n.text == "" do n.text = clean_text(n.value, a)
}


// A text area's text to set (`value`, when given) and its history, the last
// TEXTAREA_HISTORY_MAX entries of it
@(private = "file")
fill_textarea :: proc(b: ^Builder, idx: c.int, n: ^Node) {
	L := b.L
	lua.getfield(L, idx, "value")
	given := lua.type(L, -1) == .STRING
	lua.pop(L, 1)
	if given {
		n.value = field_text(b, idx, "value")
		n.flags += {.Has_Value}
	}

	lua.getfield(L, idx, "history")
	defer lua.pop(L, 1)
	if lua.type(L, -1) != .TABLE do return

	list := lua.gettop(L)
	total := int(lua.objlen(L, list))
	first := max(total - TEXTAREA_HISTORY_MAX, 0)
	history := make([dynamic]string, 0, total - first, b.nodes.allocator)
	for i in first + 1 ..= total {
		lua.rawgeti(L, list, c.int(i))
		if lua.type(L, -1) == .STRING {
			s := lua_string(L, -1)
			if b.text + len(s) > TREE_MAX_TEXT {
				b.cut += {.Text}
			} else {
				entry := clean_text(s, b.nodes.allocator)
				b.text += len(entry)
				append(&history, entry)
			}
		}
		lua.pop(L, 1)
	}
	n.history = history[:]
}


@(private = "file")
key_of :: proc(name: string) -> Button_Key {
	switch strings.to_lower(name, context.temp_allocator) {
	case "enter":            return .Enter
	case "escape", "esc":    return .Escape
	}
	return .None
}


// A Markdown node: a column of what its `text` shows, a node or a few per
// block, counted against the tree's limits as any nodes are
@(private = "file")
fill_markdown :: proc(b: ^Builder, n: ^Node, at: int, depth: int) {
	n.kind = .Column
	if n.gap == 0 do n.gap = 8
	if n.width.kind == .Default do n.width = {.Grow, 0}

	// Its text counts as the blocks' texts do, not twice
	blocks := markdown_parse(n.text)
	b.text -= len(n.text)
	n.text = ""
	md := Md_Context{color = n.color, id = n.id}
	md_children(b, n, at, blocks, md, depth)
}


// A node's id under a Markdown node is its place under it ("md.3", "md.3.1"),
// so it stays the same whatever comes before the Markdown node in the tree (a
// selection in a code block is kept by its node's id)
@(private = "file")
Md_Context :: struct {
	color: Color,  // of its text
	id:    string, // the parent's, which its children's ids start with
}


// Fills nodes[at] (`n`, its look set) with a node per block as its children
@(private = "file")
md_children :: proc(
	b: ^Builder,
	n: ^Node,
	at: int,
	blocks: []Md_Block,
	md: Md_Context,
	depth: int,
) {
	first, count := reserve(b, n, at, len(blocks), depth)
	for i in 0 ..< count {
		md_block(b, first + i, i, blocks[i], md, depth + 1)
	}
}


// Children for nodes[at]: a run of up to `want` after the nodes so far, within
// the depth and the nodes left. Sets the node (`n`) there; where they start,
// and how many
@(private = "file")
reserve :: proc(b: ^Builder, n: ^Node, at, want, depth: int) -> (first, count: int) {
	count = want
	if count > 0 && depth >= TREE_MAX_DEPTH {
		count = 0
		b.cut += {.Depth}
	}
	room := TREE_MAX_NODES - len(b.nodes)
	if count > room {
		count = max(room, 0)
		b.cut += {.Nodes}
	}

	first = len(b.nodes)
	n.first = i32(first)
	n.count = i32(count)
	b.nodes[at] = n^
	resize(&b.nodes, len(b.nodes) + count)
	return
}


// The node (and those under it) for a block of Markdown, at nodes[at], the
// `place`th under its parent
@(private = "file")
md_block :: proc(
	b: ^Builder,
	at, place: int,
	block: Md_Block,
	md: Md_Context,
	depth: int,
) {
	a := b.nodes.allocator
	n := Node{kind = .Text, color = md.color}
	n.id = unique_id(b, fmt.tprintf("%s.%d", md.id, place), at)

	switch block.kind {
	case .Paragraph:
		n.text = md_text(b, block.text)
		n.spans = md_spans(b, n.text, block.spans)
	case .Heading:
		n.text = md_text(b, block.text)
		n.spans = md_spans(b, n.text, block.spans)
		n.style = block.level <= 2 ? .Heading : .Bold
	case .Rule:
		n.kind = .Divider
	case .Table:
		n.kind = .Code
		n.text = md_text(b, block.text)
	case .Code:
		n.kind = .Code
		n.text = md_text(b, block.text)
		lang := syntax.language_for_name(block.lang)
		if lang != .None do highlight(b, &n, code_highlight(n.text, lang, a))

	case .Item:
		// Its marker, then its text, wrapping beside it
		n.kind = .Row
		n.gap = 6
		n.padding[0] = u16(min(block.level, 8) * 16)
		first, count := reserve(b, &n, at, 2, depth)
		parts := [2]Node {
			{kind = .Text, color = .Text_Dim, text = md_text(b, block.marker)},
			{kind = .Text, color = md.color, text = md_text(b, block.text)},
		}
		parts[1].spans = md_spans(b, parts[1].text, block.spans)
		for i in 0 ..< count {
			part := parts[i]
			part.id = unique_id(b, fmt.tprintf("%s.%d", n.id, i), first + i)
			b.nodes[first + i] = part
		}
		return

	case .Quote:
		// A bar, then what it quotes, as far as the nodes left go
		n.kind = .Row
		n.gap = 10
		first, count := reserve(b, &n, at, 2, depth)
		if count > 0 {
			bar := Node{kind = .Column, width = {.Fixed, 3}, height = {.Grow, 0}}
			bar.background = .Border
			bar.id = unique_id(b, fmt.tprintf("%s.0", n.id), first)
			b.nodes[first] = bar
		}
		if count > 1 {
			body := Node{kind = .Column, width = {.Grow, 0}, gap = 6, color = .Text_Dim}
			body.id = unique_id(b, fmt.tprintf("%s.1", n.id), first + 1)
			quoted := Md_Context{color = .Text_Dim, id = body.id}
			md_children(b, &body, first + 1, markdown_parse(block.text), quoted, depth + 1)
		}
		return
	}
	b.nodes[at] = n
}


// A block's text in the arena, counted against TREE_MAX_TEXT ("" past it)
@(private = "file")
md_text :: proc(b: ^Builder, text: string) -> string {
	if b.text + len(text) > TREE_MAX_TEXT {
		b.cut += {.Text}
		return ""
	}
	b.text += len(text)
	return strings.clone(text, b.nodes.allocator)
}


// A block's spans in the arena, their links counted against TREE_MAX_TEXT and
// the spans against TREE_MAX_RUNS (none past either, or for a text cut)
@(private = "file")
md_spans :: proc(b: ^Builder, text: string, spans: []Text_Span) -> []Text_Span {
	if len(spans) == 0 || text == "" {
		return nil
	}

	links := 0
	for span in spans do links += len(span.url)
	if b.text + links > TREE_MAX_TEXT {
		b.cut += {.Text}
		return nil
	}
	if b.runs + len(spans) > TREE_MAX_RUNS {
		b.cut += {.Runs}
		return nil
	}
	b.text += links
	b.runs += len(spans)

	out := make([]Text_Span, len(spans), b.nodes.allocator)
	for span, i in spans {
		out[i] = span
		out[i].url = strings.clone(span.url, b.nodes.allocator)
	}
	return out
}


// The id of a node the plugin gave none (temp): a widget keeping state goes by
// its order among those of its kind ("textarea:1"), which nodes of other
// kinds coming and going before it don't change; any other node by its place
@(private = "file")
unnamed_id :: proc(b: ^Builder, kind: Node_Kind, place: string) -> string {
	if kind not_in STATEFUL do return place

	b.unnamed[kind] += 1
	name := "textarea"
	#partial switch kind {
	case .Scroll: name = "scroll"
	case .Select: name = "select"
	}
	return fmt.tprintf("%s:%d", name, b.unnamed[kind])
}


// A child's place: "1", "1.2", "1.2.3" (temp)
@(private = "file")
child_place :: proc(place: string, i: int) -> string {
	if place == "" do return fmt.tprintf("%d", i)
	return fmt.tprintf("%s.%d", place, i)
}


// `id` unless the tree has it already, then a variant of it (in the arena):
// ids key widget state, events and Clay's elements
@(private = "file")
unique_id :: proc(b: ^Builder, id: string, at: int) -> string {
	out := id
	if out in b.ids {
		if b.duplicate == "" do b.duplicate = strings.clone(id, context.temp_allocator)
		for i := at; (out in b.ids); i += 1 {
			out = fmt.tprintf("%s#%d", id, i)
		}
	}

	out = strings.clone(out, b.nodes.allocator)
	b.ids[out] = true
	return out
}


// handlers[id .. "\0" .. event] = the function in `field`, if there is one
@(private = "file")
add_handler :: proc(
	b: ^Builder,
	idx: c.int,
	field: cstring,
	id: string,
	event: Ui_Event,
) -> (
	found: bool,
) {
	L := b.L
	lua.getfield(L, idx, field)
	if lua.type(L, -1) != .FUNCTION {
		lua.pop(L, 1)
		return false
	}

	key := fmt.tprintf("%s\x00%s", id, UI_EVENT_NAMES[event])
	push_string(L, key)
	lua.insert(L, -2)
	lua.rawset(L, b.handlers)
	return true
}


// The field with a node's text: a text's, a code block's or a button's; a
// text area's placeholder
@(private = "file")
text_key :: proc(kind: Node_Kind) -> cstring {
	#partial switch kind {
	case .Button:   return "label"
	case .Textarea: return "placeholder"
	}
	return "text"
}


// --- Text --------------------------------------------------------------------------

// A text field in the arena, cleaned, or kept `exact` (a select's values, which
// go back to the plugin); "" once the tree's text (TREE_MAX_TEXT) is spent
@(private = "file")
field_text :: proc(b: ^Builder, idx: c.int, key: cstring, exact := false) -> string {
	L := b.L
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)

	t := lua.type(L, -1)
	if t != .STRING && t != .NUMBER {
		return ""
	}

	s := lua_string(L, -1)
	if b.text + len(s) > TREE_MAX_TEXT {
		b.cut += {.Text}
		return ""
	}
	out := exact ? strings.clone(s, b.nodes.allocator) : clean_text(s, b.nodes.allocator)
	b.text += len(out)
	return out
}


// Text as fonts can draw it, which Clay and SDL_ttf don't do for us: CRLF and
// lone CRs as line breaks, tabs as spaces to the next of every TAB_WIDTH
// columns, escape sequences and other control characters gone, bytes that
// aren't UTF-8 as U+FFFD. Text that needs none of it is copied as it is
@(private)
clean_text :: proc(s: string, allocator := context.allocator) -> string {
	if text_clean(s) do return strings.clone(s, allocator)

	sb := strings.builder_make(0, len(s), allocator)
	col := 0
	for i := 0; i < len(s); {
		b := s[i]
		switch {
		case b == '\r':
			strings.write_byte(&sb, '\n')
			col = 0
			i += 2 if i + 1 < len(s) && s[i + 1] == '\n' else 1
		case b == '\n':
			strings.write_byte(&sb, '\n')
			col = 0
			i += 1
		case b == '\t':
			spaces := TAB_WIDTH - col % TAB_WIDTH
			for _ in 0 ..< spaces do strings.write_byte(&sb, ' ')
			col += spaces
			i += 1
		case b == 0x1b:
			i = escape_end(s, i)
		case b < 0x20 || b == 0x7f:
			i += 1
		case b < 0x80:
			strings.write_byte(&sb, b)
			col += 1
			i += 1
		case:
			// A character: kept unless it isn't UTF-8 or is a C1 control
			r, size := utf8.decode_rune(s[i:])
			switch {
			case r == utf8.RUNE_ERROR && size <= 1:
				strings.write_rune(&sb, utf8.RUNE_ERROR)
				col += 1
			case r >= 0x80 && r <= 0x9f:
			case:
				strings.write_string(&sb, s[i:][:size])
				col += 1
			}
			i += max(size, 1)
		}
	}
	return strings.to_string(sb)
}


// Whether text has nothing clean_text changes
@(private = "file")
text_clean :: proc(s: string) -> bool {
	wide := false
	for i in 0 ..< len(s) {
		b := s[i]
		control := (b < 0x20 && b != '\n') || b == 0x7f
		if control do return false
		if b >= 0x80 do wide = true

		// U+0080 to U+009F, the C1 controls
		c1 := b == 0xc2 && i + 1 < len(s) && s[i + 1] >= 0x80 && s[i + 1] <= 0x9f
		if c1 do return false
	}
	return !wide || utf8.valid_string(s)
}


// Where an escape sequence starting at s[i] (ESC) ends: CSI to its final byte,
// OSC and other strings to BEL or ST, others after their one byte
@(private = "file")
escape_end :: proc(s: string, i: int) -> int {
	j := i + 1
	if j >= len(s) do return j

	switch s[j] {
	case '[':
		// Parameters and intermediates, then the final byte
		for j += 1; j < len(s); j += 1 {
			final := s[j] >= 0x40 && s[j] <= 0x7e
			if final do return j + 1
			if s[j] < 0x20 do return j
		}
		return j
	case ']', 'P', 'X', '^', '_':
		for j += 1; j < len(s); j += 1 {
			if s[j] == 0x07 do return j + 1

			terminator := s[j] == 0x1b && j + 1 < len(s) && s[j + 1] == '\\'
			if terminator do return j + 2
		}
		return j
	}
	return j + 1
}


// --- Fields ------------------------------------------------------------------------

// A name field (temp), at most NAME_MAX bytes of it, or ""
@(private = "file")
field_string :: proc(L: ^lua.State, idx: c.int, key: cstring) -> string {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)

	t := lua.type(L, -1)
	if t != .STRING && t != .NUMBER {
		return ""
	}
	return strings.clone(utf8_cut(lua_string(L, -1), NAME_MAX), context.temp_allocator)
}


// An id the plugin gave (temp): at most ID_MAX bytes, with no "/", which
// starts the names the UI thread gives a node's parts ("<id>/copy")
@(private = "file")
field_id :: proc(L: ^lua.State, idx: c.int, key: cstring) -> string {
	id := utf8_cut(field_string(L, idx, key), ID_MAX)
	if strings.index_byte(id, '/') < 0 do return id

	escaped, _ := strings.replace_all(id, "/", "|", context.temp_allocator)
	return escaped
}


@(private = "file")
field_number :: proc(L: ^lua.State, idx: c.int, key: cstring) -> f64 {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)

	if lua.type(L, -1) != .NUMBER do return 0
	return f64(lua.tonumber(L, -1))
}


@(private = "file")
field_bool :: proc(L: ^lua.State, idx: c.int, key: cstring) -> bool {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)

	return bool(lua.toboolean(L, -1))
}


// "grow", "fit" or a number of layout units
@(private = "file")
field_size :: proc(L: ^lua.State, idx: c.int, key: cstring) -> Size {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)

	#partial switch lua.type(L, -1) {
	case .NUMBER:
		return {.Fixed, f32(clamp(lua.tonumber(L, -1), 0, 100_000))}
	case .STRING:
		switch lua_string(L, -1) {
		case "grow": return {.Grow, 0}
		case "fit":  return {.Fit, 0}
		}
	}
	return {}
}


// `padding`: a number for every side, or a table of left, right, top, bottom,
// x (left and right) and y (top and bottom)
@(private = "file")
field_padding :: proc(L: ^lua.State, idx: c.int) -> (out: [4]u16) {
	lua.getfield(L, idx, "padding")
	defer lua.pop(L, 1)

	#partial switch lua.type(L, -1) {
	case .NUMBER:
		v := u16(clamp(lua.tonumber(L, -1), 0, 1000))
		return {v, v, v, v}
	case .TABLE:
		top := lua.gettop(L)
		x := u16(clamp(field_number(L, top, "x"), 0, 1000))
		y := u16(clamp(field_number(L, top, "y"), 0, 1000))
		out = {x, x, y, y}
		sides := [4]cstring{"left", "right", "top", "bottom"}
		for side, i in sides {
			lua.getfield(L, top, side)
			if lua.type(L, -1) == .NUMBER {
				out[i] = u16(clamp(lua.tonumber(L, -1), 0, 1000))
			}
			lua.pop(L, 1)
		}
	}
	return
}


@(private = "file")
node_kind :: proc(name: string) -> Node_Kind {
	switch name {
	case "row":      return .Row
	case "scroll":   return .Scroll
	case "spacer":   return .Spacer
	case "divider":  return .Divider
	case "text":     return .Text
	case "code":     return .Code
	case "button":   return .Button
	case "textarea": return .Textarea
	case "diff":     return .Diff
	case "select":   return .Select
	}
	return .Column
}


@(private = "file")
align_of :: proc(name: string) -> Align {
	switch name {
	case "center": return .Center
	case "end":    return .End
	}
	return .Start
}


@(private = "file")
style_of :: proc(name: string) -> Text_Style {
	switch name {
	case "small":   return .Small
	case "heading": return .Heading
	case "bold":    return .Bold
	}
	return .Body
}


@(private = "file")
color_of :: proc(name: string) -> Color {
	switch name {
	case "text":        return .Text
	case "dim":         return .Text_Dim
	case "faint":       return .Text_Faint
	case "bright":      return .Text_Bright
	case "accent":      return .Accent
	case "error":       return .Error
	case "panel":       return .Panel
	case "background":  return .Background
	case "hover":       return .Hover
	case "selected":    return .Selected
	case "border":      return .Border
	case "code":        return .Code_Background
	case "added":       return .Added
	case "removed":     return .Removed
	case "modified":    return .Modified
	}
	return .Default
}
