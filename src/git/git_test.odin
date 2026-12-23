package git

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import lg "../../vendor/libgit2"
import "../process"
import "../trash"


// The bound structs are the size libgit2's headers make them (x64), so a
// field left out or a version bump that adds one fails here, not by
// overwriting memory. Measured with sizeof against build/deps/libgit2/include
@(test)
test_libgit2_struct_sizes :: proc(t: ^testing.T) {
	when size_of(rawptr) != 8 do return

	testing.expect_value(t, size_of(lg.Oid), 20)
	testing.expect_value(t, size_of(lg.Strarray), 16)
	testing.expect_value(t, size_of(lg.Error), 16)
	testing.expect_value(t, size_of(lg.Status_Options), 48)
	testing.expect_value(t, size_of(lg.Diff_File), 48)
	testing.expect_value(t, size_of(lg.Diff_Delta), 112)
	testing.expect_value(t, size_of(lg.Status_Entry), 24)
	testing.expect_value(t, size_of(lg.Index_Time), 8)
	testing.expect_value(t, size_of(lg.Index_Entry), 72)
	testing.expect_value(t, size_of(lg.Buf), 24)
	testing.expect_value(t, size_of(lg.Blob_Filter_Options), 40)
	testing.expect_value(t, size_of(lg.Checkout_Options), 144)
	testing.expect_value(t, size_of(lg.Time), 16)
	testing.expect_value(t, size_of(lg.Signature), 32)
	testing.expect_value(t, size_of(lg.Diff_Perfdata), 24)
}


// The log lists commits newest first with their messages; a commit's files
// and its versions of a file (and its parent's) read back; ids round-trip as hex
@(test)
test_history :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "history")
	if !ok do return
	defer os.remove_all(dir)

	// A second commit: a.txt changed, b.txt added
	write(dir, "a.txt", "one\nTWO\nthree\n")
	write(dir, "b.txt", "b\n")
	git(t, dir, "add", "-A")
	git(t, dir, "commit", "-q", "-m", "Second\n\nWith a body")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	log, problem := read_log(&r, LOG_LIMIT)
	defer log_destroy(&log)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(log.commits), 2)
	if len(log.commits) != 2 do return

	newest, first := log.commits[0], log.commits[1]
	testing.expect_value(t, newest.summary, "Second")
	testing.expect_value(t, newest.message, "Second\n\nWith a body")
	testing.expect_value(t, newest.author, "Typo Test")
	testing.expect_value(t, first.summary, "first")
	testing.expect_value(t, len(newest.short), SHORT_ID)

	// No upstream: nothing is marked unpushed
	testing.expect_value(t, log.upstream, "")
	testing.expect_value(t, log.upstream_at, -1)
	testing.expect(t, !newest.unpushed && !first.unpushed)

	// What the second commit changed
	detail, detail_problem := read_commit(&r, newest.id)
	defer commit_detail_destroy(&detail)
	testing.expect_value(t, detail_problem, "")
	testing.expect_value(t, len(detail.files), 2)
	for f in detail.files {
		switch f.path {
		case "a.txt": testing.expect_value(t, f.kind, Kind.Modified)
		case "b.txt": testing.expect_value(t, f.kind, Kind.Added)
		case:         testing.expectf(t, false, "unexpected file %s", f.path)
		}
	}

	// a.txt in the commit and in its parent; the first commit has no parent
	temp := context.temp_allocator
	after, _, in_commit, _ := read_commit_version(&r, "a.txt", newest.id, false, temp)
	before, _, in_parent, _ := read_commit_version(&r, "a.txt", newest.id, true, temp)
	testing.expect(t, in_commit && in_parent)
	testing.expect_value(t, string(after), "one\nTWO\nthree\n")
	testing.expect_value(t, string(before), "one\ntwo\nthree\n")
	_, b_before := commit_version_id(&r, "b.txt", newest.id, true)
	_, orphan := commit_version_id(&r, "a.txt", first.id, true)
	testing.expect(t, !b_before, "b.txt is new in the commit")
	testing.expect(t, !orphan, "the first commit has no parent")

	// Ids as hex
	hex := oid_hex(newest.id, context.temp_allocator)
	back, parsed := oid_from_hex(hex)
	testing.expect(t, parsed && back == newest.id)
	_, bad := oid_from_hex("xyz")
	testing.expect(t, !bad)
}


// With an upstream, the log marks the commits it doesn't have and finds the
// upstream's commit; the status names that commit, so the log follows it
@(test)
test_log_marks_unpushed :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "unpushed")
	if !ok do return
	defer os.remove_all(dir)

	// A remote of its own, the branch pushed to it
	remote := fmt.tprintf("%s-remote", dir)
	_ = os.remove_all(remote)
	defer os.remove_all(remote)
	git(t, dir, "init", "-q", "--bare", remote)
	git(t, dir, "remote", "add", "origin", remote)
	git(t, dir, "push", "-q", "-u", "origin", "main")

	r := open_test_repo(t, dir)
	defer repo_close(&r)

	// Pushed: the upstream is at HEAD
	pushed, _ := read_log(&r, LOG_LIMIT)
	testing.expect_value(t, pushed.upstream, "origin/main")
	testing.expect_value(t, pushed.upstream_at, 0)
	testing.expect(t, len(pushed.commits) == 1 && !pushed.commits[0].unpushed)
	log_destroy(&pushed)

	// Two commits more, not pushed
	write(dir, "a.txt", "one\ntwo\n")
	git(t, dir, "commit", "-q", "-am", "second")
	write(dir, "a.txt", "one\n")
	git(t, dir, "commit", "-q", "-am", "third")

	log, _ := read_log(&r, LOG_LIMIT)
	defer log_destroy(&log)
	testing.expect_value(t, len(log.commits), 3)
	if len(log.commits) != 3 do return

	// Made within a second, they still list children first
	summaries := [3]string{log.commits[0].summary, log.commits[1].summary, log.commits[2].summary}
	testing.expect_value(t, summaries, [3]string{"third", "second", "first"})
	testing.expect(t, log.commits[0].unpushed && log.commits[1].unpushed)
	testing.expect(t, !log.commits[2].unpushed, "the pushed commit isn't marked")
	testing.expect_value(t, log.upstream_at, 2)

	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect_value(t, s.upstream_head, log.commits[2].short)
	testing.expect_value(t, s.ahead, 2)
}


// A repository of its own for a test, in a temp folder, with a committed
// file "a.txt". Skipped (empty dir) without git on PATH
@(private)
temp_repo :: proc(t: ^testing.T, name: string) -> (dir: string, ok: bool) {
	if process.find_executable("git", context.temp_allocator) == "" {
		log.info("git isn't on PATH; skipped")
		return "", false
	}

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir = fmt.tprintf("%s%ctypo-git-%s-%d", tmp, os.Path_Separator, name, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)

	git(t, dir, "init", "-q", "-b", "main")
	git(t, dir, "config", "user.name", "Typo Test")
	git(t, dir, "config", "user.email", "test@example.com")
	git(t, dir, "config", "commit.gpgsign", "false")
	git(t, dir, "config", "core.autocrlf", "false")
	write(dir, "a.txt", "one\ntwo\nthree\n")
	git(t, dir, "add", "a.txt")
	git(t, dir, "commit", "-q", "-m", "first")
	return dir, true
}


// Runs git in a folder; the test fails if it does
@(private = "file")
git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "git")
	append(&all, ..args)

	code, output := run(all[:], dir, nil, context.temp_allocator)
	testing.expectf(t, code == 0, "git %v: %s", args, output, loc = loc)
	return output
}


@(private)
write :: proc(dir, name, text: string) {
	path := fmt.tprintf("%s/%s", dir, name)
	_ = os.make_directory_all(parent_folder_of(path))
	_ = os.write_entire_file(path, transmute([]u8)text)
}


