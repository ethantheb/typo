package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "buffer"
import "markdown"
import sdl "../vendor/sdl3"
import "textedit"
import "mdview"

// Tests of a Markdown file in the app's editor; the rendered view's own tests
// are in package mdview


// An editor on a Markdown document, shown rendered, with the caret at the "|"
// in `text`
@(private = "file")
md_editor_at :: proc(text: string, loc := #caller_location) -> ^Editor {
	expect_app_state_held(loc)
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
	editor_init_text(e, transmute([]u8)doc)
	e.status = .Text
	append(&e.sels, Selection{at, at, -1})

	// Parsed, and shown rendered
	e.md = new(markdown.Doc)
	markdown.doc_open(e.md, e.buf)
	markdown.doc_update(e.md, e.buf, max(int), time.Hour)
	mdview.attach(&e.md_view, e, e.md, &TEXT_KIND, .Rendered)
	e.md_view.mdv.caretless = false
	e.view = {0, 0, 400 + 2 * mdview.COLUMN_PAD, 300}
	return e
}


@(private = "file")
destroy_md_editor :: proc(e: ^Editor) {
	editor_destroy(e)
	free(e)
}


@(private = "file")
expect_after :: proc(t: ^testing.T, e: ^Editor, want: string, loc := #caller_location) {
	got := buffer.text(e.buf)
	at := e.sels[0].head
	with_caret := strings.concatenate({got[:at], "|", got[at:]}, context.temp_allocator)
	testing.expect_value(t, with_caret, want, loc = loc)
}


// Switching to the text view makes it edit like any other file
@(test)
test_md_text_view_plain_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := md_editor_at("- a\n  - |")
	defer destroy_md_editor(e)

	mdview.set_mode(&e.md_view, .Text)
	testing.expect(t, e.kind == &TEXT_KIND)

	tv_key(e, sdl.K_RETURN)
	expect_after(t, e, "- a\n  - \n  |")
	tv_key(e, sdl.K_TAB)
	expect_after(t, e, "- a\n  - \n  \t|")
	tv_key(e, sdl.K_BACKSPACE)
	expect_after(t, e, "- a\n  - \n  |")
	tv_key(e, sdl.K_TAB)
	tv_key(e, sdl.K_TAB, sdl.KMOD_SHIFT) // back to the tab stop before
	expect_after(t, e, "- a\n  - \n|")
	tv_key(e, sdl.K_BACKSPACE)
	expect_after(t, e, "- a\n  - |")

	mdview.set_mode(&e.md_view, .Rendered)
	testing.expect(t, e.kind == &mdview.KIND)
}


// No caret is drawn while a selection is being dragged, but one is while the
// button is still down after a press that hasn't moved
@(test)
test_md_no_caret_while_dragging :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := md_editor_at("Some **bold** |text.")
	defer destroy_md_editor(e)

	// The editor focused in a pane
	pane := Pane{content = e}
	focused := g.panes.focused
	defer g.panes.focused, g.mouse_down = focused, false
	g.panes.focused = &pane

	e.dragging, g.mouse_down = true, true
	testing.expect(t, editor_caret_on(e))

	e.drag_moved = true
	testing.expect(t, !editor_caret_on(e))

	g.mouse_down = false
	testing.expect(t, editor_caret_on(e))
}


// With the caret hidden, Copy and Cut do nothing, a command that selects
// shows the caret, and typing shows it and types there
@(test)
test_md_hidden_caret_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := md_editor_at("# Title\n\nSome |text.")
	defer destroy_md_editor(e)

	// Commands
	e.md_view.mdv.caretless = true
	testing.expect(t, editor_run_command(e, .Cut))
	expect_after(t, e, "# Title\n\nSome |text.")
	testing.expect(t, textedit.caret_hidden(e))
	testing.expect(t, editor_run_command(e, .Select_All))
	testing.expect(t, !textedit.caret_hidden(e))
	testing.expect_value(t, e.sels[0], Selection{0, buffer.length(e.buf), -1})

	// Typing
	e.md_view.mdv.caretless = true
	editor_text_input(e, "x")
	testing.expect(t, !textedit.caret_hidden(e))
	expect_after(t, e, "x|")

	editor_run_command(e, .Undo)
	got := buffer.text(e.buf)
	testing.expect_value(t, got, "# Title\n\nSome text.")
}


