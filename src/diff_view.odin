package editor

// A diff pane: two versions of a file side by side, the old on the left and the
// new on the right (diff_load.odin builds them). Rows pair the lines both have,
// a hunk's changed lines, and filler where one side has more; added and
// removed lines are shaded, and what changed within a changed line more so.
// Both sides scroll together; only the rows in view are drawn, so a huge file
// costs no more than a small one. Markdown shows as plain text.
//
// Between the sides each hunk has buttons: in a diff of changes the arrow
// reverts the hunk to the left side's text (in the open editor as one undo step,
// left unsaved, or in the file on disk on the writer thread if it is unchanged),
// and + stages it.
//
// A diff of staged changes has HEAD's version beside the file itself, so it can
// be edited there too. The file may differ from what is staged: each hunk knows
// what of it is staged (change_parts.odin), − unstages that and + stages the
// rest, and a hunk with nothing staged is shaded faintly, as it isn't in the
// commit. Without the file (deleted since, or its deletion staged) the staged
// version is on the right, as text.
//
// The view follows the file: a new status (git_frame) or the open editor's edits
// load it again, which changes nothing when its versions are the same

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import ttf "../vendor/sdl3/ttf"
import "buffer"
import "diff"
import "git"
import "gfx"
import "syntax"
import "textedit"
import "uitime"


DIFF_GUTTER      :: 52  // between the sides, for each hunk's buttons
DIFF_TOOLBAR     :: 30
DIFF_BUTTON      :: 20
DIFF_EDIT_DELAY  :: 150 * time.Millisecond // typing rests this long before the diff follows
DIFF_TEXT_MARGIN :: 8   // between the line numbers and the text
DIFF_FAINT       :: 0.35 // the shade of what isn't staged in a staged diff
DIFF_MIN_WIDTH   :: 280 // its least width; a window too narrow cuts the diff off at its edge

Diff_Status :: enum u8 {
	Loading,
	Ready,
	Too_Large, // not loaded; the pane offers to
	Binary,
	Error,
}

Diff_Pane_Side :: enum u8 {
	Left,
	Right,
}

// What a side's custom element draws
Diff_Draw :: struct {
	view: ^Diff_View,
	side: Diff_Pane_Side,
}

Hunk_Action_Kind :: enum u8 {
	Revert,  // to the left side's text
	Stage,   // into the index
	Unstage, // out of the index
}

// A hunk button pressed, applied at the start of the next frame
Hunk_Action :: struct {
	kind: Hunk_Action_Kind,
	hunk: int,
}

Diff_View :: struct {
	id:          u64,    // for the loader; never reused
	path:        string, // owned; the file's full path
	rel:         string, // owned; relative to the work tree, once it is known
	area:        git.Area,
	commit:      Maybe(git.Oid), // a commit's change to the file instead (its parent | it)
	from:        string,         // owned; a commit's renamed file: where it was (work tree)
	editor:      ^Editor,        // the work tree side: a view of the file's document, or nil
	placed:      bool,           // the editor took the view's scroll once it had its text

	// What is shown, from the loader
	status:      Diff_Status,
	problem:     string, // owned; why it couldn't load
	size:        int,    // its largest version's, when that is too large
	load_large:  bool,   // asked for however large it is
	signature:   Diff_Signature,
	left:        Diff_Side,
	right:       Diff_Side,
	rows:        diff.Rows,
	changes:     []Change, // a staged diff of the file: what of each hunk is staged
	left_words:  []Word_Span,
	right_words: []Word_Span,
	right_size:  int, // the file on disk as read, for a revert written there
	right_hash:  u64,
	added:       int, // lines; a staged diff's in hunks with something staged
	removed:     int,

	// Following the file
	loads:       u64,       // loads asked for
	serial:      u64,       // the load waited for, 0 for none
	stale:       bool,      // a load is due
	from_editor: bool,      // the last load asked for had an open editor's text
	opened_at:   u64,       // ticks, for the loading message
	seen:        u64,       // the open editor's buffer version last looked at
	edited_at:   time.Tick, // when it changed, until the load it causes
	clicked:     Maybe(Hunk_Action),
	reveal:      Maybe(int), // a line of the new side to scroll to once shown

	// The view, in logical pixels
	zoom:        int,
	scroll_y:    f64,
	target_y:    f64,
	glide:       f64, // a touchpad's scrolling still to go (glide_take)
	scroll_x:    f32,
	widest:      int, // columns of the widest line shown since it loaded
	char_w:      f32,
	areas:       [Diff_Pane_Side]gfx.Rect, // each side's, from the last layout
	scroll_drag: [gfx.Axis]Maybe(f32),

	// The divider between the sides, dragged by the strip of hunk buttons
	split:       f32,         // the left side's share of the sides' width; 0 for half
	split_drag:  Maybe(f32),  // while dragged: where in the strip it was taken
	divider_hot: bool,        // the pointer is on the strip where it drags
}

// The least width (logical pixels) the divider leaves each side
@(private = "file")
DIFF_SIDE_MIN :: 80

@(private = "file")
next_view_id: u64

@(private = "file")
next_patch_id: u64


// --- Opening -----------------------------------------------------------------------

// Shows a file (its full path) of one of the Git pane's areas, loading once
// the workspace's repository is known. The view keeps its zoom
diff_view_open :: proc(dv: ^Diff_View, path: string, area: git.Area) {
	diff_view_close(dv)
	next_view_id += 1

	dv.id = next_view_id
	dv.path = strings.clone(path)
	dv.area = area
	dv.status = .Loading
	dv.stale = true
	dv.opened_at = sdl.GetTicksNS()
}


// Shows what a commit changed in a file (its full path): the file in the
// commit's parent (at `from`, relative to the work tree, when the commit
// renamed it) beside it in the commit. Nothing in it can be staged or reverted
diff_view_open_commit :: proc(dv: ^Diff_View, path: string, id: git.Oid, from := "") {
	diff_view_open(dv, path, .Changes)
	dv.commit = id
	dv.from = strings.clone(from)
}


// Frees what the view shows; it can be opened again
diff_view_close :: proc(dv: ^Diff_View) {
	diff_load_cancel(dv.id)
	close_editor(dv)
	delete(dv.rel)
	delete(dv.path)
	delete(dv.from)
	delete(dv.problem)
	drop_shown(dv)

	zoom := dv.zoom
	dv^ = {}
	dv.zoom = zoom
}


// Closes the view's editor of its file, if it has one
@(private = "file")
close_editor :: proc(dv: ^Diff_View) {
	if dv.editor == nil do return

	if g.find.marked == dv.editor do find_close()
	editor_destroy(dv.editor)
	free(dv.editor)
	dv.editor = nil
}


// Lets go of the sides shown, which the loader thread frees
@(private = "file")
drop_shown :: proc(dv: ^Diff_View) {
	old := Diff_Result {
		left        = dv.left,
		right       = dv.right,
		rows        = dv.rows,
		changes     = dv.changes,
		left_words  = dv.left_words,
		right_words = dv.right_words,
	}
	diff_load_retire(old)

	dv.left, dv.right, dv.rows = {}, {}, {}
	dv.changes, dv.left_words, dv.right_words = nil, nil, nil
}


// Whether a view shows this file (full path) of this area
diff_view_is :: proc(dv: ^Diff_View, path: string, area: git.Area) -> bool {
	return same_path(dv.path, path) && dv.area == area && dv.commit == nil
}


// Whether a view shows what this commit changed in this file
diff_view_is_commit :: proc(dv: ^Diff_View, path: string, id: git.Oid) -> bool {
	shown, is_commit := dv.commit.?
	return is_commit && shown == id && same_path(dv.path, path)
}


