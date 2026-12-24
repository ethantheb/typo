package editor

import "core:path/filepath"
import "core:strings"

import "buffer"
import "langs"
import "markdown"
import "syntax"
import sdl "../vendor/sdl3"
import "gfx"
import "textedit"
import "mdview"

// Editing state for one open file. All edits go through `textedit.apply`, which
// works on every selection at once, so multi-cursor is the general case and a
// single caret is just a list of one


Selection :: buffer.Selection

// A view of a document (document.odin): an editor pane's, or a diff pane's
// work tree side. The document's fields read as the editor's own
Editor :: struct {
	// The document's text (buf, path), its selections and scroll position, and
	// the kind of view it is shown in: TEXT_KIND, or mdview.KIND for a rendered
	// Markdown file
	using tv:  textedit.View,
	using doc: ^Document,
	md_view:   mdview.View, // the rendered view of a Markdown file
	ready:     When_Ready,  // what waits for the document's text (editor_when_ready)
	plain:     bool,        // always the text view (a diff's side): Markdown isn't rendered
	diff_side: ^Diff_View,  // the diff whose right side it is, if it is one
	gaps:      Text_Gaps,   // rows between its lines that aren't text (text_gaps.odin)
	inline:    Inline_Diff, // the changes it shows expanded (git_inline.odin)

	// View state, in logical pixels. The scroll position is in tv; it eases
	// toward its target (see editor_animate)
	scrollbar_drag: [gfx.Axis]Maybe(f32), // grab offset within the thumb while dragging it
	char_w:         f32,                  // monospace advance of the editor font
	gutter_w:       f32,
	widest:         Widest_Line,          // the text view's, for sideways scrolling
	col_table:      textedit.Col_Table,   // the text view's long lines' columns
	glide:          [2]f64,               // a touchpad's scrolling still to go (glide_take)

	// Set once laid out at its real size with nothing in view still loading
	// (editor_ready); until then the pane is drawn empty
	shown:     bool,
	opened_at: u64, // ticks: when it began loading, then when it loaded

	dragging:    bool,
	drag_mode:   enum {
		Char,
		Word,
		Line,
		Block,   // a triple click on what the view selects instead of the line (a table cell)
		Columns, // Shift+Alt: a column selection from drag_corner
	},
	drag_origin: Selection, // selection made by the initial click, for word/line/block drag
	drag_corner: [2]int,    // a column selection's first corner: line, visual column
	drag_head:   [2]int,    // and the pointer's, as last selected to
	drag_from:   [2]f32,    // where the press was; the drag starts once the pointer leaves it
	drag_moved:  bool,      // the pointer has left drag_from since the press

	// The bracket beside the primary caret and its match, as last looked for
	brackets: struct {
		head, a, b: int,
		version:    u64,
		known, ok:  bool,
	},

	// The primary caret's line and visual column, cached: on a long line the
	// column takes a scan from the line start
	caret_pos: struct {
		head, line, col: int,
		version:         u64,
	},
}

File_Status :: enum {
	None,
	Loading, // its file is being read (file_load.odin)
	Text,
	Binary,
	Error,
}


// The editor whose view tv is
editor_of :: proc(tv: ^textedit.View) -> ^Editor {
	return container_of(tv, Editor, "tv")
}


// Sets up an editor's view as the text view, with its edits passed on. Call
// after editor_close, which clears it
editor_attach :: proc(e: ^Editor) {
	e.kind = &TEXT_KIND
	e.on_edit = editor_on_edit
	e.highlight = editor_highlight
}


// The highlights of the text from `start`, for typing to tell strings and
// comments: the frame's edits reach the highlighter first, and they are right
// even while a re-parse is under way. Markdown's pairs don't depend on them
@(private = "file")
editor_highlight :: proc(v: ^textedit.View, start: int, out: []syntax.Highlight) {
	e := editor_of(v)
	if e.md != nil || e.status != .Text {
		for &h in out do h = .None
		return
	}

	textedit.take_changes(e)
	syntax.highlight_exact(&e.hl, e.buf, start, out)
}


// Passes the edits made through this view on to its document (document_edited)
@(private = "file")
editor_on_edit :: proc(v: ^textedit.View, changes: []buffer.Change) {
	document_edited(editor_of(v), changes)
}


// --- Open / save (file_load.odin opens and saves) -----------------------------------

// Whether a view can show its document as rendered Markdown: a Markdown file's,
// but a diff's side, which shows the text only
renders_markdown :: proc(e: ^Editor) -> bool {
	return e != nil && e.md != nil && !e.plain
}


// Whether a Markdown file is shown rendered
md_rendered :: proc(e: ^Editor) -> bool {
	return e.md != nil && mdview.rendered(&e.md_view)
}


