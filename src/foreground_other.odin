#+build !windows
package editor

import "core:os"

// Elsewhere a new window may come forward without leave
allow_foreground :: proc(pid: int) {}


// Elsewhere a new window comes forward as it shows; true: still running
front_when_shown :: proc(p: os.Process) -> (running: bool) {
	return true
}
