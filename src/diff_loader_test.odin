package editor

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"
import "diff"
import "git"

// The diff loader's threads: a slow job holds up only its own kind, a view
// closed cancels its job, and quitting doesn't wait for one that can't be cut
// short. And what they refuse to read: versions too large. The slow jobs are
// before_load waiting to be let go


// The lanes held, and how a held job ends
@(private = "file")
held: struct {
	lanes:    bit_set[Load_Lane], // set while the threads aren't running
	stubborn: bool,               // canceling doesn't end it
	release:  bool,               // atomic
	seen:     [Load_Lane]int,     // atomic; jobs each thread began
	left:     int,                // atomic; held jobs that ended
}


@(private = "file")
hold_job :: proc(lane: Load_Lane, cancel: ^bool) {
	sync.atomic_add(&held.seen[lane], 1)
	if lane not_in held.lanes do return

	for !sync.atomic_load(&held.release) {
		canceled := sync.atomic_load(cancel) && !held.stubborn
		if canceled do break
		time.sleep(time.Millisecond)
	}
	sync.atomic_add(&held.left, 1)
}


// Runs frames until `done`, 10 seconds at most. Whether it was
@(private = "file")
frames_until :: proc(done: proc() -> bool) -> bool {
	for _ in 0 ..< 2000 {
		git_marks_frame()
		diff_views_frame()
		if done() do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}


@(private = "file")
loader_begin :: proc(lanes: bit_set[Load_Lane], stubborn := false) {
	held = {lanes = lanes, stubborn = stubborn}
	before_load = hold_job
	diff_load_init()
}


@(private = "file")
loader_end :: proc() {
	sync.atomic_store(&held.release, true)
	diff_load_destroy()
	before_load = nil
}


@(private = "file")
first_editor :: proc() -> ^Editor {
	for p in g.panes.open {
		e, is_editor := p.content.(^Editor)
		if is_editor do return e
	}
	return nil
}


@(private = "file")
marks_known :: proc() -> bool {
	return first_editor().changes.known
}


@(private = "file")
diff_held :: proc() -> bool {
	return sync.atomic_load(&held.seen[.Diffs]) > 0
}


// While a diff loads, and a large file's marks do, a small file's marks land;
// the diff's pane closed, its job ends early
@(test)
test_a_slow_diff_holds_up_no_marks :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "loader-slow", "a.txt", "one\ntwo\nthree\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	loader_begin({.Diffs, .Large_Marks})
	defer loader_end()

	// A diff whose load waits
	write_in(dir, "a.txt", "one\nTWO\nthree\n")
	dv := new(Diff_View)
	diff_view_open(dv, git_full_path("a.txt"), .Changes)
	diff_pane := Pane{id = 900, content = dv}
	append(&g.panes.open, &diff_pane)
	testing.expect(t, frames_until(diff_held), "the diff's load doesn't begin")

	// Marks of a large file, waiting too
	text := strings.repeat("a line\n", MARKS_QUICK_BYTES / 7 + 1, context.temp_allocator)
	large := Marks_Job {
		id      = 1 << 40,
		serial  = 1,
		workdir = strings.clone(g.git.info.workdir),
		rel     = strings.clone("large.txt"),
	}
	b: buffer.Buffer
	buffer.buffer_init(&b, slice.clone(transmute([]u8)text))
	defer buffer.buffer_destroy(&b)
	large.snap = buffer.snapshot(&b)
	_, done := marks_load_post(large)
	testing.expect(t, !done)

	// A small file's marks land meanwhile
	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "one\nTWO\nthree\n")
	testing.expect(t, frames_until(marks_known), "the marks wait for the slow jobs")
	testing.expect_value(t, len(e.changes.hunks), 1)
	testing.expect_value(t, dv.status, Diff_Status.Loading)

	// Closing the diff ends its job, though nothing let it go
	unordered_remove(&g.panes.open, 0)
	diff_view_close(dv)
	free(dv)
	ended := frames_until(proc() -> bool {return sync.atomic_load(&held.left) > 0})
	testing.expect(t, ended, "the closed diff's load goes on")
}


