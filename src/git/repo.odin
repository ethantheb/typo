package git

// A repository through libgit2: what the worker thread and the diff view's
// loader do with it. Every procedure here blocks on the disk; a Repo belongs to
// the thread that opened it. File versions are read as they are checked out
// (smudged: with the work tree's line endings), so they compare with the files
// themselves, and text put in the index is cleaned first

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import lg "../../vendor/libgit2"
import "../bom"
import "../diff"
import "../trash"


Repo :: struct {
	handle: ^lg.Repository,
	info:   Repo_Info, // owned
}

// Short ids are this many hex digits, as git shows them
SHORT_ID :: 7


// libgit2's global state, counted: each user calls these in pairs. Any thread
library_init :: proc() {
	lg.libgit2_init()
}


library_shutdown :: proc() {
	lg.libgit2_shutdown()
}


// Opens the repository `folder` is in (it or a folder above it). Not found
// isn't a problem; anything else says what went wrong
repo_open :: proc(r: ^Repo, folder: string) -> (found: bool, problem: string) {
	repo_close(r)

	cfolder := strings.clone_to_cstring(folder, context.temp_allocator)
	code := lg.repository_open_ext(&r.handle, cfolder, 0, nil)
	switch code {
	case lg.OK:
	case lg.ENOTFOUND:
		return false, ""
	case lg.EOWNER:
		return false, "the repository belongs to another user (see git's safe.directory)"
	case:
		return false, last_error("the repository can't be opened")
	}

	// A bare repository has no work tree to show
	workdir := lg.repository_workdir(r.handle)
	if workdir == nil {
		repo_close(r)
		return false, ""
	}

	r.info = {
		workdir = native_path(string(workdir)),
		gitdir  = native_path(string(lg.repository_path(r.handle))),
		common  = native_path(string(lg.repository_commondir(r.handle))),
	}
	return true, ""
}


repo_close :: proc(r: ^Repo) {
	if r.handle != nil do lg.repository_free(r.handle)
	repo_info_destroy(&r.info)
	r^ = {}
}


// --- Status ------------------------------------------------------------------------

// Reads of a status before one is taken though HEAD moved while it was read
@(private = "file")
STATUS_READS :: 3

// Runs once a status has listed the files, before HEAD's names are read (tests:
// what another program does just then)
@(private, thread_local)
status_files_listed: proc(r: ^Repo)


// The repository's status: its files' changes, the branch, the upstream and
// how far apart they are. All of it is about one commit: a commit made while it
// is read would leave files listed as staged under a HEAD that has them, so it
// is read again then
read_status :: proc(r: ^Repo, generation: u64) -> (s: Status, problem: string) {
	for _ in 0 ..< STATUS_READS {
		delete(s.entries)
		s = {generation = generation}

		commit := head_commit(r)
		s.entries, problem = list_files(r)
		if problem != "" do return {}, problem
		if status_files_listed != nil do status_files_listed(r)

		read_head(r, &s)
		if head_commit(r) == commit do break
	}

	for e in s.entries do s.counts[e.area] += 1
	own_strings(&s)
	return s, ""
}


// The commit HEAD is at, zero before the first
@(private = "file")
head_commit :: proc(r: ^Repo) -> (id: lg.Oid) {
	head: ^lg.Reference
	if lg.repository_head(&head, r.handle) != lg.OK do return {}
	defer lg.reference_free(head)

	target := lg.reference_target(head)
	return target != nil ? target^ : {}
}


// The files that differ between HEAD, the index and the work tree, by area
// (their strings temp)
@(private = "file")
list_files :: proc(r: ^Repo) -> (files: []Entry, problem: string) {
	// Files hashed and found unchanged, their time before the index's second,
	// have their entry's stat refreshed in the index in memory, never written
	// (a program in the background shouldn't take the index's lock), so the
	// next status doesn't hash them again
	opts: lg.Status_Options
	lg.status_options_init(&opts, lg.STATUS_OPTIONS_VERSION)
	opts.show = .Index_And_Workdir
	opts.flags =
		lg.STATUS_OPT_INCLUDE_UNTRACKED |
		lg.STATUS_OPT_RECURSE_UNTRACKED_DIRS |
		lg.STATUS_OPT_RENAMES_HEAD_TO_INDEX |
		lg.STATUS_OPT_UPDATE_INDEX_IN_MEMORY
	when ODIN_OS == .Windows {
		opts.flags |= lg.STATUS_OPT_SORT_CASE_INSENSITIVELY
	}

	list: ^lg.Status_List
	if lg.status_list_new(&list, r.handle, &opts) != lg.OK {
		return {}, last_error("the status can't be read")
	}
	defer lg.status_list_free(list)

	count := int(lg.status_list_entrycount(list))
	entries := make([dynamic]Entry, 0, count)
	for i in 0 ..< count {
		add_entries(&entries, lg.status_byindex(list, c.size_t(i)))
	}

	// The changed files as they are now, which a discard goes on
	for &e in entries {
		if e.area != .Changes do continue
		e.seen.size, e.seen.modified = file_stamp(full_path(r.info.workdir, e.path))
	}

	// By area, keeping libgit2's order (by path) within each
	slice.stable_sort_by(entries[:], area_before)
	return entries[:], ""
}


