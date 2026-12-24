#+build !windows
#+build !linux
#+build !darwin
package process


// When a process started: not looked up on these systems
@(private)
process_start :: proc(pid: int) -> (started: u64, ended: bool) {
	return 0, false
}