// The mode a Markdown file opens in: as last toggled, else from the settings
md_initial_mode :: proc(e: ^Editor) -> mdview.Mode {
	if mode, ok := g.md_modes[e.path]; ok {
		return mode
	}
	return mdview.default_mode(buffer.length(e.buf))
}


// Switches the Markdown view, remembering the choice for the file until typo exits
md_toggle_view :: proc(e: ^Editor) {
	mode := mdview.toggle_view(&e.md_view)

	if e.path in g.md_modes {
		g.md_modes[e.path] = mode
	} else {
		g.md_modes[strings.clone(e.path)] = mode
	}
}


// After the file was renamed to e.path: highlighting and language servers
// follow the new name, and the document gains or drops its Markdown structure,
// its views their rendered view. A file still loading is read again from its
// new path
editor_path_changed :: proc(e: ^Editor) {
	if e.status == .Loading {
		editor_load_moved(e)
		return
	}
	if e.status != .Text do return

	disk_path_changed(e)
	syntax.highlighter_open(&e.hl, e.buf, e.path)
	langs.doc_close(&e.lsp)
	lsp_doc_open(e)

	markdown_now := is_markdown_path(e.path)
	if markdown_now == (e.md != nil) do return

	if markdown_now {
		e.md = new(markdown.Doc)
		markdown.doc_open(e.md, e.buf)
	} else {
		markdown.doc_destroy(e.md)
		free(e.md)
		e.md = nil
	}
	for v in e.views do view_follow_markdown(v)
}


// Gives a view of a Markdown document its rendered view, or takes it from a
// view of another file. A plain view (a diff's side) always shows the text
@(private)
view_follow_markdown :: proc(e: ^Editor) {
	has := e.md_view.md != nil
	wants := e.md != nil && !e.plain
	if has == wants do return

	if wants {
		mdview.attach(&e.md_view, e, e.md, &TEXT_KIND, md_initial_mode(e))
	} else {
		mdview.destroy(&e.md_view.mdv)
		e.md_view = {}
		editor_attach(e)
		e.kind_data = nil
	}
	textedit.normalize(e)
}


is_markdown_path :: proc(path: string) -> bool {
	ext := filepath.ext(path)
	return strings.equal_fold(ext, ".md") ||
	       strings.equal_fold(ext, ".markdown") ||
	       strings.equal_fold(ext, ".mdx")
}


// The view closes; its document too if it was the last view
editor_close :: proc(e: ^Editor) {
	if d := e.doc; d != nil {
		if len(d.views) == 1 do document_close(e)
		lsp_view_closing(e)
		if view_leave(e) do document_free(d)
	}

	mdview.destroy(&e.md_view.mdv)
	textedit.col_table_destroy(&e.col_table)
	inline_destroy(e)
	delete(e.ready.heading)

	// The selections' array is kept for the next file, and what the view is
	clear(&e.sels)
	sels := e.sels
	plain, diff_side := e.plain, e.diff_side
	e^ = {}
	e.sels = sels
	e.plain, e.diff_side = plain, diff_side
}


// Closes what follows the document's text, through its last view
@(private = "file")
document_close :: proc(e: ^Editor) {
	copy_closing(e.doc)
	editor_io_close(e)
	langs.doc_close(&e.lsp)
	words_close(e)
	disk_closed(e)
	change_marks_destroy(&e.changes)
	if e.status == .Text {
		syntax.highlighter_close(&e.hl)
		buffer.buffer_destroy(e.buf)
	}
	if e.md != nil {
		markdown.doc_destroy(e.md)
		free(e.md)
		e.md = nil
	}
}


editor_destroy :: proc(e: ^Editor) {
	editor_close(e)
	delete(e.sels)
}


// Unsaved: edited since read or written, or the file was deleted meanwhile
editor_is_modified :: proc(e: ^Editor) -> bool {
	return e.status == .Text && (buffer.is_modified(e.buf) || e.disk.missing)
}


// --- Text helpers ------------------------------------------------------------------

// Line and visual column of the primary caret
caret_line_col :: proc(e: ^Editor) -> (line, col: int) {
	head := e.sels[e.primary].head
	c := &e.caret_pos

	// The zero value is right for a new file: head 0 is line 0, column 0
	if c.head != head || c.version != e.buf.version {
		line = buffer.offset_to_line(e.buf, head)
		text, start := textedit.line_text(e, line)
		c^ = {head, line, textedit.visual_col(text, head - start), e.buf.version}
	}
	return c.line, c.col
}


// --- Keyboard ----------------------------------------------------------------------

// A key in the editor's view (see textedit.key). Returns true if it was handled
editor_handle_key :: proc(e: ^Editor, key: sdl.KeyboardEvent) -> bool {
	if e.status != .Text do return false

	// Keys that edit (Backspace, Enter, Tab) type
	version := e.buf.version
	defer if e.buf.version != version do caret_typed()
	return textedit.key(e, key)
}


