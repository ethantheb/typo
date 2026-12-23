package editor

// Loading a diff view, on a thread of its own (diff_loader.odin): reads the two
// versions it compares (from git, an open editor's snapshot or the file on
// disk), diffs them, finds the words that changed within changed lines, and
// builds each side's buffer and highlighter. A job carries what its view shows
// (Diff_Signature): when nothing changed, the result says so without reading or
// diffing anything. A version over DIFF_LARGE_BYTES isn't read unless the view
// asks for it all the same

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

import "bom"
import "buffer"
import "diff"
import "git"
import "longpath"
import "syntax"


// Words are looked for in changed lines no longer than this, in at most this
// many pairs of lines; past them, changed lines are only shaded
WORD_LINE_MAX :: 1000
WORD_PAIRS_MAX :: 20_000

// A diff with a version over this says so instead of showing: each takes
// several times its size in memory
DIFF_LARGE_BYTES :: LARGE_FILE_BYTES

// Bytes looked at for a NUL that makes a file binary
BINARY_SNIFF :: 8000

// A version too large to diff is looked at for one unless reading its start
// means reading all of more than this (git.blob_start)
BINARY_SNIFF_MOST :: 256 << 20

// Where a side's text comes from
Diff_Source :: enum u8 {
	None,      // the version has no such file (an untracked file's old side)
	Head,
	Index,
	Work_Tree, // the file on disk
	Editor,    // the open editor's text
	Before,    // the file in a commit's parent
	Commit,    // the file in a commit
}

// What a diff view shows, to tell whether a new load would change it
Diff_Signature :: struct {
	left:          Diff_Source,
	right:         Diff_Source,
	left_id:       git.Oid,    // a git side's blob
	right_id:      git.Oid,
	staged_id:     git.Oid,    // between them, in a staged diff of the file
	right_stamp:   File_Stamp, // the file on disk's
	right_version: u64,        // the editor's buffer version
	right_bom:     bool,       // and whether its file has a byte order mark
	left_found:    bool,
	right_found:   bool,
	staged_found:  bool,
}

// What changed within a changed line: bytes [lo, hi) of a side's line
Word_Span :: struct {
	line:   int,
	lo, hi: int,
}

// One side of a diff
Diff_Side :: struct {
	buf:     buffer.Buffer,      // owned
	hl:      syntax.Highlighter, // owned
	exists:  bool,               // the version has the file
	bom:     bool,               // which starts with a byte order mark, not in `buf`
	endings: diff.Endings,       // its text's, which lines reverted into it take
}

Diff_Job :: struct {
	view:    u64, // the diff view's id
	serial:  u64, // its load
	workdir: string, // owned
	rel:     string, // owned; the file, relative to the work tree
	path:    string, // owned; its full path
	area:    git.Area,
	commit:  Maybe(git.Oid),         // a commit's change instead of the area's
	from:    string,                 // owned; where the commit's parent has it, if renamed
	editor:  Maybe(buffer.Snapshot), // owned; the open editor's text
	bom:     bool,                   // the editor's file starts with a byte order mark
	editing: bool,                   // the view has an editor of the file
	known:   Maybe(Diff_Signature),  // what the view shows now
	large:   bool,                   // load it however large it is
}

Diff_Load_Status :: enum u8 {
	Ready,
	Unchanged, // as the view shows it
	Too_Large, // not read: `size` is over DIFF_LARGE_BYTES
	Binary,
	Error,
}

Diff_Result :: struct {
	view:       u64,
	serial:     u64,
	status:     Diff_Load_Status,
	problem:    string, // owned; why it failed
	size:       int,    // its largest version's, when that is too large
	signature:  Diff_Signature,
	left:       Diff_Side,
	right:      Diff_Side,
	rows:       diff.Rows,    // owned
	changes:    []Change,     // owned; a staged diff of the file: each hunk's
	left_words: []Word_Span, // owned
	right_words: []Word_Span, // owned
	right_size: int, // a file read from disk: its size and hash, which a revert
	right_hash: u64, // written there checks it still has
}


diff_job_destroy :: proc(job: ^Diff_Job) {
	delete(job.workdir)
	delete(job.rel)
	delete(job.path)
	delete(job.from)
	if snap, ok := &job.editor.?; ok {
		buffer.snapshot_release(snap)
	}
	job^ = {}
}


