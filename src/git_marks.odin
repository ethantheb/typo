package editor

// Change marks: beside an editor's line numbers, what its text changed since
// the last commit, as Zed shows it. A bar marks lines added or changed, a small
// triangle where lines were removed; what is staged whole is hollow, so staging
// a change doesn't take it out of view (change_parts.odin). A press on one shows
// the change in place (git_inline.odin); a right-click opens a menu (the context
// menu's change items) to open the diff at that change, stage it, unstage it or
// revert it (what isn't staged of it, to the staged version: one undo step, left
// unsaved).
//
// A loader thread computes them (load_marks, diff_loader.odin) from a snapshot of the
// buffer and HEAD's and the staged blob, when the editor opens, once its edits
// rest (MARKS_EDIT_DELAY) and after each new status, which may have changed
// either; a job whose blobs and buffer version are the ones shown costs two blob
// lookups. A file HEAD doesn't have is compared with its staged version.
// Untracked files have none, nor do files with a version over LARGE_FILE_BYTES.
// Only the marks of lines in view are drawn. Rendered Markdown doesn't draw them

import "core:math"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import "buffer"
import "diff"
import "git"
import "gfx"
import "textedit"
import "uitime"


// Typing rests this long before the marks follow
MARKS_EDIT_DELAY :: 200 * time.Millisecond

// The marks' place, in logical pixels: their right edge left of the gutter's,
// their width (wider under the pointer), and the strip a press takes
MARK_RIGHT       :: 7
MARK_WIDTH       :: 3
MARK_HOVER_WIDTH :: 5
MARK_ZONE        :: 14

Change_Kind :: enum u8 {
	Added,
	Modified,
	Removed,
}

// A change of the marks
Change_Hunk :: struct {
	using change: Change,
	first:        int,    // its first removed line's place in Removed_Lines.starts
	head:         [2]int, // HEAD's bytes, for unstaging: where they are in Change_Marks.texts
	staged:       [2]int, // the staged bytes, for reverting: the same
}

// What marks are of: HEAD's blob, the staged one and the buffer's version
Marks_Signature :: struct {
	head:    git.Oid, // the staged one's when HEAD hasn't the file
	base:    git.Oid,
	found:   bool, // the index has the file
	version: u64,
}

// An editor's change marks (Editor.changes)
Change_Marks :: struct {
	id:         u64,           // for the loader; never reused, 0 until first asked for
	hunks:      []Change_Hunk,   // owned; by line
	removed:    ^Removed_Lines,  // a reference; HEAD's lines each hunk replaces
	new_words:  []Word_Span,     // owned; what changed within changed lines, by line
	texts:      []u8,            // owned; what unstaging and reverting put back
	signature:  Marks_Signature,
	endings:    diff.Endings,  // the editor's text's (at the signature's version)
	known:      bool,          // `signature` is a load's
	generation: u64,           // counts loads taken, so a menu on a change can tell

	// Following the text
	loads:      u64,       // loads asked for
	serial:     u64,       // the load waited for, 0 for none
	stale:      bool,      // a load is due
	seen:       u64,       // the buffer version last looked at
	edited_at:  time.Tick, // when it changed, until the load it causes
}

Marks_Job :: struct {
	lane:    Load_Lane, // the thread it runs on
	id:      u64,
	serial:  u64,
	workdir: string, // owned
	rel:     string, // owned; the file, relative to the work tree
	snap:    buffer.Snapshot, // owned
	known:   Maybe(Marks_Signature), // what the editor shows now
}

Marks_Result :: struct {
	id:        u64,
	serial:    u64,
	unchanged: bool, // as the editor shows them
	signature: Marks_Signature,
	endings:   diff.Endings,
	hunks:     []Change_Hunk, // owned
	removed:   Removed_Lines, // owned
	new_words: []Word_Span,   // owned
	texts:     []u8,          // owned
}