// Keys and typing through the app's handlers reach the rendered view's editing
@(test)
test_md_app_typing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := md_editor_at("- a|")
	defer destroy_md_editor(e)

	tv_key(e, sdl.K_RETURN)
	editor_text_input(e, "b")
	expect_after(t, e, "- a\n- b|")

	tv_key(e, sdl.K_TAB)
	expect_after(t, e, "- a\n  - b|")
}


// Markdown commands from their keys, in the text view and rendered, at every
// caret, one undo step each; elsewhere their keys run the other command bound
// to them, and the palette lists them only for Markdown files
@(test)
test_md_commands :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_visible := g.sidebar_visible
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.sidebar_visible = saved_visible
		g.panes.focused = saved_focus
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	for mode in mdview.Mode {
		e := md_editor_at("|one two\n\nthree")
		defer destroy_md_editor(e)
		mdview.set_mode(&e.md_view, mode)
		pane := Pane{content = e}
		g.panes.focused = &pane

		// Ctrl+B at two carets bolds both words, as one undo step
		append(&e.sels, Selection{7, 7, -1})
		visible := g.sidebar_visible
		testing.expect(t, press_chord_now(.B, sdl.KMOD_LCTRL), "Ctrl+B didn't run")
		testing.expect_value(t, buffer.text(e.buf), "**one** **two**\n\nthree")
		testing.expect_value(t, len(e.sels), 2)
		testing.expect_value(t, g.sidebar_visible, visible)

		// Insert table from the palette's list, after the paragraph
		testing.expect(t, command_applies(.Markdown_Table))
		textedit.set_single_selection(e, {0, 0, -1})
		testing.expect(t, run_command(.Markdown_Table))
		want := "**one** **two**\n\n|  |  |  |\n| --- | --- | --- |\n|  |  |  |\n\nthree"
		testing.expect_value(t, buffer.text(e.buf), want)
		testing.expect_value(t, e.sels[0].head, len("**one** **two**\n\n| "))

		// Heading level up by its key
		textedit.set_single_selection(e, {buffer.length(e.buf), buffer.length(e.buf), -1})
		testing.expect(t, press_chord_now(.RIGHTBRACKET, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT))
		heading := strings.concatenate({want[:len(want) - 5], "# three|"}, context.temp_allocator)
		expect_after(t, e, heading)

		// Each undone in turn
		editor_run_command(e, .Undo)
		testing.expect_value(t, buffer.text(e.buf), want)
		editor_run_command(e, .Undo)
		testing.expect_value(t, buffer.text(e.buf), "**one** **two**\n\nthree")
		editor_run_command(e, .Undo)
		testing.expect_value(t, buffer.text(e.buf), "one two\n\nthree")
	}

	// In a code file, Ctrl+B toggles the sidebar and the palette leaves them out
	code := new(Editor)
	defer destroy_md_editor(code)
	editor_attach(code)
	editor_init_text(code, transmute([]u8)strings.clone("x := 1"))
	code.status = .Text
	append(&code.sels, Selection{0, 0, -1})
	pane := Pane{content = code}
	g.panes.focused = &pane

	visible := g.sidebar_visible
	testing.expect(t, press_chord_now(.B, sdl.KMOD_LCTRL))
	testing.expect(t, g.sidebar_visible != visible, "Ctrl+B didn't toggle the sidebar")
	testing.expect_value(t, buffer.text(code.buf), "x := 1")
	testing.expect(t, !command_applies(.Markdown_Table))
	testing.expect(t, !command_applies(.Markdown_Bold))
}


