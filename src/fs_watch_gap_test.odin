package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Tests of the watcher where it could go blind: the folder deleted, renamed or
// replaced under it and back again, and what is shown from inside the folders
// the finder ignores, where everything else is dropped. The watcher's own
// thread runs, on real folders


@(private = "file")
PATIENCE :: 10 * time.Second // for something that should happen

@(private = "file")
SETTLED :: WATCH_QUIET + 150 * time.Millisecond // a burst would have been handed over

@(private)
QUICK :: Watch_Pace {
	poll       = 100 * time.Millisecond,
	check      = 200 * time.Millisecond,
	reopen_min = 100 * time.Millisecond,
}


// A fresh folder for a test (temp)
@(private = "file")
fresh_dir :: proc(t: ^testing.T, name: string) -> string {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, err := os.make_directory_temp(base, name, context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	return dir
}


@(private = "file")
at :: proc(parts: ..string) -> string {
	return strings.join(parts, os.Path_Separator_String, context.temp_allocator)
}


@(private = "file")
write :: proc(path, text: string) {
	_ = os.write_entire_file(path, transmute([]u8)text)
}


// Watches a folder, with the watcher quick to look again
@(private = "file")
start_watching :: proc(root: string, dirs: []string) {
	watch_pace = QUICK

	watch_init()
	watch_set_root(root)
	watch_set_dirs(dirs)
	time.sleep(SETTLED)
	for r in watch_take() do watch_result_destroy(r)
}


@(private = "file")
stop_watching :: proc() {
	watch_destroy()
	watch_pace = WATCH_PACE
}


// What the watcher handed over in a while
@(private = "file")
Seen :: struct {
	batches:   int,
	listed:    bool, // a folder's listing with the name waited for
	outside:   bool,
	structure: bool,
	changed:   bool, // the open file has a version with the text waited for
	missing:   bool,
}

@(private = "file")
Until :: enum {
	Time_Is_Up,
	Listed,
	Changed,
	Missing,
}


// Takes what is handed over until it is what a test waits for, or `limit`
@(private = "file")
watch_for :: proc(until: Until, limit: time.Duration, name := "", text := "") -> (seen: Seen) {
	start := time.tick_now()
	for time.tick_since(start) < limit {
		for r in watch_take() {
			switch r in r {
			case Watch_Batch:
				seen.batches += 1
				seen.outside |= r.outside
				seen.structure |= r.structure
				for l in r.listings {
					for e in l.entries do seen.listed |= e.name == name
				}
			case File_Changed:
				seen.changed |= string(r.version.data) == text
			case File_Missing:
				seen.missing = true
			case Reload_Ready:
			}
			watch_result_destroy(r)
		}

		switch until {
		case .Time_Is_Up:
		case .Listed:  if seen.listed do return
		case .Changed: if seen.changed do return
		case .Missing: if seen.missing do return
		}
		time.sleep(5 * time.Millisecond)
	}
	return
}


@(private = "file")
open_file :: proc(path: string) {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	stamp, _ := file_stamp(path)
	watch_file_open(path, file_hash(data), stamp, true)
}


// --- The folder going away ---------------------------------------------------------

// The folder deleted and made again, as a clean checkout does: what is in it
// then is listed without anything more happening, and later changes come
@(test)
test_watch_follows_a_folder_made_again :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	base := fresh_dir(t, "typo-watch-again")
	defer os.remove_all(base)
	root := at(base, "project")
	_ = os.make_directory(root)

	start_watching(root, {root})
	defer stop_watching()

	// Gone for a few tries
	testing.expect_value(t, os.remove_all(root), nil)
	watch_for(.Time_Is_Up, 500 * time.Millisecond)
	testing.expect_value(t, os.make_directory(root), nil)
	write(at(root, "first.txt"), "made with the folder")
	seen := watch_for(.Listed, PATIENCE, "first.txt")
	testing.expect(t, seen.listed, "the new folder isn't listed")
	testing.expect(t, seen.outside && seen.structure, "Git and the finder aren't told")

	write(at(root, "second.txt"), "made later")
	seen = watch_for(.Listed, PATIENCE, "second.txt")
	testing.expect(t, seen.listed, "changes in the new folder aren't seen")
}