// HEAD's lines the marks' changes replace, one change after another, with
// their changed words: the marks' and, while it shows them, an expanded
// change's gap's (counting references), so a gap keeps its lines when newer
// marks land
Removed_Lines :: struct {
	refs:   int,
	text:   []u8,        // owned
	starts: []int,       // owned; where each line starts in `text`, then the end
	words:  []Word_Span, // owned; changed words, by line in HEAD's text
}

// A change a menu was opened on: a hunk of the marks of one generation
Change_Ref :: struct {
	hunk:       int,
	generation: u64,
}

@(private = "file")
next_marks_id: u64


marks_job_destroy :: proc(job: ^Marks_Job) {
	delete(job.workdir)
	delete(job.rel)
	buffer.snapshot_release(&job.snap)
	job^ = {}
}


marks_result_destroy :: proc(r: ^Marks_Result) {
	delete(r.hunks)
	removed_lines_free(&r.removed)
	delete(r.new_words)
	delete(r.texts)
	r^ = {}
}


// Frees an editor's marks (closing it)
change_marks_destroy :: proc(m: ^Change_Marks) {
	delete(m.hunks)
	removed_release(m.removed)
	delete(m.new_words)
	delete(m.texts)
	m^ = {}
}


// Another holder of removed lines
removed_retain :: proc(r: ^Removed_Lines) -> ^Removed_Lines {
	if r != nil do r.refs += 1
	return r
}


// A holder lets go of removed lines; the last frees them
removed_release :: proc(r: ^Removed_Lines) {
	if r == nil do return

	r.refs -= 1
	if r.refs > 0 do return
	removed_lines_free(r)
	free(r)
}


@(private = "file")
removed_lines_free :: proc(r: ^Removed_Lines) {
	delete(r.text)
	delete(r.starts)
	delete(r.words)
	r^ = {}
}


// Line k of removed lines, without its line break
removed_line :: proc(r: ^Removed_Lines, k: int) -> string {
	line := string(r.text[r.starts[k]:r.starts[k + 1]])
	return strings.trim_right(line, "\r\n")
}


// What a change does to the lines
change_kind :: proc(h: diff.Line_Hunk) -> Change_Kind {
	switch {
	case h.old_lo == h.old_hi: return .Added
	case h.new_lo == h.new_hi: return .Removed
	}
	return .Modified
}


// --- Following ---------------------------------------------------------------------

// Before the panes' frames: takes the loader's marks, and asks for those due:
// an editor's first, once its edits rest, and after a new status
git_marks_frame :: proc() {
	uitime.timed(&git_ui)

	for &r in marks_load_take() {
		e := editor_with_marks(r.id)
		if e == nil || e.changes.serial != r.serial {
			marks_result_destroy(&r)
			continue
		}
		marks_landed(e, &r)
	}

	for d in all_documents() {
		if d.status == .Text do follow_text(d.views[0])
	}
}


// A new status: HEAD or the index may have changed, so every editor's marks
// load again (unchanged blobs cost only their lookup)
git_marks_follow_status :: proc() {
	for d in all_documents() {
		d.changes.stale = true
	}
}


// Whether frames must keep coming: an editor's edits wait to rest
git_marks_busy :: proc() -> bool {
	for d in all_documents() {
		if d.status == .Text && d.changes.edited_at != {} {
			return true
		}
	}
	return false
}


@(private = "file")
editor_with_marks :: proc(id: u64) -> ^Editor {
	for d in all_documents() {
		if d.status == .Text && d.changes.id == id {
			return d.views[0]
		}
	}
	return nil
}


// The file's path in the repository, if it has marks to show: in the
// workspace's repository and not too large
@(private = "file")
marks_file :: proc(e: ^Editor) -> (rel: string, ok: bool) {
	if !git_available() || e.large || e.new_file {
		return "", false
	}
	return git.relative_path(g.git.info.workdir, e.path)
}


