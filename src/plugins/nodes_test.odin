package plugins

// The nodes the host prepares on the plugin's thread (code highlighted,
// Markdown expanded, diffs, selects), their limits, and panes opened before
// their kind is registered

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "../syntax"


@(private = "file")
NODES_SOURCE :: `
typo.ui.register_pane("k", { render = function(view)
  return ui.column({}, {
    ui.code("x = 1  # one\ny = 'two'", { lang = "python" }),
    ui.code("plain text"),
    ui.markdown("# Title\n\nSome *text* with ` + "`code`" + ` and [a link](http://x).\n\n" ..
      "- one\n- two\n  more\n\n> quoted\n\n` + "```" + `odin\nx := 1\n` + "```" + `\n\n---"),
    ui.diff({ old = "a\nb\nc\n", new = "a\nB\nc\n", path = "x.py" }),
    ui.select({ id = "pick", value = "b", tooltip = "Pick one",
      options = { { value = "a", label = "A" }, { value = "b", label = "Bee", tooltip = "b" } },
      on_change = function(value) typo.send("changed", { value }) end }),
  })
end })
`


// A node whose text contains `part`, of that kind
@(private = "file")
find_node :: proc(tree: ^Tree, kind: Node_Kind, part: string) -> ^Node {
	for &n in tree.nodes {
		if n.kind == kind && strings.contains(n.text, part) {
			return &n
		}
	}
	return nil
}


@(test)
test_host_nodes :: proc(t: ^testing.T) {
	p := start_test_plugin(NODES_SOURCE)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	tree := out.tree
	defer tree_destroy(tree)

	// Code with a language has a line each, its runs in their highlights;
	// without one it has none
	code := find_node(tree, .Code, "x = 1")
	if testing.expect(t, code != nil) {
		testing.expect_value(t, len(code.lines), 2)
		testing.expect(t, len(code.runs) > 3, "too few runs")
		kinds: bit_set[syntax.Highlight]
		for run in code.runs do kinds += {run.hl}
		testing.expect(t, card(kinds) > 1, "one highlight for all")
	}
	plain := find_node(tree, .Code, "plain text")
	testing.expect(t, plain != nil && len(plain.lines) == 0)

	// Markdown: a heading, a paragraph without its markers, the list's
	// bullets and items (a carried-on line joined), the quote, highlighted
	// code and the rule
	heading := find_node(tree, .Text, "Title")
	testing.expect(t, heading != nil && heading.style == .Heading)
	testing.expect(t, find_node(tree, .Text, "Some text with code and a link.") != nil)
	testing.expect(t, find_node(tree, .Text, "•") != nil)
	testing.expect(t, find_node(tree, .Text, "two more") != nil)
	testing.expect(t, find_node(tree, .Text, "quoted") != nil)
	fenced := find_node(tree, .Code, "x := 1")
	testing.expect(t, fenced != nil && len(fenced.runs) > 1, "the fence isn't highlighted")
	dividers := 0
	for n in tree.nodes {
		if n.kind == .Divider do dividers += 1
	}
	testing.expect_value(t, dividers, 1)

	// The diff: the line removed and the one added, with context, and no
	// empty line after the last
	diff := find_node(tree, .Diff, "B")
	if testing.expect(t, diff != nil) {
		marks := make([dynamic]Line_Mark, context.temp_allocator)
		texts := make([dynamic]string, context.temp_allocator)
		for line in diff.lines {
			append(&marks, line.mark)
			append(&texts, diff.text[line.start:line.end])
		}
		want_marks := []Line_Mark{.None, .Removed, .Added, .None}
		testing.expectf(t, slice.equal(marks[:], want_marks), "%v", marks)
		testing.expectf(t, slice.equal(texts[:], []string{"a", "b", "B", "c"}), "%v", texts)
	}

	// The select shows its chosen option's label; a change goes to on_change
	pick := find_node(tree, .Select, "Bee")
	if testing.expect(t, pick != nil) {
		testing.expect_value(t, pick.value, "b")
		testing.expect_value(t, len(pick.options), 2)
		testing.expect_value(t, pick.options[1].tip, "b")
		testing.expect_value(t, pick.tip, "Pick one")
	}
	post_ui(p, 1, "pick", .Change, "a")
	testing.expect_value(t, expect_call(t, p, "changed"), `["a"]`)
}


