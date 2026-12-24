package editor

import "core:fmt"
import "core:sync"
import "core:testing"

import "gfx"


// The tree as text: a pane's id, "(a|b)" side by side, "(a/b)" stacked
@(private = "file")
shape :: proc(t: ^Tile) -> string {
	if t == nil do return ""
	if t.pane != nil do return fmt.tprintf("%d", t.pane.id)

	split := t.axis == .Row ? "|" : "/"
	return fmt.tprintf("(%s%s%s)", shape(t.children[0]), split, shape(t.children[1]))
}


// Whether every child points back at its parent
@(private = "file")
linked :: proc(t: ^Tile) -> bool {
	if t == nil || t.pane != nil {
		return true
	}

	a, b := t.children[0], t.children[1]
	return a.parent == t && b.parent == t && linked(a) && linked(b)
}


@(private = "file")
free_tree :: proc(t: ^Tile) {
	if t == nil do return

	if t.pane == nil {
		free_tree(t.children[0])
		free_tree(t.children[1])
	}
	free(t)
}


// A pane for the layout alone (temp)
@(private = "file")
temp_pane :: proc(id: u32, content: Pane_Content = nil) -> ^Pane {
	return new_clone(Pane{id = id, content = content}, context.temp_allocator)
}


@(private = "file")
expect_tree :: proc(t: ^testing.T, root: ^Tile, want: string, loc := #caller_location) {
	testing.expect_value(t, shape(root), want, loc = loc)

	well_linked := root == nil || (root.parent == nil && linked(root))
	testing.expect(t, well_linked, "parent links", loc = loc)
}


@(test)
test_pane_drops :: proc(t: ^testing.T) {
	a, b, c := Pane{id = 1}, Pane{id = 2}, Pane{id = 3}
	root: ^Tile
	defer free_tree(root)

	drop_apply(&root, &a, {kind = .Fill})
	expect_tree(t, root, "1")
	drop_apply(&root, &b, {kind = .Split, target = &a, side = .Right})
	expect_tree(t, root, "(1|2)")
	drop_apply(&root, &c, {kind = .Edge, side = .Bottom})
	expect_tree(t, root, "((1|2)/3)")

	// Moving a shown pane takes it out first; its sibling takes its split's place
	drop_apply(&root, &c, {kind = .Split, target = &a, side = .Top})
	expect_tree(t, root, "((3/1)|2)")
	drop_apply(&root, &a, {kind = .Swap, target = &b})
	expect_tree(t, root, "((3/2)|1)")
	drop_apply(&root, &b, {kind = .Shelf})
	expect_tree(t, root, "(3|1)")

	// A pane from the shelf takes the target's place; the target goes to the shelf
	drop_apply(&root, &b, {kind = .Swap, target = &a})
	expect_tree(t, root, "(3|2)")

	// A split beside itself, or beside a pane that isn't shown, changes nothing
	drop_apply(&root, &c, {kind = .Split, target = &c, side = .Left})
	expect_tree(t, root, "(3|2)")
	drop_apply(&root, &c, {kind = .Split, target = &a, side = .Left})
	expect_tree(t, root, "(3|2)")

	drop_apply(&root, &b, {kind = .Shelf})
	drop_apply(&root, &c, {kind = .Shelf})
	expect_tree(t, root, "")
}


// Splits share the space left after the gap; an edge drop takes its share
@(test)
test_pane_rects :: proc(t: ^testing.T) {
	a, b, c := Pane{id = 1}, Pane{id = 2}, Pane{id = 3}
	root: ^Tile
	defer free_tree(root)

	drop_apply(&root, &a, {kind = .Fill})
	drop_apply(&root, &b, {kind = .Edge, side = .Right})
	drop_apply(&root, &c, {kind = .Edge, side = .Bottom, share = 0.25})
	layout_tile(root, {0, 0, 406, 406})

	testing.expect_value(t, tile_find(root, &a).rect, gfx.Rect{0, 0, 200, 300})
	testing.expect_value(t, tile_find(root, &b).rect, gfx.Rect{206, 0, 200, 300})
	testing.expect_value(t, tile_find(root, &c).rect, gfx.Rect{0, 306, 406, 100})
}


