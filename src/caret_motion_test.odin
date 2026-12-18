package editor

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import clay "../vendor/clay-odin"
import "buffer"
import "gfx"
import "markdown"
import "mdview"
import "textedit"
import sdl "../vendor/sdl3"

// The animated caret as the app drives it, through keys: an editor's caret
// moving, typing (at the subtle end too), an undo, an edit from elsewhere,
// another caret, a zoom and scrolling; the keys going to the command palette
// and every other field over the panes and back, the caret travelling between
// them as one cursor; a field's typing and Home/End; a text area's caret, not
// moving under the palette; when a terminal's cursor follows its output; a
// hidden caret shown again; and keys_holder's order held to handle_key_event's


@(private = "file")
Caret_Test :: struct {
	pane:     Pane,
	bindings: Bindings,
	focused:  ^Pane,
	settings: Setting_Values,
}


// An editor on `text`, focused, with the animated caret on at `strength`
@(private = "file")
caret_test_begin :: proc(c: ^Caret_Test, e: ^Editor, strength: f64) {
	c.bindings = g.settings.bindings
	c.focused = g.panes.focused
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)
	g.settings.animated_caret = true
	g.settings.caret_trail = strength

	c.pane = Pane{content = e}
	g.panes.focused = &c.pane
	gfx.carets_destroy()
}


@(private = "file")
caret_test_end :: proc(c: ^Caret_Test) {
	g.settings.bindings = c.bindings
	g.panes.focused = c.focused
	g.settings.animated_caret = false
	g.settings.caret_trail = SETTINGS[.Caret_Trail].default.(f64)
	gfx.carets_destroy()
}


// Presses a chord through the app's key handling
@(private = "file")
caret_press :: proc(t: ^testing.T, chord: string) {
	pressed, parsed := parse_chord(chord)
	testing.expectf(t, parsed, "%s doesn't parse", chord)

	event := chord_event(pressed)
	handle_key_event(&event)
}


@(private = "file")
EDITOR_BOX :: clay.BoundingBox{0, 0, 800, 600}

@(private = "file")
FIELD_ID :: 77


// A frame drawing the editor (its carets at their lines and columns, a
// column 8 pixels wide, a line 20 tall) and, if `field` is given, another
// focused field under it and the field `holder` draws: whether the editor's
// primary caret and the field's moved. The editor's caret is drawn only
// while the keys aren't in a field, as draw_editor draws it
@(private = "file")
caret_frame :: proc(
	e: ^Editor,
	field: ^Line_Edit = nil,
	holder := Keys_Holder.Finder,
) -> (
	editor, in_field: bool,
) {
	gfx.carets_frame_begin(true, f32(g.settings.caret_trail), 1.0 / 60, caret_input_take())
	defer gfx.carets_frame_end()

	// The editor
	gfx.carets_begin(editor_carets(e, EDITOR_BOX, 1, !caret_away()))
	for s, i in e.sels {
		line := buffer.offset_to_line(&e.buf, s.head)
		col := s.head - buffer.line_start(&e.buf, line)
		y := f32(line * 20) - f32(e.scroll_y)
		box, radius := gfx.caret_bar(f32(col * 8), y, 20, 1)
		moved := gfx.caret_moves({index = i, at = s.head, box = box, radius = radius})
		if i == e.primary do editor = moved
	}
	gfx.carets_end()

	// The fields, over the editor's top
	if field == nil do return
	other := holder == .Find ? Keys_Holder.Goto_Line : Keys_Holder.Find
	under := Field_Draw{id = FIELD_ID + 1, size = 13, focused = true, holder = other}
	gfx.carets_begin(field_carets(under, {600, 60, 200, 24}, 1))
	under_bar, under_radius := gfx.caret_bar(606, 64, 16, 1)
	_ = gfx.caret_moves({box = under_bar, radius = under_radius})
	gfx.carets_end()

	d := Field_Draw {
		id      = FIELD_ID,
		text    = line_edit_string(field),
		caret   = field.caret,
		size    = 13,
		focused = true,
		holder  = holder,
	}
	gfx.carets_begin(field_carets(d, {300, 10, 400, 30}, 1))
	box, radius := gfx.caret_bar(f32(310 + 7 * field.caret), 16, 18, 1)
	in_field = gfx.caret_moves({at = field.caret, box = box, radius = radius})
	gfx.carets_end()
	return
}


