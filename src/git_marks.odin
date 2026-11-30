package editor

// Change marks: beside an editor's line numbers, what its text changed against
// the file's staged version, as VS Code and Zed show it (both compare with the
// index, so a change staged loses its mark, and the marks are the diff of
// changes the Git pane opens). A bar marks lines added or changed, a small
// triangle where lines were removed. A press on one opens a menu (the context
// menu's change items) to open the diff at that change, stage it or revert it
// (one undo step, left unsaved).
//
// The diff loader's thread computes them (load_marks) from a snapshot of the
// buffer and the staged blob, when the editor opens, once its edits rest
// (MARKS_EDIT_DELAY) and after each new status, which may have changed the
// index; a job whose blob and buffer version are the ones shown costs a blob
// lookup. Untracked files have none, nor do files over LARGE_FILE_BYTES. Only
// the marks of lines in view are drawn. Rendered Markdown doesn't draw them

import "core:math"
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

// A change: the staged version's lines [old_lo, old_hi) are the editor's
// [new_lo, new_hi)
Change_Hunk :: struct {
	using lines:      diff.Line_Hunk,
	base_lo, base_hi: int, // the bytes the staged lines take in the staged text
	text_lo, text_hi: int, // where a copy of them is in Change_Marks.old
}

// What marks are of: the staged blob and the buffer's version
Marks_Signature :: struct {
	base:    git.Oid,
	found:   bool, // the index has the file
	version: u64,
}

// An editor's change marks (Editor.changes)
Change_Marks :: struct {
	id:         u64,           // for the loader; never reused, 0 until first asked for
	hunks:      []Change_Hunk, // owned; by line
	old:        []u8,          // owned; the staged lines each hunk replaces
	signature:  Marks_Signature,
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
	hunks:     []Change_Hunk, // owned
	old:       []u8,          // owned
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
	delete(r.old)
	r^ = {}
}


// Frees an editor's marks (closing it)
change_marks_destroy :: proc(m: ^Change_Marks) {
	delete(m.hunks)
	delete(m.old)
	m^ = {}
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

	for p in g.panes.open {
		e, is_editor := p.content.(^Editor)
		if is_editor && e.status == .Text {
			follow_text(e)
		}
	}
}


// A new status: the index may have changed, so every editor's marks load
// again (an unchanged blob costs only its lookup)
git_marks_follow_status :: proc() {
	for p in g.panes.open {
		e, is_editor := p.content.(^Editor)
		if is_editor do e.changes.stale = true
	}
}


// Whether frames must keep coming: an editor's edits wait to rest
git_marks_busy :: proc() -> bool {
	for p in g.panes.open {
		e, is_editor := p.content.(^Editor)
		if is_editor && e.status == .Text && e.changes.edited_at != {} {
			return true
		}
	}
	return false
}


