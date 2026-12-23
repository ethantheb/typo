package editor

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "ipc"


// A control request nested deep enough to overflow the connection's thread's
// stack is answered with an error, not parsed
@(test)
test_deep_control_request :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := roots.list
	roots.list = make([dynamic]Control_Root)
	append(&roots.list, Control_Root{{1, .Terminal}, os.get_pid()})
	defer {
		delete(roots.list)
		roots.list = saved
	}

	deep := strings.repeat("[", 30_000, context.temp_allocator)
	request := strings.concatenate({`{"cmd": "ls", "ids": `, deep}, context.temp_allocator)
	reply := control_answer({json = request, caller = os.get_pid()}, nil)
	testing.expect_value(t, reply.status, ipc.Control_Status.Error)
	testing.expect(t, strings.contains(reply.json, "could not read"), reply.json)
}


// Restart typo from a copy in the run folder starts the typo installed once
// that is newer; a newer copy (a build tried out), or a typo run from anywhere
// else, starts again as it is
@(test)
test_restart_starts_the_newer_program :: proc(t: ^testing.T) {
	base, err := os.make_directory_temp("", "typo-restart-*", context.temp_allocator)
	if !testing.expect_value(t, err, nil) do return
	defer os.remove_all(base)

	run_dir, _ := filepath.join({base, "run"}, context.temp_allocator)
	own, _ := filepath.join({run_dir, "typo-1.exe"}, context.temp_allocator)
	installed, _ := filepath.join({base, "typo.exe"}, context.temp_allocator)
	testing.expect_value(t, os.make_directory(run_dir), nil)
	testing.expect_value(t, os.write_entire_file(own, "copy"), nil)
	testing.expect_value(t, newer_program(own, run_dir, installed), own) // none installed

	testing.expect_value(t, os.write_entire_file(installed, "installed"), nil)
	early := time.unix(1_700_000_000, 0)
	late := time.unix(1_700_000_100, 0)

	os.change_times(own, early, early)
	os.change_times(installed, late, late)
	testing.expect_value(t, newer_program(own, run_dir, installed), installed)
	testing.expect_value(t, newer_program(own, base, installed), own) // not a copy

	os.change_times(installed, early, early)
	testing.expect_value(t, newer_program(own, run_dir, installed), own)
	os.change_times(own, late, late)
	testing.expect_value(t, newer_program(own, run_dir, installed), own)
}