// A small text whose committed version is large: its marks move to the thread
// for large files
@(test)
test_marks_against_a_large_version :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	text := strings.repeat("a line\n", MARKS_QUICK_BYTES / 7 + 1, context.temp_allocator)
	dir := temp_repo(t, "loader-large", "a.txt", text)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()
	loader_begin({})
	defer loader_end()

	pane: Pane
	e := open_repo_editor(&pane, git_full_path("a.txt"), "a line\n")
	testing.expect(t, frames_until(marks_known), "no marks")
	testing.expect_value(t, len(e.changes.hunks), 1)
	testing.expect_value(t, sync.atomic_load(&held.seen[.Large_Marks]), 1)
}


// Quitting while a load is in a step that can't be cut short: typo goes on
// after LOADER_STOP_WAIT, the thread left to itself
@(test)
test_quitting_leaves_a_stuck_load :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "loader-quit", "a.txt", "one\n")
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// What the thread keeps isn't the test's to free
	{
		context.allocator = runtime.heap_allocator()
		loader_begin({.Diffs}, stubborn = true)
		job := Diff_Job {
			view    = 1 << 40,
			workdir = strings.clone(dir),
			rel     = strings.clone("a.txt"),
			path    = strings.clone(git_full_path("a.txt")),
		}
		diff_load_post(job)
	}
	testing.expect(t, frames_until(diff_held), "the load doesn't begin")

	since := time.tick_now()
	diff_load_destroy()
	took := time.tick_since(since)
	testing.expectf(t, took < 4 * LOADER_STOP_WAIT, "quitting took %v", took)
	testing.expect_value(t, sync.atomic_load(&held.left), 0)

	// Let go, so the thread ends before the folder is deleted
	sync.atomic_store(&held.release, true)
	for sync.atomic_load(&held.left) == 0 do time.sleep(time.Millisecond)
	time.sleep(50 * time.Millisecond)
	before_load = nil
}


// A file over DIFF_LARGE_BYTES isn't diffed until asked for; nor has it marks
@(test)
test_diff_of_a_file_too_large :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.ask_above_mb
	defer g.settings.ask_above_mb = saved
	g.settings.ask_above_mb = 1

	line := "a line of text that goes on for a while\n"
	text := strings.repeat(line, DIFF_LARGE_BYTES / len(line) + 1, context.temp_allocator)
	dir := temp_repo(t, "loader-too-large", "a.txt", text)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// The committed version is what is too large
	write_in(dir, "a.txt", "a line\n")
	dv := new(Diff_View)
	diff_view_open(dv, git_full_path("a.txt"), .Changes)
	pane := Pane{id = 900, content = dv}
	append(&g.panes.open, &pane)
	diff_views_frame()
	testing.expect_value(t, dv.status, Diff_Status.Too_Large)
	testing.expect_value(t, dv.size, len(text))

	// The one on disk
	write_in(dir, "b.txt", text)
	diff_view_open(dv, git_full_path("b.txt"), .Untracked)
	diff_views_frame()
	testing.expect_value(t, dv.status, Diff_Status.Too_Large)

	// A new status doesn't load it either; asking does
	diff_views_follow_status()
	diff_views_frame()
	testing.expect_value(t, dv.status, Diff_Status.Too_Large)
	diff_load_anyway(dv)
	diff_views_frame()
	testing.expect_value(t, dv.status, Diff_Status.Ready)
	testing.expect_value(t, len(dv.rows.hunks), 1)

	// No marks against the large version
	editor_pane: Pane
	e := open_repo_editor(&editor_pane, git_full_path("a.txt"), "a line\n")
	git_marks_frame()
	testing.expect(t, e.changes.known)
	testing.expect_value(t, len(e.changes.hunks), 0)
}


