#+build windows
package term

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"


// A child's chain goes through this process; no process, no chain
@(test)
test_process_ancestors :: proc(t: ^testing.T) {
	// Started by name from the current folder, which another test plants in
	desc := os.Process_Desc {
		command = {"cmd.exe", "/c", "ping -n 3 127.0.0.1 >nul"},
	}
	sync.lock(&cwd_lock)
	child, err := os.process_start(desc)
	sync.unlock(&cwd_lock)
	testing.expect_value(t, err, nil)
	if err != nil do return
	defer {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child)
	}

	chain := process_ancestors(child.pid, 8, nil, context.temp_allocator)
	testing.expectf(t, len(chain) >= 2, "chain: %v", chain)
	if len(chain) >= 2 {
		testing.expect_value(t, chain[0], child.pid)
		testing.expect_value(t, chain[1], os.get_pid())
	}

	// A program it doesn't go past: this one, whatever its name's case
	own := filepath.stem(os.args[0])
	upper := strings.to_upper(own, context.temp_allocator)
	short := process_ancestors(child.pid, 8, {"another", upper}, context.temp_allocator)
	testing.expectf(t, len(short) == 1, "past %s: %v", upper, short)

	// A limit cuts it short
	testing.expect_value(t, len(process_ancestors(child.pid, 1, nil, context.temp_allocator)), 1)
	testing.expect_value(t, len(process_ancestors(0, 8, nil, context.temp_allocator)), 0)
}
