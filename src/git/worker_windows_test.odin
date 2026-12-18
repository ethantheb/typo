#+build windows
package git

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:time"


// A changed file another program holds open, sharing nothing, can't be read, so
// a status fails while it is held. Let go before the worker's quick tries run
// out, nothing but the status after it is handed over; held through them, the
// failure is, and once it is let go the worker's next try lists the change
@(test)
test_worker_status_of_a_file_held_open :: proc(t: ^testing.T) {
	dir, ok := temp_repo(t, "held")
	if !ok do return
	defer os.remove_all(dir)

	w: Worker
	worker_start(&w, test_wake, nil)
	defer worker_stop(&w)

	last: Status
	defer status_destroy(&last)
	worker_set_folder(&w, dir)
	wait_for(&w, &last, is_status)

	// Held for a moment, longer than libgit2's own retries of a file in use
	path := change_in_place(dir, "ONE\ntwo\nthree\n", 10 * time.Second)
	held := hold(path)
	testing.expect(t, held != win.INVALID_HANDLE_VALUE, "the file is held")
	worker_refresh(&w)
	time.sleep(2 * STATUS_RETRY)
	win.CloseHandle(held)

	got, failures := wait_for(&w, &last, is_status)
	testing.expect(t, got, "the status after it is let go arrives")
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)
	testing.expect(t, has(&last, .Changes, "a.txt", .Modified))

	// Held through every try
	change_in_place(dir, "ONE\nTWO\nthree\n", 20 * time.Second)
	held = hold(path)
	testing.expect(t, held != win.INVALID_HANDLE_VALUE, "the file is held again")
	worker_refresh(&w)
	got, failures = wait_for(&w, &last, is_status_failure)
	win.CloseHandle(held)
	testing.expect(t, got, "the failure is handed over")
	testing.expectf(t, len(failures) == 1, "failures handed over: %v", failures)
	for f in failures {
		testing.expectf(t, f == strings.trim_space(f), "the system's line break is left: %q", f)
	}

	// Let go, changing nothing: the worker's own retry reads it
	got, failures = wait_for(&w, &last, is_status)
	testing.expect(t, got, "the next status arrives")
	testing.expectf(t, len(failures) == 0, "failures handed over: %v", failures)
	testing.expect(t, has(&last, .Changes, "a.txt", .Modified))
}


// Rewrites a.txt with text of its size, its time `ahead` of now, so a status
// has to read it to know whether it changed; its path (temp)
@(private = "file")
change_in_place :: proc(dir, text: string, ahead: time.Duration) -> string {
	write(dir, "a.txt", text)
	path := fmt.tprintf("%s/a.txt", dir)
	later := time.time_add(time.now(), ahead)
	_ = os.change_times(path, later, later)
	return path
}


// Opens a file sharing nothing, as some programs do while they write it
@(private = "file")
hold :: proc(path: string) -> win.HANDLE {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	return win.CreateFileW(wide, win.GENERIC_READ, 0, nil, win.OPEN_EXISTING, 0, nil)
}