// Moves the status's strings into its text
@(private = "file")
own_strings :: proc(s: ^Status) {
	total := len(s.branch) + len(s.head) + len(s.upstream) + len(s.upstream_head)
	for e in s.entries do total += len(e.path) + len(e.old_path)
	s.text = make([]u8, total)

	at := 0
	for &e in s.entries {
		move_into(s.text, &at, &e.path)
		move_into(s.text, &at, &e.old_path)
	}
	move_into(s.text, &at, &s.branch)
	move_into(s.text, &at, &s.head)
	move_into(s.text, &at, &s.upstream)
	move_into(s.text, &at, &s.upstream_head)
}


// Copies a string into `text` at `at`, which it then is a slice of
@(private = "file")
move_into :: proc(text: []u8, at: ^int, s: ^string) {
	n := copy(text[at^:], s^)
	s^ = string(text[at^:at^ + n])
	at^ += n
}


@(private = "file")
area_before :: proc(a, b: Entry) -> bool {
	return a.area < b.area
}


// The entries one file's status makes: conflicted, or staged and changed (both
// at once), or untracked
@(private = "file")
add_entries :: proc(out: ^[dynamic]Entry, se: ^lg.Status_Entry) {
	flags := se.status
	head := se.head_to_index
	work := se.index_to_workdir

	if .Conflicted in flags {
		delta := work != nil ? work : head
		append(out, Entry{path = delta_path(delta), area = .Conflicts, kind = .Conflicted})
		return
	}

	// HEAD to the index
	staged := lg.Status_Flags{
		.Index_New,
		.Index_Modified,
		.Index_Deleted,
		.Index_Renamed,
		.Index_Typechange,
	}
	if flags & staged != {} && head != nil {
		e := Entry{path = delta_path(head), area = .Staged}
		switch {
		case .Index_New in flags:     e.kind = .Added
		case .Index_Deleted in flags: e.kind = .Deleted
		case .Index_Renamed in flags:
			e.kind = .Renamed
			e.old_path = strings.clone(string(head.old_file.path), context.temp_allocator)
		case .Index_Typechange in flags: e.kind = .Typechange
		case:                            e.kind = .Modified
		}
		append(out, e)
	}

	// The index to the work tree
	if .Wt_New in flags && work != nil {
		append(out, Entry{path = delta_path(work), area = .Untracked, kind = .Untracked})
		return
	}
	changed := lg.Status_Flags{.Wt_Modified, .Wt_Deleted, .Wt_Typechange, .Wt_Renamed}
	if flags & changed != {} && work != nil {
		e := Entry{path = delta_path(work), area = .Changes}
		e.seen.staged = work.old_file.id
		switch {
		case .Wt_Deleted in flags:    e.kind = .Deleted
		case .Wt_Typechange in flags: e.kind = .Typechange
		case:                         e.kind = .Modified
		}
		append(out, e)
	}
}


// The path a change is about: the new file's, or the old one's if it is gone
// (temp)
@(private = "file")
delta_path :: proc(d: ^lg.Diff_Delta) -> string {
	path := d.new_file.path != nil ? d.new_file.path : d.old_file.path
	return strings.clone(string(path), context.temp_allocator)
}