diff_side_destroy :: proc(s: ^Diff_Side) {
	syntax.highlighter_close(&s.hl)
	buffer.buffer_destroy(&s.buf)
	s^ = {}
}


diff_result_destroy :: proc(r: ^Diff_Result) {
	delete(r.problem)
	diff_side_destroy(&r.left)
	diff_side_destroy(&r.right)
	diff.rows_destroy(&r.rows)
	delete(r.changes)
	delete(r.left_words)
	delete(r.right_words)
	r^ = {}
}


// Whether a job was canceled: what it has so far is freed, not shown
@(private)
load_canceled :: proc(cancel: ^bool) -> bool {
	return cancel != nil && sync.atomic_load(cancel)
}


// Reads, diffs and builds a diff view's sides. `cached` is a repository the
// caller keeps open between jobs; without it one is opened for this job. Once
// `cancel` is set it returns early, with an error or part of a result
@(private)
load_diff :: proc(
	job: ^Diff_Job,
	cached: ^git.Repo = nil,
	cancel: ^bool = nil,
) -> (
	r: Diff_Result,
) {
	r.view, r.serial = job.view, job.serial
	r.status = .Error

	// The repository, opened again for another work tree
	own: git.Repo
	repo := cached != nil ? cached : &own
	defer if repo == &own do git.repo_close(&own)
	if repo.handle == nil || repo.info.workdir != job.workdir {
		found, problem := git.repo_open(repo, job.workdir)
		if !found {
			r.status = .Error
			r.problem = clone_or(problem, "the repository can't be opened")
			return
		}
	}

	// What each side shows; nothing more when the view shows it already
	left, right := sources(repo, job)
	r.signature = signature(repo, job, left, right)
	if known, ok := job.known.?; ok && known == r.signature {
		r.status = .Unchanged
		return
	}

	// Not read when one is too large, beyond whether it could show at all
	size := largest_version(repo, job, &r.signature)
	if size > DIFF_LARGE_BYTES && !job.large {
		r.status = starts_binary(repo, job, &r.signature) ? .Binary : .Too_Large
		r.size = size
		return
	}
	if load_canceled(cancel) do return

	// The two texts
	old_text, old_problem := read_side(repo, job, left, &r.left.bom)
	new_text: []u8
	new_problem: string
	if !load_canceled(cancel) {
		new_text, new_problem = read_side(repo, job, right, &r.right.bom)
	}
	if old_problem != "" || new_problem != "" {
		delete(old_text)
		delete(new_text)
		r.status = .Error
		r.problem = clone_or(old_problem != "" ? old_problem : new_problem, "")
		return
	}
	if right == .Work_Tree {
		// Of all its bytes, as a patch checks them
		r.right_size = len(new_text)
		r.right_hash = file_hash(new_text)
		new_text, r.right.bom = bom.strip(new_text)
	}
	if is_binary(old_text) || is_binary(new_text) {
		delete(old_text)
		delete(new_text)
		r.status = .Binary
		return
	}

	// Each side's document (the buffers take the texts)
	r.left.exists = r.signature.left_found
	r.right.exists = r.signature.right_found
	r.left.endings = diff.endings(old_text)
	r.right.endings = diff.endings(new_text)
	buffer.buffer_init(&r.left.buf, old_text)
	buffer.buffer_init(&r.right.buf, new_text)
	if load_canceled(cancel) do return

	// The diff, side by side
	hunks, old_lines, new_lines := diff.line_hunks(old_text, new_text)
	if job.area == .Staged && job.commit == nil && right != .Index {
		problem := staged_changes(repo, job, &r, old_text, new_text)
		if problem != "" {
			delete(hunks)
			diff_side_destroy(&r.left)
			diff_side_destroy(&r.right)
			r.status = .Error
			r.problem = clone_or(problem, "")
			return
		}

		delete(hunks)
		hunks = make([]diff.Line_Hunk, len(r.changes))
		for c, i in r.changes do hunks[i] = c.lines
	}
	r.rows = diff.rows_make(hunks, old_lines, new_lines)
	if load_canceled(cancel) do return

	// And their highlighting
	syntax.highlighter_open(&r.left.hl, &r.left.buf, job.path)
	syntax.highlighter_open(&r.right.hl, &r.right.buf, job.path)

	r.left_words, r.right_words = hunk_words(
		r.rows.hunks,
		&r.left.buf,
		&r.right.buf,
		cancel,
	)
	r.status = .Ready
	return
}