// Marks an editor's text due for new marks: at first, and once edits rest.
// Outside a repository it has none
@(private = "file")
follow_text :: proc(e: ^Editor) {
	m := &e.changes
	rel, has_marks := marks_file(e)
	if !has_marks {
		// None, and a load due once there is a repository
		if m.known || m.serial != 0 {
			drop_marks(m)
		}
		m.edited_at = {}
		m.stale = true
		return
	}

	if m.id == 0 {
		next_marks_id += 1
		m.id = next_marks_id
		m.seen = e.buf.version
		m.stale = true
	}
	if e.buf.version != m.seen {
		m.seen = e.buf.version
		m.edited_at = time.tick_now()
	}
	if m.edited_at != {} && time.tick_since(m.edited_at) >= MARKS_EDIT_DELAY {
		m.edited_at = {}
		m.stale = true
	}

	if m.stale && m.serial == 0 {
		post_marks(e, rel)
	}
}


// Forgets the marks shown and the load waited for
@(private = "file")
drop_marks :: proc(m: ^Change_Marks) {
	delete(m.hunks)
	removed_release(m.removed)
	delete(m.new_words)
	delete(m.texts)
	m.hunks, m.removed, m.new_words, m.texts = nil, nil, nil, nil
	m.signature, m.known = {}, false
	m.serial = 0
	m.generation += 1
}


// Asks the loader for marks of the editor's text as it is now
@(private = "file")
post_marks :: proc(e: ^Editor, rel: string) {
	m := &e.changes
	m.loads += 1
	m.serial = m.loads
	m.stale = false

	job := Marks_Job {
		id      = m.id,
		serial  = m.serial,
		workdir = strings.clone(g.git.info.workdir),
		rel     = strings.clone(rel),
		snap    = buffer.snapshot(e.buf),
	}
	if m.known do job.known = m.signature

	if r, done := marks_load_post(job); done {
		marks_landed(e, &r)
	}
}


// A load finished: its marks take the place of those shown (taking them)
@(private = "file")
marks_landed :: proc(e: ^Editor, r: ^Marks_Result) {
	m := &e.changes
	m.serial = 0
	defer marks_result_destroy(r)
	if r.unchanged do return

	delete(m.hunks)
	removed_release(m.removed)
	delete(m.new_words)
	delete(m.texts)
	m.hunks, r.hunks = r.hunks, nil
	m.new_words, r.new_words = r.new_words, nil
	m.texts, r.texts = r.texts, nil
	m.removed = new_clone(r.removed)
	m.removed.refs = 1
	r.removed = {}
	m.signature = r.signature
	m.endings = r.endings
	m.known = true
	m.generation += 1
}


// --- The loader thread -------------------------------------------------------------