// The pane's title: the file's name and what it compares
diff_view_title :: proc(dv: ^Diff_View) -> string {
	if id, is_commit := dv.commit.?; is_commit {
		short := git.short_id(id, context.temp_allocator)
		return fmt.tprintf("%s (%s)", filepath.base(dv.path), short)
	}
	return fmt.tprintf("%s (%s)", filepath.base(dv.path), DIFF_AREA_NAMES[dv.area])
}


// What each area's diff is called: in titles and in the session
DIFF_AREA_NAMES := [git.Area]string {
	.Conflicts = "conflict",
	.Staged    = "staged",
	.Changes   = "changes",
	.Untracked = "new",
}


// The area a name in DIFF_AREA_NAMES is of
diff_area_named :: proc(name: string) -> (area: git.Area, ok: bool) {
	for n, a in DIFF_AREA_NAMES {
		if n == name do return a, true
	}
	return
}


// --- Following the file ------------------------------------------------------------

// Whether a view is of the work tree's version of a file inside `path` (a
// file or a folder): not of staged changes or a commit's, which stay when the
// file goes
diff_of_work_tree :: proc(dv: ^Diff_View, path: string) -> bool {
	work_tree := dv.area != .Staged && dv.commit == nil
	return work_tree && path_names(dv.path, path)
}


// A file or folder inside the work tree was renamed from `from` to `to`: diffs
// of a work tree version inside it follow the file. What is staged keeps the
// old name, so a staged diff lets go of the file
diff_views_moved :: proc(from, to: string) {
	staged_diffs_let_go(from)

	for p in g.panes.open {
		dv, is_diff := p.content.(^Diff_View)
		if !is_diff || !diff_of_work_tree(dv, from) {
			continue
		}

		renamed := strings.concatenate({to, dv.path[len(from):]})
		delete(dv.path)
		dv.path = renamed
		dv.stale = true
	}
}


// The staged diffs of files inside `path` close their editors, as the files
// aren't there anymore, and show what is staged. Unsaved edits only they had
// stay open in an editor of the file, unless it was `deleted`
staged_diffs_let_go :: proc(path: string, deleted := false) {
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		p := g.panes.open[i]
		dv, is_diff := p.content.(^Diff_View)
		if !is_diff || dv.area != .Staged || dv.editor == nil || !path_names(dv.path, path) {
			continue
		}

		if !deleted && pane_loses_changes(p) {
			keep_edits(p)
		}
		close_editor(dv)
		dv.stale = true
	}
}


// A new status: every diff view loads again (unchanged versions cost nothing)
diff_views_follow_status :: proc() {
	for p in g.panes.open {
		dv, is_diff := p.content.(^Diff_View)
		if is_diff do dv.stale = true
	}
}


// Before the panes' frames: applies last frame's hunk buttons, takes the
// loader's results, and asks for loads that are due: views marked stale, and
// views of an open editor's text once its edits rest
diff_views_frame :: proc() {
	uitime.timed(&git_ui)

	// The buttons first: their hunk is an index into the rows they were drawn
	// with, which a result would replace
	for p in g.panes.open {
		dv, ok := p.content.(^Diff_View)
		if !ok do continue

		if action, pressed := dv.clicked.?; pressed {
			dv.clicked = nil
			hunk_action(dv, action)
		}
	}

	for &r in diff_load_take() {
		dv := diff_view_with_id(r.view)
		if dv == nil || dv.serial != r.serial {
			diff_load_retire(r)
			continue
		}
		result_landed(dv, &r)
	}

	for p in g.panes.open {
		dv, ok := p.content.(^Diff_View)
		if !ok do continue

		follow_editor(dv)
		if dv.stale && dv.serial == 0 {
			post_load(dv)
		}
		follow_editable(dv)
		reveal_line(dv)
	}
}


// Scrolls a view to the line it was opened at (a change mark's), once loaded:
// its row a few rows below the top
@(private = "file")
reveal_line :: proc(dv: ^Diff_View) {
	line, wanted := dv.reveal.?
	settled := dv.status != .Loading && dv.serial == 0 && !dv.stale
	if !wanted || !settled {
		return
	}

	dv.reveal = nil
	if dv.status != .Ready do return

	row := diff.row_of_line(&dv.rows, line, new_side = true)
	dv.target_y = f64(max(row - 3, 0) * diff_line_height(dv))
	dv.scroll_y = dv.target_y
	clamp_diff_scroll(dv)
	diff_scroll_to_editor(dv, at_once = true)
}


// Whether frames must keep coming: an editor's edits wait to rest, or a view
// is loading or scrolling
diff_views_busy :: proc() -> bool {
	for p in g.panes.open {
		dv, ok := p.content.(^Diff_View)
		if !ok do continue

		// Without a repository nothing loads: the worker wakes the loop if one
		// opens
		loading := dv.status == .Loading && git_available()
		if loading || dv.edited_at != {} {
			return true
		}

		// What only a view drawn goes on with: one a maximized pane covers isn't
		// laid out or scrolled until it shows
		if !p.visible || dv.status != .Ready {
			continue
		}

		// Not laid out yet (its scroll bars and gutter follow the sides' bounds)
		unplaced := dv.areas[.Right].w == 0
		scrolling := dv.scroll_y != dv.target_y || dv.glide != 0
		if unplaced || scrolling || diff_editing(dv) && editor_busy(dv.editor) {
			return true
		}
	}
	return false
}


@(private = "file")
diff_view_with_id :: proc(id: u64) -> ^Diff_View {
	for p in g.panes.open {
		dv, ok := p.content.(^Diff_View)
		if ok && dv.id == id {
			return dv
		}
	}
	return nil
}


// The open view of the file a diff's work tree side shows: its own editor,
// else one of the file's document, if it is open
@(private = "file")
work_tree_editor :: proc(dv: ^Diff_View) -> ^Editor {
	if dv.editor != nil do return dv.editor
	return editor_with_path(dv.path)
}


// A view of the file follows the open editor's text: a new version (or the
// editor opening or closing) loads it again once edits rest
@(private = "file")
follow_editor :: proc(dv: ^Diff_View) {
	if dv.commit != nil do return

	e := work_tree_editor(dv)
	open := e != nil && e.status == .Text
	if open != dv.from_editor && dv.status != .Loading {
		dv.stale = true
	}
	if open && e.buf.version != dv.seen {
		dv.seen = e.buf.version
		dv.edited_at = time.tick_now()
	}

	if dv.edited_at != {} && time.tick_since(dv.edited_at) >= DIFF_EDIT_DELAY {
		dv.edited_at = {}
		dv.stale = true
	}
}


// Asks the loader for the view's versions, with what it shows now. Waits for
// the repository; a file outside it can't be shown
@(private = "file")
post_load :: proc(dv: ^Diff_View) {
	if !git_available() do return

	rel, inside := git.relative_path(g.git.info.workdir, dv.path)
	if !inside {
		dv.stale = false
		dv.status = .Error
		set_string(&dv.problem, "the file isn't in the repository")
		return
	}
	set_string(&dv.rel, rel)

	dv.loads += 1
	dv.serial = dv.loads
	dv.stale = false
	job := Diff_Job {
		view    = dv.id,
		serial  = dv.serial,
		workdir = strings.clone(g.git.info.workdir),
		rel     = strings.clone(dv.rel),
		path    = strings.clone(dv.path),
		area    = dv.area,
		commit  = dv.commit,
		from    = strings.clone(dv.from),
	}

	// The open editor's text, unless the diff is of a commit
	e := work_tree_editor(dv)
	dv.from_editor = e != nil && e.status == .Text && dv.commit == nil
	job.editing = dv.editor != nil
	if dv.from_editor {
		job.editor = buffer.snapshot(e.buf)
		job.bom = e.bom
		dv.seen = e.buf.version
	}
	if dv.status == .Ready || dv.status == .Binary {
		job.known = dv.signature
	}

	// One edited here goes on showing as it grows
	job.large = dv.load_large || diff_editing(dv)

	if r, done := diff_load_post(job); done {
		result_landed(dv, &r)
	}
}