// Frames until the carets settle
@(private = "file")
caret_settle :: proc(
	t: ^testing.T,
	e: ^Editor,
	field: ^Line_Edit = nil,
	holder := Keys_Holder.Finder,
) {
	for _ in 0 ..< 90 {
		caret_frame(e, field, holder)
		if !gfx.carets_moving() do return
	}
	testing.fail_now(t, "the carets don't settle")
}


// An editor's caret: a key, typing and an undo move it, at the subtle end
// too, not an edit from elsewhere; another caret or a zoom put it in its
// place at once; scrolling carries it along
@(test)
test_caret_editor_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := text_editor_marked("one |two\nthree\nfour\nfive\n")
	defer destroy_text_editor(e)
	c: Caret_Test
	caret_test_begin(&c, e, 1)
	defer caret_test_end(&c)

	moved, _ := caret_frame(e)
	testing.expect(t, !moved, "a caret shown the first time moved")

	// A key moves it, along a row or to another
	caret_press(t, "Right")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "Right didn't animate")
	caret_settle(t, e)
	caret_press(t, "Ctrl+End")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "Ctrl+End didn't animate")
	caret_settle(t, e)

	// Typing moves it too, at the subtle end as well
	type_text("x")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "typing didn't animate")
	caret_settle(t, e)
	g.settings.caret_trail = 0
	type_text("y")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "typing didn't animate at the subtle end")
	caret_settle(t, e)
	caret_press(t, "Ctrl+Z")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "an undo didn't animate at the subtle end")
	caret_settle(t, e)
	caret_press(t, "Ctrl+Home")
	moved, _ = caret_frame(e)
	testing.expect(t, moved, "a key didn't animate at the subtle end")
	caret_settle(t, e)
	g.settings.caret_trail = 1

	// An edit from elsewhere (a reload, a server's): in place
	server_edit := textedit.Text_Edit {
		text    = "zz\n",
		selects = true,
		sel     = {3, 3},
		primary = true,
	}
	textedit.apply_edits(e, .Other, {server_edit})
	testing.expect_value(t, e.sels[e.primary].head, 3)
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "an edit from elsewhere animated")

	// Another caret, then one again: in place
	caret_press(t, "Ctrl+Alt+Down")
	testing.expect_value(t, len(e.sels), 2)
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "adding a caret animated")
	caret_press(t, "Escape")
	testing.expect_value(t, len(e.sels), 1)
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "going back to one caret animated")

	// A zoom: in place
	textedit.set_zoom(e, 2)
	caret_press(t, "Down")
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "a move with the zoom animated")

	// Scrolling carries it along
	caret_frame(e)
	e.scroll_y += 40
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "scrolling animated")

	// Hidden (a drag selecting) and shown again: in place
	gfx.carets_frame_begin(true, 1, 1.0 / 60)
	gfx.carets_begin(editor_carets(e, EDITOR_BOX, 1, false))
	gfx.carets_end()
	gfx.carets_frame_end()
	caret_press(t, "Down")
	moved, _ = caret_frame(e)
	testing.expect(t, !moved, "a caret shown again animated")
}


// Rendered Markdown's caret hidden by a press in the side margin, then shown
// by a press elsewhere: it is just there, not coming from where it was
@(test)
test_caret_hidden_markdown :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	values := g.settings.values
	defer g.settings.values = values

	e := caret_md_editor("# Notes\n\nSome |text here.\n\nMore text below it.\n")
	defer caret_md_destroy(e)
	c: Caret_Test
	caret_test_begin(&c, e, 1)
	defer caret_test_end(&c)
	caret_frame(e)

	// Hidden: the kind's own state, which only it knows
	e.md_view.mdv.caretless = true
	testing.expect(t, textedit.caret_hidden(e))
	caret_frame(e)

	// Shown again further down
	e.md_view.mdv.caretless = false
	far := buffer.length(&e.buf) - 1
	textedit.set_single_selection(e, {far, far, -1})
	moved, _ := caret_frame(e)
	testing.expect(t, !moved, "a hidden caret shown again came from where it was")
}


