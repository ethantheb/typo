package term

// Shells started and ended on threads of their own (local.odin): what is asked
// of one before it runs, one let go of before it does, one that can't start

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"


// A command line holding this waits in shell_delay until the gate opens
@(private = "file")
GATED :: "typo-gated"

@(private = "file")
gate: struct {
	tests:   sync.Mutex, // one test at a time uses it
	open:    bool,       // atomic
	threads: [2]int,     // which thread waited, starting a shell and ending it (atomic)
	waits:   int,        // atomic
}


@(private = "file")
gate_wait :: proc(command: string) {
	if !strings.contains(command, GATED) do return

	n := sync.atomic_add(&gate.waits, 1)
	if n < len(gate.threads) {
		sync.atomic_store(&gate.threads[n], sync.current_thread_id())
	}
	start := time.tick_now()
	for !sync.atomic_load(&gate.open) && time.tick_since(start) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
}


@(private = "file")
gate_begin :: proc() {
	sync.lock(&gate.tests)
	sync.atomic_store(&gate.open, false)
	sync.atomic_store(&gate.waits, 0)
	shell_delay = gate_wait
}


@(private = "file")
gate_end :: proc() {
	sync.atomic_store(&gate.open, true)
	shells_wait(10 * time.Second)
	shell_delay = nil
	sync.unlock(&gate.tests)
}


@(private = "file")
gate_reached :: proc(waits: int) -> bool {
	start := time.tick_now()
	for sync.atomic_load(&gate.waits) < waits {
		if time.tick_since(start) > 10 * time.Second do return false
		time.sleep(time.Millisecond)
	}
	return true
}


@(private = "file")
noop :: proc "contextless" (userdata: rawptr) {}


// Whether the session's shell runs, or ran, within 10 s
@(private)
wait_started :: proc(s: ^Session) -> bool {
	l := s.backend.(Local) or_return
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		if sync.guard(&l.shell.mutex) {
			if l.shell.state != .Starting do return l.shell.state != .Failed
		}
		time.sleep(time.Millisecond)
	}
	return false
}


// Pumps until the screen shows `text`, 10 s at most
@(private = "file")
pump_until :: proc(s: ^Session, text: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		session_pump(s, 4 * time.Millisecond)
		for line in screen_text(s) {
			if strings.contains(line, text) do return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}


// What is asked of a shell while it starts holds once it runs: its size, then
// what was typed. Starting and ending it wait on another thread than this one
@(test)
test_shell_asked_while_starting :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	gate_begin()
	defer gate_end()
	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	defer session_destroy(&s)

	// Starting: it takes input, with no process yet
	session_spawn(&s, "cmd.exe /q /k rem " + GATED, "")
	testing.expect(t, gate_reached(1), "it isn't starting")
	testing.expect(t, s.running, "it doesn't take input")
	testing.expect_value(t, session_pid(&s), 0)
	typed := "mode con\r"
	session_resize(&s, 71, 13, 8, 16)
	session_input(&s, transmute([]u8)typed)
	session_pump(&s, time.Millisecond)

	// Running, started at the size before: `mode con` tells what its console has
	sync.atomic_store(&gate.open, true)
	testing.expect(t, wait_started(&s), "it didn't start")
	testing.expect(t, session_pid(&s) > 0, "its process isn't known")
	testing.expectf(t, pump_until(&s, "71"), "not its size: %q", screen_text(&s))

	// One in use isn't waited for; then ended without waiting for it
	testing.expect(t, shells_wait(0), "quitting would wait for one in use")
	sync.atomic_store(&gate.open, false)
	session_kill(&s)
	testing.expect(t, !s.running && s.backend == nil)
	testing.expect(t, gate_reached(2), "it isn't ending")
	testing.expect(t, !shells_wait(0), "it ended already")
	sync.atomic_store(&gate.open, true)
	testing.expect(t, shells_wait(10 * time.Second), "it didn't end")

	here := sync.current_thread_id()
	for &id in gate.threads {
		testing.expect(t, sync.atomic_load(&id) != here, "this thread waited for the shell")
	}
}


// A session gone while its shell starts: the shell never runs
@(test)
test_shell_let_go_while_starting :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	gate_begin()
	defer gate_end()
	tmp, _ := os.temp_directory(context.temp_allocator)
	mark := fmt.tprintf(`%s\typo-let-go-%d.txt`, tmp, os.get_pid())
	defer os.remove(mark)

	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	session_spawn(&s, fmt.tprintf(`cmd.exe /c echo %s> "%s"`, GATED, mark), "")
	testing.expect(t, gate_reached(1), "it isn't starting")
	session_destroy(&s)

	sync.atomic_store(&gate.open, true)
	testing.expect(t, shells_wait(10 * time.Second), "its thread goes on")
	testing.expect_value(t, sync.atomic_load(&gate.waits), 1) // it had no end to wait at
	testing.expect(t, !os.exists(mark), "it ran")
}


// A shell let go before its session answered what its console asked as it
// started ends at once all the same: the console would wait for 3 s
@(test)
test_shell_let_go_unanswered :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	for hold in ([]time.Duration{0, 30 * time.Millisecond, 300 * time.Millisecond}) {
		s: Session
		testing.expect(t, session_init(&s, 60, 10, noop, nil))
		session_spawn(&s, "cmd.exe /q /k", "")
		testing.expect(t, wait_started(&s), "it didn't start")
		time.sleep(hold)

		start := time.tick_now()
		session_destroy(&s)
		testing.expect(t, shells_wait(10 * time.Second), "it didn't end")
		took := time.tick_since(start)
		testing.expectf(t, took < 2 * time.Second, "%v after %v", took, hold)
	}
}