// A load finished: what it found takes the place of what was shown (taking the
// result), the scroll kept where it was
@(private = "file")
result_landed :: proc(dv: ^Diff_View, r: ^Diff_Result) {
	dv.serial = 0
	defer diff_result_destroy(r)

	switch r.status {
	case .Unchanged:
		return
	case .Too_Large, .Binary, .Error:
		drop_shown(dv)
		#partial switch r.status {
		case .Too_Large: dv.status = .Too_Large
		case .Binary:    dv.status = .Binary
		case:            dv.status = .Error
		}
		set_string(&dv.problem, r.problem)
		dv.size = r.size
		dv.signature = r.signature
		return
	case .Ready:
	}

	drop_shown(dv)
	dv.status = .Ready
	dv.signature = r.signature
	dv.left, r.left = r.left, {}
	dv.right, r.right = r.right, {}
	dv.rows, r.rows = r.rows, {}
	dv.changes, r.changes = r.changes, nil
	dv.left_words, r.left_words = r.left_words, nil
	dv.right_words, r.right_words = r.right_words, nil
	dv.right_size, dv.right_hash = r.right_size, r.right_hash
	dv.widest = 0

	// Lines added and removed
	dv.added, dv.removed = 0, 0
	for h, k in dv.rows.hunks {
		if hunk_not_staged(dv, k) do continue
		dv.added += h.new_hi - h.new_lo
		dv.removed += h.old_hi - h.old_lo
	}
	clamp_diff_scroll(dv)
	editor_fillers(dv)
}


// --- The work tree side, edited ----------------------------------------------------

// Whether a view's right side is the file's editor (a view of its document,
// shared with any editor pane of it): a diff but a commit's whose file is
// there, once the editor has its text
diff_editing :: proc(dv: ^Diff_View) -> bool {
	e := dv.editor
	return e != nil && e.status == .Text && dv.status == .Ready
}


// Opens the view's editor once the diff has the file itself on its right. A
// commit's stays as drawn, as neither side is a file to edit, and so do staged
// changes of a file that isn't there and a file over the ask_above_mb setting
// until an editor pane has opened it
@(private = "file")
follow_editable :: proc(dv: ^Diff_View) {
	editable := dv.signature.right == .Work_Tree || dv.signature.right == .Editor
	if !editable || dv.editor != nil || dv.status != .Ready || !dv.right.exists {
		return
	}

	ask_above := g.settings.ask_above_mb << 20
	if ask_above > 0 && dv.right_size > ask_above {
		d := document_with_path(dv.path)
		if d == nil || d.status != .Text {
			return
		}
	}

	e := new(Editor)
	e.plain = true
	e.diff_side = dv
	editor_open(e, dv.path)
	e.zoom = dv.zoom
	dv.editor = e
	dv.placed = false
	editor_fillers(dv)
}


// The editor's filler rows, beside the left side's lines where a change
// removed more than it added, so both sides' lines stay level (once it has
// its text)
@(private = "file")
editor_fillers :: proc(dv: ^Diff_View) {
	e := dv.editor
	if e == nil || e.status != .Text {
		return
	}

	wanted := make([dynamic]Text_Gap, context.temp_allocator)
	for h in dv.rows.hunks {
		filler := (h.old_hi - h.old_lo) - (h.new_hi - h.new_lo)
		if filler <= 0 do continue
		append(&wanted, Text_Gap{line = h.new_hi, target = f64(filler), kind = .Filler})
	}
	gaps_set(&e.gaps, e.buf, wanted[:], instant = true)
}


// Scrolls a view at once (logical pixels from its top), its editor too
diff_view_scroll_to :: proc(dv: ^Diff_View, y: f64) {
	dv.scroll_y, dv.target_y = y, y
	dv.glide = 0
	if dv.editor != nil do dv.editor.glide = {}
	diff_scroll_to_editor(dv, at_once = true)
}


// The view's scroll given to its editor (its target only, unless `at_once`)
@(private = "file")
diff_scroll_to_editor :: proc(dv: ^Diff_View, at_once := false) {
	if !diff_editing(dv) do return

	e := dv.editor
	e.target_y = dv.target_y
	if at_once do e.scroll_y = dv.scroll_y
	e.target_x = dv.scroll_x
	if at_once do e.scroll_x = dv.scroll_x
}


// The editor's frame, as the right side: the editor scrolls both sides, a
// wheel over the left side scrolling it too (editor_wheel)
@(private = "file")
editor_side_frame :: proc(dv: ^Diff_View, right: clay.ElementId, interactive, wheel: bool) {
	e := dv.editor
	if !dv.placed {
		dv.placed = true
		editor_fillers(dv)
		diff_scroll_to_editor(dv, at_once = true)
	}

	editor_frame(e, right, interactive, wheel)
	dv.scroll_y, dv.target_y = e.scroll_y, e.target_y
	dv.scroll_x = e.scroll_x
}


// A line of the editor on a diff's right side: tinted as the diff tints it,
// its changed words too (top and bottom: its row in pixels)
draw_diff_line :: proc(e: ^Editor, p: Gap_Paint, line: int, text: string, top, bottom: f32) {
	dv := e.diff_side
	if dv.status != .Ready || line >= dv.rows.new_lines {
		return
	}

	row := diff.row_at(&dv.rows, diff.row_of_line(&dv.rows, line, new_side = true))
	if row.kind == .Same do return

	x := p.b.x + p.gutter
	faint := hunk_not_staged(dv, row.hunk)
	shade := hunk_shade(gfx.theme.diff_added, faint)
	gfx.fill_rect(x, top, p.b.w - p.gutter, bottom - top, shade)
	if row.kind != .Changed || faint {
		return
	}

	for w in words_on_line(dv.right_words, line) {
		x1 := col_x(text, w.lo, p.text_x, p.adv)
		x2 := col_x(text, min(w.hi, len(text)), p.text_x, p.adv)
		width := max(x2 - x1, math.round(p.scale))
		gfx.fill_rect(x1, top, width, bottom - top, gfx.theme.diff_added_word)
	}
}


// The hunks' marks along the editor's scroll bar, when it is a diff's side
draw_diff_side_marks :: proc(e: ^Editor, scale: f32) {
	if dv := e.diff_side; dv != nil && diff_editing(dv) {
		draw_hunk_marks(dv, scale)
	}
}


// --- Hunks -------------------------------------------------------------------------

// What a hunk's buttons do in this view, if anything
hunk_actions :: proc(dv: ^Diff_View, k: int) -> (actions: bit_set[Hunk_Action_Kind]) {
	both := dv.left.exists && dv.right.exists
	if dv.commit != nil || !both {
		return {}
	}

	switch dv.area {
	case .Changes:
		return {.Revert, .Stage}

	case .Staged:
		if dv.signature.right == .Index do return {.Unstage}
		if !dv.signature.staged_found || k >= len(dv.changes) {
			return {}
		}
		if .Staged in dv.changes[k].parts do actions += {.Unstage}
		if .Unstaged in dv.changes[k].parts do actions += {.Stage}

	case .Untracked, .Conflicts:
	}
	return
}