// Ctrl+B over cells dragged across in a rendered table bolds each cell's text,
// keeping the pipes out of the markers, as one undo step
@(test)
test_md_bold_over_cells :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.panes.focused = saved_focus
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	TABLE :: "| a | b |\n| --- | --- |\n| one | two |"
	e := md_editor_at("|" + TABLE)
	defer destroy_md_editor(e)
	pane := Pane{content = e}
	g.panes.focused = &pane

	// Dragged from "one" into "two", as the mouse extends a selection
	origin := Selection{strings.index(TABLE, "one"), strings.index(TABLE, "one"), -1}
	textedit.set_single_selection(e, origin)
	testing.expect(t, e.kind.drag(e, origin, strings.index(TABLE, "two") + 1, false))

	testing.expect(t, press_chord_now(.B, sdl.KMOD_LCTRL), "Ctrl+B didn't run")
	testing.expect_value(t, buffer.text(e.buf), "| a | b |\n| --- | --- |\n| **one** | **two** |")
	editor_run_command(e, .Undo)
	testing.expect_value(t, buffer.text(e.buf), TABLE)
}


// A column selection (Shift+Alt and a drag) in a Markdown file's text view
// goes on as the pointer moves; switched to rendered (which has no columns)
// while the button is held, the drag leaves the selections as they are
@(test)
test_md_column_drag_across_view_switch :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	e := md_editor_at("|abc\ndef\nghi")
	defer destroy_md_editor(e)
	mdview.set_mode(&e.md_view, .Text)
	e.char_w = 8
	lh := f32(text_line_height(e))

	// Pressed before "b", dragged to after "e"
	p := [2]f32{e.view.x + TEXT_MARGIN + 8, e.view.y + lh / 2}
	e.dragging = true
	e.drag_mode = .Columns
	e.drag_corner = e.kind.grid_at(e, p)
	e.drag_head = e.drag_corner
	editor_drag(e, {p.x + 8, p.y + lh})
	testing.expect_value(t, len(e.sels), 2)

	// The view switched, then the pointer moves on
	mdview.toggle_view(&e.md_view)
	testing.expect(t, e.kind.grid_at == nil)
	before := e.sels[0]
	editor_drag(e, {p.x + 16, p.y + 2 * lh})
	testing.expect_value(t, len(e.sels), 2)
	testing.expect_value(t, e.sels[0], before)
}


// Insert line below (Ctrl+Return) and above with the caret in a rendered
// table: a row below or above the caret's, so the table stays one, where a
// line break would split the row and a blank line end the table; above the
// header, a line before the table
@(test)
test_md_insert_line_in_table :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.panes.focused = saved_focus
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	// The caret after `at`; `want` with "|" at the caret, the table's header on
	// line `header`
	TABLE :: "| a | b |\n| --- | --- |\n| 1 | 2 |"
	Case :: struct {
		at:     string,
		cmd:    Command,
		want:   string,
		header: int,
	}
	cases := [?]Case {
		{"| 1", .Insert_Line_Below, "| a | b |\n| --- | --- |\n| 1 | 2 |\n| | |  |", 0},
		{"| a", .Insert_Line_Below, "| a | b |\n| --- | --- |\n| | |  |\n| 1 | 2 |", 0},
		{"| 1", .Insert_Line_Above, "| a | b |\n| --- | --- |\n| | |  |\n| 1 | 2 |", 0},
		{"| a", .Insert_Line_Above, "|\n| a | b |\n| --- | --- |\n| 1 | 2 |", 1},
	}
	for c in cases {
		e := md_editor_at("|" + TABLE)
		defer destroy_md_editor(e)
		pane := Pane{content = e}
		g.panes.focused = &pane

		at := strings.index(TABLE, c.at) + len(c.at)
		textedit.set_single_selection(e, {at, at, -1})
		if c.cmd == .Insert_Line_Below {
			testing.expect(t, press_chord_now(.RETURN, sdl.KMOD_LCTRL), "Ctrl+Return didn't run")
		} else {
			testing.expect(t, run_command(c.cmd))
		}
		expect_after(t, e, c.want)

		// Still one table
		textedit.take_changes(e)
		markdown.doc_update(e.md, e.buf, max(int), time.Hour)
		is_header := markdown.is_table_header(e.md, c.header)
		testing.expectf(t, is_header, "%v after %q: no table", c.cmd, c.at)
		last := buffer.line_count(e.buf) - 1
		testing.expect_value(t, e.md.lines[last].kind, markdown.Line_Kind.Table_Row)
	}
}