// HEAD's branch and short id, the operation under way, and the upstream with
// how far ahead and behind the branch is (strings temp)
@(private = "file")
read_head :: proc(r: ^Repo, s: ^Status) {
	allocator := context.temp_allocator

	switch lg.repository_state(r.handle) {
	case .Merge:                                   s.operation = .Merging
	case .Rebase, .Rebase_Interactive, .Rebase_Merge,
	     .Apply_Mailbox, .Apply_Mailbox_Or_Rebase: s.operation = .Rebasing
	case .Cherrypick, .Cherrypick_Sequence:        s.operation = .Cherry_Picking
	case .Revert, .Revert_Sequence:                s.operation = .Reverting
	case .Bisect:                                  s.operation = .Bisecting
	case .None:
	}

	head: ^lg.Reference
	code := lg.repository_head(&head, r.handle)
	if code == lg.EUNBORNBRANCH || code == lg.ENOTFOUND {
		s.unborn = true
		s.branch = unborn_branch(r, allocator)
		return
	}
	if code != lg.OK do return
	defer lg.reference_free(head)

	if target := lg.reference_target(head); target != nil {
		s.head = short_id(target^, allocator)
	}
	if lg.repository_head_detached(r.handle) == 1 do return
	s.branch = strings.clone(string(lg.reference_shorthand(head)), allocator)

	// The upstream, if the branch has one
	upstream: ^lg.Reference
	if lg.branch_upstream(&upstream, head) != lg.OK do return
	defer lg.reference_free(upstream)
	s.upstream = strings.clone(string(lg.reference_shorthand(upstream)), allocator)

	local, remote := lg.reference_target(head), lg.reference_target(upstream)
	if remote != nil {
		s.upstream_head = short_id(remote^, allocator)
	}
	if local != nil && remote != nil {
		ahead, behind: c.size_t
		if lg.graph_ahead_behind(&ahead, &behind, r.handle, local, remote) == lg.OK {
			s.ahead, s.behind = int(ahead), int(behind)
		}
	}
}


// The branch and its upstream, whose refs the worker's poll looks at; "" for
// what there isn't (temp)
@(private)
branch_names :: proc(r: ^Repo) -> (branch, upstream: string) {
	head: ^lg.Reference
	code := lg.repository_head(&head, r.handle)
	if code == lg.EUNBORNBRANCH || code == lg.ENOTFOUND {
		return unborn_branch(r, context.temp_allocator), ""
	}
	if code != lg.OK do return "", ""
	defer lg.reference_free(head)

	if lg.repository_head_detached(r.handle) == 1 do return "", ""
	branch = strings.clone(string(lg.reference_shorthand(head)), context.temp_allocator)

	ref: ^lg.Reference
	if lg.branch_upstream(&ref, head) != lg.OK do return branch, ""
	defer lg.reference_free(ref)
	upstream = strings.clone(string(lg.reference_shorthand(ref)), context.temp_allocator)
	return branch, upstream
}


// The branch HEAD names before its first commit
@(private = "file")
unborn_branch :: proc(r: ^Repo, allocator := context.allocator) -> string {
	head: ^lg.Reference
	if lg.reference_lookup(&head, r.handle, "HEAD") != lg.OK do return ""
	defer lg.reference_free(head)

	target := lg.reference_symbolic_target(head)
	if target == nil do return ""
	name := strings.trim_prefix(string(target), "refs/heads/")
	return strings.clone(name, allocator)
}


short_id :: proc(id: lg.Oid, allocator := context.allocator) -> string {
	hex := "0123456789abcdef"

	out := make([]u8, SHORT_ID, allocator)
	for i in 0 ..< SHORT_ID {
		b := id.id[i / 2]
		nibble := i % 2 == 0 ? b >> 4 : b & 0xf
		out[i] = hex[nibble]
	}
	return string(out)
}


// --- Reading versions --------------------------------------------------------------

// A file's text in HEAD or the index, as it is checked out but for its byte
// order mark (`marked` takes whether it had one), in `allocator`, with the
// blob's id. Not found when the version has no such file
read_version :: proc(
	r: ^Repo,
	rel: string,
	version: Version,
	allocator := context.allocator,
	marked: ^bool = nil,
) -> (
	data: []u8,
	id: lg.Oid,
	found: bool,
	problem: string,
) {
	in_version: bool
	id, in_version = version_id(r, rel, version)
	if !in_version do return

	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	data, problem = unmarked_text(r, &id, crel, allocator, marked)
	return data, id, problem == "", problem
}


// How large a blob is as stored, from its header, without reading it; 0 for
// one that can't be found (reading it says why)
blob_size :: proc(r: ^Repo, id: Oid) -> int {
	odb: ^lg.Odb
	if lg.repository_odb(&odb, r.handle) != lg.OK do return 0
	defer lg.odb_free(odb)

	id := id
	size: c.size_t
	type: c.int
	if lg.odb_read_header(&size, &type, odb, &id) != lg.OK do return 0
	return int(size)
}