@(private = "file")
editor_with_marks :: proc(id: u64) -> ^Editor {
	for p in g.panes.open {
		e, is_editor := p.content.(^Editor)
		if is_editor && e.status == .Text && e.changes.id == id {
			return e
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
	delete(m.old)
	m.hunks, m.old = nil, nil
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
		snap    = buffer.snapshot(&e.buf),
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
	delete(m.old)
	m.hunks, r.hunks = r.hunks, nil
	m.old, r.old = r.old, nil
	m.signature = r.signature
	m.known = true
	m.generation += 1
}


// --- The loader thread -------------------------------------------------------------

// An editor's text against the file's staged version (on the loader's thread;
// at once without it). `cached` is a repository the caller keeps open
load_marks :: proc(job: ^Marks_Job, cached: ^git.Repo = nil) -> (r: Marks_Result) {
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

	// The staged blob: nothing more when the editor shows marks of it already
	r.signature.base, r.signature.found = git.version_id(repo, job.rel, .Index)
	if known, ok := job.known.?; ok && known == r.signature {
		r.unchanged = true
		return
	}
	if !r.signature.found do return

	// The two texts, unless either is binary
	temp := context.temp_allocator
	staged, _, found, problem := git.read_version(repo, job.rel, .Index, temp)
	if !found || problem != "" {
		return
	}
	text := buffer.snapshot_read_alloc(&job.snap, 0, job.snap.length, temp)
	if is_binary(staged) || is_binary(text) {
		return
	}

	// Each change, with a copy of the staged lines it replaces
	hunks, _, _ := diff.line_hunks(staged, text, temp)
	starts := line_starts(staged)
	old := make([dynamic]u8)
	r.hunks = make([]Change_Hunk, len(hunks))
	for h, i in hunks {
		lo, hi := line_bytes(starts, len(staged), h.old_lo, h.old_hi)
		r.hunks[i] = {
			lines   = h,
			base_lo = lo,
			base_hi = hi,
			text_lo = len(old),
			text_hi = len(old) + hi - lo,
		}
		append(&old, ..staged[lo:hi])
	}
	r.old = old[:]
	return
}


// Where each line of a text starts, counting lines as an editor does (temp)
@(private = "file")
line_starts :: proc(text: []u8) -> []int {
	starts := make([dynamic]int, 0, len(text) / 32 + 1, context.temp_allocator)
	append(&starts, 0)
	for c, i in text {
		if c == '\n' do append(&starts, i + 1)
	}
	return starts[:]
}


// Bytes [lo, hi) of lines [first, last) of a text, as hunk_bytes finds them in
// a buffer: lines that reach the text's end take the line break before them
@(private = "file")
line_bytes :: proc(starts: []int, length, first, last: int) -> (lo, hi: int) {
	count := len(starts)
	lo = first < count ? starts[first] : length
	hi = last < count ? starts[last] : length
	if last == count && first > 0 && first < count {
		lo -= 1
	}
	return
}


// --- Drawing and the pointer -------------------------------------------------------

// The first change that ends at or after a line (removed lines at it included)
@(private = "file")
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
	if len(m.hunks) == 0 || !gfx.rect_contains(e.view, p) {
		return -1
	}

	right := e.view.x + e.gutter_w
	if p.x < right - MARK_ZONE || p.x > right {
		return -1
	}

	// Within a line, or near the boundary removed lines are at
	lh := f64(text_line_height(e))
	at := (f64(p.y - e.view.y) + e.scroll_y) / lh
	line := int(math.floor(at))
	for i := first_change_at(m, line - 1); i < len(m.hunks); i += 1 {
		h := m.hunks[i]
		if h.new_lo > line + 1 do break

		if change_kind(h) == .Removed {
			if abs(at - f64(h.new_lo)) < 0.4 do return i
		} else if line >= h.new_lo && line < h.new_hi {
			return i
		}
	}
	return -1
}


// The change marks of lines [first, last), beside the line numbers. `b` and
// `gutter` are in device pixels, `y0` is where line `first` is drawn and
// `lh` a line's height there
draw_change_marks :: proc(
	e: ^Editor,
	b: gfx.Rect,
	gutter: f32,
	first, last: int,
	y0, lh, scale: f32,
) {
	m := &e.changes
	if len(m.hunks) == 0 do return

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

		// Removed lines: a triangle pointing at the boundary they were at
		if kind == .Removed {
			y := math.round(y0 + f32(h.new_lo - first) * lh)
			size := math.round((i == hovered ? 5 : 4) * scale)
			x := right - w
			gfx.fill_triangle({x, y - size}, {x + size * 1.25, y}, {x, y + size}, color)
			continue
		}

		top := max(h.new_lo, first)
		bottom := min(h.new_hi, last)
		y1 := math.round(y0 + f32(top - first) * lh)
		y2 := math.round(y0 + f32(bottom - first) * lh)
		gfx.fill_rect(right - w, y1, w, y2 - y1, color)
	}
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
	switch change_kind(e.changes.hunks[hunk]) {
	case .Added:    return "Added lines"
	case .Modified: return "Changed lines"
	case .Removed:  return "Removed lines"
	}
	return ""
}


// Puts a change's lines back as they are staged, as one undo step
git_change_revert :: proc(e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = true)
	if !ok do return

	lo, hi := hunk_bytes(&e.buf, h.new_lo, h.new_hi)
	old := string(e.changes.old[h.text_lo:h.text_hi])
	edit := textedit.Text_Edit{lo = lo, hi = hi, text = with_line_endings(old, e.buf.crlf)}
	textedit.apply_edits(e, .Other, {edit}, reveal = false)
}


// Stages a change: the editor's lines take the staged ones' place in the index
git_change_stage :: proc(e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = true)
	rel, in_repo := marks_file(e)
	if !ok || !in_repo {
		return
	}

	lo, hi := hunk_bytes(&e.buf, h.new_lo, h.new_hi)
	text := buffer.read_alloc(&e.buf, lo, hi)
	git_splice_index(rel, e.changes.signature.base, h.base_lo, h.base_hi, text)
}


// Opens the diff of the file's changes beside the editor, at the change
git_change_open_diff :: proc(p: ^Pane, e: ^Editor, ref: Change_Ref) {
	uitime.timed(&git_ui)
	h, ok := change_of(e, ref, current = false)
	rel, in_repo := marks_file(e)
	if !ok || !in_repo {
		return
	}

	git_open_diff(rel, .Changes, focus = false, beside = p, line = h.new_lo)
}