// Column selection needs the text view's columns: in rendered Markdown its keys
// do nothing, rather than reach the view as Shift+Down
@(test)
test_md_column_keys_do_nothing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.panes.focused = saved_focus
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	e := md_editor_at("one |two\n\nthree four")
	defer destroy_md_editor(e)
	pane := Pane{content = e}
	g.panes.focused = &pane

	event := scancode_event(.DOWN, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT | sdl.KMOD_LALT)
	handle_key_event(&event)
	testing.expect_value(t, len(e.sels), 1)
	testing.expect_value(t, e.sels[0].anchor, 4)
	testing.expect_value(t, e.sels[0].head, 4)
}


// While the find bar has the keys, a Markdown file's chords don't reach it:
// Ctrl+B toggles the sidebar instead of bolding the current match. A side
// button's chord is the Markdown file's when the pointer is over it
@(test)
test_md_commands_behind_fields :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_visible := g.sidebar_visible
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.sidebar_visible = saved_visible
		g.panes.focused = saved_focus
		g.find.open, g.find.pane, g.find.typing = false, nil, false
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	e := md_editor_at("one |two")
	defer destroy_md_editor(e)
	pane := Pane{content = e}
	g.panes.focused = &pane

	// The find bar open on it, with the keys
	g.find.open, g.find.pane, g.find.typing = true, &pane, true
	event := scancode_event(.B, sdl.KMOD_LCTRL)

	visible := g.sidebar_visible
	handle_key_event(&event)
	testing.expect_value(t, buffer.text(e.buf), "one two")
	testing.expect(t, g.sidebar_visible != visible, "Ctrl+B didn't toggle the sidebar")
	g.find.open, g.find.pane, g.find.typing = false, nil, false

	// A side button bound to bold too: over the Markdown file it bolds, while
	// a code file has the focus
	mouse4, _ := parse_chord("Mouse4")
	bindings_add(&g.settings.bindings, .Markdown_Bold, mouse4)
	code := new(Editor)
	defer destroy_md_editor(code)
	editor_init_text(code, transmute([]u8)strings.clone("x := 1"))
	code_pane := Pane{content = code}
	g.panes.focused = &code_pane

	cmd, _ := command_for_chord_on(mouse4, &pane)
	testing.expect_value(t, cmd, Command.Markdown_Bold)
	cmd, _ = command_for_chord(mouse4)
	testing.expect_value(t, cmd, Command.Go_Back)
}


// A chord a Markdown command shares with another: the binding editor says
// which runs where, and labels show a command's key only where it runs it
@(test)
test_md_shared_chords_shown :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_focus := g.panes.focused
	defer {
		g.settings.bindings = saved
		g.panes.focused = saved_focus
	}
	b := &g.settings.bindings
	for cmd in Command do b[cmd] = default_bindings(cmd)

	// Recorded for strikethrough, Ctrl+S stays Save's elsewhere
	ctrl_s, _ := parse_chord("Ctrl+S")
	result, from, taken := bindings_add(b, .Markdown_Strikethrough, ctrl_s)
	note := binding_note(b, .Markdown_Strikethrough, ctrl_s, result, from, taken)
	testing.expect_value(t, note, "In Markdown files Ctrl+S runs this, not Save file")

	// Recorded for Save, Ctrl+I stays italic's in Markdown files
	ctrl_i, _ := parse_chord("Ctrl+I")
	result, from, taken = bindings_add(b, .Find_File, ctrl_i)
	note = binding_note(b, .Find_File, ctrl_i, result, from, taken)
	testing.expect_value(t, note, "In Markdown files Ctrl+I runs Markdown: toggle italic instead")

	// Ctrl+B is shown for Toggle sidebar, but not with a Markdown file focused
	g.panes.focused = nil
	testing.expect_value(t, first_chord_label(.Toggle_Sidebar), "Ctrl+B")
	e := md_editor_at("|text")
	defer destroy_md_editor(e)
	pane := Pane{content = e}
	g.panes.focused = &pane
	testing.expect_value(t, first_chord_label(.Toggle_Sidebar), "")
	testing.expect_value(t, first_chord_label(.Markdown_Bold), "Ctrl+B")
	testing.expect_value(t, first_chord_label(.Find_File), "Ctrl+E")
}