// The first bytes of a blob as stored, up to `count` (temp). A loose object is
// read only that far; libgit2 reads a packed one whole, so one over `most`
// isn't read, and gives none
blob_start :: proc(r: ^Repo, id: Oid, count, most: int) -> []u8 {
	odb: ^lg.Odb
	if lg.repository_odb(&odb, r.handle) != lg.OK do return nil
	defer lg.odb_free(odb)

	id := id
	stream: ^lg.Odb_Stream
	size: c.size_t
	type: c.int
	if lg.odb_open_rstream(&stream, &size, &type, odb, &id) == lg.OK {
		defer lg.odb_stream_free(stream)

		start := make([]u8, min(count, int(size)), context.temp_allocator)
		n := 0
		for n < len(start) {
			rest := start[n:]
			got := lg.odb_stream_read(stream, raw_data(rest), c.size_t(len(rest)))
			if got <= 0 do break
			n += int(got)
		}
		return start[:n]
	}

	if blob_size(r, id) > most do return nil
	blob: ^lg.Blob
	if lg.blob_lookup(&blob, r.handle, &id) != lg.OK do return nil
	defer lg.blob_free(blob)

	data := ([^]u8)(lg.blob_rawcontent(blob))[:int(lg.blob_rawsize(blob))]
	return slice.clone(data[:min(count, len(data))], context.temp_allocator)
}


// A blob's text as it is checked out, without its byte order mark (`marked`
// takes whether it had one)
@(private)
unmarked_text :: proc(
	r: ^Repo,
	id: ^lg.Oid,
	path: cstring,
	allocator: runtime.Allocator,
	marked: ^bool,
) -> (
	text: []u8,
	problem: string,
) {
	text, problem = blob_text(r, id, path, allocator)

	had: bool
	text, had = bom.strip(text)
	if marked != nil do marked^ = had
	return text, problem
}


// The id of a file's blob in HEAD or the index, without reading it. Not found
// when the version has no such file
version_id :: proc(r: ^Repo, rel: string, version: Version) -> (id: lg.Oid, found: bool) {
	crel := strings.clone_to_cstring(rel, context.temp_allocator)

	switch version {
	case .Index:
		index: ^lg.Index
		if lg.repository_index(&index, r.handle) != lg.OK do return
		defer lg.index_free(index)
		lg.index_read(index, 0)

		entry := lg.index_get_bypath(index, crel, 0)
		if entry == nil do return
		return entry.id, true

	case .Head:
		tree: ^lg.Object
		if lg.revparse_single(&tree, r.handle, "HEAD^{tree}") != lg.OK do return
		defer lg.object_free(tree)

		te: ^lg.Tree_Entry
		if lg.tree_entry_bypath(&te, (^lg.Tree)(tree), crel) != lg.OK do return
		defer lg.tree_entry_free(te)
		return lg.tree_entry_id(te)^, true
	}
	return
}


// A blob's text as checked out to `path`
@(private)
blob_text :: proc(
	r: ^Repo,
	id: ^lg.Oid,
	path: cstring,
	allocator := context.allocator,
) -> (
	text: []u8,
	problem: string,
) {
	blob: ^lg.Blob
	if lg.blob_lookup(&blob, r.handle, id) != lg.OK {
		return nil, last_error("the file's version can't be read")
	}
	defer lg.blob_free(blob)

	opts: lg.Blob_Filter_Options
	lg.blob_filter_options_init(&opts, lg.BLOB_FILTER_OPTIONS_VERSION)
	opts.flags = lg.BLOB_FILTER_CHECK_FOR_BINARY

	out: lg.Buf
	if lg.blob_filter(&out, blob, path, &opts) != lg.OK {
		return nil, last_error("the file's version can't be read")
	}
	defer lg.buf_dispose(&out)

	return slice.clone(out.ptr[:out.size], allocator), ""
}


// --- Changing the index and the work tree ------------------------------------------

// Tries at a change of the index when another program's write overtakes it:
// typo's write is refused (libgit2's patch) and the change made again on what
// that program wrote
INDEX_TRIES :: 3

// Runs between a change of the index and its write, on this thread (tests:
// another program's write in between)
@(private, thread_local)
before_index_write: proc(r: ^Repo)

// Lines a problem names files on, one per reason (libgit2's words may name the
// file, making a reason of each); past them the rest are counted
KEPT_LINES :: 8

// What a change of the index did to its files
@(private = "file")
Index_Change :: struct {
	tried:   int,
	failed:  int,
	kept:    [dynamic]Kept,  // temp; the files that failed, by why
	notes:   [dynamic]string, // temp; lines on files the change took only in part
	refused: string,          // temp; why nothing was changed, if so
}

// Files a change didn't take, for one reason
@(private = "file")
Kept :: struct {
	first: string, // temp
	count: int,
	why:   string, // temp; "" when libgit2 gave none
}


