package editor

// Documents: an open file's text and what follows it (highlighting, Markdown's
// structure, language servers, the file on disk, word completions, change
// marks), shown by one or more views. A view is an Editor: selections, scroll,
// zoom and its kind. A file has one document however many views show it (its
// editor pane, a diff pane's work tree side), as Zed's buffers and VS Code's
// text models are shared by their editors, so there is never a second copy of
// the text to keep in step.
//
// Every view edits the same buffer. An edit is passed on as it is made
// (textedit.take_changes after each edit, document_edited): to what follows
// the text, once, and to each view, whose selections the edits of another view
// move. Undo is the document's. The first view is the document's own: the
// one language servers and the watcher's questions are about. The document
// goes when its last view closes (editor_close)

import "core:slice"
import "core:strings"

import "buffer"
import "langs"
import "markdown"
import "mdview"
import "syntax"
import "textedit"


Document :: struct {
	text:       buffer.Buffer,      // each view's buf
	file:       string,             // owned; the file's full path, each view's path
	views:      [dynamic]^Editor,   // the views showing it; the first is its own

	hl:         syntax.Highlighter,
	md:         ^markdown.Doc,      // block structure of a Markdown file, else nil
	new_file:   bool,               // path doesn't exist yet; the first save creates it
	bom:        bool,               // the file starts with a byte order mark, not in `text`
	large:      bool,               // over LARGE_FILE_BYTES: not sent to language servers
	status:     File_Status,
	load:       Load_State,         // while Loading (file_load.odin)
	save:       Save_State,         // a write under way
	lsp:        langs.Doc,          // the document on its language servers
	disk:       Disk_State,         // the file on disk, as the watcher sees it (file_sync.odin)
	words:      Word_State,         // its words, for word completions (word_completion.odin)
	copy:       Copy_State,         // the copy of its unsaved text (unsaved_copies.odin)
	changes:    Change_Marks,       // its lines against the staged version (git_marks.odin)
	given_up:   Maybe(u64),         // the version of the text the user chose to lose, asked
	                                // as it was to close (the unsaved-changes flow)
	real:       string,             // owned; where the path really leads (links, junctions,
	                                // subst drives), as the loader found it; "" until then

	// How the file indents, found when it loaded or set by converting it (none:
	// the settings decide, editor_apply_indent)
	own_indent: Maybe(textedit.Indent),
}

// The open documents (temp): those of the panes' views. Every view of an open
// file is a pane's (an editor pane, open or waiting unseen, or a diff pane)
all_documents :: proc() -> []^Document {
	docs := make([dynamic]^Document, 0, len(g.panes.open), context.temp_allocator)
	for p in g.panes.open {
		e := pane_editor(p)
		if e == nil || e.doc == nil {
			continue
		}
		if !slice.contains(docs[:], e.doc) do append(&docs, e.doc)
	}
	return docs[:]
}


// The document of a file, if it is open (paths compare without case on Windows).
// A file being renamed has both names until that lands
document_with_path :: proc(path: string) -> ^Document {
	if d := document_named(path); d != nil {
		return d
	}

	other := name_while_renaming(path)
	return other != "" ? document_named(other) : nil
}


@(private = "file")
document_named :: proc(path: string) -> ^Document {
	for p in g.panes.open {
		e := pane_editor(p)
		if e != nil && e.doc != nil && same_path(e.doc.file, path) {
			return e.doc
		}
	}
	return nil
}


// An editor of a file, if it is open: its document's own view
editor_with_path :: proc(path: string) -> ^Editor {
	d := document_with_path(path)
	return d != nil ? d.views[0] : nil
}


// An editor of a file, if it is open: by its path, else by where that really
// leads (`real`, "" when not known), as a file has more names than the one it
// was opened by (through a link, a subst drive, a short name)
editor_of_file :: proc(path, real: string) -> ^Editor {
	e := editor_with_path(path)
	if e != nil do return e
	if real == "" do return nil

	for d in all_documents() {
		if d.real != "" && same_path(d.real, real) {
			return d.views[0]
		}
	}
	return nil
}