// A binary file too large says it is binary, whichever version is large, and
// isn't offered to be loaded all the same
@(test)
test_diff_of_a_large_binary_file :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	data := make([]u8, DIFF_LARGE_BYTES + 1, context.temp_allocator)
	slice.fill(data, 'a')
	data[BINARY_SNIFF - 1] = 0
	dir := temp_repo(t, "loader-binary", "a.bin", string(data))
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// The committed version, loose, then in a pack
	write_in(dir, "a.bin", "a line\n")
	testing.expect_value(t, diff_status_of("a.bin", .Changes), Diff_Status.Binary)
	run_git(t, dir, "gc", "-q")
	testing.expect_value(t, diff_status_of("a.bin", .Changes), Diff_Status.Binary)

	// The one on disk
	write_in(dir, "b.bin", string(data))
	testing.expect_value(t, diff_status_of("b.bin", .Untracked), Diff_Status.Binary)

	// Its start is read up to where it is asked for; a packed one's only if it
	// is small enough to be read whole
	git.library_init()
	defer git.library_shutdown()
	repo: git.Repo
	_, _ = git.repo_open(&repo, dir)
	defer git.repo_close(&repo)
	id, _ := git.version_id(&repo, "a.bin", .Head)
	start := git.blob_start(&repo, id, BINARY_SNIFF, len(data))
	testing.expect(t, slice.equal(start, data[:BINARY_SNIFF]))
	testing.expect_value(t, len(git.blob_start(&repo, id, BINARY_SNIFF, len(data) - 1)), 0)

	run_git(t, dir, "add", "b.bin")
	write_in(dir, "c.txt", "short")
	run_git(t, dir, "add", "c.txt")
	id, _ = git.version_id(&repo, "c.txt", .Index)
	start = git.blob_start(&repo, id, BINARY_SNIFF, 0)
	testing.expect_value(t, string(start), "short")
}


// What a new diff view of a file shows once loaded
@(private = "file")
diff_status_of :: proc(name: string, area: git.Area) -> Diff_Status {
	dv := new(Diff_View)
	diff_view_open(dv, git_full_path(name), area)
	pane := Pane{id = 900, content = dv}
	append(&g.panes.open, &pane)
	diff_views_frame()

	status := dv.status
	pop(&g.panes.open)
	diff_view_close(dv)
	free(dv)
	return status
}


// Every line changed, each long: finding the changed words takes no memory
// that lasts past each pair of lines
@(test)
test_changed_words_let_go_of_their_memory :: proc(t: ^testing.T) {
	LINES :: 2000
	old_line := strings.repeat("word, ", WORD_LINE_MAX / 6, context.temp_allocator)
	new_line := strings.repeat("word; ", WORD_LINE_MAX / 6, context.temp_allocator)
	old_text := strings.repeat(join_line(old_line), LINES, context.temp_allocator)
	new_text := strings.repeat(join_line(new_line), LINES, context.temp_allocator)

	a, b: buffer.Buffer
	buffer.buffer_init(&a, slice.clone(transmute([]u8)old_text))
	buffer.buffer_init(&b, slice.clone(transmute([]u8)new_text))
	defer buffer.buffer_destroy(&a)
	defer buffer.buffer_destroy(&b)

	before := temp_memory_held()
	old, new := hunk_words([]diff.Line_Hunk{{0, LINES, 0, LINES}}, &a, &b)
	kept := temp_memory_held() - before
	delete(old)
	delete(new)
	testing.expectf(t, kept < 1 << 20, "%d KB kept", kept >> 10)
}


// What this thread's temp allocator holds, block by block
@(private = "file")
temp_memory_held :: proc() -> int {
	held := 0
	block := runtime.global_default_temp_allocator_data.arena.curr_block
	for block != nil {
		held += int(block.capacity)
		block = block.prev
	}
	return held
}


@(private = "file")
join_line :: proc(line: string) -> string {
	return strings.concatenate({line, "\n"}, context.temp_allocator)
}


// A blob's size comes from its header
@(test)
test_blob_size :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_repo(t, "blob-size", "a.txt", "one\ntwo\n")
	if dir == "" do return
	defer os.remove_all(dir)
	git.library_init()
	defer git.library_shutdown()

	repo: git.Repo
	found, _ := git.repo_open(&repo, dir)
	defer git.repo_close(&repo)
	testing.expect(t, found)
	id, _ := git.version_id(&repo, "a.txt", .Head)
	testing.expect_value(t, git.blob_size(&repo, id), len("one\ntwo\n"))
	testing.expect_value(t, git.blob_size(&repo, {}), 0)
}