// Changes the index with `edit` and writes it, if any file took the change,
// and says which files couldn't be `done`. Every change of the index goes
// through here: libgit2 writes the whole index it has in memory, which is as
// old as the last status, so it is read first if its file changed since (a
// `git add` or a commit in a terminal is kept; while it didn't, so is the stat
// a status refreshed in memory). A write by another program after that read is
// found under the index's lock, and the change is made again on what it wrote.
// On any failure the index is read again, so what is in memory (which the next
// status reads) is what is on disk. `took` counts the files the index written
// has the change of
@(private = "file")
change_index :: proc(
	r: ^Repo,
	data: $T,
	edit: proc(r: ^Repo, index: ^lg.Index, data: T) -> Index_Change,
	done: string,
) -> (
	problem: string,
	took: int,
) {
	index: ^lg.Index
	if lg.repository_index(&index, r.handle) != lg.OK {
		return last_error("the index can't be read"), 0
	}
	defer lg.index_free(index)

	for try in 1 ..= INDEX_TRIES {
		// From its file if that changed; in full after a write was refused
		force: c.int = try > 1 ? 1 : 0
		if lg.index_read(index, force) != lg.OK {
			problem = last_error("the index can't be read")
			break
		}

		change := edit(r, index, data)
		written: c.int = lg.OK
		if change.refused == "" && change.failed < change.tried {
			if before_index_write != nil do before_index_write(r)
			written = lg.index_write(index)
		}
		// Another program wrote it after it was read: again on what it wrote
		if written == lg.EMODIFIED && try < INDEX_TRIES {
			continue
		}

		if written != lg.OK {
			problem = last_error("the index can't be written")
		} else {
			problem = change_problem(change, done)
			took = change.tried - change.failed
		}
		break
	}

	if problem != "" do lg.index_read(index, 1)
	return
}


// Counts a file tried, keeping it with libgit2's words if it failed
@(private = "file")
change_tried :: proc(change: ^Index_Change, rel: string, code: c.int) {
	change.tried += 1
	if code == lg.OK do return
	change_kept(change, rel, last_error(""))
}


// Counts a file the change didn't take, with the others kept for that reason
@(private = "file")
change_kept :: proc(change: ^Index_Change, rel, why: string) {
	change.failed += 1
	for &k in change.kept {
		if k.why == why {
			k.count += 1
			return
		}
	}

	if change.kept == nil do change.kept = make([dynamic]Kept, context.temp_allocator)
	append(&change.kept, Kept{first = rel, count = 1, why = why})
}


// What a change that didn't take says: why it was refused, or which files
// couldn't be `done`, a line for each reason. "" when every file took it
@(private = "file")
change_problem :: proc(change: Index_Change, done: string) -> string {
	if change.refused != "" do return change.refused

	lines := make([dynamic]string, context.temp_allocator)
	rest := 0
	for k, i in change.kept {
		if i >= KEPT_LINES {
			rest += k.count
			continue
		}

		name := k.first
		if k.count > 1 do name = fmt.tprintf("%s and %d more", k.first, k.count - 1)
		line := fmt.tprintf("%s can't be %s", name, done)
		if k.why != "" do line = fmt.tprintf("%s (%s)", line, k.why)
		append(&lines, line)
	}
	if rest > 0 {
		append(&lines, fmt.tprintf("%d more files can't be %s", rest, done))
	}
	append(&lines, ..change.notes[:])
	return strings.join(lines[:], "\n", context.temp_allocator)
}


// Stages files: their work tree versions go in the index (a file gone from the
// work tree leaves it). Staging a conflicted file marks it resolved. Files that
// can't be staged (a repository of its own inside the work tree) are left and
// named; the rest are staged
stage :: proc(r: ^Repo, paths: []string) -> string {
	problem, _ := change_index(r, paths, stage_into, "staged")
	return problem
}


@(private = "file")
stage_into :: proc(r: ^Repo, index: ^lg.Index, paths: []string) -> (change: Index_Change) {
	for rel in paths {
		crel := strings.clone_to_cstring(rel, context.temp_allocator)
		full := full_path(r.info.workdir, rel)

		code: c.int
		if os.exists(full) {
			code = lg.index_add_bypath(index, crel)
		} else {
			code = lg.index_remove_bypath(index, crel)
		}
		change_tried(&change, rel, code)
	}
	return
}


// Unstages files: the index takes HEAD's version of each again, or drops a
// file HEAD hasn't. Files that can't be unstaged are left and named
unstage :: proc(r: ^Repo, paths: []string) -> string {
	problem, _ := change_index(r, paths, unstage_from, "unstaged")
	return problem
}