// Markdown and highlighted lines count against the tree's limits: a long
// Markdown list stops at TREE_MAX_NODES, code draws NODE_MAX_LINES lines and
// loses its highlights past TREE_MAX_RUNS, and the plugin hears why
@(test)
test_host_nodes_within_limits :: proc(t: ^testing.T) {
	source := `
		local items, lines = {}, {}
		for i = 1, 3000 do items[i] = "- item " .. i end
		for i = 1, 2000 do lines[i] = "x = " .. i .. "  # c" end
		typo.ui.register_pane("k", { render = function(view)
		  if view.state.code then
		    local code = table.concat(lines, "\n")
		    local blocks = {}
		    for i = 1, 2 do blocks[i] = ui.code(code, { lang = "python" }) end
		    return ui.column({}, blocks)
		  end
		  return ui.markdown(table.concat(items, "\n"))
		end })
		typo.on("code", function()
		  for _, v in ipairs(typo.ui.views("k")) do v.state.code = true; v:update() end
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect(t, len(out.tree.nodes) <= TREE_MAX_NODES)
	tree_destroy(out.tree)
	testing.expect(t, wait_logged(p, "cut at 2000 nodes"))

	post_event(p, "code", "{}")
	out, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	// The first block draws NODE_MAX_LINES highlighted lines and counts the
	// rest; the last, past the runs, is drawn plain and whole
	first := out.tree.nodes[1]
	testing.expect_value(t, first.kind, Node_Kind.Code)
	testing.expect_value(t, len(first.lines), NODE_MAX_LINES)
	testing.expect_value(t, int(first.more), 2000 - NODE_MAX_LINES)
	last := out.tree.nodes[2]
	testing.expect(t, len(last.runs) == 0 && len(last.lines) == 0, "highlighted past the cap")
	testing.expect_value(t, last.more, 0)
	testing.expect(t, strings.contains(last.text, "x = 2000"))
	tree_destroy(out.tree)
	testing.expect(t, wait_logged(p, "highlighting cut"))
}


// A pane opened before its kind is registered (restored before the plugin
// got to it) waits, then opens with what it saved
@(test)
test_pane_waits_for_its_kind :: proc(t: ^testing.T) {
	source := `
		typo.on("register", function()
		  typo.ui.register_pane("late", {
		    open = function(view, saved) typo.send("opened", { view.id, saved.x }) end,
		    render = function() return ui.text("late pane") end,
		  })
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":3,"kind":"late","saved":{"x":7}}`)
	post_event(p, "register", "{}")
	testing.expect_value(t, expect_call(t, p, "opened"), `[3,7]`)

	out, ok := next_tree(t, p)
	if testing.expect(t, ok) {
		testing.expect_value(t, out.view, 3)
		testing.expect_value(t, out.tree.nodes[0].text, "late pane")
		tree_destroy(out.tree)
	}
}


// A button or select marked `decision` is one (only the user's own input acts
// on it), any other node isn't; a tree showing a decision's button the user
// can press asks them something, one whose decision buttons are off or that
// has only a decision's select doesn't
@(test)
test_decision_nodes :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", { render = function(view)
		  if view.state.answered then
		    return ui.column({}, {
		      ui.button({ id = "off", label = "Allow", decision = true, disabled = true }),
		      ui.select({ id = "mode", value = "a", decision = true,
		        options = { { value = "a", label = "A" } } }),
		    })
		  end
		  return ui.column({}, {
		    ui.button({ id = "allow", label = "Allow", decision = true }),
		    ui.button({ id = "show", label = "Show" }),
		    ui.text("words", { id = "words", decision = true }),
		  })
		end })
		typo.on("answer", function()
		  for _, view in ipairs(typo.ui.views("k")) do
		    view.state.answered = true
		    view:update()
		  end
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// Asked
	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect(t, out.tree.asks, "a decision's button shows")
	testing.expect(t, decides(t, out.tree, "allow"))
	testing.expect(t, !decides(t, out.tree, "show"))
	testing.expect(t, !decides(t, out.tree, "words"))
	tree_destroy(out.tree)

	// Answered: its button off, and a decision's select
	post_event(p, "answer", "{}")
	out, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect(t, !out.tree.asks, "nothing is asked")
	testing.expect(t, decides(t, out.tree, "mode"))
	tree_destroy(out.tree)
}


