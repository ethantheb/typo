#+build windows
package editor

// A terminal whose shell starts on its thread (term/local.odin): what the app
// says of it meanwhile, and who a program in it is once it runs

import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "term"
import sdl "../vendor/sdl3"


@(private = "file")
starting_open: bool // atomic; until then a shell waits to start


@(private = "file")
starting_wait :: proc(command: string) {
	start := time.tick_now()
	for !sync.atomic_load(&starting_open) && time.tick_since(start) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
}


@(private = "file")
Caller_Found :: struct {
	pid:    int,
	caller: Control_Caller,
	mine:   bool,
}


@(private = "file")
caller_find :: proc(f: ^Caller_Found) {
	f.caller, f.mine = find_caller(f.pid)
}


// While its shell starts a terminal counts as running, with no program in it
// and no caller; then a program under it is its caller, an agent's as the
// terminal is, also one asking before the window has published the shell
@(test)
test_terminal_whose_shell_starts :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("shell-starts")
	defer os.remove_all(root)
	defer close_test_project()
	term.shell_delay = starting_wait
	defer term.shell_delay = nil
	sync.atomic_store(&starting_open, false)
	defer sync.atomic_store(&starting_open, true)

	open_project(root)
	saved_shell := g.settings.terminal_shell
	g.settings.terminal_shell = "cmd.exe"
	defer g.settings.terminal_shell = saved_shell
	pane := panes_add_terminal()
	tm := pane.content.(^Terminal)
	tm.origin = .Agent
	terminal_start_shell(tm)

	// Starting
	testing.expect(t, terminal_alive(pane), "it doesn't count as running")
	testing.expect(t, shell_starting(), "typo ctl wait idle wouldn't wait for it")
	testing.expect_value(t, term.session_pid(&tm.session), 0)
	publish_roots()
	testing.expect_value(t, roots_of(pane.id), 0)
	c := programs_check_start({pane})
	defer programs_check_release(c)
	start := time.tick_now()
	for !programs_check_done(c) && time.tick_since(start) < 10 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, programs_check_done(c))
	testing.expect_value(t, programs_check_first(c, 0), "")

	// Running, not published yet: a program in it asks, and waits for that
	sync.atomic_store(&starting_open, true)
	found: Caller_Found
	for found.pid == 0 && time.tick_since(start) < 10 * time.Second {
		found.pid = term.session_pid(&tm.session)
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, found.pid > 0, "it didn't start") do return
	testing.expect(t, !shell_starting())
	asking := thread.create_and_start_with_poly_data(&found, caller_find)
	time.sleep(50 * time.Millisecond)
	publish_roots()
	thread.join(asking)
	thread.destroy(asking)
	testing.expect_value(t, roots_of(pane.id), 1)
	testing.expect(t, found.mine, "not one of this window's")
	testing.expect_value(t, found.caller, Control_Caller{pane.id, .Agent})

	// Closed: gone from what may control the window at once
	pane_close(pane, ask = false)
	publish_roots()
	testing.expect_value(t, roots_of(pane.id), 0)
	control_destroy()
}


// Keys pressed before its shell is started (the shell setting is still looked
// up) wait for it: Enter too, which starts one only once one ended
@(test)
test_terminal_typed_into_before_its_shell :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("typed-early")
	defer os.remove_all(root)
	defer close_test_project()
	term.shell_delay = starting_wait
	defer term.shell_delay = nil
	sync.atomic_store(&starting_open, false)
	defer sync.atomic_store(&starting_open, true)

	open_project(root)
	saved_shell := g.settings.terminal_shell
	g.settings.terminal_shell = "cmd.exe"
	defer g.settings.terminal_shell = saved_shell
	tm := panes_add_terminal().content.(^Terminal)

	typed := sdl.Event{text = {type = .TEXT_INPUT, text = "dir"}}
	enter := key_event(sdl.K_RETURN)
	enter.key.scancode = .RETURN
	testing.expect(t, terminal_handle_event(tm, &typed))
	testing.expect(t, terminal_handle_event(tm, &enter))
	testing.expect(t, !tm.spawned, "Enter started it")

	terminal_start_shell(tm)
	local, is_local := tm.session.backend.(term.Local)
	if !testing.expect(t, is_local, "it isn't starting") do return
	sync.guard(&local.shell.mutex)
	testing.expect_value(t, string(local.shell.outgoing[:]), "dir\r")
}


@(private = "file")
roots_of :: proc(pane: u32) -> (n: int) {
	sync.guard(&roots.mutex)
	for r in roots.list {
		if r.self == pane do n += 1
	}
	return
}


// A check of the programs outlives who asked: its thread is the heap's
@(test)
test_programs_check_is_the_heaps :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		programs_check_release(programs_check_start({}))
	}
	testing.expect_value(t, tracker.total_allocation_count, 0)
}


// The window is above a caller started here, unless another window comes first
@(test)
test_started_here :: proc(t: ^testing.T) {
	me := os.get_pid()
	testing.expect(t, started_here({5, 6, me, 7}, {me}))
	testing.expect(t, !started_here({5, 8, me}, {me, 8}))
	testing.expect(t, !started_here({me, 7}, {me}))
	testing.expect(t, !started_here({5, 6}, {me}))
}
