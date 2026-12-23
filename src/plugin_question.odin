package editor

// A question in a plugin's pane (a column with `whole`: what an agent asks
// before it acts) is answered only once all of it has been in view. The tree
// says when something was cut as it was made (plugins.Tree.short); what a pane
// cuts is known only from its layout, so it is judged here, each frame from the
// one before: while a scroll in the question holds more than it has shown, the
// question reaches out of the pane, or a text in it had no room, what allows it
// takes no press and no key. What declines always does. Page Down, Page Up and
// End scroll the question, so it can be read and answered from the keyboard

import "core:fmt"
import "core:slice"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "gfx"
import "plugins"


// Why a question can't be allowed as it is laid out
@(private)
Question_Hold :: enum u8 {
	None,
	New,    // it hasn't been laid out and looked at yet
	Unseen, // a scroll in it hasn't been at its end
	Cut,    // something in it isn't in view, or had no room
}

@(private)
Question_State :: struct {
	drawn:  u64,  // the question laid out last frame (plugins.Tree.question), 0 for none
	judged: u64,  // the one `hold` is about
	cut:    bool, // a text in it was cut as it was laid out
	hold:   Question_Hold,
}

// The least height of a question's scroll that shows what it holds
@(private = "file")
QUESTION_LEAST :: 40

// The scrolls of questions that clip whatever a frame's rows took of
// ROW_CLIP_BUDGET: past it one would show no more than its box, and its
// question couldn't be allowed
@(private = "file")
QUESTION_CLIPS :: 4

@(private = "file")
HOLD_TIPS := [Question_Hold]string {
	.None   = "",
	.New    = "",
	.Unseen = "Scroll to the end of what it asks first",
	.Cut    = "Not all of what this allows is in view: make the pane larger",
}


// Before layout: whether the question laid out last frame has been in view, all
// of it
@(private)
question_frame :: proc(pane: ^Pane, v: ^Plugin_View) {
	q := &v.question
	drawn, cut := q.drawn, q.cut
	q.drawn, q.cut = 0, false

	q.judged = v.tree != nil ? v.tree.question : 0
	switch {
	case q.judged == 0:
		q.hold = .None
	case drawn != q.judged:
		q.hold = .New
	case:
		q.hold = cut ? .Cut : .None
		shown, _ := element_rect(pane_id(pane))
		judge_node(v, &v.tree.nodes[0], rect_overlap(shown, window_rect()), false)
	}
}


// Whether a button allows what a question asks, and can't as it is laid out
@(private)
question_holds :: proc(v: ^Plugin_View, n: ^plugins.Node) -> bool {
	if .Whole not_in n.flags || .Decision not_in n.flags || .Declines in n.flags {
		return false
	}
	return v.question.hold != .None || v.tree == nil || v.tree.question != v.question.judged
}


// Why, for its tooltip
@(private)
question_tip :: proc(v: ^Plugin_View) -> string {
	return HOLD_TIPS[v.question.hold]
}


// Notes the question as laid out: the next frame judges it
@(private)
question_drawn :: proc(v: ^Plugin_View) {
	v.question.drawn = v.tree.question
	if v.question.drawn != v.question.judged || v.question.hold == .New {
		g.animating = true
	}
}


// Notes that a node didn't fit where it was laid out
@(private)
question_cut :: proc(v: ^Plugin_View, n: ^plugins.Node) {
	if .Whole in n.flags do v.question.cut = true
}


// Whether a question's scroll clips past the budget of the frame's rows
@(private)
question_clips :: proc(n: ^plugins.Node) -> bool {
	return .Whole in n.flags && g.row_clips < ROW_CLIP_BUDGET + QUESTION_CLIPS
}


// Judges a node and those under it, `shown` being what is in view where it is
@(private = "file")
judge_node :: proc(v: ^Plugin_View, n: ^plugins.Node, shown: gfx.Rect, asked: bool) {
	shown := shown
	asked := asked

	#partial switch n.kind {
	case .Popup:
		shown = window_rect() // over the pane

	case .Scroll:
		r, laid_out := element_rect(node_id(v, n.id))
		if !laid_out do return
		if asked {
			judge_scroll(v, n, r)
			return
		}
		shown = rect_overlap(shown, r)

	case .Column:
		if .Whole not_in n.flags || asked {
			break
		}

		// All of it in the pane, but for what its scrolls hold
		r, laid_out := element_rect(node_id(v, n.id))
		asked = true
		in_view := laid_out && within(r, shown)
		if !in_view do v.question.hold = .Cut
	}

	for i in n.first ..< n.first + n.count {
		judge_node(v, &v.tree.nodes[i], shown, asked)
	}
}


// Whether a scroll of a question has been at its end since it asked, which one
// that shows all it holds is. An end the pane cuts off wasn't seen
@(private = "file")
judge_scroll :: proc(v: ^Plugin_View, n: ^plugins.Node, r: gfx.Rect) {
	data := clay.GetScrollContainerData(node_id(v, n.id))
	if !data.found || r.h < min(QUESTION_LEAST, data.contentDimensions.height) {
		v.question.hold = .Cut
		return
	}

	s, known := v.scrolls[n.id]
	if !known do return
	if scroll_left(data) <= 1 && v.question.hold != .Cut {
		s.seen = v.tree.question
	}
	if s.seen != v.tree.question && v.question.hold == .None {
		v.question.hold = .Unseen
	}
}