// The size of the largest version a diff reads, found without reading them
@(private = "file")
largest_version :: proc(repo: ^git.Repo, job: ^Diff_Job, s: ^Diff_Signature) -> int {
	size := 0
	if s.left_found do size = git.blob_size(repo, s.left_id)
	if s.staged_found do size = max(size, git.blob_size(repo, s.staged_id))

	#partial switch s.right {
	case .Index, .Commit:
		if s.right_found do size = max(size, git.blob_size(repo, s.right_id))
	case .Work_Tree:
		size = max(size, int(s.right_stamp.size))
	case .Editor:
		size = max(size, job.editor.?.length)
	}
	return size
}


// Whether a version a diff shows is binary, by its start: the file or the
// editor's text first, as git's may have to be read whole
@(private = "file")
starts_binary :: proc(repo: ^git.Repo, job: ^Diff_Job, s: ^Diff_Signature) -> bool {
	#partial switch s.right {
	case .Work_Tree:
		start, _ := read_file_shared(job.path, context.temp_allocator, BINARY_SNIFF)
		if is_binary(start) do return true
	case .Editor:
		snap := &job.editor.?
		count := min(snap.length, BINARY_SNIFF)
		start := buffer.snapshot_read_alloc(snap, 0, count, context.temp_allocator)
		if is_binary(start) do return true
	case .Index, .Commit:
		if s.right_found && blob_starts_binary(repo, s.right_id) {
			return true
		}
	}
	return s.left_found && blob_starts_binary(repo, s.left_id)
}


@(private = "file")
blob_starts_binary :: proc(repo: ^git.Repo, id: git.Oid) -> bool {
	return is_binary(git.blob_start(repo, id, BINARY_SNIFF, BINARY_SNIFF_MOST))
}


// The changes of a staged diff of the file (r.changes): HEAD's version to the
// file's text, each with what of it is staged. Returns what went wrong, if
// anything did
@(private = "file")
staged_changes :: proc(
	repo: ^git.Repo,
	job: ^Diff_Job,
	r: ^Diff_Result,
	head_text, text: []u8,
) -> string {
	staged: []u8
	if r.signature.staged_found {
		problem: string
		staged, _, _, problem = git.read_version(repo, job.rel, .Index, context.temp_allocator)
		if problem != "" do return problem
	}

	b: buffer.Buffer
	buffer.buffer_init(&b, slice.clone(staged))
	defer buffer.buffer_destroy(&b)
	r.changes = changes_between(&r.left.buf, &b, &r.right.buf, head_text, staged, text)
	return ""
}


// Where a diff view's sides come from: the staged version beside the work
// tree's (an open editor's text, if any) for changes, HEAD's beside the file for
// staged ones, so it can be edited there too, nothing beside the file for an
// untracked one, and HEAD's beside the file with its conflict markers for a
// conflict; a commit's: its parent's beside its own
@(private = "file")
sources :: proc(repo: ^git.Repo, job: ^Diff_Job) -> (left, right: Diff_Source) {
	if job.commit != nil do return .Before, .Commit

	work: Diff_Source = job.editor != nil ? .Editor : .Work_Tree
	switch job.area {
	case .Changes:   return .Index, work
	case .Staged:    return .Head, staged_beside_file(repo, job) ? work : .Index
	case .Untracked: return .None, work
	case .Conflicts: return .Head, work
	}
	return .None, work
}


// Whether a staged diff can show the file itself: it is there, and staged as
// more than its deletion. A link's or a folder's staged version isn't what is
// read at its path
@(private = "file")
staged_beside_file :: proc(repo: ^git.Repo, job: ^Diff_Job) -> bool {
	if job.editing && job.editor != nil {
		return true
	}

	_, staged := git.version_id(repo, job.rel, .Index)
	if !staged do return false

	if job.editor != nil do return true
	info, err := os.lstat(longpath.utf8(job.path), context.temp_allocator)
	return err == nil && info.type == .Regular
}