// An editor's text against HEAD's version of the file and the staged one (on
// a loader thread; at once without them). `cached` is a repository the caller
// keeps open. `large` when a blob is too large for the job's thread, the job
// one for the thread for large files. `cancel` cuts it short
load_marks :: proc(
	job: ^Marks_Job,
	cached: ^git.Repo = nil,
	cancel: ^bool = nil,
) -> (
	r: Marks_Result,
	large: bool,
) {
	r.id, r.serial = job.id, job.serial
	r.signature.version = job.snap.version
	if job.snap.length > LARGE_FILE_BYTES do return

	// The repository, opened again for another work tree
	own: git.Repo
	repo := cached != nil ? cached : &own
	defer if repo == &own do git.repo_close(&own)
	if repo.handle == nil || repo.info.workdir != job.workdir {
		found, _ := git.repo_open(repo, job.workdir)
		if !found do return
	}

	// The blobs: nothing more when the editor shows marks of them already
	r.signature.base, r.signature.found = git.version_id(repo, job.rel, .Index)
	head_id, in_head := git.version_id(repo, job.rel, .Head)
	r.signature.head = in_head ? head_id : r.signature.base
	if known, ok := job.known.?; ok && known == r.signature {
		r.unchanged = true
		return
	}
	if !r.signature.found do return

	// None for a large version; a smaller one may still be for another thread
	size := git.blob_size(repo, r.signature.base)
	if in_head do size = max(size, git.blob_size(repo, head_id))
	if size > LARGE_FILE_BYTES do return
	if size > MARKS_QUICK_BYTES && job.lane == .Marks {
		large = true
		return
	}

	// The texts, unless one is binary; HEAD's only when it isn't the staged one
	temp := context.temp_allocator
	staged_text, _, found, problem := git.read_version(repo, job.rel, .Index, temp)
	if !found || problem != "" {
		return
	}
	any_staged := r.signature.head != r.signature.base
	head_text := staged_text
	if any_staged {
		head_text, _, found, problem = git.read_version(repo, job.rel, .Head, temp)
		if !found || problem != "" {
			return
		}
	}
	text := buffer.snapshot_read_alloc(&job.snap, 0, job.snap.length, temp)
	if is_binary(head_text) || is_binary(staged_text) || is_binary(text) {
		return
	}
	if load_canceled(cancel) do return

	// The changes
	staged_buf, head_buf, now: buffer.Buffer
	buffer.buffer_init(&staged_buf, slice.clone(staged_text))
	buffer.buffer_init(&now, slice.clone(text))
	defer buffer.buffer_destroy(&staged_buf)
	defer buffer.buffer_destroy(&now)
	head := &staged_buf
	if any_staged {
		buffer.buffer_init(&head_buf, slice.clone(head_text))
		head = &head_buf
	}
	defer if any_staged do buffer.buffer_destroy(&head_buf)

	changes := changes_between(head, &staged_buf, &now, head_text, staged_text, text)
	defer delete(changes)

	// Each with a copy of HEAD's lines it replaces and where each starts (one
	// reaching the text's end has the line break before its first line), and
	// of what unstaging and reverting it put back
	r.endings = diff.endings(text)
	old := make([dynamic]u8)
	texts := make([dynamic]u8)
	starts := make([dynamic]int)
	r.hunks = make([]Change_Hunk, len(changes))
	for c, i in changes {
		h := &r.hunks[i]
		h.change = c
		h.first = len(starts)

		lo, hi := hunk_bytes(head, c.old_lo, c.old_hi)
		for line in c.old_lo ..< c.old_hi {
			append(&starts, len(old) + buffer.line_start(head, line) - lo)
		}
		append(&old, ..head_text[lo:hi])

		if .Staged in c.parts {
			lo, hi = hunk_bytes(head, c.whole.old_lo, c.whole.old_hi)
			h.head = append_text(&texts, head_text[lo:hi])
		}
		if .Unstaged in c.parts {
			h.staged = append_text(&texts, staged_text[c.base_lo:c.base_hi])
		}
	}
	append(&starts, len(old))
	r.removed = {text = old[:], starts = starts[:]}
	r.texts = texts[:]

	// The words changed within them
	lines := make([]diff.Line_Hunk, len(changes), temp)
	for c, i in changes do lines[i] = c.lines
	r.removed.words, r.new_words = hunk_words(lines, head, &now, cancel)
	return
}


// Adds text to a list of them, giving where it is there
@(private = "file")
append_text :: proc(texts: ^[dynamic]u8, text: []u8) -> [2]int {
	start := len(texts)
	append(texts, ..text)
	return {start, len(texts)}
}


// --- Drawing and the pointer -------------------------------------------------------

