package process

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"


// When a process started, as a number no other process with its id has: made of
// the clock ticks from the system's start to its own and the id of this start of
// the system, as clocks are set anew and ticks begin again. 0 if it can't be
// told. `ended`: only its parent still has to learn that it ended
@(private)
process_start :: proc(pid: int) -> (started: u64, ended: bool) {
	STATE, START :: 0, 19 // of the fields after the program's name

	path := fmt.tprintf("/proc/%d/stat", pid)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return 0, false

	// The name is in parentheses and may hold any character
	stat := string(data)
	name_end := strings.last_index_byte(stat, ')')
	fields := strings.fields(stat[name_end + 1:], context.temp_allocator)
	if name_end < 0 || len(fields) <= START {
		return 0, false
	}

	boot, boot_err := os.read_entire_file(
		"/proc/sys/kernel/random/boot_id",
		context.temp_allocator,
	)
	if boot_err == nil {
		start := strings.concatenate({string(boot), fields[START]}, context.temp_allocator)
		started = max(hash.fnv64a(transmute([]u8)start), 1)
	}
	return started, fields[STATE] == "Z" || fields[STATE] == "X"
}
