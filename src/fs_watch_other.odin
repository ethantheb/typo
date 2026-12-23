#+build !windows
package editor

import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "listing"

// The watcher's notifications elsewhere: the folder is walked every
// TREE_POLL and compared with the walk before (inotify isn't recursive and
// FSEvents needs CoreServices bindings; either can replace this behind the same
// procedures). Folders the finder ignores are walked only where something in
// them is shown


@(private = "file")
TREE_POLL :: 2 * time.Second

@(private = "file")
TREE_POLL_MAX :: 200_000 // entries; a bigger folder is only watched this far

@(private = "file")
Snapshot_Entry :: struct {
	stamp:  File_Stamp,
	is_dir: bool,
}

Watch_Platform :: struct {
	wake:      sync.Sema,
	root:      string,                    // owned; "" when not watching
	snapshot:  map[string]Snapshot_Entry, // path (owned) -> what it was at the last walk
	next_walk: time.Tick,
}


platform_init :: proc(p: ^Watch_Platform) {}


platform_destroy :: proc(p: ^Watch_Platform) {
	platform_close(p)
}


platform_open :: proc(p: ^Watch_Platform, root: string) -> bool {
	p.root = strings.clone(root)
	walk_snapshot(p.root, nil, &p.snapshot)
	p.next_walk = time.tick_add(time.tick_now(), TREE_POLL)
	return true
}


platform_close :: proc(p: ^Watch_Platform) {
	clear_snapshot(&p.snapshot)
	delete(p.snapshot)
	delete(p.root)
	p.snapshot = nil
	p.root = ""
}


platform_active :: proc(p: ^Watch_Platform) -> bool {
	return p.root != ""
}


// The walk goes by path, so it always looks at what is there now
platform_still_there :: proc(p: ^Watch_Platform, root: string) -> bool {
	return true
}


platform_is_folder :: proc(path: string) -> bool {
	return os.is_dir(path)
}


// Waits for the watcher thread, told to stop, to end
platform_join :: proc(t: ^thread.Thread) {
	thread.join(t)
}


platform_interrupt :: proc(t: ^thread.Thread) {}


// Ends a wait early. Safe from any thread
platform_wake :: proc(p: ^Watch_Platform) {
	sync.sema_post(&p.wake)
}


// Waits up to `timeout`, walking the folder when due (the ignored folders in
// `inside` too) and appending what changed since the last walk to `events`.
// Never reports an overflow
platform_wait :: proc(
	p: ^Watch_Platform,
	root: string,
	timeout: time.Duration,
	inside: ^Watch_Inside,
	events: ^[dynamic]Watch_Event,
) -> (
	overflow: bool,
) {
	wait := timeout
	if p.root != "" {
		wait = min(wait, max(time.tick_diff(time.tick_now(), p.next_walk), 0))
	}
	if sync.sema_wait_with_timeout(&p.wake, wait) do return false
	if p.root == "" || time.tick_diff(p.next_walk, time.tick_now()) < 0 {
		return false
	}

	// The walk, compared with the one before
	now: map[string]Snapshot_Entry
	walk_snapshot(p.root, inside, &now)
	for path, entry in now {
		before, found := p.snapshot[path]
		switch {
		case !found:
			append(events, Watch_Event{strings.clone(path, context.temp_allocator), .Added})
		case !entry.is_dir && before.stamp != entry.stamp:
			append(events, Watch_Event{strings.clone(path, context.temp_allocator), .Modified})
		}
	}
	for path in p.snapshot {
		if path in now do continue
		append(events, Watch_Event{strings.clone(path, context.temp_allocator), .Removed})
	}

	clear_snapshot(&p.snapshot)
	delete(p.snapshot)
	p.snapshot = now
	p.next_walk = time.tick_add(time.tick_now(), TREE_POLL)
	return false
}


// Every file and folder under root. Inside ignored folders only those holding
// an open file or shown in the tree (`inside`, if any) are looked in
@(private = "file")
walk_snapshot :: proc(root: string, inside: ^Watch_Inside, out: ^map[string]Snapshot_Entry) {
	Folder :: struct {
		path:    string,
		ignored: bool, // an ignored folder, or inside one
	}
	stack := make([dynamic]Folder, context.temp_allocator)
	append(&stack, Folder{strings.trim_right(root, "/"), false})

	for len(stack) > 0 && len(out) < TREE_POLL_MAX {
		dir := pop(&stack)
		entries, ok := listing.list_directory(dir.path)
		if !ok do continue

		for e in entries {
			path := strings.concatenate({dir.path, "/", e.name})
			stamp, _ := file_stamp(path)
			out[path] = {stamp, e.is_dir}
			if !e.is_dir || e.is_link {
				continue
			}

			ignored := dir.ignored || slice.contains(FINDER_IGNORED_DIRS[:], e.name)
			if ignored && !inside_folder(inside, path) {
				continue
			}

			append(&stack, Folder{strings.clone(path, context.temp_allocator), ignored})
		}
	}
}


@(private = "file")
clear_snapshot :: proc(m: ^map[string]Snapshot_Entry) {
	for path in m do delete(path)
	clear(m)
}


// --- Reading files -----------------------------------------------------------------

// A file's size and modification time. Missing only when it isn't there; any
// other failure says nothing about whether it is
file_stamp :: proc(path: string) -> (stamp: File_Stamp, err: Read_Error) {
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err == .Not_Exist do return {}, .Missing
	if stat_err != nil do return {}, .Failed

	return {info.size, time.to_unix_nanoseconds(info.modification_time)}, .None
}


// Reads a file, whole or its first `most` bytes. Files here aren't locked
// against reading, so never Busy
read_file_shared :: proc(
	path: string,
	allocator := context.allocator,
	most := max(int),
) -> (
	[]u8,
	Read_Error,
) {
	if most < max(int) {
		f, open_err := os.open(path)
		if open_err != nil {
			return nil, os.exists(path) ? .Failed : .Missing
		}
		defer os.close(f)

		start := make([]u8, most, allocator)
		n, _ := os.read_full(f, start)
		return start[:max(n, 0)], .None
	}

	data, err := os.read_entire_file(path, allocator)
	if err == nil do return data, .None
	if !os.exists(path) do return nil, .Missing
	return nil, .Failed
}