// A shortcut through the key path: the scancode the chords match on, the
// command it is bound to run
press_chord_now :: proc(scancode: sdl.Scancode, mod: sdl.Keymod) -> bool {
	key: sdl.KeyboardEvent
	key.scancode = scancode
	key.key = sdl.GetKeyFromScancode(scancode, {}, true)
	key.mod = mod

	cmd, bound := command_for_key(key)
	return bound && run_command(cmd)
}


// Every kind of view has the procs it needs
@(test)
test_kinds_complete :: proc(t: ^testing.T) {
	testing.expect_value(t, textedit.missing_proc(&TEXT_KIND), "")
	testing.expect_value(t, textedit.missing_proc(&mdview.KIND), "")
}


// While the workspace's index is built, file after file each frame, a
// document's wikilinks are looked up once and its view is ready once they
// have answers; the index changes for others only once the walk ends, and the
// view stays ready while they are looked up again in it
@(test)
test_md_wikilinks_while_indexing :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("md-wiki-index")
	defer os.remove_all(root)
	_ = write_in(root, "Near.md", "x")
	far := write_in(in_dir(root, "deep"), "Far.md", "x")

	// A walk under way, which the test feeds
	f := &g.finder
	f.shared = new(Index_Shared)
	f.indexing = true
	f.indexer = thread.create_and_start(idle_indexer)
	defer {
		mdview.images_destroy()
		finder_invalidate()
		delete(f.files)
		f.files = nil
	}
	first := f.generation

	e := md_editor_at("|[[Near]]\n\n[[Far]]")
	defer destroy_md_editor(e)
	document_set_path(e.doc, in_dir(root, "index.md"))

	// Ready once the first answers land, and from then on
	start := time.tick_now()
	for !index_grows(e) && time.tick_since(start) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	FRAMES :: 30
	ready := 0
	for _ in 0 ..< FRAMES {
		if index_grows(e) do ready += 1
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, ready == FRAMES, "ready in %d of %d frames", ready, FRAMES)
	testing.expect_value(t, f.generation, first)

	// The walk ends: a new index, its targets looked up again while the view
	// shows the answers it had
	sync.lock(&f.shared.mutex)
	append(&f.shared.pending, strings.clone(far))
	f.shared.done = true
	sync.unlock(&f.shared.mutex)
	ready_after := index_grows(e)
	testing.expect_value(t, f.generation, first + 1)
	testing.expect(t, ready_after, "not ready while looked up again in the new index")
}


// A frame of the app with one more file indexed; whether the editor is ready
@(private = "file")
index_grows :: proc(e: ^Editor) -> bool {
	f := &g.finder
	if f.indexing {
		indexed := in_dir(g.workspace.root, fmt.tprintf("file%d.txt", len(f.files)))
		sync.lock(&f.shared.mutex)
		append(&f.shared.pending, strings.clone(indexed))
		sync.unlock(&f.shared.mutex)
	}

	finder_frame()
	mdview.media_frame()
	e.kind.frame_begin(e)
	defer e.kind.frame_end(e)
	return e.kind.ready(e)
}


@(private = "file")
idle_indexer :: proc() {}