// The folder renamed, another then in its place: the system goes on watching
// the one renamed, whose changes aren't the project's
@(test)
test_watch_follows_the_path_not_the_folder :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	base := fresh_dir(t, "typo-watch-renamed")
	defer os.remove_all(base)
	root := at(base, "project")
	_ = os.make_directory(root)
	write(at(root, "open.txt"), "before")

	start_watching(root, {root})
	defer stop_watching()
	open_file(at(root, "open.txt"))
	defer unwatch_file(at(root, "open.txt"))

	testing.expect_value(t, os.rename(root, at(base, "moved")), nil)
	seen := watch_for(.Missing, PATIENCE)
	testing.expect(t, seen.missing, "the open file isn't reported gone")

	_ = os.make_directory(root)
	write(at(root, "open.txt"), "another")
	seen = watch_for(.Changed, PATIENCE, text = "another")
	testing.expect(t, seen.changed, "the open file's new version isn't seen")

	// Changes now come from the one in its place
	watch_for(.Time_Is_Up, SETTLED)
	write(at(root, "here.txt"), "")
	seen = watch_for(.Listed, PATIENCE, "here.txt")
	testing.expect(t, seen.listed, "the folder in its place isn't watched")
	watch_for(.Time_Is_Up, SETTLED)
	write(at(base, "moved", "there.txt"), "")
	seen = watch_for(.Time_Is_Up, SETTLED)
	testing.expect_value(t, seen.batches, 0)
}


// A folder that isn't there when the project opens is watched once it is, and
// the watcher stops at once while it waits for it
@(test)
test_watch_waits_for_a_missing_folder :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	base := fresh_dir(t, "typo-watch-late")
	defer os.remove_all(base)
	root := at(base, "project")

	start_watching(root, {root})
	_ = os.make_directory(root)
	write(at(root, "late.txt"), "")
	seen := watch_for(.Listed, PATIENCE, "late.txt")
	testing.expect(t, seen.listed, "it isn't watched once there")

	// Another project, not there: stopping doesn't wait for the next try
	watch_pace.reopen_min = WATCH_REOPEN_MAX
	watch_set_root(at(base, "nowhere"))
	time.sleep(50 * time.Millisecond)
	start := time.tick_now()
	stop_watching()
	took := time.tick_since(start)
	testing.expectf(t, took < 2 * time.Second, "stopping took %v", took)
}


// A wait that took far longer than asked was the machine asleep; one a busy
// machine made a little late wasn't
@(test)
test_sleep_is_told_from_a_late_wait :: proc(t: ^testing.T) {
	testing.expect(t, !wait_overslept(time.Second, time.Second))
	testing.expect(t, !wait_overslept(time.Second, 3 * time.Second))
	testing.expect(t, !wait_overslept(0, WATCH_SLEPT))
	testing.expect(t, wait_overslept(time.Second, time.Minute))
}


// --- Ignored folders ---------------------------------------------------------------

@(private = "file")
BUILD_FILES :: 1000


// A build writing into an ignored folder nobody has open wakes nothing, though
// the folder was expanded once and Windows reports it written to itself
@(test)
test_builds_nobody_looks_at_are_free :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := fresh_dir(t, "typo-watch-build")
	defer os.remove_all(root)
	target := at(root, "target")
	_ = os.make_directory(target)
	write(at(root, "main.rs"), "")

	start_watching(root, {root})
	defer stop_watching()
	open_file(at(root, "main.rs"))
	defer unwatch_file(at(root, "main.rs"))

	_ = os.make_directory(at(target, "debug"))
	for i in 0 ..< BUILD_FILES {
		folder := i % 2 == 0 ? target : at(target, "debug")
		write(at(folder, fmt.tprintf("%d.o", i)), "object")
	}
	seen := watch_for(.Time_Is_Up, SETTLED)
	testing.expect_value(t, seen, Seen{})

	// A file with such a name isn't such a folder, and the rest goes on
	write(at(root, "venv"), "one")
	watch_for(.Time_Is_Up, SETTLED)
	write(at(root, "venv"), "written again")
	seen = watch_for(.Time_Is_Up, SETTLED)
	testing.expect(t, seen.outside, "a file named as an ignored folder isn't followed")
}