// A new document of a file, with no text yet and no views
@(private)
document_new :: proc(path: string) -> ^Document {
	d := new(Document)
	d.file = strings.clone(path)
	return d
}


// Makes an editor a view of a document
@(private)
view_join :: proc(e: ^Editor, d: ^Document) {
	e.doc = d
	e.tv.buf = &d.text
	e.tv.path = d.file
	append(&d.views, e)
}


// Takes an editor out of its document's views; returns whether it was the
// last, the document then to be closed
@(private)
view_leave :: proc(e: ^Editor) -> (last: bool) {
	d := e.doc
	for v, i in d.views {
		if v == e {
			ordered_remove(&d.views, i)
			break
		}
	}

	// Language servers' requests and problems are about its own view
	if len(d.views) > 0 && d.lsp.view == &e.tv {
		d.lsp.view = &d.views[0].tv
		d.views[0].problems = e.problems
	}
	return len(d.views) == 0
}


// Frees a document no view shows (what follows its text is closed already)
@(private)
document_free :: proc(d: ^Document) {
	delete(d.views)
	delete(d.file)
	delete(d.real)
	free(d)
}


// Gives the document a new path (a rename), in every view
document_set_path :: proc(d: ^Document, path: string) {
	delete(d.file)
	d.file = strings.clone(path)
	d.copy.moves += 1
	for v in d.views do v.tv.path = d.file
}


// Whether the document has views other than `e`
document_shared :: proc(e: ^Editor) -> bool {
	return e.doc != nil && len(e.doc.views) > 1
}


// Makes an editor the only view of a new document holding `text` (taken), as
// if its file had loaded: for tests, which free it with editor_free_text or
// editor_destroy
editor_init_text :: proc(e: ^Editor, text: []u8) {
	d := new(Document)
	view_join(e, d)
	buffer.buffer_init(&d.text, text)
	d.status = .Text
}


// Frees the document editor_init_text made, with its text (nothing else
// following it)
editor_free_text :: proc(e: ^Editor) {
	d := e.doc
	buffer.buffer_destroy(&d.text)
	delete(d.views)
	delete(d.file)
	free(d)
	e.doc = nil
	e.tv.buf = nil
}


// Edits were made through view `e`: highlighting, Markdown's structure,
// language servers and words follow them once, and every view its text's
// layout; the other views' selections move with the text, and so do the places
// kept of it: a mouse selection's start, where Go to line came from
@(private)
document_edited :: proc(e: ^Editor, changes: []buffer.Change) {
	d := e.doc
	syntax.highlighter_update(&d.hl, &d.text, changes)
	if d.md != nil do markdown.doc_edit(d.md, changes)
	langs.doc_changed(&d.lsp, changes)
	if len(changes) > 0 do words_edited(e)

	// Undone to what is on disk: what is typed from here on comes from that
	if !buffer.is_modified(&d.text) do d.disk.base = nil

	for v in d.views {
		widest_line_edited(v, changes)
		inline_edited(v, changes)
		if d.md != nil do mdview.edit(&v.md_view, changes)
		if v != e do textedit.follow_changes(v, changes)
		drag_edited(v, changes)
		goto_line_edited(v, changes)
	}
}


// Moves where a mouse selection under way began with the text, which can change
// under it (a reload, a server's edit): the drag goes on from there
@(private = "file")
drag_edited :: proc(e: ^Editor, changes: []buffer.Change) {
	if !e.dragging do return

	for c in changes {
		e.drag_origin = textedit.selection_through(e.drag_origin, c)

		// A column selection's first corner, by its line
		line := &e.drag_corner[0]
		if line^ > c.old_end.row {
			line^ += c.new_end.row - c.old_end.row
		} else if line^ > c.start.row {
			line^ = min(line^, c.new_end.row)
		}
	}
}