@(private = "file")
unstage_from :: proc(r: ^Repo, index: ^lg.Index, paths: []string) -> (change: Index_Change) {
	tree: ^lg.Object
	if lg.revparse_single(&tree, r.handle, "HEAD^{tree}") != lg.OK {
		tree = nil // no commit yet: every file leaves the index
	}
	defer if tree != nil do lg.object_free(tree)

	for rel in paths {
		crel := strings.clone_to_cstring(rel, context.temp_allocator)

		te: ^lg.Tree_Entry
		in_head := tree != nil && lg.tree_entry_bypath(&te, (^lg.Tree)(tree), crel) == lg.OK
		code: c.int
		if in_head {
			entry := lg.Index_Entry {
				mode = u32(lg.tree_entry_filemode(te)),
				id   = lg.tree_entry_id(te)^,
				path = crel,
			}
			lg.tree_entry_free(te)
			code = lg.index_add(index, &entry)
		} else {
			code = lg.index_remove_bypath(index, crel)
		}
		change_tried(&change, rel, code)
	}
	return
}


// Discards files' changes in the work tree: each is checked out from the
// index, whose entries then have the files' new stat. Only files still as the
// user was asked about them (`seen`, from a status) are; one staged or removed
// from the index meanwhile (a checkout of a file gone from the index deletes
// it), changed on disk meanwhile, a folder now, or under a file or a link where
// its folder was (a checkout deletes the folder's files or the file, or writes
// through the link) is kept and named, and so is a submodule. A new file (git
// add -N: its staged version is empty) goes to the trash first. Nothing is
// discarded while the index is locked. `discarded`: some file was
discard :: proc(r: ^Repo, paths: []string, seen: []Seen) -> (problem: string, discarded: bool) {
	if len(paths) == 0 do return "", false
	assert(len(seen) == len(paths))

	// The lock checked before anything is checked out, not at the write
	if os.exists(in_folder(r.info.gitdir, "index.lock")) {
		locked := "the index is locked (index.lock: another program is at work in the " +
			"repository, or one stopped halfway), so nothing was discarded"
		return locked, false
	}

	files := Discarding {
		paths = paths,
		seen  = seen,
		done  = make([]bool, len(paths), context.temp_allocator),
	}
	took: int
	problem, took = change_index(r, files, checkout_from, "discarded")
	return problem, took > 0
}


@(private = "file")
Discarding :: struct {
	paths: []string,
	seen:  []Seen,
	done:  []bool, // temp; checked out by an earlier try, whose write was refused
}


// Checks out from `index`, as change_index read it, the files still as they
// were asked about, leaving the write to change_index (libgit2 would write the
// index it has in memory)
@(private = "file")
checkout_from :: proc(r: ^Repo, index: ^lg.Index, files: Discarding) -> (change: Index_Change) {
	cpaths := make([dynamic]cstring, context.temp_allocator)
	chosen := make([dynamic]int, context.temp_allocator)
	for rel, i in files.paths {
		change.tried += 1
		crel := strings.clone_to_cstring(rel, context.temp_allocator)
		entry := lg.index_get_bypath(index, crel, 0)
		why := staged_refuses(entry, files.seen[i])

		switch {
		case why != "" && files.done[i]:
			// Checked out by an earlier try: the work tree has what was asked,
			// the index what the program that overtook its write staged
			change.failed += 1
			if change.notes == nil do change.notes = make([dynamic]string, context.temp_allocator)
			note := fmt.tprintf(
				"%s's changes were discarded, but its staged version changed meanwhile, " +
				"which was kept",
				rel,
			)
			append(&change.notes, note)
			continue

		case why != "":
			change_kept(&change, rel, why)
			continue

		case !files.done[i]:
			why = work_tree_refuses(r, rel, files.seen[i])
			if why == "" do why = trash_new_file(r, rel, entry, files.seen[i])
			if why != "" {
				change_kept(&change, rel, why)
				continue
			}
		}

		append(&cpaths, crel)
		append(&chosen, i)
	}
	if len(cpaths) == 0 do return

	opts: lg.Checkout_Options
	lg.checkout_options_init(&opts, lg.CHECKOUT_OPTIONS_VERSION)
	opts.checkout_strategy =
		lg.CHECKOUT_FORCE | lg.CHECKOUT_DISABLE_PATHSPEC_MATCH | lg.CHECKOUT_DONT_WRITE_INDEX
	opts.paths = {raw_data(cpaths), c.size_t(len(cpaths))}

	if lg.checkout_index(r.handle, index, &opts) != lg.OK {
		change.refused = last_error("the changes can't be discarded")
		return
	}
	for i in chosen do files.done[i] = true
	return
}


// Why a file's entry in the index stops its discard, or ""
@(private = "file")
staged_refuses :: proc(entry: ^lg.Index_Entry, seen: Seen) -> string {
	switch {
	case entry == nil:
		return "it was removed from the index meanwhile"
	case entry.mode == lg.FILEMODE_COMMIT:
		return "it is a submodule, which typo doesn't check out"
	case entry.id != seen.staged:
		return "its staged version changed meanwhile"
	}
	return ""
}