// The first change that ends at or after a line (removed lines at it included)
first_change_at :: proc(m: ^Change_Marks, line: int) -> int {
	lo, hi := 0, len(m.hunks)
	for lo < hi {
		mid := (lo + hi) / 2
		if m.hunks[mid].new_hi < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}


// The change whose mark is under a point (logical pixels), or -1
change_at :: proc(e: ^Editor, p: [2]f32) -> int {
	m := &e.changes
	if len(m.hunks) == 0 || e.diff_side != nil || !gfx.rect_contains(e.view, p) {
		return -1
	}

	right := e.view.x + e.gutter_w
	if p.x < right - MARK_ZONE || p.x > right {
		return -1
	}

	// Within a line, in the gap of a change's removed lines, or near the
	// boundary removed lines are at
	lh := f64(text_line_height(e))
	y := f64(p.y - e.view.y) + e.scroll_y
	line, in_gap := text_line_at(e, y)
	at := f64(line) + (y - text_line_top(e, line)) / lh
	for i := first_change_at(m, line - 1); i < len(m.hunks); i += 1 {
		h := m.hunks[i]
		if h.new_lo > line + 1 do break

		switch {
		case in_gap:
			if h.new_lo == line do return i
		case change_kind(h) == .Removed:
			if abs(at - f64(h.new_lo)) < 0.4 do return i
		case line >= h.new_lo && line < h.new_hi:
			return i
		}
	}
	return -1
}


// The change marks of lines [first, last), beside the line numbers. `b` and
// `gutter` are in device pixels, `origin` is where the text's top is drawn
// and `lh` a row's height there
draw_change_marks :: proc(
	e: ^Editor,
	b: gfx.Rect,
	gutter: f32,
	first, last: int,
	origin: f64,
	lh, scale: f32,
) {
	m := &e.changes
	if len(m.hunks) == 0 || e.diff_side != nil {
		return
	}

	hovered := -1
	if ui_interactive() do hovered = change_at(e, g.mouse_pos)
	right := b.x + gutter - math.round(MARK_RIGHT * scale)

	for i := first_change_at(m, first); i < len(m.hunks); i += 1 {
		h := m.hunks[i]
		if h.new_lo > last do break

		kind := change_kind(h)
		color := change_color(kind)
		width: f32 = i == hovered ? MARK_HOVER_WIDTH : MARK_WIDTH
		w := max(math.round(width * scale), 1)

		// Removed lines: a bar along them when shown, else a triangle
		// pointing at the boundary they were at
		y, _ := text_row_px(e, h.new_lo, origin, lh)
		hollow := .Unstaged not_in h.parts
		shown := shown_rows(e, h)
		if shown > 0 {
			y_gap := y - math.round(f32(shown) * lh)
			bar := gfx.Rect{right - w, y_gap, w, y - y_gap}
			draw_mark_bar(bar, gfx.theme.git_deleted, hollow, scale)
		}
		if kind == .Removed {
			if shown > 0 do continue
			size := math.round((i == hovered ? 5 : 4) * scale)
			draw_mark_triangle({right - w, y}, size, color, hollow, scale)
			continue
		}

		top := max(h.new_lo, first)
		bottom := min(h.new_hi, last)
		if bottom <= top do continue
		y1, _ := text_row_px(e, top, origin, lh)
		_, y2 := text_row_px(e, bottom - 1, origin, lh)
		draw_mark_bar({right - w, y1, w, y2 - y1}, color, hollow, scale)
	}
}


// A mark's bar (pixels): its outline only when `hollow`
@(private = "file")
draw_mark_bar :: proc(r: gfx.Rect, color: clay.Color, hollow: bool, scale: f32) {
	line := max(math.round(scale), 1)
	if !hollow || r.h <= 2 * line {
		gfx.fill_rect(r.x, r.y, r.w, r.h, color)
		return
	}

	gfx.fill_rect(r.x, r.y, line, r.h, color)
	gfx.fill_rect(r.x + r.w - line, r.y, line, r.h, color)
	gfx.fill_rect(r.x + line, r.y, r.w - 2 * line, line, color)
	gfx.fill_rect(r.x + line, r.y + r.h - line, r.w - 2 * line, line, color)
}


// A mark's triangle, pointing right from the middle of its left side `at`
// (pixels): its outline only when `hollow`
@(private = "file")
draw_mark_triangle :: proc(at: [2]f32, size: f32, color: clay.Color, hollow: bool, scale: f32) {
	x, y := at.x, at.y
	width := size * 1.25
	if !hollow {
		gfx.fill_triangle({x, y - size}, {x + width, y}, {x, y + size}, color)
		return
	}

	line := max(math.round(scale), 1)
	gfx.fill_line({x, y - size}, {x + width, y}, line, color)
	gfx.fill_line({x + width, y}, {x, y + size}, line, color)
	gfx.fill_line({x, y - size}, {x, y + size}, line, color)
}


@(private = "file")
change_color :: proc(kind: Change_Kind) -> clay.Color {
	switch kind {
	case .Added:    return gfx.theme.git_added
	case .Modified: return gfx.theme.git_modified
	case .Removed:  return gfx.theme.git_deleted
	}
	return gfx.theme.text_faint
}


// --- A change's menu ---------------------------------------------------------------

// The change a menu was opened on, if the editor still shows those marks (and,
// `current`, of its text as it is now)
@(private = "file")
change_of :: proc(e: ^Editor, ref: Change_Ref, current: bool) -> (h: Change_Hunk, ok: bool) {
	m := &e.changes
	if e.status != .Text || m.generation != ref.generation || ref.hunk >= len(m.hunks) {
		return
	}
	if current && m.signature.version != e.buf.version {
		m.stale = true
		return
	}
	return m.hunks[ref.hunk], true
}


// What a change's menu says it is about (static)
change_title :: proc(e: ^Editor, hunk: int) -> string {
	h := e.changes.hunks[hunk]
	titles := CHANGE_TITLES[change_kind(h)]
	switch h.parts {
	case {.Staged}:            return titles[1]
	case {.Staged, .Unstaged}: return titles[2]
	}
	return titles[0]
}


// A change's title: not staged, staged and partly staged
@(private = "file")
CHANGE_TITLES := [Change_Kind][3]string {
	.Added    = {"Added lines", "Added lines, staged", "Added lines, partly staged"},
	.Modified = {"Changed lines", "Changed lines, staged", "Changed lines, partly staged"},
	.Removed  = {"Removed lines", "Removed lines, staged", "Removed lines, partly staged"},
}


// Puts a change's lines back as they are staged, as one undo step: what isn't
// staged of it goes
git_change_revert :: proc(e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = true)
	if !ok || .Unstaged not_in h.parts {
		return
	}

	// The staged lines with the text's line endings
	lo, hi := hunk_bytes(e.buf, h.whole.new_lo, h.whole.new_hi)
	old := e.changes.texts[h.staged[0]:h.staged[1]]
	text := diff.with_endings(old, e.changes.endings, context.temp_allocator)
	edit := textedit.Text_Edit{lo = lo, hi = hi, text = string(text)}
	textedit.apply_edits(e, .Other, {edit}, reveal = false)
}