// Whether a hunk of a staged diff has nothing staged: the file was changed
// there since, which the commit won't have
hunk_not_staged :: proc(dv: ^Diff_View, k: int) -> bool {
	return k >= 0 && k < len(dv.changes) && .Staged not_in dv.changes[k].parts
}


// A hunk's shade: fainter when it isn't staged in a staged diff
@(private = "file")
hunk_shade :: proc(color: clay.Color, faint: bool) -> clay.Color {
	c := color
	if faint do c.a *= DIFF_FAINT
	return c
}


// Bytes [lo, hi) of lines [first, last) of a text, as a hunk replaces them:
// every hunk's bytes, a diff view's sides', an editor's and the staged text's
// for change marks. Lines that reach the text's end take the line break before
// them ("\r\n" whole), as the last line has none of its own
@(private)
hunk_bytes :: proc(b: ^buffer.Buffer, first, last: int) -> (lo, hi: int) {
	count := buffer.line_count(b)
	lo = first < count ? buffer.line_start(b, first) : buffer.length(b)
	hi = last < count ? buffer.line_start(b, last) : buffer.length(b)
	if last == count && first > 0 && first < count {
		lo = buffer.line_end(b, first - 1)
	}
	return
}


// Applies a hunk button: the right side's lines get the left side's
// (reverting), or the index gets the file's (staging) or HEAD's
// (unstaging). Ignored when the view no longer shows what the button was for
@(private = "file")
hunk_action :: proc(dv: ^Diff_View, action: Hunk_Action) {
	uitime.timed(&git_ui)
	if dv.status != .Ready || action.hunk >= len(dv.rows.hunks) {
		return
	}

	// Only what the view's buttons offer
	if action.kind not_in hunk_actions(dv, action.hunk) do return
	if len(dv.changes) > 0 {
		staged_hunk_action(dv, action)
		return
	}

	h := dv.rows.hunks[action.hunk]
	left_lo, left_hi := hunk_bytes(&dv.left.buf, h.old_lo, h.old_hi)
	right_lo, right_hi := hunk_bytes(&dv.right.buf, h.new_lo, h.new_hi)
	left_text := buffer.read_alloc(&dv.left.buf, left_lo, left_hi)
	right_text := buffer.read_alloc(&dv.right.buf, right_lo, right_hi)

	// The side written to keeps its line endings (the index's, splice_index)
	switch action.kind {
	case .Revert:
		text := diff.with_endings(left_text, dv.right.endings, context.temp_allocator)
		revert_hunk(dv, right_lo, right_hi, string(text))
	case .Stage:
		git_splice_index(dv.rel, dv.signature.left_id, left_lo, left_hi, right_text)
	case .Unstage:
		git_splice_index(dv.rel, dv.signature.right_id, right_lo, right_hi, left_text)
	}
}


// A hunk button of a staged diff of the file: the staged version, which neither
// side shows, gets HEAD's lines or the file's
@(private = "file")
staged_hunk_action :: proc(dv: ^Diff_View, action: Hunk_Action) {
	c := dv.changes[action.hunk]
	b := &dv.left.buf
	first, last := c.whole.old_lo, c.whole.old_hi
	if action.kind == .Stage {
		b = &dv.right.buf
		first, last = c.whole.new_lo, c.whole.new_hi
	}

	lo, hi := hunk_bytes(b, first, last)
	text := buffer.read_alloc(b, lo, hi)
	git_splice_index(dv.rel, dv.signature.staged_id, c.base_lo, c.base_hi, text)
}


// Replaces bytes [lo, hi) of the work tree's version with `text`: in the
// file's document if it is open (one undo step), else in the file if it is
// still as read. The view loads again once it changed. A document only the
// view shows, with nothing unsaved, is saved too, as the file is what was
// reverted
@(private = "file")
revert_hunk :: proc(dv: ^Diff_View, lo, hi: int, text: string) {
	e := work_tree_editor(dv)

	switch dv.signature.right {
	case .Editor:
		dv.stale = true
		if e == nil || e.status != .Text || e.buf.version != dv.signature.right_version {
			return
		}
		only_here := len(e.views) == 1 && e.views[0] == dv.editor
		unsaved := editor_is_modified(e)

		edit := textedit.Text_Edit{lo = lo, hi = hi, text = text}
		textedit.apply_edits(e, .Other, {edit}, reveal = false)
		if only_here && !unsaved {
			save_or_ask(e, exact = true)
		}

	case .Work_Tree:
		// Opened meanwhile: its text is what to revert
		if e != nil {
			dv.stale = true
			return
		}

		next_patch_id += 1
		job := Patch_Job {
			id   = next_patch_id,
			path = strings.clone(dv.path),
			size = dv.right_size,
			hash = dv.right_hash,
			lo   = lo,
			hi   = hi,
			text = transmute([]u8)strings.clone(text),
		}
		if r, done := io_post_patch(job); done {
			diff_patch_landed(r)
			io_result_destroy(r)
		}

	case .None, .Head, .Index, .Before, .Commit:
	}
}


// The writer patched a file for a revert, or couldn't: its diffs load again,
// and so does the status
diff_patch_landed :: proc(r: Patch_Result) {
	for p in g.panes.open {
		dv, is_diff := p.content.(^Diff_View)
		if is_diff && same_path(dv.path, r.path) {
			dv.stale = true
		}
	}

	if r.problem == "" {
		git_workspace_changed()
		return
	}
	if !g.dialog.open {
		message := fmt.tprintf("%s wasn't changed: %s.", relative_to_root(r.path), r.problem)
		show_notice("Couldn't revert", message)
	}
}


// The row the next (dir > 0) or previous hunk starts at, from the top of the
// view; -1 if there is none
@(private = "file")
hunk_row_from_view :: proc(dv: ^Diff_View, dir: int) -> int {
	top := int(dv.target_y / f64(diff_line_height(dv)) + 0.5)
	if dir > 0 {
		for start in dv.rows.starts {
			if start > top do return start
		}
		return -1
	}

	for i := len(dv.rows.starts) - 1; i >= 0; i -= 1 {
		if dv.rows.starts[i] < top do return dv.rows.starts[i]
	}
	return -1
}


// Scrolls to the next or previous hunk, a few rows below the top. Returns false
// if there is none that way
diff_step_hunk :: proc(dv: ^Diff_View, dir: int) -> bool {
	row := hunk_row_from_view(dv, dir)
	if row < 0 do return false

	dv.target_y = f64(max(row - 3, 0) * diff_line_height(dv))
	clamp_diff_scroll(dv)

	// Editing: the caret goes to the hunk's first line
	if diff_editing(dv) {
		e := dv.editor
		k, _ := slice.binary_search(dv.rows.starts, row)
		if k < len(dv.rows.hunks) {
			line := min(dv.rows.hunks[k].new_lo, buffer.line_count(e.buf) - 1)
			at := buffer.line_start(e.buf, line)
			textedit.set_single_selection(e, {at, at, -1})
		}
		diff_scroll_to_editor(dv)
	}
	return true
}


// --- Per frame ---------------------------------------------------------------------

// The row height at the view's zoom
diff_line_height :: proc(dv: ^Diff_View) -> int {
	return editor_line_height(textedit.zoom_factor(dv.zoom))
}


// Zooms the view's text, keeping its top row at the top
diff_view_set_zoom :: proc(dv: ^Diff_View, step: int) {
	before := f64(diff_line_height(dv))
	top := dv.target_y / before

	dv.zoom = textedit.clamp_zoom(step)
	after := f64(diff_line_height(dv))
	dv.scroll_y, dv.target_y = top * after, top * after
	dv.scroll_x = 0

	if dv.editor != nil do dv.editor.zoom = dv.zoom
	diff_scroll_to_editor(dv, at_once = true)
}