// What the sides would show, found without reading them
@(private = "file")
signature :: proc(repo: ^git.Repo, job: ^Diff_Job, left, right: Diff_Source) -> Diff_Signature {
	s := Diff_Signature{left = left, right = right}

	#partial switch left {
	case .Head:  s.left_id, s.left_found = git.version_id(repo, job.rel, .Head)
	case .Index: s.left_id, s.left_found = git.version_id(repo, job.rel, .Index)
	case .Before:
		s.left_id, s.left_found = git.commit_version_id(repo, before_path(job), job.commit.?, true)
	}

	#partial switch right {
	case .Commit:
		s.right_id, s.right_found = git.commit_version_id(repo, job.rel, job.commit.?, false)
	case .Index:
		s.right_id, s.right_found = git.version_id(repo, job.rel, .Index)
	case .Work_Tree:
		stamp, err := file_stamp(job.path)
		s.right_stamp, s.right_found = stamp, err != .Missing
	case .Editor:
		s.right_version = job.editor.?.version
		s.right_bom = job.bom
		s.right_found = true
	}

	// A staged diff of the file also depends on the version between them
	if job.area == .Staged && job.commit == nil && right != .Index {
		s.staged_id, s.staged_found = git.version_id(repo, job.rel, .Index)
	}
	return s
}


// A side's text, owned; empty when the version has no such file. Without its
// byte order mark, which `marked` takes, but for the file on disk: all its bytes
@(private = "file")
read_side :: proc(
	repo: ^git.Repo,
	job: ^Diff_Job,
	source: Diff_Source,
	marked: ^bool,
) -> (
	[]u8,
	string,
) {
	switch source {
	case .None:
		return nil, ""

	case .Head, .Index:
		version: git.Version = source == .Head ? .Head : .Index
		text, _, _, problem := git.read_version(repo, job.rel, version, marked = marked)
		return text, problem

	case .Work_Tree:
		text, err := read_file_shared(job.path)
		#partial switch err {
		case .None, .Missing: return text, ""
		case .Busy:           return nil, "the file is locked by another program"
		}
		return nil, "the file can't be read"

	case .Editor:
		snap := &job.editor.?
		marked^ = job.bom
		return buffer.snapshot_read_alloc(snap, 0, snap.length, context.allocator), ""

	case .Before, .Commit:
		parent := source == .Before
		rel := parent ? before_path(job) : job.rel
		id := job.commit.?
		text, _, _, problem := git.read_commit_version(repo, rel, id, parent, marked = marked)
		return text, problem
	}
	return nil, ""
}


// Where a commit's parent has the file: where it was, if the commit renamed it
@(private = "file")
before_path :: proc(job: ^Diff_Job) -> string {
	return job.from != "" ? job.from : job.rel
}


@(private)
is_binary :: proc(text: []u8) -> bool {
	return slice.contains(text[:min(len(text), BINARY_SNIFF)], 0)
}


// The words that changed in each pair of the hunks' lines, within the limits:
// the old text's (`base`) and the new one's (`now`)
hunk_words :: proc(
	hunks: []diff.Line_Hunk,
	base, now: ^buffer.Buffer,
	cancel: ^bool = nil,
) -> (
	old, new: []Word_Span,
) {
	old_words := make([dynamic]Word_Span)
	new_words := make([dynamic]Word_Span)
	pairs := 0

	pairing: for h in hunks {
		n := min(h.old_hi - h.old_lo, h.new_hi - h.new_lo)
		for i in 0 ..< n {
			pairs += 1
			if pairs > WORD_PAIRS_MAX || load_canceled(cancel) {
				break pairing
			}

			// Each pair's temp memory goes with it: with long lines it is tens of
			// KB, a GB over a file whose every line changed
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			old_line, new_line := h.old_lo + i, h.new_lo + i
			a := buffer_line(base, old_line)
			b := buffer_line(now, new_line)
			if len(a) > WORD_LINE_MAX || len(b) > WORD_LINE_MAX {
				continue
			}

			removed, added, ok := diff.words(a, b, context.temp_allocator)
			if !ok do continue
			for x in removed do append(&old_words, Word_Span{old_line, x[0], x[1]})
			for x in added do append(&new_words, Word_Span{new_line, x[0], x[1]})
		}
	}
	return old_words[:], new_words[:]
}


// A line of a buffer, without its line break (temp)
buffer_line :: proc(b: ^buffer.Buffer, line: int) -> string {
	start := buffer.line_start(b, line)
	end := buffer.line_end(b, line)
	return string(buffer.read_alloc(b, start, max(end, start)))
}


@(private = "file")
clone_or :: proc(s, fallback: string) -> string {
	return strings.clone(s != "" ? s : fallback)
}
