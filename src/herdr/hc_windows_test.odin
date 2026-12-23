#+build windows
package herdr

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

import "../process"


// `hc connect` gets the session its client started in, named in its own
// environment; once this process's environment names another (a sandbox ended:
// the user's own core), it isn't started at all. With a batch file that says
// what it was given in place of hc, so no core is reached or started
@(test)
test_connect_keeps_to_its_session :: proc(t: ^testing.T) {
	sync.guard(&sandbox_lock) // the environment is this test's meanwhile
	temp, _ := os.temp_directory(context.temp_allocator)
	name := fmt.tprintf("typo-hc-session-%d", os.get_pid())
	dir, _ := filepath.join({temp, name}, context.temp_allocator)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	fake, _ := filepath.join({dir, "hc.cmd"}, context.temp_allocator)
	script := "@echo %1 %HC_SESSION%\r\n"
	_ = os.write_entire_file(fake, transmute([]u8)script)

	saved: [len(SESSION_VARS)]string
	for name, i in SESSION_VARS {
		saved[i] = os.get_env(name, context.temp_allocator)
		os.unset_env(name)
	}
	defer for name, i in SESSION_VARS {
		if saved[i] == "" do os.unset_env(name)
		else do os.set_env(name, saved[i])
	}

	// A client started in a session, and one started outside any
	outside := session_env(context.temp_allocator)
	testing.expect_value(t, len(outside), 0)
	os.set_env("HC_SESSION", "typo-test")
	os.set_env("XDG_STATE_HOME", dir)
	inside := session_env(context.temp_allocator)
	testing.expect_value(t, len(inside), 2)

	got, started := connect_output(fake, inside)
	testing.expect(t, started, "it wasn't started in its session")
	testing.expect_value(t, got, "connect typo-test")
	_, started = connect_output(fake, outside)
	testing.expect(t, !started, "one from outside was started in the session")

	// The session ends
	os.unset_env("HC_SESSION")
	os.unset_env("XDG_STATE_HOME")
	got, started = connect_output(fake, inside)
	testing.expectf(t, !started, "started outside its session: %q", got)
	got, started = connect_output(fake, outside)
	testing.expect(t, started, "it wasn't started outside")
	testing.expect_value(t, got, "connect")
}


// What connect_start's program prints (temp), if it starts
@(private = "file")
connect_output :: proc(hc: string, session: []string) -> (output: string, started: bool) {
	p: process.Process
	if !connect_start(&p, hc, session) do return "", false
	defer process.process_close(&p)

	text := make([dynamic]u8, context.temp_allocator)
	buf: [256]u8
	for {
		n := process.process_read(&p, .Stdout, buf[:])
		if n <= 0 do break
		append(&text, ..buf[:n])
	}
	return strings.trim_space(string(text[:])), true
}