// Before layout: each side's place, the mouse and scrolling. `left`, `right` are
// the sides' elements; `wheel` tells whether the wheel can reach it (wheel_takes)
diff_view_frame :: proc(
	dv: ^Diff_View,
	left, right: clay.ElementId,
	interactive, wheel: bool,
) {
	for side in Diff_Pane_Side {
		r, placed := element_rect(side == .Left ? left : right)
		if placed do dv.areas[side] = r
	}
	dv.char_w = editor_char_width(textedit.zoom_factor(dv.zoom))
	dv.divider_hot = false
	if dv.status != .Ready do return

	// The editor on the right scrolls both sides
	if diff_editing(dv) {
		if interactive || dv.split_drag != nil {
			divider_mouse(dv)
		}
		editor_side_frame(dv, right, interactive, wheel)
		return
	}

	diff_wheel(dv, wheel)

	// The mouse; a divider drag goes on wherever the pointer goes
	if interactive {
		diff_mouse(dv)
	} else if dv.split_drag != nil {
		divider_mouse(dv)
	}
	clamp_diff_scroll(dv)
	animate_diff_scroll(dv)
}


// The wheel scrolls, sideways with Shift
@(private = "file")
diff_wheel :: proc(dv: ^Diff_View, reach: bool) {
	over := gfx.rect_contains(dv.areas[.Left], g.mouse_pos) ||
	        gfx.rect_contains(dv.areas[.Right], g.mouse_pos)
	if !wheel_takes(rawptr(dv), reach, over) do return

	wheel := wheel_amount(g.settings.touchpad_speed)
	dx, dy := wheel.x, wheel.y
	if sdl.GetModState() & sdl.KMOD_SHIFT != {} do dx, dy = dy, 0

	step_y := f64(dy) * f64(g.settings.scroll_lines) * f64(diff_line_height(dv))
	if g.wheel_precise {
		dv.glide -= step_y
	} else {
		dv.target_y -= step_y
	}
	dv.scroll_x -= dx * WHEEL_COLUMNS * dv.char_w
}


// The scroll bars and the divider drag
@(private = "file")
diff_mouse :: proc(dv: ^Diff_View) {
	divider_mouse(dv)

	for axis in gfx.Axis {
		track, thumb, ok := diff_scrollbar(dv, axis)
		if !ok {
			dv.scroll_drag[axis] = nil
			continue
		}

		max_scroll := axis == .Vertical ? diff_max_scroll_y(dv) : f64(diff_max_scroll_x(dv))
		to, active := scrollbar_mouse(&dv.scroll_drag[axis], track, thumb, axis, max_scroll)
		if !active do continue

		if axis == .Vertical {
			dv.scroll_y, dv.target_y = to, to
		} else {
			dv.scroll_x = f32(to)
		}
	}
}


// The divider: a press on the strip between the sides (not on a hunk's
// buttons) takes it, dragging moves it, a double press puts it back halfway
@(private = "file")
divider_mouse :: proc(dv: ^Diff_View) {
	left, right := dv.areas[.Left], dv.areas[.Right]
	strip := gfx.Rect{left.x + left.w, left.y, right.x - (left.x + left.w), left.h}
	on_strip := gfx.rect_contains(strip, g.mouse_pos) && !on_hunk_buttons(dv, g.mouse_pos)
	dv.divider_hot = on_strip || dv.split_drag != nil

	if on_strip && g.mouse_pressed && dv.split_drag == nil {
		if g.mouse_clicks == 2 {
			dv.split = 0
		} else {
			dv.split_drag = g.mouse_pos.x - strip.x
		}
	}

	grab, dragging := dv.split_drag.?
	if !dragging do return
	if !g.mouse_down {
		dv.split_drag = nil
		return
	}

	// The left side's share, leaving each side some room
	sides := left.w + right.w
	if sides <= 2 * DIFF_SIDE_MIN do return
	least := DIFF_SIDE_MIN / sides
	dv.split = clamp((g.mouse_pos.x - grab - left.x) / sides, least, 1 - least)
}


// Whether a point on the strip between the sides is on a hunk's buttons, which
// take presses there rather than the divider
@(private = "file")
on_hunk_buttons :: proc(dv: ^Diff_View, at: [2]f32) -> bool {
	lh := f64(diff_line_height(dv))
	row := int((f64(at.y - dv.areas[.Right].y) + dv.scroll_y) / lh)
	k, found := slice.binary_search(dv.rows.starts, row)
	return found && hunk_actions(dv, k) != {}
}


// Whether the pointer is on a diff's divider, or dragging it (the mouse cursor)
diff_divider_hot :: proc() -> bool {
	for p in g.panes.open {
		dv, is_diff := p.content.(^Diff_View)
		if is_diff && pane_shown(p) && dv.divider_hot {
			return true
		}
	}
	return false
}


// The left side's width, once the divider was moved (leaving each side some
// room, the pane may have narrowed since); 0 while it is halfway
@(private = "file")
left_width :: proc(dv: ^Diff_View) -> f32 {
	sides := dv.areas[.Left].w + dv.areas[.Right].w
	if dv.split == 0 || sides <= 2 * DIFF_SIDE_MIN {
		return 0
	}
	return clamp(math.round(sides * dv.split), DIFF_SIDE_MIN, sides - DIFF_SIDE_MIN)
}


// The last row can scroll to the top
@(private)
diff_max_scroll_y :: proc(dv: ^Diff_View) -> f64 {
	return f64(max(dv.rows.count - 1, 0) * diff_line_height(dv))
}


// As far as the widest line shown, with a little room after it, in the
// narrower side (both scroll together; the divider may make either narrower)
@(private = "file")
diff_max_scroll_x :: proc(dv: ^Diff_View) -> f32 {
	side_w := min(dv.areas[.Left].w, dv.areas[.Right].w)
	text_w := side_w - side_gutter(dv) - DIFF_TEXT_MARGIN - 2 * dv.char_w
	return max(f32(dv.widest) * dv.char_w - text_w, 0)
}


@(private = "file")
clamp_diff_scroll :: proc(dv: ^Diff_View) {
	max_y := diff_max_scroll_y(dv)
	dv.target_y = clamp(dv.target_y, 0, max_y)
	dv.scroll_y = clamp(dv.scroll_y, 0, max_y)
	dv.scroll_x = clamp(dv.scroll_x, 0, diff_max_scroll_x(dv))
}


// Eases toward the scroll target as the editor does
@(private = "file")
animate_diff_scroll :: proc(dv: ^Diff_View) {
	// A touchpad moves the view and its target alike
	if dv.glide != 0 {
		step := glide_take(&dv.glide, g.settings.smooth_scroll)
		dv.scroll_y += step
		dv.target_y += step
		clamp_diff_scroll(dv)
	}

	if !g.settings.smooth_scroll {
		dv.scroll_y = dv.target_y
		return
	}

	dv.scroll_y = scroll_ease(dv.scroll_y, dv.target_y, dv.areas[.Right].y)
}


// The vertical bar along the right side's right edge, the sideways one along
// its bottom (short of the corner when both show)
@(private = "file")
diff_scrollbar :: proc(dv: ^Diff_View, axis: gfx.Axis) -> (track, thumb: gfx.Rect, ok: bool) {
	area := dv.areas[.Right]
	if axis == .Vertical {
		return scrollbar_geometry(area, .Vertical, dv.scroll_y, diff_max_scroll_y(dv))
	}

	gutter := side_gutter(dv)
	text := gfx.Rect{area.x + gutter, area.y, area.w - gutter, area.h}
	if diff_max_scroll_y(dv) > 0 do text.w -= SCROLLBAR_WIDTH
	return scrollbar_geometry(text, .Horizontal, f64(dv.scroll_x), f64(diff_max_scroll_x(dv)))
}