// Why the work tree stops a file's discard, or "": a checkout writes through a
// link on the file's way, deletes a file where its folder was or a folder
// where it was, and overwrites what was written after the status
@(private = "file")
work_tree_refuses :: proc(r: ^Repo, rel: string, seen: Seen) -> string {
	// The folders on its way
	for i in 0 ..< len(rel) {
		if rel[i] != '/' do continue

		folder := full_path(r.info.workdir, rel[:i])
		info, err := os.lstat(folder, context.temp_allocator)
		if err != nil do break // none from here: the checkout makes them

		if is_link(folder) {
			return "a folder on its way is a link, which discarding would write through"
		}
		if info.type != .Directory {
			return "a file is where its folder was, which discarding would delete"
		}
	}

	full := full_path(r.info.workdir, rel)
	if os.is_directory(full) {
		return "it is a folder now, which discarding would delete"
	}
	size, modified := file_stamp(full)
	if size != seen.size || !same_time(modified, seen.modified) {
		return "it changed on disk meanwhile"
	}
	return ""
}


// A new file (added with git add -N, its staged version empty) goes to the
// trash before a checkout empties it; why it can't, or ""
@(private = "file")
trash_new_file :: proc(r: ^Repo, rel: string, entry: ^lg.Index_Entry, seen: Seen) -> string {
	is_new := entry.flags_extended & lg.INDEX_ENTRY_INTENT_TO_ADD != 0
	if !is_new || seen.size <= 0 {
		return ""
	}

	full := full_path(r.info.workdir, rel)
	moved := trash_for_tests != nil ? trash_for_tests(full) : trash.move(full)
	if moved != .Done {
		return "it is new and can't be moved to the trash first"
	}
	return ""
}


// Stands in for the system's trash, on this thread (tests)
@(private, thread_local)
trash_for_tests: proc(path: string) -> trash.Result


// A file's size and modification time (nanoseconds since the epoch), or -1 and
// 0 without one
@(private = "file")
file_stamp :: proc(path: string) -> (size, modified: i64) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return -1, 0
	return info.size, time.to_unix_nanoseconds(info.modification_time)
}


// Whether two modification times are the same at the coarser of their
// resolutions: a synced drive keeping milliseconds (Google Drive) moves a
// file's time to its millisecond, as libgit2's patch compares them
@(private = "file")
same_time :: proc(a, b: i64) -> bool {
	MS :: 1_000_000
	if a % MS == 0 || b % MS == 0 {
		return a / MS == b / MS
	}
	return a == b
}


// Moves untracked files to the trash (or deletes them for good), and removes
// the folders they leave empty. A file that can't go to the trash stays, and
// says so; so does one staged elsewhere meanwhile
delete_untracked :: proc(r: ^Repo, paths: []string, to_trash: bool) -> string {
	index: ^lg.Index
	if lg.repository_index(&index, r.handle) != lg.OK {
		return last_error("the index can't be read")
	}
	defer lg.index_free(index)
	if lg.index_read(index, 0) != lg.OK {
		return last_error("the index can't be read")
	}

	kept: Index_Change
	for rel in paths {
		// Staged elsewhere since the status that listed it
		kept.tried += 1
		if in_index(index, rel) {
			change_kept(&kept, rel, "it was staged meanwhile")
			continue
		}

		full := full_path(r.info.workdir, rel)
		if problem := remove_file(full, rel, to_trash); problem != "" {
			return problem
		}

		// Folders left empty, up to the work tree
		dir := parent_folder(full)
		for len(dir) > len(r.info.workdir) {
			if os.remove(dir) != nil do break
			dir = parent_folder(dir)
		}
	}
	return change_problem(kept, "deleted")
}


// Whether the index has a file, at any stage
@(private = "file")
in_index :: proc(index: ^lg.Index, rel: string) -> bool {
	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	for stage in 0 ..= 3 {
		if lg.index_get_bypath(index, crel, c.int(stage)) != nil do return true
	}
	return false
}


// Why a file couldn't be removed, or ""
@(private = "file")
remove_file :: proc(full, rel: string, to_trash: bool) -> string {
	if !to_trash {
		if err := os.remove(full); err != nil {
			return fmt.tprintf("%s can't be deleted (%s)", rel, os.error_string(err))
		}
		return ""
	}

	switch trash.move(full) {
	case .Done:
	case .Not_Recyclable:
		return fmt.tprintf("%s can't be moved to the trash here, so it was kept", rel)
	case .Failed:
		return fmt.tprintf("%s can't be moved to the trash", rel)
	}
	return ""
}


