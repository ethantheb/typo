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

Editor :: struct {
	// The document, its selections and scroll position, and the kind of view
	// it is shown in: TEXT_KIND, or mdview.KIND for a rendered Markdown file
	using tv: textedit.View,
	hl:       syntax.Highlighter,
	md:       ^markdown.Doc, // block structure of a Markdown file, else nil
	md_view:  mdview.View,   // the rendered view of a Markdown file
	new_file: bool,          // path doesn't exist yet; the first save creates it
	large:    bool,          // over LARGE_FILE_BYTES: not sent to language servers
	status:   File_Status,
	load:     Load_State,      // while Loading (file_load.odin)
	save:     Save_State,      // a write under way
	lsp:      langs.Doc,       // the document on its language servers
	disk:     Disk_State,      // the file on disk, as the watcher sees it (file_sync.odin)
	words:    Word_State,      // its words, for word completions (word_completion.odin)
	changes:  Change_Marks,    // its lines against the staged version (git_marks.odin)

	// View state, in logical pixels. The scroll position is in tv; it eases
	// toward its target (see editor_animate)
	scrollbar_drag: [gfx.Axis]Maybe(f32), // grab offset within the thumb while dragging it
	char_w:         f32,                  // monospace advance of the editor font
	gutter_w:       f32,
	widest:         Widest_Line,          // the text view's, for sideways scrolling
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
		Block, // a triple click on what the view selects instead of the line (a table cell)
	},
	drag_origin: Selection, // selection made by the initial click, for word/line/block drag
	drag_from:   [2]f32,    // where the press was; the drag starts once the pointer leaves it
	drag_moved:  bool,      // the pointer has left drag_from since the press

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
}


// Passes the buffer's edits to the highlighter, the text view's widest line,
// the Markdown structure and the language servers
@(private = "file")
editor_on_edit :: proc(v: ^textedit.View, changes: []buffer.Change) {
	e := editor_of(v)
	syntax.highlighter_update(&e.hl, &e.buf, changes)
	widest_line_edited(e, changes)

	if e.md != nil {
		markdown.doc_edit(e.md, changes)
		mdview.edit(&e.md_view, changes)
	}

	langs.doc_changed(&e.lsp, changes)
	if len(changes) > 0 do words_edited(e)
}


// --- Open / save (file_load.odin opens and saves) -----------------------------------

// Whether a Markdown file is shown rendered
md_rendered :: proc(e: ^Editor) -> bool {
	return e.md != nil && mdview.rendered(&e.md_view)
}


// The mode a Markdown file opens in: as last toggled, else from the settings
md_initial_mode :: proc(e: ^Editor) -> mdview.Mode {
	if mode, ok := g.md_modes[e.path]; ok {
		return mode
	}
	return mdview.default_mode(buffer.length(&e.buf))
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
// follow the new name, and the editor gains or drops its Markdown structure and
// rendered view. A file still loading is read again from its new path
editor_path_changed :: proc(e: ^Editor) {
	if e.status == .Loading {
		editor_load_moved(e)
		return
	}
	if e.status != .Text do return

	disk_path_changed(e)
	syntax.highlighter_open(&e.hl, &e.buf, e.path)
	langs.doc_close(&e.lsp)
	lsp_doc_open(e)

	markdown_now := is_markdown_path(e.path)
	if markdown_now == (e.md != nil) do return

	if markdown_now {
		e.md = new(markdown.Doc)
		markdown.doc_open(e.md, &e.buf)
		mdview.attach(&e.md_view, e, e.md, &TEXT_KIND, md_initial_mode(e))
	} else {
		markdown.doc_destroy(e.md)
		free(e.md)
		e.md = nil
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


editor_close :: proc(e: ^Editor) {
	editor_io_close(e)
	langs.doc_close(&e.lsp)
	words_close(e)
	disk_closed(e)
	change_marks_destroy(&e.changes)
	if e.status == .Text {
		syntax.highlighter_close(&e.hl)
		buffer.buffer_destroy(&e.buf)
	}
	if e.md != nil {
		markdown.doc_destroy(e.md)
		free(e.md)
	}
	mdview.destroy(&e.md_view.mdv)
	delete(e.path)

	// The selections' array is kept for the next file
	clear(&e.sels)
	sels := e.sels
	e^ = {}
	e.sels = sels
}


editor_destroy :: proc(e: ^Editor) {
	editor_close(e)
	delete(e.sels)
}


// Unsaved: edited since read or written, or the file was deleted meanwhile
editor_is_modified :: proc(e: ^Editor) -> bool {
	return e.status == .Text && (buffer.is_modified(&e.buf) || e.disk.missing)
}


// --- Text helpers ------------------------------------------------------------------

// Line and visual column of the primary caret
caret_line_col :: proc(e: ^Editor) -> (line, col: int) {
	head := e.sels[e.primary].head
	c := &e.caret_pos

	// The zero value is right for a new file: head 0 is line 0, column 0
	if c.head != head || c.version != e.buf.version {
		line = buffer.offset_to_line(&e.buf, head)
		text, start := textedit.line_text(e, line)
		c^ = {head, line, textedit.visual_col(text, head - start), e.buf.version}
	}
	return c.line, c.col
}


// --- Keyboard ----------------------------------------------------------------------

// A key in the editor's view (see textedit.key). Returns true if it was handled
editor_handle_key :: proc(e: ^Editor, key: sdl.KeyboardEvent) -> bool {
	if e.status != .Text do return false
	return textedit.key(e, key)
}


// Runs an editing command (bound in the settings). Returns false if it doesn't
// apply, e.g. no text file is open
editor_run_command :: proc(e: ^Editor, cmd: Command) -> bool {
	if e.status != .Text do return false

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
		}
	}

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
	case .Toggle_Markdown_View:
		if e.md == nil do return false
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


editor_text_input :: proc(e: ^Editor, text: string) {
	if e.status != .Text do return

	textedit.show_caret(e, true)
	e.kind.text_input(e, text)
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