// A Markdown file's editor shown rendered, its caret at the "|" in `text`
@(private = "file")
caret_md_editor :: proc(text: string) -> ^Editor {
	g.settings.font_size = 15
	g.settings.line_height = 1.35
	g.settings.markdown_font_size = 16
	g.settings.markdown_line_height = 1.5
	g.settings.markdown_max_width = 0
	md_env_init()

	// The document without the "|"
	at := strings.index_byte(text, '|')
	e := new(Editor)
	editor_attach(e)
	doc := strings.concatenate({text[:at], text[at + 1:]})
	buffer.buffer_init(&e.buf, transmute([]u8)doc)
	e.status = .Text
	append(&e.sels, Selection{at, at, -1})

	// Parsed, and shown rendered
	e.md = new(markdown.Doc)
	markdown.doc_open(e.md, &e.buf)
	markdown.doc_update(e.md, &e.buf, max(int), time.Hour)
	mdview.attach(&e.md_view, e, e.md, &TEXT_KIND, .Rendered)
	e.md_view.mdv.caretless = false
	e.view = {0, 0, 400 + 2 * mdview.COLUMN_PAD, 300}
	return e
}


@(private = "file")
caret_md_destroy :: proc(e: ^Editor) {
	editor_destroy(e)
	free(e)
}


// Text typed into the focused editor, as the app hands it over
@(private = "file")
type_text :: proc(s: string) {
	event := text_event(s)
	handle_key_event(&event)
}


// The keys going to the command palette and back: the caret travels from
// the editor to its field and back; in the field typing and Home/End move it.
// At the subtle end it doesn't travel
@(test)
test_caret_travels_to_palette :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := text_editor_marked("one\ntwo\nthree|\n")
	defer destroy_text_editor(e)
	c: Caret_Test
	caret_test_begin(&c, e, 1)
	defer caret_test_end(&c)
	defer {
		finder_destroy()
		g.finder = {}
		state_destroy()
	}

	caret_frame(e)
	testing.expect_value(t, keys_holder(), Keys_Holder.Pane)

	// The palette takes the keys: the caret goes there
	caret_press(t, "Ctrl+Shift+P")
	testing.expect(t, g.finder.open, "the palette didn't open")
	testing.expect_value(t, keys_holder(), Keys_Holder.Finder)
	editor, field := caret_frame(e, &g.finder.query)
	testing.expect(t, !editor && field, "the caret didn't travel to the palette")
	caret_settle(t, e, &g.finder.query)

	// Typing and Home/End in the field
	type_text("ab")
	_, field = caret_frame(e, &g.finder.query)
	testing.expect(t, field, "typing in the field didn't animate")
	caret_settle(t, e, &g.finder.query)
	caret_press(t, "Home")
	_, field = caret_frame(e, &g.finder.query)
	testing.expect(t, field, "Home didn't animate")
	caret_settle(t, e, &g.finder.query)
	caret_press(t, "End")
	_, field = caret_frame(e, &g.finder.query)
	testing.expect(t, field, "End didn't animate")

	// Esc gives them back: the caret goes back
	caret_press(t, "Escape")
	testing.expect(t, !g.finder.open, "Esc didn't close the palette")
	editor, _ = caret_frame(e)
	testing.expect(t, editor, "the caret didn't travel back")
	caret_settle(t, e)

	// At the subtle end it is just there
	g.settings.caret_trail = 0
	caret_press(t, "Ctrl+Shift+P")
	_, field = caret_frame(e, &g.finder.query)
	testing.expect(t, !field, "the caret travelled at the subtle end")
	caret_press(t, "Escape")
	editor, _ = caret_frame(e)
	testing.expect(t, !editor, "the caret travelled back at the subtle end")
}