// Whether the node with that id is a decision (a failure if there is none)
@(private = "file")
decides :: proc(t: ^testing.T, tree: ^Tree, id: string, loc := #caller_location) -> bool {
	for n in tree.nodes {
		if n.id == id do return .Decision in n.flags
	}
	testing.expectf(t, false, "no node %q", id, loc = loc)
	return false
}


// Diffs past the tree's limits: a diff cut past TREE_MAX_RUNS keeps only lines
// whose runs are in the node's, a long one draws NODE_MAX_LINES and counts the
// rest, one with a side past TREE_MAX_TEXT says it isn't shown, and the tree
// stays within its elements and words
@(test)
test_big_diffs :: proc(t: ^testing.T) {
	source := `
		local function lines(n, tag)
		  local out = {}
		  for i = 1, n do out[i] = "x = " .. i .. "  # " .. tag end
		  return table.concat(out, "\n")
		end
		typo.ui.register_pane("k", { render = function()
		  local nodes = {}
		  for i = 1, 4 do
		    local old, new = lines(2000, "old"), lines(2000, "new")
		    nodes[i] = ui.diff({ old = old, new = new, path = "a.py" })
		  end
		  nodes[5] = ui.diff({ old = string.rep("a", 2 * 1024 * 1024), new = "b" })
		  return ui.column({}, nodes)
		end })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	tree := out.tree
	defer tree_destroy(tree)

	diffs := make([dynamic]^Node, context.temp_allocator)
	for &n in tree.nodes {
		if n.kind == .Diff do append(&diffs, &n)
	}
	if !testing.expect_value(t, len(diffs), 5) do return

	// Every line's text and runs are the node's
	for n in diffs {
		for line in n.lines {
			testing.expect(t, int(line.first + line.count) <= len(n.runs), "a line's runs")
			testing.expect(t, line.start <= line.end && int(line.end) <= len(n.text))
		}
	}

	// The first is drawn to NODE_MAX_LINES with its runs, the rest counted;
	// a later one was cut past the runs
	first := diffs[0]
	testing.expect_value(t, len(first.lines), NODE_MAX_LINES)
	testing.expect_value(t, int(first.more), 4000 - NODE_MAX_LINES)
	testing.expect(t, len(first.runs) > 0)
	testing.expect(t, len(diffs[3].runs) == 0, "the last diff kept its runs")

	// A side too long: a note, not a deletion of everything
	testing.expect_value(t, len(diffs[4].lines), 0)
	testing.expect_value(t, diffs[4].text, DIFF_NOT_SHOWN)

	// Within what a frame draws for it
	testing.expect(t, tree.elements <= TREE_MAX_ELEMENTS + 4 * TREE_MAX_NODES)
	testing.expect(t, tree.words <= TREE_MAX_WORDS + 4 * TREE_MAX_NODES)
	elements, words := 0, 0
	for &n in tree.nodes {
		e, w := node_cost(&n)
		elements += e
		words += w
	}
	testing.expect_value(t, tree.elements, elements)
	testing.expect_value(t, tree.words, words)
}


// Text past TREE_MAX_WORDS is cut, as Clay measures every word it draws
@(test)
test_tree_words_cut :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", { render = function()
		  local nodes = {}
		  for i = 1, 40 do nodes[i] = ui.text(string.rep("w ", 1000)) end
		  return ui.column({}, nodes)
		end })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)

	testing.expect(t, out.tree.words <= TREE_MAX_WORDS, "past the words")
	testing.expect(t, wait_logged(p, "text cut at"))
}


// A Markdown node's nodes are named by their place under it: a code block in
// a reply keeps its id when nodes come before the reply (a selection in it is
// kept by that id), in a list item and a quote too
@(test)
test_markdown_ids_stay :: proc(t: ^testing.T) {
	source := `
		local reply = "Text\n\n` + "```" + `py\nx = 1\n` + "```" + `\n\n- item\n\n> quoted\n"
		local function render(extra)
		  local nodes = {}
		  for i = 1, extra do nodes[i] = ui.text("before " .. i) end
		  nodes[#nodes + 1] = ui.markdown(reply, { id = "md" })
		  return ui.column({}, nodes)
		end
		typo.ui.register_pane("a", { render = function() return render(0) end })
		typo.ui.register_pane("b", { render = function() return render(3) end })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	ids: [2][3]string
	for kind, i in ([]string{"a", "b"}) {
		post_event(p, "view_open", fmt.tprintf(`{{"view":%d,"kind":"%s"}}`, i + 1, kind))
		out, ok := next_tree(t, p)
		if !testing.expect(t, ok) do return
		defer tree_destroy(out.tree)

		for part, k in ([]string{"x = 1", "item", "quoted"}) {
			n := find_node(out.tree, k == 0 ? .Code : .Text, part)
			if testing.expectf(t, n != nil, "%s: no %q", kind, part) {
				ids[i][k] = strings.clone(n.id, context.temp_allocator)
			}
		}
	}

	testing.expect_value(t, ids[0][0], "md.1")
	testing.expect_value(t, ids[0][1], "md.2.1")
	testing.expect_value(t, ids[0][2], "md.3.1.0")
	testing.expect_value(t, ids[1], ids[0])
	free_all(context.temp_allocator)
}


// Every node has an id of its own, a child that isn't a node and a quote at
// the node limit included. Widgets keeping state without one keep it by
// their order among their kind, whatever comes before them, and the log says
// so; a title is a line of at most TITLE_MAX bytes
@(test)
test_node_ids :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", {
		  open = function(view) view.title = string.rep("é", 300) .. "\nmore" end,
		  render = function(view)
		    local nodes = {}
		    if view.state.full then
		      for i = 1, 1996 do nodes[i] = ui.spacer() end
		      nodes[1997] = ui.markdown("> quoted")
		      return ui.column({}, nodes)
		    end
		    nodes = { "not a node", 5 }
		    if view.state.more then nodes[#nodes + 1] = ui.text("inserted") end
		    nodes[#nodes + 1] = ui.textarea({})
		    nodes[#nodes + 1] = ui.scroll({}, { ui.text("in it") })
		    return ui.column({}, nodes)
		  end,
		})
		typo.on("set", function(info)
		  local view = typo.ui.views("k")[1]
		  view.state[info.what] = true
		  view:update()
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	expect_ids_unique(t, out.tree)
	title := out.tree.title
	testing.expect(t, len(title) <= TITLE_MAX && utf8.valid_string(title), title)
	testing.expect(t, !strings.contains(title, "\n"), title)
	area := find_kind(out.tree, .Textarea)
	scroll := find_kind(out.tree, .Scroll)
	testing.expect(t, area != nil && area.id == "textarea:1")
	testing.expect(t, scroll != nil && scroll.id == "scroll:1")
	tree_destroy(out.tree)
	testing.expect(t, wait_logged(p, "without an id: 2"))

	// A node inserted before them leaves their ids as they were
	post_event(p, "set", `{"what":"more"}`)
	out, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect(t, find_node(out.tree, .Text, "inserted") != nil)
	area = find_kind(out.tree, .Textarea)
	testing.expect(t, area != nil && area.id == "textarea:1")
	tree_destroy(out.tree)

	// A quote with one node left of the tree's
	post_event(p, "set", `{"what":"full"}`)
	out, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, len(out.tree.nodes), TREE_MAX_NODES)
	expect_ids_unique(t, out.tree)
	tree_destroy(out.tree)
}


// The ids a plugin gives are short (ID_MAX) and have no "/", which starts the
// names the UI thread gives a node's parts ("<id>/copy"); a button's submits
// and a scroll's reveal name them the same way. A select's values are kept
// exactly, counted against the tree's text, and a title stays within
// TITLE_MAX once cleaned
@(test)
test_node_ids_short :: proc(t: ^testing.T) {
	source := `
		local long = string.rep("i", 4000)
		local big = string.rep("v", 600 * 1024)
		typo.ui.register_pane("k", {
		  open = function(view) view.title = string.rep("\t", 200) .. string.rep("\255", 200) end,
		  render = function(view)
		    return ui.column({}, {
		      ui.textarea({ id = long }),
		      ui.textarea({ id = "box/copy" }),
		      ui.button({ id = "send", label = "Send", submits = "box/copy" }),
		      ui.scroll({ id = "log", reveal = "box/copy" }, { ui.text("x") }),
		      ui.select({ id = "one", value = big, options = { { value = big, label = "Big" } } }),
		    })
		  end,
		})
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)
	tree := out.tree

	// Ids, and what names them
	expect_ids_unique(t, tree)
	for n in tree.nodes {
		testing.expectf(t, len(n.id) <= ID_MAX, "an id of %d bytes", len(n.id))
		testing.expectf(t, !strings.contains(n.id, "/"), "the id %q", n.id)
	}
	testing.expect_value(t, tree.nodes[2].id, "box|copy")
	testing.expect_value(t, find_kind(tree, .Button).submits, "box|copy")
	testing.expect_value(t, find_kind(tree, .Scroll).value, "box|copy")

	// The select's values within the tree's text: its own whole, its
	// option's past what is left
	choice := find_kind(tree, .Select)
	if testing.expect(t, choice != nil && len(choice.options) == 1) {
		testing.expect_value(t, len(choice.value), 600 * 1024)
		testing.expect_value(t, len(choice.options[0].value), 0)
	}

	// The title, cleaned, then cut
	title := tree.title
	testing.expectf(t, len(title) <= TITLE_MAX, "a title of %d bytes", len(title))
	testing.expect(t, utf8.valid_string(title))
}


// A question (`whole`): its text is as it was given, what has no look of its own
// shown as its code, code and Markdown as written, every line of a change there.
// While something in it is cut, what allows is off and it says so. What is
// served `first` is there whatever comes before it takes
@(test)
test_question_whole :: proc(t: ^testing.T) {
	source := `
		local function question(view)
		  local lines = view.state.huge and 5000 or 900
		  return ui.column({ whole = true, first = true }, {
		    ui.text("a\27]0;b\7c\u{202e}d\u{200b}e\r\nf\rg\0h", { id = "text", max_lines = 1 }),
		    ui.code(string.rep("long ", 50) .. "\n\tend", { id = "code", lang = "lua" }),
		    ui.markdown("a [link](http://x.y) &#7;\n~~~sh hidden\nls\n~~~", { id = "md" }),
		    ui.diff({ id = "change", old = "", new = string.rep("x\n", lines) }),
		    ui.row({ first = true }, {
		      ui.button({ id = "yes", label = "Yes", decision = true }),
		      ui.button({ id = "no", label = "No", decision = true, declines = true }),
		      ui.button({ id = "blank", label = " ", decision = true, declines = true }),
		    }),
		    ui.text("cut", { id = "note", when_cut = true }),
		  })
		end
		typo.ui.register_pane("k", { render = function(view)
		  local log = {}
		  for i = 1, 3000 do log[i] = ui.text(string.rep("w ", 30)) end
		  return ui.column({}, { ui.column({ id = "log" }, log), question(view) })
		end })
		typo.on("huge", function()
		  local view = typo.ui.views("k")[1]
		  view.state.huge = true
		  view:update()
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	tree := out.tree
	text := find_node(tree, .Text, "0;b")
	want := "a<U+001B>]0;b<U+0007>c<U+202E>d<U+200B>e\nf<U+000D>g<U+0000>h"
	if testing.expect(t, text != nil) {
		testing.expect_value(t, text.text, want)
		testing.expect_value(t, text.max_lines, 0)
	}
	testing.expect(t, find_node(tree, .Text, "long \n    end") != nil, "code isn't wrapped text")
	testing.expect(t, find_node(tree, .Text, "[link](http://x.y) &#7;") != nil)
	testing.expect(t, find_node(tree, .Text, "~~~sh hidden\nls") != nil)
	diff := find_kind(tree, .Diff)
	testing.expect(t, diff != nil && len(diff.lines) >= 900 && diff.more == 0)
	testing.expect(t, !tree.short && !off(tree, "yes") && !off(tree, "no"))
	testing.expect(t, off(tree, "blank"), "a decision without a label can be pressed")
	testing.expect(t, find_node(tree, .Text, "cut") == nil, "it says it is cut")
	tree_destroy(tree)

	post_event(p, "huge", "{}")
	out, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	defer tree_destroy(out.tree)
	testing.expect(t, out.tree.short && off(out.tree, "yes") && !off(out.tree, "no"))
	testing.expect(t, find_node(out.tree, .Text, "cut") != nil, "it doesn't say it is cut")
}

// Whether the button is there, off
@(private = "file")
off :: proc(tree: ^Tree, id: string) -> bool {
	n := node_with(tree, id)
	return n != nil && .Disabled in n.flags
}


// Every tree that is cut is told to the plugin, the problem the same or not, so
// it can go on showing less until one fits
@(test)
test_every_cut_told :: proc(t: ^testing.T) {
	p := start_test_plugin(`
		local rows, cuts = 6000, 0
		typo.ui.register_pane("k", { render = function(view)
		  local out = { ui.text("cuts " .. cuts, { first = true }) }
		  for i = 1, rows do out[#out + 1] = ui.text("row") end
		  return ui.column({}, out)
		end })
		typo.on("tree_cut", function()
		  cuts, rows = cuts + 1, rows - 1000
		  typo.ui.views("k")[1]:update()
		end)
	`)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	tree := wait_tree(t, p, "cuts 5")
	if !testing.expect(t, tree != nil, "a cut wasn't told") do return
	defer tree_destroy(tree)
	testing.expect(t, len(tree.nodes) < TREE_MAX_NODES)
}


// Every node's id differs, and only the root's (the view's) is ""
@(private = "file")
expect_ids_unique :: proc(t: ^testing.T, tree: ^Tree, loc := #caller_location) {
	seen := make(map[string]bool, context.temp_allocator)
	for n, i in tree.nodes {
		testing.expect(t, i == 0 || n.id != "", "a node without an id", loc = loc)
		testing.expectf(t, !(n.id in seen), "the id %q twice", n.id, loc = loc)
		seen[n.id] = true
	}
}


@(private)
find_kind :: proc(tree: ^Tree, kind: Node_Kind) -> ^Node {
	for &n in tree.nodes {
		if n.kind == kind do return &n
	}
	return nil
}


// Escapes and entities standing for control characters are cleaned as the
// rest of a tree's text is, in a link's destination too
@(test)
test_markdown_entities_cleaned :: proc(t: ^testing.T) {
	text, _ := inline_styled("a&#27;[31mb&#7;c&#13;d")
	testing.expect_value(t, text, "a[31mbc\nd")

	link, spans := inline_styled("[l](http://x&#1;y)")
	testing.expect_value(t, link, "l")
	if testing.expect_value(t, len(spans), 1) {
		testing.expect_value(t, spans[0].url, "http://xy")
	}
	free_all(context.temp_allocator)
}


// Diffs whose changes reach the end of the text, with and without a last
// line break on either side: the diff counts a line after a last line break,
// and every line it names is shown, with no empty line where both end in one
@(test)
test_diff_changes_at_the_end :: proc(t: ^testing.T) {
	Case :: struct {
		old, new: string,
		want:     []string, // the shown lines, marked "+", "-" or " "
	}
	cases := [?]Case {
		{"a\nb\n", "a\nb\nc\n", {" a", " b", "+c"}},
		{"a\nb\nc\n", "a\nb\n", {" a", " b", "-c"}},
		{"a\nb", "a\nb\n", {" a", " b", "+"}},
		{"a\nb\n", "a\nb", {" a", " b", "-"}},
		{"", "x\n", {"+x", " "}},
		{"x\n", "", {"-x", " "}},
	}

	for c in cases {
		code := code_diff(c.old, c.new, .None, context.temp_allocator)
		got := make([dynamic]string, context.temp_allocator)
		for line in code.lines {
			sign := line.mark == .Added ? "+" : line.mark == .Removed ? "-" : " "
			text := code.text[line.start:line.end]
			append(&got, strings.concatenate({sign, text}, context.temp_allocator))
		}
		same := len(got) == len(c.want)
		for line, i in got {
			same &&= line == c.want[i]
		}
		testing.expectf(t, same, "%q -> %q: got %v, want %v", c.old, c.new, got, c.want)
	}
	free_all(context.temp_allocator)
}


// Inline Markdown becomes the text without its markers, and spans of it in
// their styles or links: emphasis, strikethrough, code (one padding space
// each side dropped), links with their destination, autolinks and bare URLs;
// escapes and entities resolved; asterisks and underscores that mark nothing
// kept
@(test)
test_markdown_inline_spans :: proc(t: ^testing.T) {
	Want :: struct {
		start, end: u32,
		style:      Span_Styles,
		url:        string,
	}
	Case :: struct {
		source: string,
		text:   string,
		spans:  []Want,
	}
	cases := []Case {
		{
			"Some **bold** and *em* text",
			"Some bold and em text",
			{{5, 9, {.Bold}, ""}, {14, 16, {.Italic}, ""}},
		},
		{"a `x *y*` b", "a x *y* b", {{2, 7, {.Code}, ""}}},
		{"`` `x` ``", "`x`", {{0, 3, {.Code}, ""}}},
		{"~~gone~~ now", "gone now", {{0, 4, {.Strike}, ""}}},
		{
			`[the *docs*](http://a.b/c "t")`,
			"the docs",
			{{0, 4, {}, "http://a.b/c"}, {4, 8, {.Italic}, "http://a.b/c"}},
		},
		{"<me@x.org>", "me@x.org", {{0, 8, {}, "mailto:me@x.org"}}},
		{"see https://x.y/z.", "see https://x.y/z.", {{4, 17, {}, "https://x.y/z"}}},
		{"***both*** end", "both end", {{0, 4, {.Bold, .Italic}, ""}}},
		{`a \* b &amp; c`, "a * b & c", nil},
		{"2 * 3 * 4 and snake_case_name", "2 * 3 * 4 and snake_case_name", nil},
		{"**`code`** after", "code after", {{0, 4, {.Bold, .Code}, ""}}},
	}

	for c in cases {
		text, spans := inline_styled(c.source)
		testing.expectf(t, text == c.text, "%q: text %q, want %q", c.source, text, c.text)

		same := len(spans) == len(c.spans)
		for span, i in spans {
			if !same do break
			w := c.spans[i]
			same = span.start == w.start && span.end == w.end && span.style == w.style
			same = same && span.url == w.url
		}
		testing.expectf(t, same, "%q: spans %v, want %v", c.source, spans, c.spans)
	}
	free_all(context.temp_allocator)
}


// The nodes of a composer and its surroundings: icons, a ring, clickable
// rows, quiet buttons, choices, a header's actions and a popup, wrong values
// of each left out
@(test)
test_widget_nodes :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", { render = function(view)
		  return ui.column({ id = "root", outlines = "box" }, {
		    ui.actions({ ui.button({ id = "hist", icon = "history", quiet = true }) }),
		    ui.popup({ on_close = function() typo.send("closed", {}) end }, { ui.text("hi") }),
		    ui.row({ id = "line", on_click = function() typo.send("line", {}) end }, {
		      ui.icon("terminal"), ui.icon("no such icon"), ui.icon(7),
		    }),
		    ui.row({ id = "still" }, {}),
		    ui.ring({ id = "ring", value = 7, on_show = function() typo.send("shown", {}) end },
		      { ui.text("tip") }),
		    ui.ring({ id = "bad", value = "much" }),
		    ui.textarea({ id = "box", bare = true, rows = 2, trigger = "/", choices = {
		      { value = "/a", label = "Ay", tooltip = "first", checked = true },
		      5, { value = "/b" },
		    } }),
		    ui.scroll({ id = "fit", max_height = 120 }, {}),
		  })
		end })
		local added, removed = typo.diff_counts("a\nb\nc\n", "a\nB\nc\nd\n")
		typo.on("counts", function() typo.send("counts", { added, removed }) end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "view_open", `{"view":1,"kind":"k"}`)
	out, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	tree := out.tree
	defer tree_destroy(tree)

	icons := make([dynamic]Icon_Name, context.temp_allocator)
	for &n in tree.nodes {
		if n.kind == .Icon do append(&icons, n.icon)
		if n.kind == .Actions || n.kind == .Popup do testing.expect(t, n.count == 1)

		switch n.id {
		case "root":
			testing.expect_value(t, n.outlines, "box")
		case "hist":
			testing.expect_value(t, n.icon, Icon_Name.History)
			testing.expect(t, .Quiet in n.flags)
		case "line":
			testing.expect(t, .Clicks in n.flags)
		case "still":
			testing.expect(t, .Clicks not_in n.flags)
		case "ring":
			testing.expect_value(t, n.amount, 1)
			testing.expect(t, .Hears_Show in n.flags)
		case "bad":
			testing.expect_value(t, n.amount, 0)
		case "fit":
			testing.expect_value(t, n.max_height, 120)
		case "box":
			testing.expect(t, .Bare in n.flags && .Has_Choices in n.flags)
			testing.expect_value(t, n.trigger, "/")
			testing.expect_value(t, n.rows, 2)
			if testing.expect_value(t, len(n.options), 2) {
				testing.expect(t, n.options[0].checked && n.options[0].tip == "first")
				testing.expect_value(t, n.options[1].label, "/b")
			}
		}
	}
	testing.expect(t, slice.equal(icons[:], []Icon_Name{.Terminal, .None, .None}))

	// Their events, and a diff's counts
	post_ui(p, 1, "line", .Click, "")
	expect_call(t, p, "line")
	post_ui(p, 1, "ring", .Show, "")
	expect_call(t, p, "shown")
	post_event(p, "counts", "{}")
	testing.expect_value(t, expect_call(t, p, "counts"), `[2,1]`)
}