// Runs an editing command (bound in the settings). Returns false if it doesn't
// apply, e.g. no text file is open
editor_run_command :: proc(e: ^Editor, cmd: Command) -> bool {
	if e.status != .Text do return false

	// An edit it makes moves the caret as a key's move does (caret_input)
	version := e.buf.version
	defer if e.buf.version != version do caret_commanded()

	// Markdown commands edit as typing does, so they show a hidden caret
	if cmd in MARKDOWN_COMMANDS {
		if !renders_markdown(e) do return false
		textedit.show_caret(e, true)
		return mdview.run_command(&e.md_view, MARKDOWN_COMMAND[cmd])
	}

	if textedit.caret_hidden(e) {
		// Nothing to copy; pasting shows the caret, as typing does, and
		// commands that select show it where it is
		#partial switch cmd {
		case .Copy, .Cut:
			return true
		case .Paste:
			textedit.show_caret(e, true)
		case .Select_All, .Undo, .Redo, .Add_Cursor_Above, .Add_Cursor_Below,
		     .Move_Line_Up, .Move_Line_Down:
			textedit.show_caret(e, false)
		case:
			if cmd in TEXT_COMMANDS do textedit.show_caret(e, false)
		}
	}

	if cmd in TEXT_COMMANDS do return editor_text_command(e, cmd)

	#partial switch cmd {
	case .Save:             save_or_ask(e)
	case .Undo:             textedit.undo(e)
	case .Redo:             textedit.redo(e)
	case .Select_All:       textedit.select_all(e)
	case .Copy, .Cut:       editor_copy(e, cmd == .Cut)
	case .Paste:            editor_paste(e)
	case .Add_Cursor_Above: textedit.add_cursor_vertical(e, -1)
	case .Add_Cursor_Below: textedit.add_cursor_vertical(e, +1)
	case .Move_Line_Up:     textedit.move_lines(e, -1)
	case .Move_Line_Down:   textedit.move_lines(e, +1)
	case .Toggle_Inline_Diff:
		if !inline_shown(e) do return false
		return inline_toggle_at_caret(e)
	case .Toggle_All_Inline_Diffs:
		if !inline_shown(e) || len(e.changes.hunks) == 0 {
			return false
		}
		inline_toggle_all(e)
	case .Toggle_Markdown_View:
		if !renders_markdown(e) do return false
		md_toggle_view(e)
	case .Go_To_Definition: return lsp_go_to_definition(e, e.sels[e.primary].head)
	case .Find_References:  return lsp_find_references(e, e.sels[e.primary].head)
	case .Go_To_File_Symbol:
		lsp_find_file_symbols(e)
	case .Trigger_Completion:
		return lsp_trigger_completion(e)
	case .Show_Signature_Help:
		return lsp_show_signature(e)
	case .Rename_Symbol:    return lsp_rename_start(e)
	case .Show_Hover:       lsp_hover_at_caret(e)
	case .Next_Problem:     return lsp_step_problem(e, +1)
	case .Previous_Problem: return lsp_step_problem(e, -1)
	case:                   return false
	}
	return true
}


// The mdview command each Markdown command runs
@(private = "file")
MARKDOWN_COMMAND := #partial [Command]mdview.Command {
	.Markdown_Bold            = .Bold,
	.Markdown_Italic          = .Italic,
	.Markdown_Strikethrough   = .Strikethrough,
	.Markdown_Inline_Code     = .Inline_Code,
	.Markdown_Link            = .Link,
	.Markdown_Table           = .Table,
	.Markdown_Code_Block      = .Code_Block,
	.Markdown_Rule            = .Rule,
	.Markdown_Task            = .Task,
	.Markdown_Bullets         = .Bullets,
	.Markdown_Numbers         = .Numbers,
	.Markdown_Heading_Up      = .Heading_Up,
	.Markdown_Heading_Down    = .Heading_Down,
}


// The commands of the editing core (textedit) that only select and move
// carets, changing no text
SELECTION_COMMANDS :: bit_set[Command]{
	.Add_Next_Occurrence,
	.Select_All_Occurrences,
	.Skip_Occurrence,
	.Remove_Last_Cursor,
	.Add_Cursors_To_Line_Ends,
	.Column_Select_Up,
	.Column_Select_Down,
	.Column_Select_Left,
	.Column_Select_Right,
	.Expand_Selection,
	.Shrink_Selection,
	.Go_To_Bracket,
	.Subword_Left,
	.Subword_Right,
	.Select_Subword_Left,
	.Select_Subword_Right,
}