// A frame drawing a text area (the Git pane's message box): whether its
// primary caret moved
@(private = "file")
area_frame :: proc(ta: ^Text_Area, box: gfx.Rect) -> bool {
	gfx.carets_frame_begin(true, f32(g.settings.caret_trail), 1.0 / 60, caret_input_take())
	defer gfx.carets_frame_end()

	gfx.carets_begin(area_carets(ta, box, 1))
	defer gfx.carets_end()

	moved := false
	for s, i in ta.sels {
		line := buffer.offset_to_line(&ta.buf, s.head)
		col := s.head - buffer.line_start(&ta.buf, line)
		at := [2]f32{box.x + f32(col * 7), box.y + f32(line * 18)}
		bar, radius := gfx.caret_bar(at.x, at.y, 18, 1)
		gone := gfx.caret_moves({index = i, at = s.head, box = bar, radius = radius})
		if i == ta.primary do moved = gone
	}
	return moved
}


// A text area's caret moves with its keys while it has them, and not
// without them: the command palette over it, or its pane not focused
@(test)
test_caret_text_area :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := text_editor_marked("one|\n")
	defer destroy_text_editor(e)
	c: Caret_Test
	caret_test_begin(&c, e, 1)
	defer caret_test_end(&c)
	defer {
		finder_destroy()
		g.finder = {}
		state_destroy()
	}

	ta: Text_Area
	text_area_init(&ta)
	defer text_area_destroy(&ta)
	ta.focused = true
	box := gfx.Rect{20, 500, 300, 60}

	moved := area_frame(&ta, box)
	testing.expect(t, !moved, "an empty box's caret moved")

	// Typing, Enter, Up and End move it
	for key in ([]string{"a", "b"}) {
		event := text_event(key)
		text_area_event(&ta, &event)
		testing.expect(t, area_frame(&ta, box), "typing didn't animate")
	}
	for _ in 0 ..< 60 do area_frame(&ta, box)
	for key in ([]sdl.Keycode{sdl.K_RETURN, sdl.K_UP, sdl.K_END}) {
		event := key_event(key)
		text_area_event(&ta, &event)
		testing.expectf(t, area_frame(&ta, box), "%v didn't animate", key)
		for _ in 0 ..< 60 do area_frame(&ta, box)
	}

	// The palette over it, still focused: the keys are the palette's
	caret_press(t, "Ctrl+Shift+P")
	testing.expect_value(t, keys_holder(), Keys_Holder.Finder)
	testing.expect(t, caret_away(), "the box's caret is drawn under the palette")
	textedit.set_single_selection(&ta, {0, 0, -1})
	testing.expect(t, !area_frame(&ta, box), "a box under the palette animated")
	caret_press(t, "Escape")
	testing.expect_value(t, keys_holder(), Keys_Holder.Pane)
	for _ in 0 ..< 60 do area_frame(&ta, box)

	// Its pane not focused: in place
	ta.focused = false
	event := text_event("c")
	text_area_event(&ta, &event)
	testing.expect(t, !area_frame(&ta, box), "a box without the keys animated")
}


// The keys going to each field over the panes and back, through their keys
// where they have them: the editor's caret isn't drawn while they are there
// (one cursor), the field's comes from it, and it goes back when the field
// closes
@(test)
test_caret_fields_take_the_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := text_editor_marked("one\ntwo|\nthree\n")
	defer destroy_text_editor(e)
	c: Caret_Test
	caret_test_begin(&c, e, 1)
	defer caret_test_end(&c)
	defer {
		goto_line_destroy()
		g.goto_line = {}
		rename_destroy()
		lsp_rename_destroy()
		project_picker_destroy()
		g.project_picker = {}
		find_destroy()
		g.find = {}
		line_edit_destroy(&g.settings_window.search)
		g.settings_window.search = {}
		g.settings_window.open = false
	}
	fields := []Keys_Holder{.Goto_Line, .Rename, .Lsp_Rename, .Project_Picker, .Settings, .Find}

	caret_frame(e)
	for holder in fields {
		caret_settle(t, e)
		field := field_open(t, e, holder)
		testing.expectf(t, keys_holder() == holder, "%v: the keys are %v's", holder, keys_holder())
		testing.expectf(t, caret_away(), "%v: the editor's caret is still drawn", holder)

		editor, in_field := caret_frame(e, field, holder)
		testing.expectf(t, !editor && in_field, "%v: the caret didn't travel there", holder)
		caret_settle(t, e, field, holder)

		field_close(t, holder)
		testing.expectf(t, keys_holder() == .Pane, "%v kept the keys", holder)
		testing.expectf(t, !caret_away(), "%v: the editor's caret is still away", holder)
		editor, _ = caret_frame(e)
		testing.expectf(t, editor, "%v: the caret didn't travel back", holder)
	}
}


