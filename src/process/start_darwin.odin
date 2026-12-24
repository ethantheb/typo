package process

import "core:sys/darwin"
import "core:sys/posix"


// When a process started (Unix time in microseconds), 0 if it can't be told:
// another user's may not be asked. `ended`: only its parent still has to learn
// that it ended
@(private)
process_start :: proc(pid: int) -> (started: u64, ended: bool) {
	ZOMBIE :: 5

	info: darwin.proc_bsdinfo
	size := i32(size_of(info))
	got := darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &info, size)
	if got != size do return 0, false

	started = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
	return started, info.pbi_status == ZOMBIE
}