// The editing commands of the editing core (textedit): selections, lines,
// comments and case
TEXT_COMMANDS :: SELECTION_COMMANDS | bit_set[Command]{
	.Copy_Line_Up,
	.Copy_Line_Down,
	.Delete_Line,
	.Join_Lines,
	.Insert_Line_Below,
	.Insert_Line_Above,
	.Indent_Lines,
	.Outdent_Lines,
	.Sort_Lines,
	.Toggle_Line_Comment,
	.Toggle_Block_Comment,
	.Upper_Case,
	.Lower_Case,
	.Title_Case,
	.Transpose,
	.Trim_Trailing_Whitespace,
	.Indent_With_Spaces,
	.Indent_With_Tabs,
}


// Runs one of TEXT_COMMANDS. Column selections need the text view's columns:
// they do nothing in rendered Markdown. A command takes its key even when it
// has nothing to do, so the key doesn't reach the view as another one
// (Shift+Alt+Left as Shift+Left)
@(private = "file")
editor_text_command :: proc(e: ^Editor, cmd: Command) -> bool {
	columns := e.kind == &TEXT_KIND
	#partial switch cmd {
	case .Add_Next_Occurrence:      textedit.select_next(e)
	case .Select_All_Occurrences:   textedit.select_all_occurrences(e)
	case .Skip_Occurrence:          textedit.skip_occurrence(e)
	case .Remove_Last_Cursor:       textedit.remove_last_caret(e)
	case .Add_Cursors_To_Line_Ends: textedit.carets_at_line_ends(e)
	case .Column_Select_Up:
		if columns do textedit.box_move(e, .Up)
	case .Column_Select_Down:
		if columns do textedit.box_move(e, .Down)
	case .Column_Select_Left:
		if columns do textedit.box_move(e, .Left)
	case .Column_Select_Right:
		if columns do textedit.box_move(e, .Right)
	case .Expand_Selection:         textedit.expand_selection(e)
	case .Shrink_Selection:         textedit.shrink_selection(e)
	case .Go_To_Bracket:            textedit.go_to_bracket(e)
	case .Subword_Left:             textedit.move(e, .Subword_Left, false)
	case .Subword_Right:            textedit.move(e, .Subword_Right, false)
	case .Select_Subword_Left:      textedit.move(e, .Subword_Left, true)
	case .Select_Subword_Right:     textedit.move(e, .Subword_Right, true)
	case .Copy_Line_Up:             textedit.copy_lines(e, -1)
	case .Copy_Line_Down:           textedit.copy_lines(e, +1)
	case .Delete_Line:              textedit.delete_lines(e)
	case .Join_Lines:               textedit.join_lines(e)
	case .Insert_Line_Below:        editor_insert_line(e, +1)
	case .Insert_Line_Above:        editor_insert_line(e, -1)
	case .Indent_Lines:             textedit.indent_lines(e, +1)
	case .Outdent_Lines:            textedit.indent_lines(e, -1)
	case .Sort_Lines:               textedit.sort_lines(e)
	case .Toggle_Line_Comment:      textedit.toggle_line_comment(e)
	case .Toggle_Block_Comment:     textedit.toggle_block_comment(e)
	case .Upper_Case:               textedit.change_case(e, .Upper)
	case .Lower_Case:               textedit.change_case(e, .Lower)
	case .Title_Case:               textedit.change_case(e, .Title)
	case .Transpose:                textedit.transpose(e)
	case .Trim_Trailing_Whitespace: textedit.trim_trailing_whitespace(e)
	case .Indent_With_Spaces:
		spaces := e.indent.spaces > 0 ? e.indent.spaces : g.settings.indent_size
		if spaces <= 0 do spaces = textedit.TAB_WIDTH
		textedit.convert_indentation(e, true, spaces)
		e.own_indent = e.indent
		for v in e.views do v.indent = e.indent
	case .Indent_With_Tabs:
		textedit.convert_indentation(e, false, 0)
		e.own_indent = e.indent
		for v in e.views do v.indent = e.indent
	}
	return true
}


// Insert line below (dir = 1) or above; in a rendered table, a row there
@(private = "file")
editor_insert_line :: proc(e: ^Editor, dir: int) {
	rendered := e.md != nil && e.kind != &TEXT_KIND
	if rendered && mdview.table_insert_line(&e.md_view, dir) {
		return
	}
	textedit.insert_line(e, dir)
}


editor_text_input :: proc(e: ^Editor, text: string) {
	if e.status != .Text do return

	textedit.show_caret(e, true)
	e.kind.text_input(e, text)
	caret_typed()
	lsp_typed(e, text)
}


// Copies the selected text (see textedit.copy_text) to the clipboard
editor_copy :: proc(e: ^Editor, cut: bool) {
	text := textedit.copy_text(e, cut)
	_ = sdl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
}


editor_paste :: proc(e: ^Editor) {
	raw := sdl.GetClipboardText()
	if raw == nil do return
	defer sdl.free(raw)

	textedit.paste(e, string(cstring(raw)))
}