// Gives a field over the panes the keys, as its key or the app does: its text
@(private = "file")
field_open :: proc(t: ^testing.T, e: ^Editor, holder: Keys_Holder) -> ^Line_Edit {
	#partial switch holder {
	case .Goto_Line:
		caret_press(t, "Ctrl+G")
		return &g.goto_line.edit

	case .Rename:
		rename_start_file("notes.txt", .Tree)
		return &g.rename.edit

	case .Lsp_Rename:
		// As a server's answer opens it (lsp_rename.odin's open_field)
		sr := &g.lsp.rename
		sr.editor = e
		line_edit_set(&sr.field, "two", 0, 3)
		sr.open = true
		sr.lo, sr.hi = 4, 7
		sr.version = e.buf.version
		return &sr.field

	case .Project_Picker:
		caret_press(t, "Ctrl+R")
		return &g.project_picker.filter

	case .Settings:
		// Its search has the keys when it opens (settings_window_toggle)
		w := &g.settings_window
		w.open = true
		w.zone = .Search
		return &w.search

	case .Find:
		caret_press(t, "Ctrl+F")
		return &g.find.edit
	}
	return nil
}


// The keys back from a field over the panes
@(private = "file")
field_close :: proc(t: ^testing.T, holder: Keys_Holder) {
	if holder == .Settings {
		g.settings_window.open = false
		return
	}
	caret_press(t, "Escape")
}


// keys_holder's order is handle_key_event's: the handler of each field in
// KEYS_ORDER is called there after the one before it
@(test)
test_keys_holder_order :: proc(t: ^testing.T) {
	// Every field over the panes, once
	listed: bit_set[Keys_Holder]
	for holder in KEYS_ORDER {
		testing.expectf(t, holder not_in listed, "%v listed twice", holder)
		listed += {holder}
	}
	testing.expect_value(t, listed, ~bit_set[Keys_Holder]{} - {.None, .Pane})

	// handle_key_event's body
	source := #load("main.odin", string)
	start := strings.index(source, "\nhandle_key_event :: proc")
	testing.expect(t, start >= 0, "handle_key_event isn't in main.odin")
	if start < 0 do return
	body := source[start + 1:]
	body = body[:strings.index(body, "\n}")]

	// The handlers, in order
	handlers := KEYS_HANDLERS
	last := -1
	for holder in KEYS_ORDER {
		at := call_at(body, handlers[holder])
		testing.expectf(t, at > last, "%s isn't called after the one before", handlers[holder])
		last = at
	}
}


// Where `name` is called in `body`, not as part of a longer name; -1 if it isn't
@(private = "file")
call_at :: proc(body, name: string) -> int {
	call := strings.concatenate({name, "("}, context.temp_allocator)
	for from := 0; from < len(body); {
		i := strings.index(body[from:], call)
		if i < 0 do return -1

		at := from + i
		before := at > 0 ? body[at - 1] : ' '
		letter := before >= 'a' && before <= 'z' || before >= 'A' && before <= 'Z'
		if !letter && before != '_' && before != '.' {
			return at
		}
		from = at + 1
	}
	return -1
}


// A terminal's cursor follows typing's echo, nothing else: output on its own
// or a screen redrawn puts it in place at once
@(test)
test_terminal_cursor_snaps :: proc(t: ^testing.T) {
	term_: Terminal
	testing.expect(t, cursor_snaps(&term_), "output without typing moved the cursor")

	term_.typed_at = time.tick_now()
	testing.expect(t, !cursor_snaps(&term_), "typing's echo didn't move the cursor")

	term_.rows_built = TERMINAL_ECHO_ROWS + 1
	testing.expect(t, cursor_snaps(&term_), "a screen redrawn moved the cursor")

	term_.rows_built = 0
	term_.typed_at = time.tick_add(time.tick_now(), -2 * TERMINAL_ECHO)
	testing.expect(t, cursor_snaps(&term_), "output long after typing moved the cursor")
}
