package savefile

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"

// Files of save's own (the original moved aside, a temporary file) that
// couldn't be deleted when a save was done with them, as another program held
// them open: a sync client or an antivirus reading what just appeared. They
// are remembered and deleted once they are let go of (leftovers_delete, which
// the watcher thread calls). Only names save made in this run are here, so
// nothing else is ever deleted


@(private = "file")
RETRY_FIRST :: 500 * time.Millisecond // a leftover is tried again after this, then twice as long

@(private = "file")
RETRY_MAX :: time.Minute

@(private = "file")
LAST_STEP :: 50 * time.Millisecond // between tries in leftovers_finish

@(private = "file")
Leftover :: struct {
	path:   string, // owned
	record: string, // owned; its save's in the journal, which goes with it, or ""
	due:    time.Tick,
	wait:   time.Duration,
}

@(private = "file")
leftovers: struct {
	mutex: sync.Mutex,
	list:  [dynamic]Leftover, // on the heap, as any thread saves
	count: int, // the list's length, read without the mutex
}


// Deletes a file of save's own once the save has ended, now or once nothing
// holds it, its save's record then with it
@(private)
discard :: proc(path: string, record: string) {
	if delete_file(path) do return

	// Only that is left to do, should this run end first
	record := record_done(record)
	context.allocator = runtime.heap_allocator()
	sync.guard(&leftovers.mutex)
	if leftovers.list == nil {
		leftovers.list = make([dynamic]Leftover)
	}

	left := Leftover {
		path   = strings.clone(path),
		record = strings.clone(record),
		due    = time.tick_add(time.tick_now(), RETRY_FIRST),
		wait   = RETRY_FIRST,
	}
	append(&leftovers.list, left)
	sync.atomic_store(&leftovers.count, len(leftovers.list))
}


// Whether a leftover waits whose save has this record
@(private)
leftover_of :: proc(record: string) -> bool {
	sync.guard(&leftovers.mutex)
	for left in leftovers.list {
		if left.record == record do return true
	}
	return false
}


// Tries the leftovers whose turn it is again, or `all` of them. Returns those
// deleted (temp). Any thread; costs an atomic load while there are none
leftovers_delete :: proc(all := false) -> (deleted: []string) {
	if sync.atomic_load(&leftovers.count) == 0 do return nil

	// Those due, taken out while they are tried, so a save never waits for that
	now := time.tick_now()
	due := make([dynamic]Leftover, context.temp_allocator)
	if sync.guard(&leftovers.mutex) {
		for i := len(leftovers.list) - 1; i >= 0; i -= 1 {
			left := leftovers.list[i]
			if !all && time.tick_diff(now, left.due) > 0 {
				continue
			}

			append(&due, left)
			unordered_remove(&leftovers.list, i)
		}
	}

	gone := make([dynamic]string, context.temp_allocator)
	records := make([dynamic]string, context.temp_allocator)
	for &left in due {
		if delete_file(left.path) {
			append(&gone, strings.clone(left.path, context.temp_allocator))
			append(&records, strings.clone(left.record, context.temp_allocator))
			delete(left.path, runtime.heap_allocator())
			delete(left.record, runtime.heap_allocator())
			continue
		}

		left.wait = min(left.wait * 2, RETRY_MAX)
		left.due = time.tick_add(now, left.wait)
		sync.guard(&leftovers.mutex)
		append(&leftovers.list, left)
	}

	if sync.guard(&leftovers.mutex) {
		sync.atomic_store(&leftovers.count, len(leftovers.list))
	}

	// Their saves are over, but for those with another still held
	for record in records do record_end(record)
	return gone[:]
}


// Before the process ends: tries for up to `patience`, then lets go of those
// still held, which stay on disk until the next start (recover). Returns how
// many do
leftovers_finish :: proc(patience: time.Duration) -> (left: int) {
	start := time.tick_now()
	for {
		leftovers_delete(all = true)
		if sync.atomic_load(&leftovers.count) == 0 do break
		if time.tick_since(start) >= patience do break
		time.sleep(LAST_STEP)
	}

	sync.guard(&leftovers.mutex)
	left = len(leftovers.list)
	for l in leftovers.list {
		delete(l.path, runtime.heap_allocator())
		delete(l.record, runtime.heap_allocator())
	}
	delete(leftovers.list)
	leftovers.list = nil
	sync.atomic_store(&leftovers.count, 0)
	return left
}