// An open file in an ignored folder reloads, is reported gone when a folder it
// is in is moved away, and comes back, as npm install does it. Its
// neighbours' changes wake nothing
@(test)
test_open_file_in_ignored_folder_is_followed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := fresh_dir(t, "typo-watch-ignored")
	defer os.remove_all(root)
	pkg := at(root, "node_modules", "pkg")
	_ = os.make_directory_all(at(pkg, "lib"))
	path := at(pkg, "lib", "index.d.ts")
	write(path, "one")

	start_watching(root, {root})
	defer stop_watching()
	open_file(path)
	defer unwatch_file(path)

	write(path, "two")
	seen := watch_for(.Changed, PATIENCE, text = "two")
	testing.expect(t, seen.changed, "the new version isn't seen")
	testing.expect_value(t, seen.batches, 0)

	write(at(pkg, "lib", "other.d.ts"), "")
	seen = watch_for(.Time_Is_Up, SETTLED)
	testing.expect_value(t, seen, Seen{})

	// Moved aside with its folder, then another version in its place
	aside := at(root, "node_modules", ".pkg-old")
	testing.expect_value(t, os.rename(pkg, aside), nil)
	seen = watch_for(.Missing, PATIENCE)
	testing.expect(t, seen.missing, "it isn't reported gone")

	_ = os.make_directory_all(at(pkg, "lib"))
	write(path, "three")
	seen = watch_for(.Changed, PATIENCE, text = "three")
	testing.expect(t, seen.changed, "it isn't seen come back")
	testing.expect(t, !seen.outside, "the Git status was asked for")
}


// A folder shown open in an ignored one follows what is added to it, without
// the finder's index or the Git status thrown away; closed, it doesn't, and
// opened again it is listed again
@(test)
test_folder_shown_in_ignored_one_is_followed :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := fresh_dir(t, "typo-watch-shown")
	defer os.remove_all(root)
	target := at(root, "target")
	debug := at(target, "debug")
	_ = os.make_directory_all(debug)

	start_watching(root, {root, target, debug})
	defer stop_watching()
	write(at(debug, "a.o"), "")
	seen := watch_for(.Listed, PATIENCE, "a.o")
	testing.expect(t, seen.listed, "a file added there isn't listed")
	testing.expect(t, !seen.outside && !seen.structure, "it made more than the tree stale")

	// Written again: the listing is the same
	watch_for(.Time_Is_Up, SETTLED)
	write(at(debug, "a.o"), "more")
	seen = watch_for(.Time_Is_Up, SETTLED)
	testing.expect_value(t, seen, Seen{})

	// Closed, written to, and opened again
	watch_set_dirs({root, target})
	time.sleep(50 * time.Millisecond)
	write(at(debug, "b.o"), "")
	seen = watch_for(.Time_Is_Up, SETTLED)
	testing.expect_value(t, seen, Seen{})
	watch_set_dirs({root, target, debug})
	seen = watch_for(.Listed, PATIENCE, "b.o")
	testing.expect(t, seen.listed, "it isn't listed again when shown again")
}


// The tree has its ignored folders followed only while they are shown open,
// the others once they were listed
@(test)
test_tree_follows_ignored_folders_shown_open :: proc(t: ^testing.T) {
	root := fresh_dir(t, "typo-watch-tree")
	defer os.remove_all(root)
	src, target := at(root, "src"), at(root, "target")
	debug := at(target, "debug")
	_ = os.make_directory(src)
	_ = os.make_directory_all(debug)

	ws: Workspace
	workspace_open(&ws, root)
	defer workspace_destroy(&ws)
	workspace_expand(&ws, {src, target, debug})
	expect_dirs(t, &ws, {root, src, target, debug})

	// Collapsed, each says the folders followed changed if they did
	version := ws.loaded_version
	toggle(&ws, src)
	testing.expect_value(t, ws.loaded_version, version)
	expect_dirs(t, &ws, {root, src, target, debug})
	toggle(&ws, target)
	testing.expect(t, ws.loaded_version != version, "the watcher isn't told")
	expect_dirs(t, &ws, {root, src})

	// Shown again by a file opened in it
	version = ws.loaded_version
	workspace_reveal(&ws, at(debug, "a.o"))
	testing.expect(t, ws.loaded_version != version, "the watcher isn't told")
	expect_dirs(t, &ws, {root, src, target, debug})
}


@(private = "file")
toggle :: proc(ws: ^Workspace, path: string) {
	for n, i in ws.nodes {
		if n.path == path {
			workspace_toggle(ws, i)
			return
		}
	}
}


@(private = "file")
expect_dirs :: proc(t: ^testing.T, ws: ^Workspace, want: []string, loc := #caller_location) {
	got := workspace_loaded_dirs(ws)
	same := len(got) == len(want)
	for dir, i in want {
		if same do same = got[i] == dir
	}
	testing.expectf(t, same, "%v followed, expected %v", got, want, loc = loc)
}