// Page Down, Page Up and End scroll the question that shows (the first, whose
// buttons Enter and Esc press), while nothing is being written: only the user's
// own keys, as its end having shown is what lets it be allowed
@(private)
question_key :: proc(v: ^Plugin_View, key: sdl.KeyboardEvent) -> bool {
	paging := key.key == sdl.K_PAGEDOWN || key.key == sdl.K_PAGEUP || key.key == sdl.K_END
	held := key.mod & (sdl.KMOD_SHIFT | sdl.KMOD_CTRL | sdl.KMOD_ALT) != {}
	if !paging || held || g.control_input {
		return false
	}
	if v.tree == nil || v.tree.question == 0 || writing(v) {
		return false
	}

	asked := first_question(v, &v.tree.nodes[0])
	if asked == nil do return false
	page_question(v, asked, key.key)
	return true
}


// The first question under a node, in the tree's order
@(private = "file")
first_question :: proc(v: ^Plugin_View, n: ^plugins.Node) -> ^plugins.Node {
	if n.kind == .Column && .Whole in n.flags {
		return n
	}

	for i in n.first ..< n.first + n.count {
		asked := first_question(v, &v.tree.nodes[i])
		if asked != nil do return asked
	}
	return nil
}


// Scrolls a question: down its first scroll that isn't at its end, up its last
// that isn't at its start
@(private = "file")
page_question :: proc(v: ^Plugin_View, asked: ^plugins.Node, key: sdl.Keycode) {
	scrolls := make([dynamic]^plugins.Node, context.temp_allocator)
	question_scrolls(v, asked, &scrolls)
	if key == sdl.K_PAGEUP do slice.reverse(scrolls[:])

	for n in scrolls {
		data := clay.GetScrollContainerData(node_id(v, n.id))
		if !data.found do continue

		left := key == sdl.K_PAGEUP ? -data.scrollPosition.y : scroll_left(data)
		if left <= 1 do continue

		// A page keeps a little of the one before in view
		height := data.scrollContainerDimensions.height
		by := min(left, max(height - PAGE_KEPT, height / 2))
		switch key {
		case sdl.K_PAGEUP:   data.scrollPosition.y += by
		case sdl.K_PAGEDOWN: data.scrollPosition.y -= by
		case sdl.K_END:      data.scrollPosition.y -= left
		}
		return
	}
}

// How much of a question's page the next one still shows
@(private = "file")
PAGE_KEPT :: 32


// The scrolls of a question, but for those in another
@(private = "file")
question_scrolls :: proc(v: ^Plugin_View, n: ^plugins.Node, out: ^[dynamic]^plugins.Node) {
	for i in n.first ..< n.first + n.count {
		child := &v.tree.nodes[i]
		if child.kind == .Scroll {
			append(out, child)
		} else {
			question_scrolls(v, child, out)
		}
	}
}


// How far below what a scroll shows its end is
@(private = "file")
scroll_left :: proc(data: clay.ScrollContainerData) -> f32 {
	over := data.contentDimensions.height - data.scrollContainerDimensions.height
	return over + data.scrollPosition.y
}


@(private = "file")
window_rect :: proc() -> gfx.Rect {
	return {0, 0, f32(g.window_w), f32(g.window_h)}
}


// Whether a rect is in another, give or take a pixel
@(private = "file")
within :: proc(r, of: gfx.Rect) -> bool {
	across := r.x >= of.x - 1 && r.x + r.w <= of.x + of.w + 1
	down := r.y >= of.y - 1 && r.y + r.h <= of.y + of.h + 1
	return across && down
}


@(private = "file")
MORE_BELOW :: "More below: scroll to the end to allow it (Page Down, End)"


// The line under a question's scroll that holds more than it shows: there is
// more below, until its end was in view. The line stays then, so nothing moves
// as what allows it comes on
@(private)
question_line_ui :: proc(v: ^Plugin_View, n: ^plugins.Node, s: ^Plugin_Scroll) {
	data := clay.GetScrollContainerData(node_id(v, n.id))
	if !data.found do return
	over := data.contentDimensions.height - data.scrollContainerDimensions.height
	if over <= 1 do return

	seen := s.seen == v.tree.question
	text := seen ? "Shown to its end" : MORE_BELOW
	color := seen ? gfx.theme.text_faint : gfx.theme.accent_text
	if clay.UI(question_line_id(v, n.id))({
		layout = {
			sizing = {width = clay.SizingGrow()},
			childGap = 6,
			childAlignment = {y = .Center},
		},
	}) {
		icon(seen ? .Check : .Arrow_Down, color, 14)
		config := clay.TextElementConfig {
			textColor  = color,
			fontId     = u16(gfx.Font_Id.Body),
			fontSize   = FONT_SIZE_SMALL,
			lineHeight = PARAGRAPH_LINE_HEIGHT,
		}
		clay.TextDynamic(text, config)
	}
}


@(private)
question_line_id :: proc(v: ^Plugin_View, scroll: string) -> clay.ElementId {
	return node_id(v, fmt.tprintf("%s/more", scroll))
}