// The Git pane opens as a column as tall as the work area on the sidebar's side;
// diffs, files and terminals open beside it, a diff as wide as it can be
@(test)
test_git_and_diff_places :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_panes, saved_w, saved_h := g.panes, g.window_w, g.window_h
	saved_sidebar, saved_side := g.sidebar_visible, g.settings.sidebar_side
	defer {
		g.panes, g.window_w, g.window_h = saved_panes, saved_w, saved_h
		g.sidebar_visible, g.settings.sidebar_side = saved_sidebar, saved_side
	}

	view: Git_View
	e1, e2: Editor
	terminal: Terminal
	git_p := temp_pane(1, &view)
	a, b := temp_pane(2, &e1), temp_pane(3, &e2)
	term_p, diff := temp_pane(4, &terminal), temp_pane(5)

	Case :: struct {
		side:       string,
		w:          i32,
		git, diff:  string, // the panes once the Git pane opened, then the diff
		two, alone: string, // the diff with two editors; opened with only the Git pane
	}
	cases := [?]Case {
		{"left", 1440, "(1|(2/4))", "(1|(5/4))", "(1|(5/((2|3)/4)))", "(1|5)"},
		{"right", 1440, "((2/4)|1)", "((5/4)|1)", "((5/((2|3)/4))|1)", "(5|1)"},
		{"left", 2400, "(1|(2/4))", "(1|(5/4))", "(1|((5|3)/4))", "(1|5)"},
	}
	for c in cases {
		g.panes = {}
		g.window_w, g.window_h, g.sidebar_visible = c.w, 900, false
		g.settings.sidebar_side = c.side
		root := &g.panes.root
		append(&g.panes.open, a, b, term_p, git_p)
		defer delete(g.panes.open)
		defer free_tree(root^)

		// A file, a terminal under it, then the Git pane
		drop_apply(root, a, place_for(a))
		g.panes.last_editor = a
		drop_apply(root, term_p, place_for(term_p))
		drop_apply(root, git_p, place_for_git())
		expect_tree(t, root^, c.git)
		layout_tile(root^, work_rect())
		git_rect := tile_find(root^, git_p).rect
		testing.expect_value(t, git_rect.h, work_rect().h)
		testing.expect(t, abs(git_rect.w - GIT_WIDTH) <= PANE_GAP, "the Git pane's width")

		// A diff takes the editor's place, and gives it back
		drop_apply(root, diff, place_for_diff())
		expect_tree(t, root^, c.diff)
		drop_apply(root, a, {kind = .Swap, target = diff})

		// With two editors side by side, in place of one only if it is wide enough
		drop_apply(root, b, place_beside(b, nil))
		drop_apply(root, diff, place_for_diff())
		expect_tree(t, root^, c.two)

		// With the Git pane alone, whatever opens makes it a column
		for p in ([?]^Pane{a, b, term_p, diff}) {
			drop_apply(root, p, {kind = .Shelf})
		}
		drop_apply(root, diff, place_for_diff())
		expect_tree(t, root^, c.alone)
		layout_tile(root^, work_rect())
		git_w := tile_find(root^, git_p).rect.w
		testing.expect(t, abs(git_w - GIT_WIDTH) <= PANE_GAP, "the Git pane's width")
	}
}


// Beside a terminal alone, a diff goes over it, or next to the Git pane where
// both have room; files and terminals leave the Git pane's column as tall
@(test)
test_places_beside_git :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_panes, saved_w, saved_h := g.panes, g.window_w, g.window_h
	saved_sidebar, saved_side := g.sidebar_visible, g.settings.sidebar_side
	defer {
		g.panes, g.window_w, g.window_h = saved_panes, saved_w, saved_h
		g.sidebar_visible, g.settings.sidebar_side = saved_sidebar, saved_side
	}

	view: Git_View
	e: Editor
	terminal: Terminal
	git_p, a := temp_pane(1, &view), temp_pane(2, &e)
	term_p, diff := temp_pane(4, &terminal), temp_pane(5)

	g.panes = {}
	g.window_w, g.window_h, g.sidebar_visible = 1440, 900, false
	g.settings.sidebar_side = "left"
	root := &g.panes.root
	append(&g.panes.open, git_p, a, term_p)
	defer delete(g.panes.open)
	defer free_tree(root^)

	drop_apply(root, git_p, place_for_git())
	drop_apply(root, term_p, place_for(term_p))
	expect_tree(t, root^, "(1|4)")
	drop_apply(root, diff, place_for_diff())
	expect_tree(t, root^, "(1|(5/4))")
	drop_apply(root, diff, {kind = .Shelf})
	drop_apply(root, a, place_for(a))
	expect_tree(t, root^, "(1|(2/4))")
	drop_apply(root, a, {kind = .Shelf})

	// A very wide window
	g.window_w = 2400
	drop_apply(root, diff, place_for_diff())
	expect_tree(t, root^, "(1|(5|4))")
	drop_apply(root, diff, {kind = .Shelf})

	// The Git pane moved to the right, then over the terminal
	drop_apply(root, git_p, {kind = .Edge, side = .Right})
	drop_apply(root, diff, place_for_diff())
	expect_tree(t, root^, "((5/4)|1)")
	drop_apply(root, diff, {kind = .Shelf})
	drop_apply(root, git_p, {kind = .Edge, side = .Top})
	g.window_w = 1440
	drop_apply(root, diff, place_for_diff())
	expect_tree(t, root^, "(5/(1/4))")
}


// A split keeps each side its least width where both fit, the Git pane's more
// than an editor's; an area too narrow for both shares it in proportion
@(test)
test_pane_least_width :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	view: Git_View
	git_p, b := Pane{id = 1, content = &view}, Pane{id = 2}
	root: ^Tile
	defer free_tree(root)

	drop_apply(&root, &b, {kind = .Fill})
	drop_apply(&root, &git_p, {kind = .Edge, side = .Left, share = 0.1})
	least := f32(GIT_MIN_WIDTH + PANE_GAP + PANE_MIN_SIZE)
	testing.expect_value(t, panes_min_width(), 0) // g.panes isn't this tree
	testing.expect_value(t, tile_min(root, .Row), least)

	layout_tile(root, {0, 0, 1006, 400})
	testing.expect_value(t, tile_find(root, &git_p).rect.w, GIT_MIN_WIDTH)

	// 170 shared 240 : 100
	layout_tile(root, {0, 0, 176, 400})
	testing.expect_value(t, tile_find(root, &git_p).rect.w, 120)
	testing.expect_value(t, tile_find(root, &b).rect.w, 50)
}
