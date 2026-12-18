package ipc

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"


// A project's name doesn't depend on how its folder is written (case on
// Windows, a trailing separator), and different folders get different names
@(test)
test_project_name :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		a := project_name(`C:\Work\App`)
		b := project_name(`c:\work\app\`)
		c := project_name(`C:\Work\Other`)
	} else {
		a := project_name("/work/app")
		b := project_name("/work/app/")
		c := project_name("/work/other")
	}

	testing.expect(t, strings.has_prefix(a, PROJECT_PREFIX))
	testing.expect_value(t, len(a), len(PROJECT_PREFIX) + 16)
	testing.expect_value(t, a, b)
	testing.expect(t, a != c)
}


// A window's endpoint is found under its project until it is taken off; a
// stale entry can be forgotten; names typo didn't make are refused
@(test)
test_project_registry :: proc(t: ^testing.T) {
	name := project_name("typo-registry-test-folder")
	endpoint := "endpoint-for-the-test"
	if !project_register(name, endpoint) {
		testing.fail_now(t, "the registry can't be written")
	}

	listed := project_endpoints(name)
	testing.expect_value(t, len(listed), 1)
	if len(listed) == 1 do testing.expect_value(t, listed[0], endpoint)

	project_forget(name, endpoint)
	testing.expect_value(t, len(project_endpoints(name)), 0)

	testing.expect(t, project_register(name, endpoint))
	project_unregister(name)
	testing.expect_value(t, len(project_endpoints(name)), 0)

	// Only names project_name makes reach the file system
	testing.expect(t, !project_register(`project:..\..\x`, endpoint))
	testing.expect(t, !project_register("other:0123456789abcdef", endpoint))
}


@(private = "file")
Raises :: struct {
	mutex: sync.Mutex,
	roots: [dynamic]string, // owned; the projects asked for
}


// Answers a raise for the project the window shows, refusing others
@(private = "file")
raise_handler :: proc(req: Request, userdata: rawptr) -> Reply {
	seen := (^Raises)(userdata)
	sync.guard(&seen.mutex)
	append(&seen.roots, strings.clone(req.paths[0]))

	shown := req.command == .Raise && strings.has_suffix(req.paths[0], "shown")
	return {ok = shown}
}


// A typo about to open a project in a new window asks the window listed under
// it to come to the front: true if one did. An entry nobody serves any more
// is forgotten
@(test)
test_raise_project_window :: proc(t: ^testing.T) {
	seen: Raises
	defer {
		for r in seen.roots do delete(r)
		delete(seen.roots)
	}

	s: Server
	testing.expect(t, server_start(&s, raise_handler, &seen))
	defer server_stop(&s)

	// A window showing the project
	root := `C:\work\` when ODIN_OS == .Windows else "/work/"
	shown := fmt.tprintf("%stypo-raise-test-%d-shown", root, os.get_pid())
	name := project_name(shown)
	if !project_register(name, s.endpoint) {
		testing.fail_now(t, "the registry can't be written")
	}
	defer project_unregister(name)
	testing.expect(t, raise_project_window(shown))

	sync.lock(&seen.mutex)
	testing.expect_value(t, len(seen.roots), 1)
	if len(seen.roots) == 1 do testing.expect_value(t, seen.roots[0], shown)
	sync.unlock(&seen.mutex)

	// None for another project; a window that exited is forgotten
	other := fmt.tprintf("%stypo-raise-test-%d-other", root, os.get_pid())
	testing.expect(t, !raise_project_window(other))
	gone := `\\.\pipe\typo-1-0000000000000000` when ODIN_OS == .Windows else "/none/ipc.sock"
	testing.expect(t, project_register(project_name(other), gone))
	defer project_unregister(project_name(other))
	testing.expect(t, !raise_project_window(other))
	testing.expect_value(t, len(project_endpoints(project_name(other))), 0)
}
