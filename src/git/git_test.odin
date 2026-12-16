package git

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import lg "../../vendor/libgit2"
import "../process"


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
@(private = "file")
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


@(private = "file")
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


@(private = "file")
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
	testing.expect_value(t, discard(&r, {"a.txt"}), "")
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

@(private = "file")
test_wake :: proc "contextless" (data: rawptr) {}


// Takes the worker's events until `want` returns true for one, or 10 s pass;
// returns whether it did. Statuses are kept in `last`
@(private = "file")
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
			if f, failed := e.(Op_Failed); failed {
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


@(private = "file")
is_status :: proc(e: ^Event) -> bool {
	_, ok := e.(Status_Ready)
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
