package git

// Commit history, read with libgit2 on the worker's thread: the branch's
// commits newest first (read_log), what one changed (read_commit), and a
// file's text in a commit or its parent, for the diff view

import "core:mem/virtual"
import "core:strings"

import lg "../../vendor/libgit2"


// Commits read at most
LOG_LIMIT :: 500

Commit_Info :: struct {
	id:       Oid,
	short:    string,
	summary:  string, // the message's first paragraph, on one line
	message:  string, // all of it
	author:   string,
	time:     i64,    // seconds since the epoch
	unpushed: bool,   // the branch's upstream doesn't have it
}

// The branch's commits newest first, with where its upstream is among them.
// Its strings and list live in `arena`
Log :: struct {
	commits:     []Commit_Info,
	upstream:    string, // the branch's upstream, e.g. "origin/main", or ""
	upstream_at: int,    // the upstream's commit in the list, -1 if not in it
	arena:       virtual.Arena,
}

Commit_File :: struct {
	path:     string,
	old_path: string, // where a rename came from, else ""
	kind:     Kind,
}

// What a commit changed, against its first parent (or nothing, for the first
// commit). Its strings and list live in `arena`
Commit_Detail :: struct {
	id:      Oid,
	message: string,
	files:   []Commit_File,
	failed:  bool, // it couldn't be read (the worker says why with Op_Failed)
	arena:   virtual.Arena,
}


// The commits HEAD reaches, newest first, up to `limit`, those the upstream
// doesn't have marked. By time only: a topological order would walk the whole
// history before the first commit. None before the first commit
read_log :: proc(r: ^Repo, limit: int) -> (log: Log, problem: string) {
	a := virtual.arena_allocator(&log.arena)
	log.upstream_at = -1

	walk: ^lg.Revwalk
	if lg.revwalk_new(&walk, r.handle) != lg.OK {
		return log, last_error("the history can't be read")
	}
	defer lg.revwalk_free(walk)
	lg.revwalk_sorting(walk, lg.SORT_TIME)
	if lg.revwalk_push_head(walk) != lg.OK do return

	// Each commit's id, summary, author and time, and its parents
	commits := make([dynamic]Commit_Info, 0, 64, a)
	parents := make([dynamic][]Oid, 0, 64, context.temp_allocator)
	id: lg.Oid
	for len(commits) < limit && lg.revwalk_next(&id, walk) == lg.OK {
		c: ^lg.Commit
		if lg.commit_lookup(&c, r.handle, &id) != lg.OK do continue
		defer lg.commit_free(c)

		info := Commit_Info {
			id      = id,
			short   = short_id(id, a),
			summary = strings.clone(string(lg.commit_summary(c)), a),
			message = strings.clone(strings.trim_space(string(lg.commit_message(c))), a),
			time    = lg.commit_time(c),
		}
		if author := lg.commit_author(c); author != nil {
			info.author = strings.clone(string(author.name), a)
		}
		append(&commits, info)
		append(&parents, parent_ids(c))
	}
	log.commits = commits[:]

	order_ties(log.commits, parents[:])
	mark_unpushed(r, &log)
	return
}


// A commit's parents' ids (temp)
@(private = "file")
parent_ids :: proc(c: ^lg.Commit) -> []Oid {
	ids := make([]Oid, lg.commit_parentcount(c), context.temp_allocator)
	for &id, i in ids {
		p := lg.commit_parent_id(c, u32(i))
		if p != nil do id = p^
	}
	return ids
}


// Commits made within the same second come from a walk by time in any order:
// each run of them is put children first, as git log shows them. `parents`
// are each commit's
@(private = "file")
order_ties :: proc(commits: []Commit_Info, parents: [][]Oid) {
	lo := 0
	for lo < len(commits) {
		hi := lo + 1
		for hi < len(commits) && commits[hi].time == commits[lo].time {
			hi += 1
		}
		if hi - lo > 1 do order_run(commits[lo:hi], parents[lo:hi])
		lo = hi
	}
}


// Orders commits of the same time so that none comes after one of its
// parents, keeping the walk's order otherwise
@(private = "file")
order_run :: proc(run: []Commit_Info, parents: [][]Oid) {
	// How many commits of the run each one is a parent of
	children := make([]int, len(run), context.temp_allocator)
	for ids in parents {
		count_parents(run, ids, children, 1)
	}

	// Each time, the first commit left that none left has as a parent (or the
	// first left, should every one be)
	sorted := make([]Commit_Info, len(run), context.temp_allocator)
	taken := make([]bool, len(run), context.temp_allocator)
	for &out in sorted {
		next := -1
		for j in 0 ..< len(run) {
			if taken[j] || (children[j] > 0 && next >= 0) {
				continue
			}
			next = j
			if children[j] == 0 do break
		}

		taken[next] = true
		out = run[next]
		count_parents(run, parents[next], children, -1)
	}
	copy(run, sorted)
}


// Adds `delta` to the count of each commit of the run that is one of `ids`
@(private = "file")
count_parents :: proc(run: []Commit_Info, ids: []Oid, counts: []int, delta: int) {
	for id in ids {
		for c, j in run {
			if c.id == id do counts[j] += delta
		}
	}
}