// Stages a change: the editor's lines take the staged ones' place in the index
git_change_stage :: proc(e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = true)
	rel, in_repo := marks_file(e)
	if !ok || !in_repo || .Unstaged not_in h.parts {
		return
	}

	lo, hi := hunk_bytes(e.buf, h.whole.new_lo, h.whole.new_hi)
	text := buffer.read_alloc(e.buf, lo, hi)
	git_splice_index(rel, e.changes.signature.base, h.base_lo, h.base_hi, text)
}


// Unstages a change: HEAD's lines take the staged ones' place in the index.
// The editor's text stays
git_change_unstage :: proc(e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = false)
	rel, in_repo := marks_file(e)
	if !ok || !in_repo || .Staged not_in h.parts {
		return
	}

	text := e.changes.texts[h.head[0]:h.head[1]]
	git_splice_index(rel, e.changes.signature.base, h.base_lo, h.base_hi, text)
}


// Opens the diff the change is in beside the editor, at the change: the file's
// changes, or the staged ones once all of it is staged
git_change_open_diff :: proc(p: ^Pane, e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = false)
	rel, in_repo := marks_file(e)
	if !ok || !in_repo {
		return
	}

	area: git.Area = .Unstaged in h.parts ? .Changes : .Staged
	git_open_diff(rel, area, focus = false, beside = p, line = h.new_lo)
}