// What a shell let go of asked isn't answered to the one started after it,
// whose own questions are
@(test)
test_replies_of_the_shell_before :: proc(t: ^testing.T) {
	gate_begin()
	defer gate_end()
	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	defer session_destroy(&s)

	session_spawn(&s, "cmd.exe /q /k rem " + GATED, "")
	shell_wrote(&s, "before\x1b[c")
	session_kill(&s)
	session_spawn(&s, "cmd.exe /q /k rem " + GATED, "")
	session_pump(&s, time.Second)
	testing.expect_value(t, shell_input(&s), "")
	testing.expect(t, strings.has_prefix(screen_text(&s)[0], "before"), "not shown")

	shell_wrote(&s, "\x1b[c")
	session_pump(&s, time.Second)
	testing.expect(t, strings.has_prefix(shell_input(&s), REPLY_START), shell_input(&s))
}


// Input before the first shell is started waits for it; after one ended there
// is none to keep it for
@(test)
test_input_before_a_shell :: proc(t: ^testing.T) {
	gate_begin()
	defer gate_end()
	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	defer session_destroy(&s)

	typed := "early\r"
	session_input(&s, transmute([]u8)typed)
	session_spawn(&s, "cmd.exe /q /k rem " + GATED, "")
	testing.expect_value(t, shell_input(&s), typed)

	session_kill(&s)
	session_input(&s, transmute([]u8)typed)
	session_spawn(&s, "cmd.exe /q /k rem " + GATED, "")
	testing.expect_value(t, shell_input(&s), "")
}


// As if the session's shell had written `text`
@(private = "file")
shell_wrote :: proc(s: ^Session, text: string) {
	sh := s.backend.(Local).shell
	sync.guard(&sh.mutex)
	append(&sh.incoming, text)
}


// The input the session's shell hasn't been written yet (temp)
@(private = "file")
shell_input :: proc(s: ^Session) -> string {
	sh := s.backend.(Local).shell
	sync.guard(&sh.mutex)
	return strings.clone(string(sh.outgoing[:]), context.temp_allocator)
}


// Threads that free themselves can outlive the caller's allocator: nothing of
// them comes from it (a test's would report a leak)
@(test)
test_shell_threads_are_the_heaps :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	defer session_destroy(&s)

	{
		context.allocator = mem.tracking_allocator(&tracker)
		shell_prefetch("cmd.exe /k rem typo-heap")
		session_spawn(&s, "cmd.exe /c echo x", "")
	}
	testing.expect_value(t, tracker.total_allocation_count, 0)
	testing.expect(t, wait_started(&s), "it didn't start")
}


// A shell that can't start says so once, and another can be started after
@(test)
test_shell_that_cannot_start :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	s: Session
	testing.expect(t, session_init(&s, 60, 10, noop, nil))
	defer session_destroy(&s)
	session_spawn(&s, "typo-no-such-shell.exe", "")

	found: Pump
	start := time.tick_now()
	for !found.ended && time.tick_since(start) < 10 * time.Second {
		found = session_pump(&s, time.Millisecond)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, found.ended && found.failed, "it doesn't say it failed")
	testing.expect(t, !s.running)
	testing.expect(t, !session_pump(&s, time.Millisecond).ended, "said twice")

	session_spawn(&s, "cmd.exe /c echo typo-second-try", "")
	testing.expect(t, pump_until(&s, "typo-second-try"), "another doesn't start")
}


// A test's shells, through the bundled ConPTY or the built-in one, leave what the
// user's typo wrote out alone: nothing is deleted there, nor written. Nor is
// anything deleted where they write theirs, which other tests' use meanwhile
@(test)
test_extracted_conpty_left_alone :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&cwd_lock) // the environment is the process's too

	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-conpty-test", context.temp_allocator)
	defer os.remove_all(dir)
	theirs := fmt.tprintf(`%s\typo\conpty-theirs`, dir)
	_ = os.make_directory_all(theirs)
	tests := fmt.tprintf(`%s\typo-conpty\conpty-test-%d`, base, os.get_pid())
	_ = os.make_directory_all(tests)
	defer os.remove(tests)

	before := os.get_env("LOCALAPPDATA", context.temp_allocator)
	_ = os.set_env("LOCALAPPDATA", dir)
	defer _ = os.set_env("LOCALAPPDATA", before)

	for bundled in ([]bool{true, false}) {
		s: Session
		testing.expect(t, session_init(&s, 60, 10, noop, nil))
		defer session_destroy(&s)
		session_spawn(&s, "cmd.exe /c echo typo-conpty-shell", "", bundled_conpty = bundled)
		testing.expect(t, pump_until(&s, "typo-conpty-shell"), "the shell doesn't run")
	}

	infos, _ := os.read_all_directory_by_path(fmt.tprintf(`%s\typo`, dir), context.temp_allocator)
	testing.expect_value(t, len(infos), 1)
	testing.expect(t, os.is_dir(theirs), "the user's was deleted")
	testing.expect(t, os.is_dir(tests), "the tests' was deleted")
}