// Keys while the diff pane has them: scrolling, and F8 / Shift+F8 (next and
// previous problem) to the next and previous hunk
diff_view_handle_key :: proc(dv: ^Diff_View, event: ^sdl.Event) -> bool {
	if event.type != .KEY_DOWN || dv.status != .Ready {
		return false
	}

	// The editor on the right takes the keys, but for stepping through hunks
	if diff_editing(dv) {
		cmd, bound := command_for_key(event.key)
		if !bound do return false
		#partial switch cmd {
		case .Next_Problem:     diff_step_hunk(dv, +1)
		case .Previous_Problem: diff_step_hunk(dv, -1)
		case:                   return false
		}
		return true
	}

	lh := f64(diff_line_height(dv))
	page := max(f64(dv.areas[.Right].h) - lh, lh)
	switch event.key.key {
	case sdl.K_UP:       dv.target_y -= lh
	case sdl.K_DOWN:     dv.target_y += lh
	case sdl.K_PAGEUP:   dv.target_y -= page
	case sdl.K_PAGEDOWN: dv.target_y += page
	case sdl.K_HOME:     dv.target_y = 0
	case sdl.K_END:      dv.target_y = diff_max_scroll_y(dv)
	case:
		cmd, bound := command_for_key(event.key)
		if !bound do return false
		#partial switch cmd {
		case .Next_Problem:     diff_step_hunk(dv, +1)
		case .Previous_Problem: diff_step_hunk(dv, -1)
		case:                   return false
		}
	}
	clamp_diff_scroll(dv)
	return true
}


// --- UI ----------------------------------------------------------------------------

// The pane's body: a toolbar over the two sides, with each hunk's buttons
// between them
diff_view_ui :: proc(p: ^Pane, dv: ^Diff_View, left, right: clay.ElementId) {
	diff_toolbar(p, dv)

	switch dv.status {
	case .Loading:
		if sdl.GetTicksNS() - dv.opened_at > EDITOR_SHOW_WAIT {
			centered_message("Loading…")
		}
		return
	case .Too_Large:
		too_large_message(p, dv)
		return
	case .Binary:
		centered_message("Binary file not shown")
		return
	case .Error:
		centered_message(fmt.tprintf("Couldn't show the diff: %s", dv.problem))
		return
	case .Ready:
	}

	if clay.UI()({
		layout = {sizing = {clay.SizingGrow(), clay.SizingGrow()}},
		border = {color = gfx.theme.border, width = {top = 1}},
	}) {
		if clay.UI()({layout = {sizing = {left_sizing(dv), clay.SizingGrow()}}}) {
			custom_element(left, Diff_Draw{dv, .Left})
		}
		hunk_gutter(p, dv)
		if diff_editing(dv) {
			custom_element(right, dv.editor)
		} else {
			custom_element(right, Diff_Draw{dv, .Right})
		}
	}
}


// In place of a diff too large to load unasked: its size, and a button to load
// it all the same
@(private = "file")
too_large_message :: proc(p: ^Pane, dv: ^Diff_View) {
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
			childAlignment = {x = .Center, y = .Center},
			childGap = 8,
		},
	}) {
		size := size_text(i64(dv.size))
		label(fmt.tprintf("Large file (%s), not compared", size), gfx.theme.text_dim)
		if button(clay.ID("DiffLoadLarge", p.id), "Compare anyway") {
			diff_load_anyway(dv)
		}
	}
}


// Loads a diff left out for its size
@(private)
diff_load_anyway :: proc(dv: ^Diff_View) {
	dv.load_large = true
	dv.stale = true
	dv.status = .Loading
	dv.opened_at = sdl.GetTicksNS()
}


// The left side's width: half the sides', or where the divider was moved
@(private = "file")
left_sizing :: proc(dv: ^Diff_View) -> clay.SizingAxis {
	w := left_width(dv)
	return w > 0 ? clay.SizingFixed(w) : clay.SizingGrow()
}


// Each side's name and lines, aligned with the side, then going from hunk to
// hunk, staging or unstaging the file and opening it
@(private = "file")
diff_toolbar :: proc(p: ^Pane, dv: ^Diff_View) {
	left_name, right_name := side_names(dv)

	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(DIFF_TOOLBAR)},
			childAlignment = {y = .Center},
		},
	}) {
		// The old side, as wide as its rows
		if clay.UI()({
			layout = {
				sizing = {left_sizing(dv), clay.SizingGrow()},
				padding = {left = 12},
				childGap = 8,
				childAlignment = {y = .Center},
			},
			clip = {horizontal = true},
		}) {
			label(left_name, gfx.theme.text_dim, FONT_SIZE_SMALL, .SemiBold)
			if dv.removed > 0 {
				label(fmt.tprintf("−%d", dv.removed), gfx.theme.git_deleted, FONT_SIZE_SMALL)
			}
		}

		spacer_x(DIFF_GUTTER)

		// The new side, and the buttons
		if clay.UI()({
			layout = {
				sizing = {clay.SizingGrow(), clay.SizingGrow()},
				padding = {left = 12, right = 6},
				childGap = 8,
				childAlignment = {y = .Center},
			},
			clip = {horizontal = true},
		}) {
			label(right_name, gfx.theme.text_dim, FONT_SIZE_SMALL, .SemiBold)
			if dv.added > 0 {
				label(fmt.tprintf("+%d", dv.added), gfx.theme.git_added, FONT_SIZE_SMALL)
			}
			if dv.status == .Ready && dv.added == 0 && dv.removed == 0 {
				label(no_changes_text(dv), gfx.theme.text_faint, FONT_SIZE_SMALL)
			}
			push_right()
			diff_toolbar_buttons(p, dv)
		}
	}
}


// What the toolbar says of two sides whose lines are the same. A byte order
// mark one of them lacks isn't in their texts
@(private)
no_changes_text :: proc(dv: ^Diff_View) -> string {
	both := dv.left.exists && dv.right.exists
	switch {
	case both && dv.left.bom != dv.right.bom: return "Only the byte order mark changed"
	case dv.area == .Staged:                  return "Nothing staged"
	}
	return "No changes"
}


@(private = "file")
diff_toolbar_buttons :: proc(p: ^Pane, dv: ^Diff_View) {
	if clay.UI()({layout = {childGap = 2, childAlignment = {y = .Center}}}) {
		has_hunks := dv.status == .Ready && len(dv.rows.hunks) > 0
		if has_hunks {
			prev := clay.ID("DiffPrevious", p.id)
			next := clay.ID("DiffNext", p.id)
			chord_prev := first_chord_label(.Previous_Problem)
			chord_next := first_chord_label(.Next_Problem)
			if icon_button(prev, .Chevron_Up, 22, 14, "Previous change", chord_prev) {
				diff_step_hunk(dv, -1)
			}
			if icon_button(next, .Chevron_Down, 22, 14, "Next change", chord_next) {
				diff_step_hunk(dv, +1)
			}
		}

		// The whole file in or out of the index, once it is known in the repository
		entry := git.Entry{path = dv.rel, area = dv.area}
		switch {
		case dv.rel == "", dv.commit != nil:
		case dv.area == .Staged:
			if icon_button(clay.ID("DiffUnstage", p.id), .Minus, 22, 14, "Unstage file") {
				git_unstage({entry})
			}
		case:
			if icon_button(clay.ID("DiffStage", p.id), .Plus, 22, 14, "Stage file") {
				git_stage({dv.rel})
			}
		}

		open_tip := "Open file"
		if icon_button(clay.ID("DiffOpen", p.id), .File_Code, 22, 14, open_tip) {
			defer_action(Open_File(strings.clone(dv.path)))
		}
	}
}