// Marks the log's commits the branch's upstream doesn't have, and finds the
// upstream's own commit among them. Nothing without an upstream (a detached
// HEAD has none)
@(private = "file")
mark_unpushed :: proc(r: ^Repo, log: ^Log) {
	head: ^lg.Reference
	if lg.repository_head(&head, r.handle) != lg.OK do return
	defer lg.reference_free(head)

	upstream: ^lg.Reference
	if lg.branch_upstream(&upstream, head) != lg.OK do return
	defer lg.reference_free(upstream)

	target := lg.reference_target(upstream)
	if target == nil do return
	name := string(lg.reference_shorthand(upstream))
	log.upstream = strings.clone(name, virtual.arena_allocator(&log.arena))

	// What HEAD reaches and the upstream doesn't, as many as the log lists:
	// both walks go by time, so those are the log's
	walk: ^lg.Revwalk
	if lg.revwalk_new(&walk, r.handle) != lg.OK do return
	defer lg.revwalk_free(walk)
	lg.revwalk_sorting(walk, lg.SORT_TIME)
	if lg.revwalk_push_head(walk) != lg.OK do return
	if lg.revwalk_hide(walk, target) != lg.OK do return

	ahead := make(map[Oid]struct{}, context.temp_allocator)
	id: lg.Oid
	for len(ahead) < len(log.commits) && lg.revwalk_next(&id, walk) == lg.OK {
		ahead[id] = {}
	}

	for &c, i in log.commits {
		if c.id == target^ do log.upstream_at = i
		c.unpushed = c.id in ahead
	}
}


log_destroy :: proc(log: ^Log) {
	virtual.arena_destroy(&log.arena)
	log^ = {}
}


// A commit's message and the files it changed against its first parent, with
// renames found
read_commit :: proc(r: ^Repo, id: Oid) -> (detail: Commit_Detail, problem: string) {
	a := virtual.arena_allocator(&detail.arena)
	detail.id = id

	id := id
	c: ^lg.Commit
	if lg.commit_lookup(&c, r.handle, &id) != lg.OK {
		return detail, last_error("the commit can't be read")
	}
	defer lg.commit_free(c)
	detail.message = strings.clone(strings.trim_right_space(string(lg.commit_message(c))), a)

	// Its tree beside its parent's (none for the first commit)
	tree, parent_tree: ^lg.Tree
	if lg.commit_tree(&tree, c) != lg.OK do return detail, last_error("the commit can't be read")
	defer lg.tree_free(tree)
	if lg.commit_parentcount(c) > 0 {
		parent: ^lg.Commit
		if lg.commit_parent(&parent, c, 0) == lg.OK {
			defer lg.commit_free(parent)
			_ = lg.commit_tree(&parent_tree, parent)
		}
	}
	defer if parent_tree != nil do lg.tree_free(parent_tree)

	diff: ^lg.Diff
	if lg.diff_tree_to_tree(&diff, r.handle, parent_tree, tree, nil) != lg.OK {
		return detail, last_error("the commit's changes can't be read")
	}
	defer lg.diff_free(diff)
	_ = lg.diff_find_similar(diff, nil)

	// Each file
	n := int(lg.diff_num_deltas(diff))
	files := make([]Commit_File, n, a)
	for &f, i in files {
		d := lg.diff_get_delta(diff, uint(i))
		f.kind = delta_kind(d.status)
		gone := d.status == lg.DELTA_DELETED
		f.path = strings.clone(string(gone ? d.old_file.path : d.new_file.path), a)
		if d.status == lg.DELTA_RENAMED {
			f.old_path = strings.clone(string(d.old_file.path), a)
		}
	}
	detail.files = files
	return
}


commit_detail_destroy :: proc(d: ^Commit_Detail) {
	virtual.arena_destroy(&d.arena)
	d^ = {}
}


@(private = "file")
delta_kind :: proc(status: i32) -> Kind {
	switch status {
	case lg.DELTA_ADDED, lg.DELTA_COPIED: return .Added
	case lg.DELTA_DELETED:                return .Deleted
	case lg.DELTA_RENAMED:                return .Renamed
	case lg.DELTA_TYPECHANGE:             return .Typechange
	}
	return .Modified
}


// The id of a file's blob in a commit, or in its first parent; not found when
// that has no such file (or the commit has no parent)
commit_version_id :: proc(
	r: ^Repo,
	rel: string,
	id: Oid,
	parent: bool,
) -> (
	blob: Oid,
	found: bool,
) {
	id := id
	c: ^lg.Commit
	if lg.commit_lookup(&c, r.handle, &id) != lg.OK do return
	defer lg.commit_free(c)

	// The parent instead, if asked
	of := c
	if parent {
		if lg.commit_parentcount(c) == 0 do return
		if lg.commit_parent(&of, c, 0) != lg.OK do return
	}
	defer if of != c do lg.commit_free(of)

	tree: ^lg.Tree
	if lg.commit_tree(&tree, of) != lg.OK do return
	defer lg.tree_free(tree)

	te: ^lg.Tree_Entry
	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	if lg.tree_entry_bypath(&te, tree, crel) != lg.OK do return
	defer lg.tree_entry_free(te)
	return lg.tree_entry_id(te)^, true
}


// A file's text in a commit or its first parent, as checked out, in
// `allocator`, with its blob's id. Not found when that has no such file
read_commit_version :: proc(
	r: ^Repo,
	rel: string,
	id: Oid,
	parent: bool,
	allocator := context.allocator,
	marked: ^bool = nil,
) -> (
	data: []u8,
	blob: Oid,
	found: bool,
	problem: string,
) {
	blob, found = commit_version_id(r, rel, id, parent)
	if !found do return

	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	data, problem = unmarked_text(r, &blob, crel, allocator, marked)
	return data, blob, problem == "", problem
}
