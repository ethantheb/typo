package plugins

// What of a view's tree can be selected and copied, worked out on the plugin's
// thread as the tree is built: its texts, code and diffs in reading order (the
// nodes themselves are stored a level at a time), what sets each apart from
// the one before it in copied text, and the markers of list items. The UI
// thread selects in them (plugin_select.odin)

import "core:c"
import "core:hash"
import "core:mem"
import "core:strings"

import lua "../../vendor/luajit"


// The most bytes of `copy` text a tree holds, beside the text it shows; past
// it a node has none, and what it shows is copied instead
TREE_MAX_COPY :: 1024 * 1024

// A node whose text can be selected
Tree_Text :: struct {
	node:   i32,        // nodes[node]
	region: i32,        // the outermost scroll it is in, -1 for none
	before: Text_Break, // between it and the text before it
	key:    u64,        // its node's id, hashed: finds it in a newer tree
	marker: string,     // a list item's, as it shows ("•", "2."), or ""
	level:  u8,         // the item's indentation (0, 1, ...)
}

// What sets a text apart from the one before it in copied text
Text_Break :: enum u8 {
	Paragraph, // an empty line
	Line,      // a line break
	Space,     // beside each other in a row
}

@(private = "file")
Walk :: struct {
	nodes:  []Node,
	texts:  [dynamic]Tree_Text,
	before: Text_Break, // for the next text found
}


// The tree's texts in reading order, and each node's place among them (-1 for
// one that isn't one)
find_texts :: proc(nodes: []Node, a: mem.Allocator) -> (texts: []Tree_Text, places: []i32) {
	w := Walk {
		nodes = nodes,
		texts = make([dynamic]Tree_Text, a),
	}
	if len(nodes) > 0 do walk_node(&w, 0, -1)

	places = make([]i32, len(nodes), a)
	for &place in places do place = -1
	for text, i in w.texts {
		places[text.node] = i32(i)
	}
	return w.texts[:], places
}


// A node's id as the UI thread compares it to find a text again
id_hash :: proc(id: string) -> u64 {
	return hash.fnv64a(transmute([]u8)id)
}


// Where a text's bytes that can be selected end: a diff's lines not drawn
// ("… N more lines") are left out
text_end :: proc(n: ^Node) -> int {
	if n.kind != .Diff do return len(n.text)
	if len(n.lines) == 0 do return 0
	return int(n.lines[len(n.lines) - 1].end)
}


// Adds the texts at nodes[at] and under it; whether there were any
@(private = "file")
walk_node :: proc(w: ^Walk, at, region: i32) -> bool {
	n := &w.nodes[at]
	#partial switch n.kind {
	case .Text, .Code, .Diff:
		if text_end(n) == 0 do return false

		text := Tree_Text{node = at, region = region, before = w.before, key = id_hash(n.id)}
		append(&w.texts, text)
		return true
	case .Ring, .Actions, .Popup:
		// Shown apart from the pane's text: in a tooltip, the header, over it
		return false
	}

	region := region
	if n.kind == .Scroll && region < 0 {
		region = at
	}

	// Its children; the break before one's text is this container's once a
	// child before it had some
	marker := ""
	last: ^Node
	for i in n.first ..< n.first + n.count {
		child := &w.nodes[i]
		if .List_Marker in child.flags {
			marker = child.text
			continue
		}

		if last != nil do w.before = break_between(w, n, last, child)
		first := len(w.texts)
		if !walk_node(w, i, region) do continue

		last = child
		if marker != "" {
			w.texts[first].marker = marker
			w.texts[first].level = u8(min(n.padding[0] / LIST_INDENT, 255))
			marker = ""
		}
	}
	return last != nil
}


// What sets two children of a container apart: texts side by side are a space
// apart, a scroll's children and Markdown's blocks a paragraph, list items and
// what else is stacked a line
@(private = "file")
break_between :: proc(w: ^Walk, parent, a, b: ^Node) -> Text_Break {
	switch {
	case parent.kind == .Row:
		return a.kind == .Text && b.kind == .Text ? .Space : .Line
	case parent.kind == .Scroll:
		return .Paragraph
	case .Markdown in parent.flags:
		return is_item(w, a) && is_item(w, b) ? .Line : .Paragraph
	}
	return .Line
}


// Whether a node is a list item's row: its marker, then its text
@(private = "file")
is_item :: proc(w: ^Walk, n: ^Node) -> bool {
	return n.kind == .Row && n.count > 0 && .List_Marker in w.nodes[n.first].flags
}


// A node's text for the clipboard: `copy` a string, or true for the node's own
// text exactly as given (Markdown's source), and the node a button `copies`.
// Past TREE_MAX_COPY it has none
@(private)
fill_copy :: proc(L: ^lua.State, idx: c.int, n: ^Node, copied: ^int, a: mem.Allocator) {
	if id := field_id(L, idx, "copies"); id != "" {
		n.copies = strings.clone(id, a)
	}

	lua.getfield(L, idx, "copy")
	defer lua.pop(L, 1)

	#partial switch lua.type(L, -1) {
	case .STRING:
		n.copy = copy_field(L, -1, copied, a)
	case .BOOLEAN:
		if !lua.toboolean(L, -1) do return

		lua.getfield(L, idx, "text")
		if lua.type(L, -1) == .STRING {
			n.copy = copy_field(L, -1, copied, a)
		}
		lua.pop(L, 1)
	}
}


@(private = "file")
copy_field :: proc(L: ^lua.State, idx: c.int, copied: ^int, a: mem.Allocator) -> string {
	s := lua_string(L, idx)
	if copied^ + len(s) > TREE_MAX_COPY do return ""

	copied^ += len(s)
	return strings.clone(s, a)
}