// What each side is
@(private = "file")
side_names :: proc(dv: ^Diff_View) -> (left, right: string) {
	if id, is_commit := dv.commit.?; is_commit {
		short := git.short_id(id, context.temp_allocator)
		return fmt.tprintf("Before %s", short), short
	}

	switch dv.area {
	case .Changes:   return "Staged", "Working tree"
	case .Staged:    return "HEAD", dv.signature.right == .Index ? "Staged" : "Working tree"
	case .Untracked: return "Not in Git", "Working tree"
	case .Conflicts: return "HEAD", "Working tree"
	}
	return "", ""
}


// How far the gutter's rows from row `first` scroll up: as far as the sides
// are drawn, in whole pixels (scroll_origin)
@(private)
gutter_offset :: proc(dv: ^Diff_View, first: int) -> f32 {
	lh := f64(diff_line_height(dv))
	scale := max(gfx.scale, 0.01)
	top := dv.areas[.Right].y * scale
	drawn := (f64(top) - textedit.scroll_origin(top, dv.scroll_y, scale)) / f64(scale)
	return f32(drawn - f64(first) * lh)
}


// The strip between the sides: each hunk's buttons beside its first row, for
// the hunks in view (the pane's height bounds the rows). Its rows scroll with
// the sides
@(private = "file")
hunk_gutter :: proc(p: ^Pane, dv: ^Diff_View) {
	lh := f32(diff_line_height(dv))
	first := int(dv.scroll_y / f64(lh))
	shown := int(p.rect.h / lh) + 2
	offset := gutter_offset(dv, first)

	if clay.UI(clay.ID("DiffGutter", p.id))({
		layout = {
			sizing = {clay.SizingFixed(DIFF_GUTTER), clay.SizingGrow()},
			layoutDirection = .TopToBottom,
		},
		backgroundColor = gfx.theme.gutter,
		border = {color = gfx.theme.border, width = {left = 1, right = 1}},
		clip = {vertical = true, childOffset = {0, -offset}},
	}) {
		at := first
		for start, k in dv.rows.starts {
			if start < first do continue
			if start >= first + shown do break

			actions := hunk_actions(dv, k)
			if actions == {} do continue

			gap := f32(start - at) * lh
			if gap > 0 {
				if clay.UI()({layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(gap)}}}) {}
			}
			hunk_buttons(p, dv, k, lh, actions)
			at = start + 1
		}
	}
}


// A hunk's buttons, in a row as tall as a line
@(private = "file")
hunk_buttons :: proc(
	p: ^Pane,
	dv: ^Diff_View,
	k: int,
	lh: f32,
	actions: bit_set[Hunk_Action_Kind],
) {
	size := min(f32(DIFF_BUTTON), lh)
	key := u32(p.id) << 20 | u32(k)

	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(lh)},
			childGap = 2,
			childAlignment = {x = .Center, y = .Center},
		},
	}) {
		if .Revert in actions {
			revert := clay.ID("DiffRevert", key)
			if icon_button(revert, .Arrow_Right, size, 13, "Revert this change") {
				dv.clicked = Hunk_Action{.Revert, k}
			}
		}
		if .Unstage in actions {
			unstage := clay.ID("DiffUnstageHunk", key)
			if icon_button(unstage, .Minus, size, 13, "Unstage this change") {
				dv.clicked = Hunk_Action{.Unstage, k}
			}
		}
		if .Stage in actions {
			if icon_button(clay.ID("DiffStageHunk", key), .Plus, size, 13, "Stage this change") {
				dv.clicked = Hunk_Action{.Stage, k}
			}
		}
	}
}


// --- Drawing -----------------------------------------------------------------------

// The width of a side's line numbers
@(private = "file")
side_gutter :: proc(dv: ^Diff_View) -> f32 {
	lines := max(dv.rows.old_lines, dv.rows.new_lines)
	digits := len(fmt.tprintf("%d", lines))
	return f32(max(digits, 3)) * dv.char_w + 20
}


// Draws one side's rows in view (pixels): shading, changed words, the text and
// its line numbers; the right side also draws the scroll bars
draw_diff_side :: proc(d: Diff_Draw, b: clay.BoundingBox, scale: f32) {
	dv := d.view
	if dv.status != .Ready || dv.char_w <= 0 {
		return
	}

	zoom := textedit.zoom_factor(dv.zoom)
	font := gfx.text_get_font(&gfx.text_system, .Editor, editor_font_size(zoom))
	if font == nil do return

	gfx.push_clip_box(b)
	defer gfx.pop_clip()

	side := d.side == .Left ? &dv.left : &dv.right
	words := d.side == .Left ? dv.left_words : dv.right_words

	// Metrics
	adv := dv.char_w * scale
	line_height := diff_line_height(dv)
	lh := f32(line_height) * scale
	gutter := math.round(side_gutter(dv) * scale)
	text_x := b.x + gutter + DIFF_TEXT_MARGIN * scale - dv.scroll_x * scale
	text_dy := math.round((lh - f32(ttf.GetFontHeight(font))) / 2)
	first_col := int(dv.scroll_x / dv.char_w)
	col_count := int((b.width - gutter) / adv) + 2

	// The rows in view, and this side's line in each
	first := int(dv.scroll_y) / line_height
	origin := textedit.scroll_origin(b.y, dv.scroll_y, scale)
	y0 := f32(origin + f64(first) * f64(lh)) // rows at round(y0 + i * lh)
	last := min(first + int(b.height / lh) + 2, dv.rows.count)
	if first >= last do return

	rows := make([]diff.Row, last - first, context.temp_allocator)
	lo_line, hi_line := max(int), -1
	for &row, i in rows {
		row = diff.row_at(&dv.rows, first + i)
		line := d.side == .Left ? row.old : row.new
		if line < 0 do continue
		lo_line = min(lo_line, line)
		hi_line = max(hi_line, line)
	}

	// The side's text and highlights for those lines, in one read each
	text, text_start, hl := side_span(side, lo_line, hi_line)

	// Shading behind each row, and the changed words in it
	for row, i in rows {
		y := math.round(y0 + f32(i) * lh)
		y2 := math.round(y0 + f32(i + 1) * lh)
		line := d.side == .Left ? row.old : row.new

		faint := hunk_not_staged(dv, row.hunk)
		shade := hunk_shade(row_shade(row.kind, d.side, line < 0), faint && line >= 0)
		if shade.a > 0 do gfx.fill_rect(b.x, y, b.width, y2 - y, shade)
		if line < 0 || row.kind != .Changed || faint {
			continue
		}

		line_text, _ := span_line(side, text, text_start, line)
		word := d.side == .Left ? gfx.theme.diff_removed_word : gfx.theme.diff_added_word
		for w in words_on_line(words, line) {
			x1 := col_x(line_text, w.lo, text_x, adv)
			x2 := col_x(line_text, min(w.hi, len(line_text)), text_x, adv)
			gfx.fill_rect(x1, y, max(x2 - x1, math.round(scale)), y2 - y, word)
		}
	}

	// The text
	for row, i in rows {
		line := d.side == .Left ? row.old : row.new
		if line < 0 do continue

		y := math.round(y0 + f32(i) * lh)
		line_text, start := span_line(side, text, text_start, line)
		dv.widest = max(dv.widest, textedit.visual_col(line_text, len(line_text)))

		lo := clamp(start - text_start, 0, len(hl))
		hi := clamp(lo + len(line_text), lo, len(hl))
		for run in editor_runs(line_text, hl[lo:hi], nil, first_col, col_count) {
			x := math.round(text_x + f32(run.col) * adv)
			t := gfx.text_get(&gfx.text_system, font, run.text)
			gfx.draw_text(t, x, y + text_dy, gfx.theme.syntax[run.hl])
		}
	}

	// Line numbers, over the text scrolled under them
	draw_line_numbers(dv, d.side, rows, {b.x, y0, gutter, lh}, font, text_dy, b.height, scale)

	if d.side == .Right do draw_diff_scrollbars(dv, scale)
}