@(private = "file")
read :: proc(dir, name: string) -> string {
	data, _ := os.read_entire_file(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
	return string(data)
}


@(private = "file")
parent_folder_of :: proc(path: string) -> string {
	i := strings.last_index_any(path, `/\`)
	return i > 0 ? path[:i] : path
}


@(private = "file")
open_test_repo :: proc(t: ^testing.T, dir: string) -> (r: Repo) {
	found, problem := repo_open(&r, dir)
	testing.expectf(t, found, "opened: %s", problem)
	return
}


@(private = "file")
status_of :: proc(t: ^testing.T, r: ^Repo) -> Status {
	s, problem := read_status(r, 1)
	testing.expectf(t, problem == "", "status: %s", problem)
	return s
}


@(private)
has :: proc(s: ^Status, area: Area, path: string, kind: Kind) -> bool {
	e, found := find_entry(s, area, path)
	return found && e.kind == kind
}


@(test)
test_status_lists_each_area :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "status")
	if !ok do return
	defer os.remove_all(dir)

	// Staged, then changed again; another changed; an untracked file in a folder
	write(dir, "a.txt", "one\nTWO\nthree\n")
	git(t, dir, "add", "a.txt")
	write(dir, "a.txt", "one\nTWO\nthree\nfour\n")
	write(dir, "new/b.txt", "b\n")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)

	testing.expect(t, has(&s, .Staged, "a.txt", .Modified))
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified))
	testing.expect(t, has(&s, .Untracked, "new/b.txt", .Untracked))
	testing.expect_value(t, s.counts[.Staged], 1)
	testing.expect_value(t, s.counts[.Changes], 1)
	testing.expect_value(t, s.counts[.Untracked], 1)
	testing.expect_value(t, s.branch, "main")
	testing.expect_value(t, len(s.head), SHORT_ID)
	testing.expect(t, !s.unborn)

	// Entries are by area
	for i in 1 ..< len(s.entries) {
		testing.expect(t, s.entries[i - 1].area <= s.entries[i].area)
	}
}


// A file's time matches its index entry's at the coarser of their
// resolutions (patches/libgit2.patch, as JGit compares them): an entry written
// where times keep 100 ns, its file read through a drive keeping milliseconds
// (Google Drive), is unchanged without being hashed. A change of the same size
// to another millisecond of that second is still found
@(test)
test_status_times_at_coarser_resolution :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "resolution")
	if !ok do return
	defer os.remove_all(dir)

	// The entry's time in 100 ns, the file's that time cut to milliseconds
	SECOND :: 1_700_000_000
	path := fmt.tprintf("%s/a.txt", dir)
	set_file_time(path, SECOND, 250_000_000)
	r := open_test_repo(t, dir)
	testing.expect_value(t, stage(&r, {"a.txt"}), "")
	set_entry_time(t, &r, "a.txt", {SECOND, 250_123_400})
	repo_close(&r)

	r = open_test_repo(t, dir)
	listed, hashed := status_cost(t, &r)
	testing.expect_value(t, listed, 0)
	testing.expect_value(t, hashed, 0)
	repo_close(&r)

	// Rewritten at the same size a millisecond later, which only a comparison
	// to the millisecond tells apart
	write(dir, "a.txt", "one\nTWO\nthree\n")
	set_file_time(path, SECOND, 251_000_000)

	r = open_test_repo(t, dir)
	defer repo_close(&r)
	listed, hashed = status_cost(t, &r)
	testing.expect_value(t, hashed, 1)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "a same-size change is found")
}


// After a checkout that writes files and then the index within one second, a
// status hashes none of them: entries older than the index aren't racy, to
// the nanosecond (libgit2's own check, which the patch keeps)
@(test)
test_status_after_a_checkout_in_one_second :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "checkout")
	if !ok do return
	defer os.remove_all(dir)

	// a.txt and b.txt written, staged, then the index, all in one second
	SECOND :: 1_700_000_100
	write(dir, "b.txt", "b\n")
	r := open_test_repo(t, dir)
	testing.expect_value(t, stage(&r, {"b.txt"}), "")
	for name, i in ([?]string{"a.txt", "b.txt"}) {
		ns := u32(100_000_000 * (i + 1))
		set_file_time(fmt.tprintf("%s/%s", dir, name), SECOND, ns)
		set_entry_time(t, &r, name, {SECOND, ns})
	}
	repo_close(&r)
	set_file_time(fmt.tprintf("%s/.git/index", dir), SECOND, 900_000_000)

	r = open_test_repo(t, dir)
	defer repo_close(&r)
	listed, hashed := status_cost(t, &r)
	testing.expect_value(t, listed, 1) // b.txt, staged
	testing.expect_value(t, hashed, 0)
}


// A file whose stat differs from its entry's, its text the same, is hashed by
// one status, whose refresh stays in the index in memory: the next status
// hashes nothing, and the index file isn't written. A change after that is
// still found
@(test)
test_status_refreshes_the_index_in_memory :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "refresh")
	if !ok do return
	defer os.remove_all(dir)

	// a.txt's time moved, as a copy or a sync can
	path := fmt.tprintf("%s/a.txt", dir)
	set_file_time(path, 1_700_000_000, 500_000_000)
	index_before := read(dir, ".git/index")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	testing.expect_value(t, len(s.entries), 0)
	status_destroy(&s)

	listed, hashed := status_cost(t, &r)
	testing.expect_value(t, listed, 0)
	testing.expect_value(t, hashed, 0)
	testing.expect(t, read(dir, ".git/index") == index_before, "the index file is unchanged")

	// Rewritten at the same size, another time
	write(dir, "a.txt", "one\nTWO\nthree\n")
	set_file_time(path, 1_700_000_001, 0)
	s = status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "a change after it is found")
}


// Times that compare equal at a coarse unit are racy at that unit: an entry
// in whole seconds, its file rewritten at the same size later in that second
// and the index written after that, still in that second. git, comparing
// whole seconds, finds the change too
@(test)
test_status_racy_at_the_unit_compared :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "racy-unit")
	if !ok do return
	defer os.remove_all(dir)

	// a.txt staged with its time a whole second
	SECOND :: 1_700_000_000
	path := fmt.tprintf("%s/a.txt", dir)
	set_file_time(path, SECOND, 0)
	r := open_test_repo(t, dir)
	testing.expect_value(t, stage(&r, {"a.txt"}), "")
	repo_close(&r)

	// Rewritten at the same size at .7; the index written at .8
	write(dir, "a.txt", "one\nTWO\nthree\n")
	set_file_time(path, SECOND, 700_000_000)
	write(dir, "b.txt", "b\n")
	r = open_test_repo(t, dir)
	testing.expect_value(t, stage(&r, {"b.txt"}), "")
	repo_close(&r)
	set_file_time(fmt.tprintf("%s/.git/index", dir), SECOND, 800_000_000)

	r = open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "the change is found")
	changed := git(t, dir, "diff", "--name-only")
	testing.expect_value(t, changed, "a.txt")
}


// When typo writes the index after such a change, the entry's time in the
// second of the index it read, the write smudges it (as racy in whole
// seconds), so the change is still found once the index is newer
@(test)
test_index_write_smudges_at_the_unit_compared :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "smudge-unit")
	if !ok do return
	defer os.remove_all(dir)

	// a.txt staged with its time a whole second; the index written at .5
	SECOND :: 1_700_000_000
	path := fmt.tprintf("%s/a.txt", dir)
	set_file_time(path, SECOND, 0)
	r := open_test_repo(t, dir)
	testing.expect_value(t, stage(&r, {"a.txt"}), "")
	repo_close(&r)
	set_file_time(fmt.tprintf("%s/.git/index", dir), SECOND, 500_000_000)

	// Rewritten at the same size at .7, then another file staged
	write(dir, "a.txt", "one\nTWO\nthree\n")
	set_file_time(path, SECOND, 700_000_000)
	write(dir, "b.txt", "b\n")
	r = open_test_repo(t, dir)
	defer repo_close(&r)
	testing.expect_value(t, stage(&r, {"b.txt"}), "")

	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "the change is found")
	changed := git(t, dir, "diff", "--name-only")
	testing.expect_value(t, changed, "a.txt")
}


// A file hashed by a status while its entry is racy (its time not before the
// index's second) isn't refreshed, so a later change of the same size in that
// second is found, by typo and by git, after typo writes the index. Written
// unsmudged, a refresh would hide it
@(test)
test_status_leaves_racy_entries :: proc(t: ^testing.T) {
	// Times in whole seconds, as a file system keeping seconds has them
	racy_change_found(t, "racy-seconds", 0, 0, 0)

	// Times in milliseconds: git compares whole seconds
	racy_change_found(t, "racy-ms", 100_000_000, 123_000_000, 789_000_000)
}


@(private = "file")
racy_change_found :: proc(t: ^testing.T, name: string, index_ns, first_ns, then_ns: u32) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, name)
	if !ok do return
	defer os.remove_all(dir)

	// The index last written in this second, a.txt saved in it unchanged
	SECOND :: 1_700_000_000
	path := fmt.tprintf("%s/a.txt", dir)
	set_file_time(fmt.tprintf("%s/.git/index", dir), SECOND, index_ns)
	set_file_time(path, SECOND, first_ns)

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	testing.expect_value(t, len(s.entries), 0)
	status_destroy(&s)

	// Saved again at the same size in that second
	write(dir, "a.txt", "one\nTWO\nthree\n")
	set_file_time(path, SECOND, then_ns)
	s = status_of(t, &r)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "the change is found")
	status_destroy(&s)

	// Another file staged: typo writes the index
	write(dir, "b.txt", "b\n")
	testing.expect_value(t, stage(&r, {"b.txt"}), "")
	s = status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "and after the index is written")
	changed := git(t, dir, "diff", "--name-only")
	testing.expect_value(t, changed, "a.txt")
}


// A refresh changes only an entry's stat, and a write keeps the rest as it
// was: the path's case as committed (the folder's differs on disk) and intent
// to add (git add -N). The stat is written with them, so a status of the
// written index hashes nothing
@(test)
test_refresh_keeps_the_entry :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "keeps")
	if !ok do return
	defer os.remove_all(dir)

	// Docs/Notes.md committed, its folder now "docs" on disk
	write(dir, "Docs/Notes.md", "notes\n")
	git(t, dir, "add", "Docs/Notes.md")
	git(t, dir, "commit", "-q", "-m", "notes")
	_ = os.rename(fmt.tprintf("%s/Docs", dir), fmt.tprintf("%s/folder", dir))
	_ = os.rename(fmt.tprintf("%s/folder", dir), fmt.tprintf("%s/docs", dir))

	// empty.txt to be added; both files' times moved, as a sync does
	write(dir, "empty.txt", "")
	git(t, dir, "add", "-N", "empty.txt")
	set_file_time(fmt.tprintf("%s/docs/Notes.md", dir), 1_700_000_000, 500_000_000)
	set_file_time(fmt.tprintf("%s/empty.txt", dir), 1_700_000_000, 500_000_000)

	// Two statuses: the second reads the refreshed entries
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	for _ in 0 ..< 2 {
		s := status_of(t, &r)
		renamed := false
		for e in s.entries {
			renamed ||= e.old_path != ""
		}
		testing.expect(t, !renamed, "no rename shows")
		status_destroy(&s)
	}

	// Another file staged: typo writes the index
	write(dir, "b.txt", "b\n")
	testing.expect_value(t, stage(&r, {"b.txt"}), "")
	files := git(t, dir, "ls-files")
	testing.expect(t, strings.contains(files, "Docs/Notes.md"), "the path keeps its case")
	staged := git(t, dir, "diff", "--cached", "--name-only")
	testing.expect_value(t, staged, "b.txt") // empty.txt is still only to be added

	// The refreshed stat was written too
	written := open_test_repo(t, dir)
	defer repo_close(&written)
	_, hashed := status_cost(t, &written)
	testing.expect_value(t, hashed, 0)
}


// An entry whose blob isn't in the object database (a partial clone, git
// update-index --cacheinfo, an index synced before its objects) doesn't fail
// the status, and its refresh lasts
@(test)
test_status_with_a_blob_missing :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "missing")
	if !ok do return
	defer os.remove_all(dir)

	// h.txt's entry names its blob, which was never written
	write(dir, "h.txt", "hello\n")
	id := strings.trim_space(git(t, dir, "hash-object", "h.txt"))
	git(t, dir, "update-index", "--add", "--cacheinfo", fmt.tprintf("100644,%s,h.txt", id))
	set_file_time(fmt.tprintf("%s/h.txt", dir), 1_700_000_000, 500_000_000)

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Staged, "h.txt", .Added), "it shows as staged")
	_, hashed := status_cost(t, &r)
	testing.expect_value(t, hashed, 0)
}


// Unstaging a hunk of the same size leaves its entry no stat, so the file's
// change from it shows, to typo and to git, whether the entry's stat was the
// file's from staging it or from a status's refresh
@(test)
test_unstaged_hunk_shows_as_a_change :: proc(t: ^testing.T) {
	unstaged_hunk_shows(t, "hunk-staged", refreshed = false)
	unstaged_hunk_shows(t, "hunk-refreshed", refreshed = true)
}


@(private = "file")
unstaged_hunk_shows :: proc(t: ^testing.T, name: string, refreshed: bool) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, name)
	if !ok do return
	defer os.remove_all(dir)

	// TWO staged, by typo, or by git and then a status's refresh
	path := fmt.tprintf("%s/a.txt", dir)
	write(dir, "a.txt", "one\nTWO\nthree\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	if refreshed {
		git(t, dir, "add", "a.txt")
		set_file_time(path, 1_700_000_000, 123_456_700)
		s := status_of(t, &r)
		status_destroy(&s)
	} else {
		set_file_time(path, 1_700_000_000, 123_456_700)
		testing.expect_value(t, stage(&r, {"a.txt"}), "")
	}

	// The hunk unstaged: two again in the index
	_, staged, _, _ := read_version(&r, "a.txt", .Index, context.temp_allocator)
	lo := len("one\n")
	hi := lo + len("TWO\n")
	two := transmute([]u8)string("two\n")
	testing.expect_value(t, splice_index(&r, "a.txt", staged, lo, hi, two), "")

	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified), "the unstaged change shows")
	changed := git(t, dir, "diff", "--name-only")
	testing.expect_value(t, changed, "a.txt")
}


// Staging a folder's files with a repository of its own among them stages
// the others and names it; the status in memory is then what git sees on disk
@(test)
test_stage_around_a_nested_repository :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "nested")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "group/file.txt", "file\n")
	write(dir, "group/inner/x.txt", "x\n")
	git(t, fmt.tprintf("%s/group/inner", dir), "init", "-q")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	testing.expect(t, has(&s, .Untracked, "group/inner/", .Untracked), "the nested repository")
	status_destroy(&s)

	problem := stage(&r, {"group/file.txt", "group/inner/"})
	testing.expect(t, strings.contains(problem, "group/inner/"), "it names what it left")

	// What typo shows is what git shows
	s = status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Staged, "group/file.txt", .Added), "the file is staged")
	cli := git(t, dir, "status", "--porcelain", "-uall")
	testing.expect(t, strings.contains(cli, "A  group/file.txt"), "and on disk")
	testing.expect(t, has(&s, .Untracked, "group/inner/", .Untracked), "the repository is left")
}


// A change of the index that can't be written leaves nothing in memory
@(test)
test_unwritten_stage_leaves_nothing_staged :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "locked")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "b.txt", "b\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)

	// Another program holds the index's lock
	write(dir, ".git/index.lock", "")
	testing.expect(t, stage(&r, {"b.txt"}) != "", "the stage fails")
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Untracked, "b.txt", .Untracked), "nothing is staged")
	_ = os.remove(fmt.tprintf("%s/.git/index.lock", dir))
}


// A file staged, or files staged and committed, in a terminal after typo's
// last status are kept when typo discards another file's changes: libgit2
// would check out from the index as that status read it and write it back
@(test)
test_discard_keeps_changes_made_elsewhere :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-elsewhere")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "b.txt", "b\n")
	write(dir, "c.txt", "c\n")
	git(t, dir, "add", "b.txt", "c.txt")
	git(t, dir, "commit", "-q", "-m", "b and c")

	// b.txt and c.txt changed; a status reads the index
	write(dir, "b.txt", "B\n")
	write(dir, "c.txt", "C\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)

	// b.txt staged in a terminal, then c.txt discarded
	git(t, dir, "add", "b.txt")
	testing.expect_value(t, discard_seen(t, &r, &s, {"c.txt"}), "")
	testing.expect_value(t, read(dir, "c.txt"), "c\n")
	testing.expect_value(t, git(t, dir, "diff", "--cached", "--name-only"), "b.txt")
	status_destroy(&s)

	// a.txt changed and c.txt again; a status; a.txt and b.txt committed in a
	// terminal, then c.txt discarded: nothing staged reverts that commit
	write(dir, "a.txt", "one\nTWO\nthree\n")
	write(dir, "c.txt", "C\n")
	s = status_of(t, &r)
	git(t, dir, "commit", "-q", "-m", "elsewhere", "a.txt", "b.txt")
	testing.expect_value(t, discard_seen(t, &r, &s, {"c.txt"}), "")
	testing.expect_value(t, read(dir, "c.txt"), "c\n")
	testing.expect_value(t, git(t, dir, "diff", "--cached", "--name-only"), "")
	testing.expect_value(t, git(t, dir, "status", "--porcelain"), "")
	status_destroy(&s)
}


// A discard goes on only while each file is as the status showed it: a file
// removed from the index (git rm --cached: a checkout of a file gone from the
// index deletes it), staged again or changed on disk meanwhile is kept, and so
// is one whose checkout would delete what the work tree has instead: a folder
// where the file was, a file where its folder was. Each reason gets a line,
// naming its first file; the other files are discarded
@(test)
test_discard_refuses_files_changed_elsewhere :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-refused")
	if !ok do return
	defer os.remove_all(dir)

	for name in ([]string{"b", "c", "e", "f", "g", "h", "d/x"}) {
		write(dir, fmt.tprintf("%s.txt", name), fmt.tprintf("%s\n", name))
	}
	git(t, dir, "add", "-A")
	git(t, dir, "commit", "-q", "-m", "files")

	// Every file changed; e.txt is a folder of new files now, and folder d a file
	for name in ([]string{"a", "b", "c", "f", "g", "h"}) {
		upper := strings.to_upper(fmt.tprintf("%s\n", name), context.temp_allocator)
		write(dir, fmt.tprintf("%s.txt", name), upper)
	}
	_ = os.remove(fmt.tprintf("%s/e.txt", dir))
	write(dir, "e.txt/new.txt", "new\n")
	_ = os.remove_all(fmt.tprintf("%s/d", dir))
	write(dir, "d", "a file of its own\n")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "e.txt", .Deleted), "e.txt listed as deleted")
	testing.expect(t, has(&s, .Changes, "d/x.txt", .Deleted), "d/x.txt listed as deleted")

	// Meanwhile a.txt and f.txt removed from the index, b.txt staged, g.txt
	// and h.txt written (h.txt as long as before)
	git(t, dir, "rm", "-q", "--cached", "a.txt", "f.txt")
	git(t, dir, "add", "b.txt")
	write(dir, "g.txt", "written meanwhile\n")
	write(dir, "h.txt", "W\n")
	later := time.time_add(time.now(), 5 * time.Second)
	_ = os.change_times(fmt.tprintf("%s/h.txt", dir), later, later)

	// Each alone
	Kept :: struct {
		path, why: string,
	}
	alone := []Kept {
		{"a.txt", "it was removed from the index meanwhile"},
		{"b.txt", "its staged version changed meanwhile"},
		{"d/x.txt", "a file is where its folder was, which discarding would delete"},
		{"e.txt", "it is a folder now, which discarding would delete"},
		{"g.txt", "it changed on disk meanwhile"},
		{"h.txt", "it changed on disk meanwhile"},
	}
	for k in alone {
		problem, discarded := discard(&r, {k.path}, seen_in(t, &s, {k.path}))
		want := fmt.tprintf("%s can't be discarded (%s)", k.path, k.why)
		testing.expect_value(t, problem, want)
		testing.expect(t, !discarded, k.path)
	}

	// All at once: a line per reason, and c.txt discarded
	all := []string{"a.txt", "b.txt", "c.txt", "d/x.txt", "e.txt", "f.txt", "g.txt", "h.txt"}
	problem, discarded := discard(&r, all, seen_in(t, &s, all))
	lines := []string {
		"a.txt and 1 more can't be discarded (it was removed from the index meanwhile)",
		"b.txt can't be discarded (its staged version changed meanwhile)",
		"d/x.txt can't be discarded (a file is where its folder was, which discarding " +
		"would delete)",
		"e.txt can't be discarded (it is a folder now, which discarding would delete)",
		"g.txt and 1 more can't be discarded (it changed on disk meanwhile)",
	}
	testing.expect_value(t, problem, strings.join(lines, "\n", context.temp_allocator))
	testing.expect(t, discarded, "c.txt is discarded")

	testing.expect_value(t, read(dir, "a.txt"), "A\n")
	testing.expect_value(t, read(dir, "b.txt"), "B\n")
	testing.expect_value(t, read(dir, "c.txt"), "c\n")
	testing.expect_value(t, read(dir, "d"), "a file of its own\n")
	testing.expect_value(t, read(dir, "e.txt/new.txt"), "new\n")
	testing.expect_value(t, read(dir, "f.txt"), "F\n")
	testing.expect_value(t, read(dir, "g.txt"), "written meanwhile\n")
	testing.expect_value(t, read(dir, "h.txt"), "W\n")
	testing.expect_value(t, git(t, dir, "show", ":b.txt"), "B")
	staged := git(t, dir, "ls-files")
	testing.expect(t, !strings.contains(staged, "a.txt"), "a.txt stays unstaged")

	// An untracked file staged in a terminal meanwhile isn't deleted
	write(dir, "d.txt", "d\n")
	s2 := status_of(t, &r)
	status_destroy(&s2)
	git(t, dir, "add", "d.txt")
	d_kept := delete_untracked(&r, {"d.txt"}, to_trash = false)
	testing.expect_value(t, d_kept, "d.txt can't be deleted (it was staged meanwhile)")
	testing.expect_value(t, read(dir, "d.txt"), "d\n")
}


// A folder on a file's way that became a link (a junction on Windows) to a
// folder outside the work tree: a checkout would write through it
@(test)
test_discard_refuses_a_link_on_the_way :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-link")
	if !ok do return
	defer os.remove_all(dir)
	outside := fmt.tprintf("%s-outside", dir)
	_ = os.make_directory_all(outside)
	defer os.remove_all(outside)

	write(dir, "d/x.txt", "x\n")
	git(t, dir, "add", "-A")
	git(t, dir, "commit", "-q", "-m", "d")

	// d/x.txt changed; then folder d a link to a folder with an x.txt of its own
	write(dir, "d/x.txt", "X\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)

	write(outside, "x.txt", "outside\n")
	link := full_path(dir, "d")
	_ = os.remove_all(link)
	if !link_folder(t, link, native_path(outside, context.temp_allocator)) do return
	defer os.remove(link) // the link alone, before the work tree goes

	problem := discard_seen(t, &r, &s, {"d/x.txt"})
	want := "d/x.txt can't be discarded (a folder on its way is a link, which discarding " +
		"would write through)"
	testing.expect_value(t, problem, want)
	testing.expect_value(t, read(outside, "x.txt"), "outside\n")
}


// Makes `link` a link to the folder `target`: a junction on Windows, which
// takes no privilege
@(private = "file")
link_folder :: proc(t: ^testing.T, link, target: string) -> bool {
	when ODIN_OS == .Windows {
		args := []string{"cmd", "/c", "mklink", "/J", link, target}
		code, output := run(args, "", nil, context.temp_allocator)
		testing.expectf(t, code == 0, "mklink: %s", output)
		return code == 0
	} else {
		made := os.symlink(target, link) == nil
		testing.expect(t, made, "the link is made")
		return made
	}
}


// A submodule moved to another commit: typo doesn't check one out, and the
// discard says so
@(test)
test_discard_leaves_a_submodule :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-submodule")
	if !ok do return
	defer os.remove_all(dir)

	// sub, a repository of its own, recorded at its first commit
	sub := fmt.tprintf("%s/sub", dir)
	_ = os.make_directory_all(sub)
	git(t, sub, "init", "-q", "-b", "main")
	git(t, sub, "config", "user.name", "Typo Test")
	git(t, sub, "config", "user.email", "test@example.com")
	git(t, sub, "config", "commit.gpgsign", "false")
	write(sub, "s.txt", "s\n")
	git(t, sub, "add", "-A")
	git(t, sub, "commit", "-q", "-m", "s")
	git(t, dir, "add", "sub")
	git(t, dir, "commit", "-q", "-m", "sub")

	// Its next commit
	write(sub, "s.txt", "s2\n")
	git(t, sub, "commit", "-q", "-a", "-m", "s2")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "sub", .Modified), "sub listed as changed")

	problem := discard_seen(t, &r, &s, {"sub"})
	want := "sub can't be discarded (it is a submodule, which typo doesn't check out)"
	testing.expect_value(t, problem, want)
	testing.expect_value(t, read(sub, "s.txt"), "s2\n")
}


// A lock left on the index (by a program at work, or one that stopped
// halfway): nothing is checked out, rather than files checked out and the
// write refused
@(test)
test_discard_with_the_index_locked :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-locked")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "a.txt", "changed\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)

	lock := fmt.tprintf("%s/.git/index.lock", dir)
	write(dir, ".git/index.lock", "")
	problem, discarded := discard(&r, {"a.txt"}, seen_in(t, &s, {"a.txt"}))
	testing.expect(t, strings.has_prefix(problem, "the index is locked"), problem)
	testing.expect(t, strings.has_suffix(problem, "so nothing was discarded"), problem)
	testing.expect(t, !discarded, "nothing discarded")
	testing.expect_value(t, read(dir, "a.txt"), "changed\n")

	// Once it is gone
	_ = os.remove(lock)
	testing.expect_value(t, discard_seen(t, &r, &s, {"a.txt"}), "")
	testing.expect_value(t, read(dir, "a.txt"), "one\ntwo\nthree\n")
}


// A file added with git add -N is new work whose staged version is empty: it
// goes to the trash before the discard empties it, as git would
@(test)
test_discard_trashes_a_new_file_first :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "discard-new")
	if !ok do return
	defer os.remove_all(dir)
	aside = fmt.tprintf("%s-trash", dir)
	_ = os.make_directory_all(aside)
	defer os.remove_all(aside)
	trash_for_tests = move_aside
	defer trash_for_tests = nil

	write(dir, "new.txt", "new work\n")
	git(t, dir, "add", "-N", "new.txt")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)
	testing.expect(t, has(&s, .Changes, "new.txt", .Modified), "new.txt listed as changed")

	testing.expect_value(t, discard_seen(t, &r, &s, {"new.txt"}), "")
	testing.expect_value(t, read(dir, "new.txt"), "")
	testing.expect_value(t, read(aside, "new.txt"), "new work\n")
}


// Where move_aside puts files, as the trash would take them
@(private = "file", thread_local)
aside: string


@(private = "file")
move_aside :: proc(path: string) -> trash.Result {
	name := path[strings.last_index_any(path, "/\\") + 1:]
	if os.rename(path, fmt.tprintf("%s/%s", aside, name)) != nil do return .Failed
	return .Done
}


// libgit2's patch: writing an index whose file another program changed since
// it was read is refused, so its change isn't lost. The file's checksum tells,
// or its stamp with index.skipHash (git writes no checksum then); an index
// read again is written
@(test)
test_index_write_refuses_a_changed_file :: proc(t: ^testing.T) {
	refuses_a_changed_index(t, "stale-index", skip_hash = false)
	refuses_a_changed_index(t, "stale-index-nohash", skip_hash = true)
}


@(private = "file")
refuses_a_changed_index :: proc(t: ^testing.T, name: string, skip_hash: bool) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, name)
	if !ok do return
	defer os.remove_all(dir)

	// With index.skipHash, the index as git writes it: no checksum
	if skip_hash {
		git(t, dir, "config", "index.skipHash", "true")
		write(dir, "x.txt", "x\n")
		git(t, dir, "add", "x.txt")
		index_file := read(dir, ".git/index")
		trailer := index_file[len(index_file) - 20:]
		testing.expect_value(t, trailer, string(make([]u8, 20, context.temp_allocator)))
	}

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	status_destroy(&s)

	// b.txt staged in a terminal; the index in memory written as the status read it
	write(dir, "b.txt", "b\n")
	git(t, dir, "add", "b.txt")
	index: ^lg.Index
	testing.expect_value(t, lg.repository_index(&index, r.handle), lg.OK)
	defer lg.index_free(index)
	testing.expect_value(t, lg.index_write(index), lg.EMODIFIED)
	testing.expect(t, strings.contains(git(t, dir, "ls-files"), "b.txt"), "b.txt stays staged")

	// Staging reads it again and keeps b.txt
	write(dir, "c.txt", "c\n")
	testing.expect_value(t, stage(&r, {"c.txt"}), "")
	files := git(t, dir, "ls-files")
	testing.expect(t, strings.contains(files, "b.txt") && strings.contains(files, "c.txt"))
}


// Another program's write between typo's read of the index and its write (a
// git add in a terminal just then): typo's write is refused under the index's
// lock and its change made again on what was written. A discard checks out
// again from the index as it is then, unless that changed the file's staged
// version
@(test)
test_index_change_made_again_after_a_write_between :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "write-between")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "b.txt", "b\n")
	write(dir, "c.txt", "c\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)
	before_index_write = add_elsewhere
	defer before_index_write = nil

	// b.txt staged by "a terminal" while typo stages c.txt
	elsewhere = {dir = dir, path = "b.txt"}
	testing.expect_value(t, stage(&r, {"c.txt"}), "")
	testing.expect_value(t, elsewhere.writes, 1)
	staged := git(t, dir, "diff", "--cached", "--name-only")
	testing.expect_value(t, staged, "b.txt\nc.txt")

	// b.txt changed and staged by "a terminal" while typo discards a.txt's
	// change: checked out again from what it wrote
	git(t, dir, "commit", "-q", "-m", "b and c")
	write(dir, "a.txt", "changed\n")
	s := status_of(t, &r)
	elsewhere = {dir = dir, path = "b.txt", text = "b meanwhile\n"}
	testing.expect_value(t, discard_seen(t, &r, &s, {"a.txt"}), "")
	testing.expect_value(t, elsewhere.writes, 1)
	testing.expect_value(t, read(dir, "a.txt"), "one\ntwo\nthree\n")
	testing.expect_value(t, git(t, dir, "show", ":b.txt"), "b meanwhile")
	status_destroy(&s)

	// a.txt itself changed and staged meanwhile, after its checkout: the work
	// tree has what was asked, the index what the program staged, and both are
	// said
	write(dir, "a.txt", "changed\n")
	s = status_of(t, &r)
	elsewhere = {dir = dir, path = "a.txt", text = "staged meanwhile\n"}
	problem, discarded := discard(&r, {"a.txt"}, seen_in(t, &s, {"a.txt"}))
	want := "a.txt's changes were discarded, but its staged version changed meanwhile, " +
		"which was kept"
	testing.expect_value(t, problem, want)
	testing.expect(t, !discarded, "the write that took is the other program's")
	testing.expect_value(t, read(dir, "a.txt"), "staged meanwhile\n")
	testing.expect_value(t, git(t, dir, "show", ":a.txt"), "staged meanwhile")
	testing.expect_value(t, git(t, dir, "diff", "--name-only"), "")
	status_destroy(&s)
}


// Each file as a status lists its change, for a discard
@(private = "file")
seen_in :: proc(
	t: ^testing.T,
	s: ^Status,
	paths: []string,
	loc := #caller_location,
) -> []Seen {
	seen := make([]Seen, len(paths), context.temp_allocator)
	for rel, i in paths {
		e, found := find_entry(s, .Changes, rel)
		testing.expectf(t, found, "%s is listed as changed", rel, loc = loc)
		seen[i] = e.seen
	}
	return seen
}


// Discards files' changes as a status listed them; what went wrong
@(private = "file")
discard_seen :: proc(
	t: ^testing.T,
	r: ^Repo,
	s: ^Status,
	paths: []string,
	loc := #caller_location,
) -> string {
	problem, _ := discard(r, paths, seen_in(t, s, paths, loc))
	return problem
}


// What add_elsewhere does, once: `path` written with `text` (unless empty)
// and staged by git
@(private = "file", thread_local)
elsewhere: struct {
	dir:    string,
	path:   string,
	text:   string,
	writes: int,
}


@(private = "file")
add_elsewhere :: proc(r: ^Repo) {
	if elsewhere.writes > 0 do return
	elsewhere.writes += 1

	if elsewhere.text != "" do write(elsewhere.dir, elsewhere.path, elsewhere.text)
	run([]string{"git", "add", elsewhere.path}, elsewhere.dir, nil, context.temp_allocator)
}


// Sets a file's modification time
@(private = "file")
set_file_time :: proc(path: string, second: i64, nanoseconds: u32) {
	at := time.unix(second, i64(nanoseconds))
	_ = os.change_times(path, at, at)
}


// Sets a staged file's entry's modification time, writing the index
@(private = "file")
set_entry_time :: proc(t: ^testing.T, r: ^Repo, rel: string, mtime: lg.Index_Time) {
	index: ^lg.Index
	if lg.repository_index(&index, r.handle) != lg.OK {
		testing.fail_now(t, "the index can't be read")
	}
	defer lg.index_free(index)

	crel := strings.clone_to_cstring(rel, context.temp_allocator)
	found := lg.index_get_bypath(index, crel, 0)
	if found == nil {
		testing.fail_now(t, "the file isn't staged")
	}

	entry := found^
	entry.path = crel
	entry.mtime = mtime
	testing.expect_value(t, lg.index_add(index, &entry), lg.OK)
	testing.expect_value(t, lg.index_write(index), lg.OK)
}


// How many entries a status lists, and how many files it hashed for them
@(private = "file")
status_cost :: proc(t: ^testing.T, r: ^Repo) -> (listed, hashed: int) {
	opts: lg.Status_Options
	lg.status_options_init(&opts, lg.STATUS_OPTIONS_VERSION)
	opts.flags = lg.STATUS_OPT_INCLUDE_UNTRACKED

	list: ^lg.Status_List
	if lg.status_list_new(&list, r.handle, &opts) != lg.OK {
		testing.fail_now(t, "the status can't be read")
	}
	defer lg.status_list_free(list)

	perf := lg.Diff_Perfdata{version = lg.DIFF_PERFDATA_VERSION}
	testing.expect_value(t, lg.status_list_get_perfdata(&perf, list), lg.OK)
	return int(lg.status_list_entrycount(list)), int(perf.oid_calculations)
}


@(test)
test_stage_unstage_discard :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "stage")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "a.txt", "changed\n")
	write(dir, "c.txt", "untracked\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)

	// Staging takes the work tree's version
	testing.expect_value(t, stage(&r, {"a.txt", "c.txt"}), "")
	s := status_of(t, &r)
	testing.expect(t, has(&s, .Staged, "a.txt", .Modified))
	testing.expect(t, has(&s, .Staged, "c.txt", .Added))
	testing.expect_value(t, s.counts[.Changes] + s.counts[.Untracked], 0)
	status_destroy(&s)

	// Unstaging puts HEAD's back, and drops a file HEAD hasn't
	testing.expect_value(t, unstage(&r, {"a.txt", "c.txt"}), "")
	s = status_of(t, &r)
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified))
	testing.expect(t, has(&s, .Untracked, "c.txt", .Untracked))
	testing.expect_value(t, s.counts[.Staged], 0)
	status_destroy(&s)

	// Discarding checks out the index's version; deleting removes the file
	s = status_of(t, &r)
	testing.expect_value(t, discard_seen(t, &r, &s, {"a.txt"}), "")
	status_destroy(&s)
	testing.expect_value(t, read(dir, "a.txt"), "one\ntwo\nthree\n")
	testing.expect_value(t, delete_untracked(&r, {"c.txt"}, to_trash = false), "")
	testing.expect(t, !os.exists(fmt.tprintf("%s/c.txt", dir)))

	s = status_of(t, &r)
	testing.expect_value(t, len(s.entries), 0)
	status_destroy(&s)
}


@(test)
test_versions_and_hunks_in_the_index :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "splice")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "a.txt", "one\nTWO\nthree\nfour\n")
	r := open_test_repo(t, dir)
	defer repo_close(&r)

	// HEAD's and the index's versions, the same before staging
	head, head_id, in_head, _ := read_version(&r, "a.txt", .Head, context.temp_allocator)
	staged, staged_id, in_index, _ := read_version(&r, "a.txt", .Index, context.temp_allocator)
	testing.expect(t, in_head && in_index)
	testing.expect_value(t, string(head), "one\ntwo\nthree\n")
	testing.expect_value(t, string(staged), string(head))
	testing.expect(t, head_id == staged_id)
	_, _, missing, _ := read_version(&r, "nope.txt", .Index, context.temp_allocator)
	testing.expect(t, !missing)

	// Staging one hunk: "two" becomes "TWO" in the index, "four" stays unstaged
	lo := len("one\n")
	hi := lo + len("two\n")
	text := transmute([]u8)string("TWO\n")
	testing.expect_value(t, splice_index(&r, "a.txt", staged_id, lo, hi, text), "")
	staged, _, _, _ = read_version(&r, "a.txt", .Index, context.temp_allocator)
	testing.expect_value(t, string(staged), "one\nTWO\nthree\n")

	s := status_of(t, &r)
	testing.expect(t, has(&s, .Staged, "a.txt", .Modified))
	testing.expect(t, has(&s, .Changes, "a.txt", .Modified))
	status_destroy(&s)

	// A splice against a version that isn't staged anymore is refused
	problem := splice_index(&r, "a.txt", staged_id, 0, 0, transmute([]u8)string("x\n"))
	testing.expect(t, problem != "")
}


@(test)
test_line_endings_follow_the_work_tree :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "crlf")
	if !ok do return
	defer os.remove_all(dir)

	// Stored with LF, checked out with CRLF
	git(t, dir, "config", "core.autocrlf", "true")
	r := open_test_repo(t, dir)
	defer repo_close(&r)

	text, id, found, _ := read_version(&r, "a.txt", .Index, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, string(text), "one\r\ntwo\r\nthree\r\n")

	// Text spliced in as checked out is stored with LF
	lo := len("one\r\n")
	hi := lo + len("two\r\n")
	two := transmute([]u8)string("2\r\n")
	testing.expect_value(t, splice_index(&r, "a.txt", id, lo, hi, two), "")
	stored := git(t, dir, "cat-file", "-p", ":a.txt")
	testing.expect_value(t, stored, "one\n2\nthree")
}


@(test)
test_unborn_branch :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	if process.find_executable("git", context.temp_allocator) == "" do return

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir := fmt.tprintf("%s%ctypo-git-unborn-%d", tmp, os.Path_Separator, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	git(t, dir, "init", "-q", "-b", "trunk")
	write(dir, "x.txt", "x\n")

	r := open_test_repo(t, dir)
	defer repo_close(&r)
	s := status_of(t, &r)
	defer status_destroy(&s)

	testing.expect(t, s.unborn)
	testing.expect_value(t, s.branch, "trunk")
	testing.expect(t, has(&s, .Untracked, "x.txt", .Untracked))

	// Unstaging with no commit drops the file from the index
	testing.expect_value(t, stage(&r, {"x.txt"}), "")
	testing.expect_value(t, unstage(&r, {"x.txt"}), "")
}


// --- The worker --------------------------------------------------------------------

@(private)
test_wake :: proc "contextless" (data: rawptr) {}


// Takes the worker's events until `want` returns true for one, or 10 s pass;
// returns whether it did, and the failures handed over meanwhile. Statuses are
// kept in `last`
@(private)
wait_for :: proc(
	w: ^Worker,
	last: ^Status,
	want: proc(e: ^Event) -> bool,
) -> (
	done: bool,
	failures: [dynamic]string,
) {
	failures = make([dynamic]string, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		for &e in worker_take(w) {
			#partial switch f in e {
			case Op_Failed:
				append(&failures, strings.clone(f.message, context.temp_allocator))
			case Status_Failed:
				append(&failures, strings.clone(f.message, context.temp_allocator))
			}
			if want(&e) do done = true
			if s, is_status := &e.(Status_Ready); is_status {
				status_destroy(last)
				last^ = s.status
				s.status = {}
			}
			event_destroy(&e)
		}
		if done do return
		time.sleep(5 * time.Millisecond)
	}
	return
}


@(private)
is_status :: proc(e: ^Event) -> bool {
	_, ok := e.(Status_Ready)
	return ok
}


@(private)
is_status_failure :: proc(e: ^Event) -> bool {
	_, ok := e.(Status_Failed)
	return ok
}


@(test)
test_worker_stages_and_commits :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "worker")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)

	// The repository opens, with its first status
	write(dir, "a.txt", "changed\n")
	worker_set_folder(&w, dir)
	got, _ := wait_for(&w, &last, is_status)
	testing.expect(t, got)
	testing.expect(t, has(&last, .Changes, "a.txt", .Modified))

	// Staging is followed by a fresh status
	worker_post(&w, Stage{paths = clone_paths({"a.txt"})})
	got, _ = wait_for(&w, &last, is_status)
	testing.expect(t, got && has(&last, .Staged, "a.txt", .Modified))

	// Committing through the command line
	testing.expect(t, worker_run(&w, .Commit, op_args(.Commit, &last), "Second commit\n"))
	committed := proc(e: ^Event) -> bool {
		d, ok := e.(Remote_Done)
		return ok && d.op == .Commit && d.ok
	}
	got, _ = wait_for(&w, &last, committed)
	testing.expect(t, got)

	// The status after it is clean, and the log has the message
	for worker_busy(&w) do time.sleep(5 * time.Millisecond)
	wait_for(&w, &last, proc(e: ^Event) -> bool {return false})
	testing.expect_value(t, len(last.entries), 0)
	log := git(t, dir, "log", "-1", "--format=%s")
	testing.expect_value(t, log, "Second commit")
}


// A push that failed carries what runs it again: git's full path, its
// arguments each whole (a branch named "a&calc;$(calc)" is one, never joined
// into a line a shell would read) and the folder it ran in
@(test)
test_failed_push_keeps_its_words :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "rerun")
	if !ok do return
	defer os.remove_all(dir)
	git(t, dir, "checkout", "-q", "-b", "a&calc;$(calc)")

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// No origin: the push fails, publishing the branch
	testing.expect_value(t, last.branch, "a&calc;$(calc)")
	testing.expect(t, worker_run(&w, .Push, op_args(.Push, &last)))
	rerun_folder = dir
	got, _ := wait_for(&w, &last, proc(e: ^Event) -> bool {
		d, is_done := e.(Remote_Done)
		is_push := is_done && d.op == .Push
		if !is_push do return false

		want := []string{"push", "--set-upstream", "origin", "a&calc;$(calc)"}
		same := len(d.args) == len(want)
		for arg, i in d.args {
			same &&= arg == want[i]
		}
		full_path := filepath.is_abs(d.program)
		return !d.ok && same && full_path && same_folder(d.cwd, rerun_folder)
	})
	testing.expect(t, got)
}


// The folder test_failed_push_keeps_its_words's push runs in
@(private = "file")
rerun_folder: string


// Whether two paths name one folder, whatever their separators and case
@(private = "file")
same_folder :: proc(a, b: string) -> bool {
	return strings.equal_fold(folder_key(a), folder_key(b))
}


// A folder's path with / for its separators and none at its end (temp)
@(private = "file")
folder_key :: proc(path: string) -> string {
	slashed, _ := strings.replace_all(path, `\`, "/", context.temp_allocator)
	return strings.trim_right(slashed, "/")
}


@(test)
test_worker_follows_commits_made_elsewhere :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "elsewhere")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)

	write(dir, "a.txt", "changed\n")
	worker_set_folder(&w, dir)
	got, _ := wait_for(&w, &last, is_status)
	testing.expect(t, got && len(last.entries) == 1)

	// A commit in "a terminal": the poll sees the index and the branch move
	git(t, dir, "commit", "-q", "-a", "-m", "elsewhere")
	clean := proc(e: ^Event) -> bool {
		s, ok := e.(Status_Ready)
		return ok && len(s.status.entries) == 0
	}
	got, _ = wait_for(&w, &last, clean)
	testing.expect(t, got)
}


// A commit made while a status is read, between its files and HEAD: the status
// is all about one commit, never files listed as staged under a HEAD that has
// them
@(test)
test_status_with_a_commit_made_meanwhile :: proc(t: ^testing.T) {
	library_init()
	defer library_shutdown()
	dir, ok := temp_repo(t, "commit-meanwhile")
	if !ok do return
	defer os.remove_all(dir)

	write(dir, "a.txt", "changed\n")
	git(t, dir, "add", "a.txt")
	r := open_test_repo(t, dir)
	defer repo_close(&r)

	status_files_listed = proc(r: ^Repo) {
		status_files_listed = nil
		commit := []string{"git", "commit", "-q", "-m", "meanwhile"}
		run(commit, r.info.workdir, nil, context.temp_allocator)
	}
	defer status_files_listed = nil
	s := status_of(t, &r)
	defer status_destroy(&s)

	testing.expect(t, status_files_listed == nil, "the commit was made")
	head := git(t, dir, "rev-parse", "HEAD")
	testing.expect_value(t, s.head, head[:SHORT_ID])
	testing.expect_value(t, len(s.entries), 0)
	testing.expect_value(t, s.counts[.Staged], 0)
}


// A file staged in "a terminal" while a status is read, after its files were
// listed: the poll sees it, though nothing changes after
@(test)
test_worker_sees_a_change_made_during_a_status :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "during-status")
	if !ok do return
	defer os.remove_all(dir)
	write(dir, "b.txt", "b\n")

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)
	if sync.guard(&w.mutex) {
		w.files_listed = proc(r: ^Repo) {
			run([]string{"git", "add", "b.txt"}, r.info.workdir, nil, context.temp_allocator)
		}
	}

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	got, _ := wait_for(&w, &last, is_status)
	testing.expect(t, got && has(&last, .Untracked, "b.txt", .Untracked))

	staged := proc(e: ^Event) -> bool {
		s, is_status := &e.(Status_Ready)
		return is_status && has(&s.status, .Staged, "b.txt", .Added)
	}
	got, _ = wait_for(&w, &last, staged)
	testing.expect(t, got, "the file staged meanwhile shows")
}


// An upstream set in "a terminal" while a status is read: a push after it,
// which moves only the upstream's ref, shows
@(test)
test_worker_follows_an_upstream_set_during_a_status :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "upstream-during")
	if !ok do return
	defer os.remove_all(dir)

	remote := fmt.tprintf("%s-remote", dir)
	defer os.remove_all(remote)
	git(t, dir, "init", "-q", "--bare", remote)
	git(t, dir, "remote", "add", "origin", remote)
	git(t, dir, "push", "-q", "origin", "HEAD:refs/heads/main")
	git(t, dir, "commit", "-q", "--allow-empty", "-m", "more")

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)
	if sync.guard(&w.mutex) {
		w.files_listed = proc(r: ^Repo) {
			set := []string{"git", "branch", "-q", "--set-upstream-to=origin/main"}
			run(set, r.info.workdir, nil, context.temp_allocator)
		}
	}

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	got, _ := wait_for(&w, &last, is_status)
	testing.expect(t, got && last.upstream == "origin/main" && last.ahead == 1)

	// Past the refreshes under way, so that only the poll can see the push
	time.sleep(1500 * time.Millisecond)
	for &e in worker_take(&w) do event_destroy(&e)

	git(t, dir, "push", "-q", "origin", "HEAD:refs/heads/main")
	pushed := proc(e: ^Event) -> bool {
		s, is_status := &e.(Status_Ready)
		return is_status && s.status.ahead == 0
	}
	got, _ = wait_for(&w, &last, pushed)
	testing.expect(t, got, "the push shows")
}


@(test)
test_worker_reports_failures :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "failures")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Nothing staged: the commit fails, with git's words
	testing.expect(t, worker_run(&w, .Commit, op_args(.Commit, &last), "Nothing\n"))
	failed := proc(e: ^Event) -> bool {
		d, ok := e.(Remote_Done)
		return ok && !d.ok && d.output != ""
	}
	got, _ := wait_for(&w, &last, failed)
	testing.expect(t, got)

	// Only git's words about credentials count as wanting them
	testing.expect(t, !auth_failed("fatal: No configured push destination."))
	testing.expect(t, auth_failed("fatal: Authentication failed for 'https://x'"))
}


// A refresh asked for right after a status waits out REFRESH_GAP, not the next
// poll
@(test)
test_worker_refreshes_after_the_gap :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "gap")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	start := time.tick_now()
	worker_refresh(&w)
	got, _ := wait_for(&w, &last, is_status)
	took := time.tick_since(start)
	testing.expect(t, got, "the status arrives")
	testing.expectf(t, took < POLL - REFRESH_GAP, "it came after %v", took)
}


// A status that fails is tried again. Failing once (the work tree changed while
// it was read), nothing is handed over but the status after it. Failing through
// its quick tries, the failure is handed over once, after their waits; then the
// worker rests and tries again on its own, and the status after it follows
@(test)
test_worker_retries_a_failed_status :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "retry")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Failing once: the retry's status, no failure
	write(dir, "a.txt", "changed\n")
	worker_fail_statuses(&w, 1)
	worker_refresh(&w)
	got, failures := wait_for(&w, &last, is_status)
	testing.expect(t, got, "the retry's status arrives")
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)
	testing.expect(t, has(&last, .Changes, "a.txt", .Modified))

	// Failing through the quick tries: handed over once, after their waits
	worker_fail_statuses(&w, STATUS_TRIES)
	start := time.tick_now()
	worker_refresh(&w)
	got, failures = wait_for(&w, &last, is_status_failure)
	reported := time.tick_now()
	testing.expect(t, got, "the failure is handed over")
	testing.expectf(t, len(failures) == 1, "failures handed over: %v", failures)
	quick := retry_wait(1) + retry_wait(2)
	took := time.tick_diff(start, reported)
	testing.expectf(t, took >= quick, "handed over after %v", took)

	// The worker rests, then tries again on its own
	testing.expect(t, rests(&w), "a failure handed over isn't busy")
	got, failures = wait_for(&w, &last, is_status)
	healed := time.tick_since(reported)
	testing.expect(t, got, "the status after it arrives unasked")
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)
	testing.expectf(t, healed >= retry_wait(STATUS_TRIES) - TICK_SLACK, "after %v", healed)
}


// Refreshes asked for during the quick tries count as tries, so a failure that
// lasts is handed over though they keep coming (a work tree being written).
// Once it was, a refresh asked for starts the tries over: failing once more, it
// is tried again at the quick pace, not the slow one
@(test)
test_worker_starts_the_tries_over :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "over")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Failing for good while refreshes keep being asked for
	worker_fail_statuses(&w, 1000)
	reported := false
	start := time.tick_now()
	for !reported && time.tick_since(start) < 3 * time.Second {
		worker_refresh(&w)
		time.sleep(50 * time.Millisecond)
		reported = len(take_events(&w, &last)) > 0
	}
	testing.expect(t, reported, "the failure is handed over")
	testing.expect(t, rests(&w), "then the worker rests")

	// Asked again, failing once more for the same reason
	worker_fail_statuses(&w, 1)
	start = time.tick_now()
	worker_refresh(&w)
	got, failures := wait_for(&w, &last, is_status)
	took := time.tick_since(start)
	testing.expect(t, got, "the status arrives")
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)
	testing.expectf(t, took < retry_wait(STATUS_TRIES), "it came after %v", took)
}


// While the status keeps failing the worker tries again on its own, each wait
// twice the last up to STATUS_RETRY_MAX, without handing the same failure over
// again; another reason is handed over once its quick tries fail
@(test)
test_worker_retries_slowly_while_it_fails :: proc(t: ^testing.T) {
	// The waits
	testing.expect_value(t, retry_wait(1), STATUS_RETRY)
	testing.expect_value(t, retry_wait(2), 2 * STATUS_RETRY)
	testing.expect_value(t, retry_wait(3), 4 * STATUS_RETRY)
	testing.expect_value(t, retry_wait(10), STATUS_RETRY_MAX)
	testing.expect_value(t, retry_wait(1000), STATUS_RETRY_MAX)

	dir, ok := temp_repo(t, "slowly")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Failing for good
	worker_fail_statuses(&w, 1000, "held open")
	worker_refresh(&w)
	got, failures := wait_for(&w, &last, is_status_failure)
	reported := time.tick_now()
	testing.expect(t, got && len(failures) == 1, "the failure is handed over")
	testing.expect(t, rests(&w), "a failure handed over isn't busy")

	// The next try comes after its wait, handing nothing over
	tried, in_time := next_try(&w)
	testing.expect(t, in_time, "tried again")
	if in_time {
		waited := time.tick_diff(reported, tried)
		wait := retry_wait(STATUS_TRIES)
		testing.expectf(t, waited >= wait - TICK_SLACK, "tried again after %v", waited)
		testing.expectf(t, waited < wait + time.Second, "tried again after %v", waited)
	}

	// What that try hands over, if anything, comes right after it
	time.sleep(200 * time.Millisecond)
	failures = take_events(&w, &last)
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)

	// Another reason, asked again: handed over once its quick tries failed
	worker_fail_statuses(&w, 1000, "deleted meanwhile")
	worker_refresh(&w)
	got, failures = wait_for(&w, &last, is_status_failure)
	testing.expect(t, got, "the new failure is handed over")
	testing.expectf(t, len(failures) == 1, "failures handed over: %v", failures)
	if len(failures) == 1 do testing.expect_value(t, failures[0], "deleted meanwhile")

	// Failing no more
	worker_fail_statuses(&w, 0)
	worker_refresh(&w)
	got, _ = wait_for(&w, &last, is_status)
	testing.expect(t, got, "the status arrives")
}


// An error's message without the system's line break, and the fallback for one
// that is only space (an empty problem would read as success)
@(test)
test_error_messages :: proc(t: ^testing.T) {
	testing.expect_value(t, error_message("could not open 'a'\r\n", "none"), "could not open 'a'")
	testing.expect_value(t, error_message(" \r\n", "none"), "none")
	testing.expect_value(t, error_message("", "none"), "none")
	testing.expect_value(t, error_message(nil, "none"), "none")
}


// How much earlier than its due time a try can look, the test seeing events a
// little after they happen
@(private = "file")
TICK_SLACK :: 50 * time.Millisecond


// Waits (2 s at most) until the worker has nothing to do; whether it did
@(private = "file")
rests :: proc(w: ^Worker) -> bool {
	for i := 0; i < 400 && worker_busy(w); i += 1 {
		time.sleep(5 * time.Millisecond)
	}
	return !worker_busy(w)
}


// Waits (5 s at most) for the next status the test made fail to be tried; when
@(private = "file")
next_try :: proc(w: ^Worker) -> (at: time.Tick, ok: bool) {
	left := forced_left(w)
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		if forced_left(w) < left do return time.tick_now(), true
		time.sleep(2 * time.Millisecond)
	}
	return {}, false
}


@(private = "file")
forced_left :: proc(w: ^Worker) -> int {
	sync.guard(&w.mutex)
	return w.fail_statuses
}


// Takes the events waiting, keeping a status in `last`; the failures among them
@(private = "file")
take_events :: proc(w: ^Worker, last: ^Status) -> [dynamic]string {
	failures := make([dynamic]string, context.temp_allocator)
	for &e in worker_take(w) {
		#partial switch f in e {
		case Op_Failed:     append(&failures, strings.clone(f.message, context.temp_allocator))
		case Status_Failed: append(&failures, strings.clone(f.message, context.temp_allocator))
		case Status_Ready:
			status_destroy(last)
			last^ = f.status
			e = nil
		}
		event_destroy(&e)
	}
	return failures
}


@(test)
test_worker_cancels_a_command :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "cancel")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Commands carry the stall limit
	testing.expect(t, worker_run(&w, .Fetch, {"git", "config", "http.lowSpeedTime"}))
	limited := proc(e: ^Event) -> bool {
		d, ok := e.(Remote_Done)
		return ok && d.ok && d.output == "60"
	}
	got, _ := wait_for(&w, &last, limited)
	testing.expect(t, got)

	// A command that would wait half a minute (a shell alias, so git runs a
	// process of its own) ends at once, cancelled, not failed
	for worker_running(&w) do time.sleep(5 * time.Millisecond)
	waiting := []string{"git", "-c", "alias.wait=!sleep 30", "wait"}
	testing.expect(t, worker_run(&w, .Fetch, waiting))
	time.sleep(300 * time.Millisecond)
	start := time.tick_now()
	worker_cancel(&w)

	cancelled := proc(e: ^Event) -> bool {
		d, ok := e.(Remote_Done)
		return ok && d.cancelled && !d.auth
	}
	got, _ = wait_for(&w, &last, cancelled)
	testing.expect(t, got)
	testing.expect(t, time.tick_since(start) < 5 * time.Second)
	testing.expect(t, !worker_running(&w))
}


@(private = "file")
clone_paths :: proc(paths: []string) -> []string {
	out := make([]string, len(paths))
	for p, i in paths do out[i] = strings.clone(p)
	return out
}
