package editor

import "core:strings"
import "core:sync"
import "core:time"

import "term"

import sdl "../vendor/sdl3"

// Perf phase: a terminal whose shell takes long to start and to end (as with
// security software looking at it), and one that can't start.
//  - What is typed before the shell runs reaches it once it does, also what
//    was typed before it was started (its setting is looked up first).
//  - Closing its pane doesn't wait for it.
//  - The other says so in its pane, and Enter tries again.
// The phase's limit on the terminals' share holds the UI thread to not waiting.


@(private = "file")
Start_Step :: enum {
	Starting, // the pane shown; typed into as its shell starts
	Typed,    // its output shown; the pane closed
	Failing,  // another, whose shell can't start; Enter once it says so
	Again,    // it says so again
}

// How long the shell takes to start and to end, more than any limit here
@(private = "file")
SLOW :: 400 * time.Millisecond

@(private = "file")
START_LIMIT :: 15 * time.Second

@(private = "file")
ts: struct {
	step:   Start_Step,
	since:  time.Tick,
	pane:   ^Pane,
	shell:  string, // the user's setting, put back
	focus:  ^Pane,
	starts: int, // times a shell was started or ended (atomic)
}


@(private = "file")
slow_shell :: proc(command: string) {
	sync.atomic_add(&ts.starts, 1)
	time.sleep(SLOW)
}


@(private)
phase_terminal_start :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		ts = {focus = g.panes.focused}
		ts.shell = strings.clone(g.settings.user.terminal_shell)
		g.panes.maximized = nil
		term.shell_delay = slow_shell
		start_terminal(ODIN_OS == .Windows ? "cmd.exe /q /k prompt $G" : "/bin/sh")
		check(p, "it isn't started before it is drawn", !ts.pane.content.(^Terminal).spawned)
		when ODIN_OS == .Windows {
			check(p, "the user's extracted ConPTY is left alone", term.conpty_apart)
		}
		perf_type("echo typed")
		next_step(.Starting)
		return false
	}

	t := ts.pane.content.(^Terminal)
	waited := time.tick_since(ts.since) > START_LIMIT
	switch ts.step {
	case .Starting:
		if !t.spawned && !waited {
			return false
		}

		check(p, "a terminal is there before its shell", term.session_pid(&t.session) == 0)
		perf_type("-early")
		perf_press_chord(.RETURN, {})
		next_step(.Typed)

	case .Typed:
		shown := terminal_row(t, "typed-early", whole = true) >= 0
		if !shown && !waited {
			return false
		}

		check(p, "what was typed before it ran reaches it", shown)
		result(p, "a slow shell's first output", ms_since(ts.since), "ms", 5000)

		closing := time.tick_now()
		pane_close(ts.pane, ask = false)
		check(p, "closing it doesn't wait for it", time.tick_since(closing) < SLOW)
		start_terminal("typo-no-such-shell.exe")
		next_step(.Failing)

	case .Failing:
		failed := terminal_shows(t, "Could not start the shell")
		if !failed && !waited {
			return false
		}

		check(p, "a shell that can't start says so in its pane", failed)
		check(p, "and isn't running", !terminal_alive(ts.pane))
		ts.starts = 0
		perf_press(sdl.K_RETURN)
		check(p, "Enter tries again", terminal_alive(ts.pane))
		next_step(.Again)

	case .Again:
		if terminal_alive(ts.pane) && !waited {
			return false
		}

		check(p, "and it says so again", sync.atomic_load(&ts.starts) == 1)
		start_phase_end(p)
		return true
	}
	return false
}


// Shows a new terminal running `shell`, with the keys; maximized, so its lines
// aren't wrapped beside the terminals of the phases before
@(private = "file")
start_terminal :: proc(shell: string) {
	set_string(&g.settings.user.terminal_shell, shell)
	settings_resolve(&g.settings)
	ts.pane = panes_new_terminal()
	pane_focus(ts.pane)
	if pane_fill(ts.pane) == .Shared do pane_toggle_maximized()
}


@(private = "file")
start_phase_end :: proc(p: ^Perf) {
	pane_close(ts.pane, ask = false)
	check(p, "closed shells end", term.shells_wait(START_LIMIT))
	term.shell_delay = nil

	set_string(&g.settings.user.terminal_shell, ts.shell)
	settings_resolve(&g.settings)
	delete(ts.shell)
	for q in g.panes.open {
		if q == ts.focus do pane_focus(q)
	}
	ts = {}
}


@(private = "file")
next_step :: proc(step: Start_Step) {
	ts.step = step
	ts.since = time.tick_now()
}
