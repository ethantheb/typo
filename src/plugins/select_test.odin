package plugins

// What of a tree can be selected (select.odin): its texts in reading order (not
// those of a popup or a ring's tooltip),
// what sets each apart, list items' markers, and the `copy` text of nodes

import "core:fmt"
import "core:strings"
import "core:testing"


@(private = "file")
TEXTS_SOURCE :: `
typo.ui.register_pane("k", { render = function(view)
  return ui.column({}, {
    ui.actions({ ui.button({ id = "new", icon = "plus" }) }),
    ui.popup({ id = "pop" }, { ui.text("in a popup") }),
    ui.ring({ id = "ring", value = 0.5 }, { ui.text("in a tooltip") }),
    ui.text("status"),
    ui.scroll({ id = "log" }, {
      ui.markdown("# Title\n\nA para\n\n- one\n  1. two\n- three\n\nEnd",
        { id = "md", copy = true }),
      ui.column({ id = "card", copy = "the card" }, {
        ui.row({}, { ui.text("name"), ui.text("value"), ui.button({ id = "b", label = "Press" }) }),
        ui.code("x\ny", { id = "code" }),
      }),
      ui.diff({ id = "none", old = "same", new = "same" }),
    }),
    ui.button({ id = "copy", label = "Copy", copies = "md", shown_on = "log" }),
    ui.text("last"),
  })
end })
`


@(test)
test_texts_in_reading_order :: proc(t: ^testing.T) {
	p := start_test_plugin(TEXTS_SOURCE)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	tree := out.tree
	defer tree_destroy(tree)

	Want :: struct {
		text:   string,
		before: Text_Break,
		marker: string,
		level:  u8,
		inside: bool, // the scroll
	}
	wanted := []Want {
		{"status", .Paragraph, "", 0, false},
		{"Title", .Line, "", 0, true},
		{"A para", .Paragraph, "", 0, true},
		{"one", .Paragraph, "•", 0, true},
		{"two", .Line, "1.", 1, true},
		{"three", .Line, "•", 0, true},
		{"End", .Paragraph, "", 0, true},
		{"name", .Paragraph, "", 0, true},
		{"value", .Space, "", 0, true},
		{"x\ny", .Line, "", 0, true},
		{"last", .Line, "", 0, false},
	}
	testing.expect_value(t, len(tree.texts), len(wanted))
	if len(tree.texts) != len(wanted) do return

	for want, i in wanted {
		text := tree.texts[i]
		node := tree.nodes[text.node]
		testing.expect_value(t, node.text, want.text)
		testing.expect_value(t, text.marker, want.marker)
		testing.expect_value(t, text.level, want.level)
		testing.expect_value(t, text.region >= 0, want.inside)
		testing.expect_value(t, int(tree.places[text.node]), i)
		if i > 0 {
			testing.expectf(t, text.before == want.before, "%s: %v", want.text, text.before)
		}
	}
}


// `copy = true` is the Markdown as given, a string is itself; `copies` is the
// node's id
@(test)
test_copy_texts :: proc(t: ^testing.T) {
	p := start_test_plugin(TEXTS_SOURCE)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)

	seen := 0
	for n in out.tree.nodes {
		switch n.id {
		case "md":
			seen += 1
			testing.expect_value(t, n.copy, "# Title\n\nA para\n\n- one\n  1. two\n- three\n\nEnd")
		case "card":
			seen += 1
			testing.expect_value(t, n.copy, "the card")
		case "copy":
			seen += 1
			testing.expect_value(t, n.copies, "md")
			testing.expect_value(t, n.shown_on, "log")
		case:
			testing.expect_value(t, n.copy, "")
		}
	}
	testing.expect_value(t, seen, 3)
}


// A tree holds TREE_MAX_COPY of it; a node past that has none
@(test)
test_copy_text_capped :: proc(t: ^testing.T) {
	SOURCE :: `
typo.ui.register_pane("k", { render = function(view)
  local big = string.rep("x", SIZE)
  return ui.column({}, {
    ui.column({ id = "a", copy = big }, {}),
    ui.column({ id = "b", copy = big }, {}),
    ui.column({ id = "c", copy = "small" }, {}),
  })
end })
`
	size := fmt.tprint(TREE_MAX_COPY * 2 / 3)
	source, _ := strings.replace_all(SOURCE, "SIZE", size, context.temp_allocator)
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)

	total := 0
	for n in out.tree.nodes {
		total += len(n.copy)
		if n.id == "a" do testing.expect_value(t, len(n.copy), TREE_MAX_COPY * 2 / 3)
		if n.id == "b" do testing.expect_value(t, len(n.copy), 0)
		if n.id == "c" do testing.expect_value(t, n.copy, "small")
	}
	testing.expect(t, total <= TREE_MAX_COPY)
}


// Code and diffs copy with the tabs they were given, whole or in part
@(test)
test_copied_tabs :: proc(t: ^testing.T) {
	p := start_test_plugin(`
		typo.ui.register_pane("k", { render = function(view)
		  return ui.column({}, {
		    ui.code("if x:\n\tpass\t# é", { id = "code" }),
		    ui.diff({ id = "diff", old = "", new = "\tone\n\t\ttwo" }),
		    ui.markdown("~~~\n\tfenced\n~~~", { id = "md" }),
		    ui.text("a\tb", { id = "text" }),
		  })
		end })
	`)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)

	code := node_with(out.tree, "code")
	testing.expect_value(t, code.text, "if x:\n    pass    # é")
	testing.expect_value(t, original_text(code, 0, len(code.text)), "if x:\n\tpass\t# é")
	testing.expect_value(t, original_text(code, 0, 14), "if x:\n\tpass")
	testing.expect_value(t, original_text(code, 8, 16), "  pass  ")
	diff := node_with(out.tree, "diff")
	added := original_text(diff, 0, len(diff.text)) // after an empty line removed
	testing.expect_value(t, added, "\n\tone\n\t\ttwo")
	for &n in out.tree.nodes {
		if n.kind == .Code && strings.contains(n.text, "fenced") {
			testing.expect_value(t, original_text(&n, 0, len(n.text)), "\tfenced")
		}
	}
	testing.expect_value(t, node_with(out.tree, "text").text, "a   b")
}
