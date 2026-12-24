#+build windows
package process

import "core:os"
import "core:testing"

// Which process has an id: found by opening it, else in the system's list


// Both ways tell the same of a process that may be opened, and the list tells of
// the System process (always 4), which may not
@(test)
test_process_start_times :: proc(t: ^testing.T) {
	started, running := process_running(os.get_pid())
	testing.expect(t, running && started != 0)
	listed, is_listed := process_listed(os.get_pid())
	testing.expect(t, is_listed)
	testing.expect_value(t, listed, started)

	started, running = process_running(4)
	testing.expect(t, running && started != 0, "the System process has no start")

	NONE :: 2147483646
	_, running = process_listed(NONE)
	testing.expect(t, !running)
	testing.expect(t, !still_runs(NONE, 0))
}


// An id used again is told by its start, whoever has it now
@(test)
test_ids_come_again :: proc(t: ^testing.T) {
	for pid in ([]int{os.get_pid(), 4}) {
		started, _ := process_running(pid)
		testing.expect(t, still_runs(pid, started))
		testing.expect(t, !still_runs(pid, started - 1))
		testing.expect(t, still_runs(pid, 0), "one whose start isn't known may be it")
	}
}