@(private = "file")
parent_folder :: proc(path: string) -> string {
	i := len(path) - 1
	for i > 0 && !is_separator(path[i]) {
		i -= 1
	}
	return path[:max(i, 0)]
}


// Replaces bytes [lo, hi) of a file's staged text (as checked out) with
// `text`: staging or unstaging a hunk. Refused if the staged version isn't
// `base` anymore, as the offsets are in it (after its byte order mark, which
// stays as it is). The lines put in take the staged text's line endings
// (diff.with_endings), as the diff doesn't count them
splice_index :: proc(r: ^Repo, rel: string, base: lg.Oid, lo, hi: int, text: []u8) -> string {
	splice := Splice_Index{path = rel, base = base, lo = lo, hi = hi, text = text}
	problem, _ := change_index(r, splice, splice_into, "staged")
	return problem
}


@(private = "file")
splice_into :: proc(r: ^Repo, index: ^lg.Index, splice: Splice_Index) -> (change: Index_Change) {
	rel := splice.path
	lo, hi := splice.lo, splice.hi

	// The staged version, unchanged since the diff was made
	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	found := lg.index_get_bypath(index, crel, 0)
	if found == nil || found.id != splice.base {
		change.refused = fmt.tprintf("%s changed in the index meanwhile", rel)
		return
	}

	// Without the file's stat, as git apply --cached leaves an entry: the old
	// entry's would match the file while its text doesn't, hiding the change
	entry := lg.Index_Entry {
		mode = found.mode,
		id   = found.id,
		path = crel,
	}

	staged, problem := blob_text(r, &entry.id, crel, context.temp_allocator)
	if problem != "" {
		change.refused = problem
		return
	}
	marked: bool
	staged, marked = bom.strip(staged)
	if lo < 0 || hi > len(staged) || lo > hi {
		change.refused = fmt.tprintf("%s changed in the index meanwhile", rel)
		return
	}

	// The new text, cleaned as git add would
	text := diff.with_endings(splice.text, diff.endings(staged), context.temp_allocator)
	spliced := make([dynamic]u8, 0, len(staged) - (hi - lo) + len(text), context.temp_allocator)
	append(&spliced, ..bom.prefix(marked))
	append(&spliced, ..staged[:lo])
	append(&spliced, ..text)
	append(&spliced, ..staged[hi:])

	clean, clean_problem := cleaned(r, crel, spliced[:])
	if clean_problem != "" {
		change.refused = clean_problem
		return
	}

	code := lg.index_add_from_buffer(index, &entry, raw_data(clean), c.size_t(len(clean)))
	change_tried(&change, rel, code)
	return
}


// Text as git stores it for `path` (line endings and other filters undone),
// in the temp allocator
@(private = "file")
cleaned :: proc(r: ^Repo, path: cstring, text: []u8) -> ([]u8, string) {
	filters: ^lg.Filter_List
	if lg.filter_list_load(&filters, r.handle, nil, path, .To_Odb, 0) != lg.OK {
		return nil, last_error("the file's filters can't be loaded")
	}
	if filters == nil do return text, "" // no filter applies
	defer lg.filter_list_free(filters)

	out: lg.Buf
	applied := lg.filter_list_apply_to_buffer(&out, filters, raw_data(text), c.size_t(len(text)))
	if applied != lg.OK {
		return nil, last_error("the file's filters failed")
	}
	defer lg.buf_dispose(&out)
	return slice.clone(out.ptr[:out.size], context.temp_allocator), ""
}


// --- Following the repository ------------------------------------------------------

// The files whose change means the status may have: the index, HEAD, the
// refs (packed and loose) of the branch and of the upstream, and what a merge
// or fetch leaves (temp)
watched_files :: proc(r: ^Repo, branch, upstream: string) -> []string {
	files := make([dynamic]string, context.temp_allocator)

	gitdir, common := r.info.gitdir, r.info.common
	append(&files, in_folder(gitdir, "index"))
	append(&files, in_folder(gitdir, "HEAD"))
	append(&files, in_folder(gitdir, "MERGE_HEAD"))
	append(&files, in_folder(gitdir, "rebase-merge"))
	append(&files, in_folder(common, "packed-refs"))
	append(&files, in_folder(common, "FETCH_HEAD"))
	if branch != "" {
		append(&files, in_folder(common, "refs/heads/", branch))
	}
	if upstream != "" {
		append(&files, in_folder(common, "refs/remotes/", upstream))
	}
	return files[:]
}


// A path in a folder, from parts joined as they are (temp)
@(private = "file")
in_folder :: proc(dir: string, parts: ..string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, dir)
	strings.write_byte(&sb, '/')
	for part in parts do strings.write_string(&sb, part)
	return native_path(strings.to_string(sb), context.temp_allocator)
}