// A row's shading on a side: removed lines red on the left, added lines green
// on the right, filler where the side has no line
@(private = "file")
row_shade :: proc(kind: diff.Row_Kind, side: Diff_Pane_Side, filler: bool) -> clay.Color {
	if filler do return gfx.theme.diff_filler

	switch kind {
	case .Same:             return {}
	case .Changed:          return side == .Left ? gfx.theme.diff_removed : gfx.theme.diff_added
	case .Removed:          return gfx.theme.diff_removed
	case .Added:            return gfx.theme.diff_added
	}
	return {}
}


// The text of lines [lo, hi] of a side and their highlights (temp), capped
// like the editor's; empty when no line shows
@(private = "file")
side_span :: proc(
	side: ^Diff_Side,
	lo, hi: int,
) -> (
	text: string,
	start: int,
	hl: []syntax.Highlight,
) {
	if hi < lo do return

	b := &side.buf
	start = buffer.line_start(b, lo)
	end := hi + 1 < buffer.line_count(b) ? buffer.line_start(b, hi + 1) : buffer.length(b)
	end = min(end, start + textedit.MAX_LINE_SCAN)

	text = string(buffer.read_alloc(b, start, end))
	hl = make([]syntax.Highlight, len(text), context.temp_allocator)
	syntax.highlight_range(&side.hl, b, start, hl)
	return
}


// A line's text within a span read by side_span, without its line break, and
// where it starts in the document
@(private = "file")
span_line :: proc(side: ^Diff_Side, text: string, text_start, line: int) -> (string, int) {
	b := &side.buf
	start := buffer.line_start(b, line)
	end := buffer.line_end(b, line)

	lo := clamp(start - text_start, 0, len(text))
	hi := clamp(end - text_start, lo, len(text))
	return text[lo:hi], start
}


// The changed-word spans of a line, out of a side's (sorted by line)
words_on_line :: proc(words: []Word_Span, line: int) -> []Word_Span {
	lo, hi := 0, len(words)
	for lo < hi {
		mid := (lo + hi) / 2
		if words[mid].line < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	end := lo
	for end < len(words) && words[end].line == line {
		end += 1
	}
	return words[lo:end]
}


// The line numbers of a side's rows, right-aligned in its gutter, in the
// gutter's color shaded like the rows. `grid` is the gutter's left and width,
// the first row's top and a row's height
@(private = "file")
draw_line_numbers :: proc(
	dv: ^Diff_View,
	side: Diff_Pane_Side,
	rows: []diff.Row,
	grid: gfx.Rect,
	font: ^ttf.Font,
	text_dy, height, scale: f32,
) {
	zoom := textedit.zoom_factor(dv.zoom)
	gfx.fill_rect(grid.x, grid.y - grid.h, grid.w, height + 2 * grid.h, gfx.theme.gutter)

	num_font := gfx.text_get_font(&gfx.text_system, .Editor, gutter_font_size(zoom))
	if num_font == nil do return
	num_dy := text_dy + f32(ttf.GetFontAscent(font) - ttf.GetFontAscent(num_font))
	right := grid.x + grid.w - math.round(10 * scale)

	for row, i in rows {
		y := math.round(grid.y + f32(i) * grid.h)
		y2 := math.round(grid.y + f32(i + 1) * grid.h)
		line := side == .Left ? row.old : row.new

		faint := line >= 0 && hunk_not_staged(dv, row.hunk)
		shade := hunk_shade(row_shade(row.kind, side, line < 0), faint)
		if shade.a > 0 do gfx.fill_rect(grid.x, y, grid.w, y2 - y, shade)
		if line < 0 do continue

		t := gfx.text_get(&gfx.text_system, num_font, fmt.tprintf("%d", line + 1))
		if t == nil do continue

		w, h: i32
		_ = ttf.GetTextSize(t, &w, &h)
		color := row.kind == .Same ? gfx.theme.text_faint : gfx.theme.text_dim
		gfx.draw_text(t, right - f32(w), y + num_dy, color)
	}
}


// The scroll bars' thumbs, each brighter while hovered or dragged, over the
// hunks' marks
@(private = "file")
draw_diff_scrollbars :: proc(dv: ^Diff_View, scale: f32) {
	draw_hunk_marks(dv, scale)

	for axis in gfx.Axis {
		track, thumb, ok := diff_scrollbar(dv, axis)
		if !ok do continue

		hot := dv.scroll_drag[axis] != nil || gfx.rect_contains(track, g.mouse_pos)
		r, c := gfx.scrollbar_thumb_look(thumb, axis, hot)

		b := clay.BoundingBox{r.x * scale, r.y * scale, r.w * scale, r.h * scale}
		radius := min(b.width, b.height) / 2
		gfx.fill_rounded_rect(b, {radius, radius, radius, radius}, c)
	}
}


// Where the hunks are, along the vertical scroll bar's track: added lines
// green, removed red, changed yellow, as the Git pane colors files, so the
// changes can be found at a glance in a long file. Each is where the thumb is
// when the hunk is in view (track_place)
@(private = "file")
draw_hunk_marks :: proc(dv: ^Diff_View, scale: f32) {
	track, thumb, ok := diff_scrollbar(dv, .Vertical)
	max_scroll := f32(diff_max_scroll_y(dv))
	if !ok || dv.rows.count == 0 || max_scroll <= 0 {
		return
	}

	lh := f32(diff_line_height(dv))
	for h, k in dv.rows.hunks {
		top := f32(dv.rows.starts[k]) * lh
		bottom := top + f32(diff.hunk_rows(h)) * lh
		y := track_place(track, thumb, max_scroll, top)
		height := max(track_place(track, thumb, max_scroll, bottom) - y, HUNK_MARK_MIN)

		color := gfx.theme.git_modified
		if h.old_lo == h.old_hi do color = gfx.theme.git_added
		if h.new_lo == h.new_hi do color = gfx.theme.git_deleted
		color = hunk_shade(color, hunk_not_staged(dv, k))

		mark := gfx.Rect{track.x + 1, y, track.w - 2, height}
		gfx.fill_rect(mark.x * scale, mark.y * scale, mark.w * scale, mark.h * scale, color)
	}
}


// Where content `y` pixels down goes on a vertical scroll bar's track: as the
// thumb moves, so a line in the middle of the view is in the middle of the
// thumb, however long the thumb is (its least length, or a last line that
// scrolls to the top)
@(private)
track_place :: proc(track, thumb: gfx.Rect, max_scroll, y: f32) -> f32 {
	page := track.h
	per_pixel := (track.h - thumb.h) / max_scroll
	return track.y + thumb.h / 2 + (y - page / 2) * per_pixel
}


// The least height (logical pixels) of a hunk's mark, so one line shows
@(private = "file")
HUNK_MARK_MIN :: 2
