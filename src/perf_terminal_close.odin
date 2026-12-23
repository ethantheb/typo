package editor

import "core:slice"
import "core:strings"
import "core:time"

import "term"

// Perf phase: closing a terminal that runs a program (terminal_programs.odin).
// A new terminal runs ping for a few seconds; closing its pane asks, naming
// it, and Cancel keeps the terminal. Once ping has ended, the idle terminal
// closes without asking. Programs under a shell are only looked up on Windows


@(private = "file")
CLOSE_LIMIT :: 15 * time.Second // for each step to show what it waits for

@(private = "file")
Close_Step :: enum {
	Starting,  // the shell's prompt
	Running,   // ping, until its output starts
	Asking,    // closing the pane asks
	Cancelled, // Cancel keeps it
	Ending,    // ping, until the shell's prompt is back after it
	Closing,   // closing it again doesn't ask
}

@(private = "file")
tc: struct {
	step:  Close_Step,
	since: time.Tick,
	pane:  ^Pane,
}


@(private)
phase_terminal_close :: proc(p: ^Perf, frame: int) -> bool {
	when ODIN_OS != .Windows do return true

	if frame == 0 {
		tc.pane = panes_new_terminal()
		pane_focus(tc.pane)
		next_step(.Starting)
		return false
	}

	open := slice.contains(g.panes.open[:], tc.pane)
	t := open ? tc.pane.content.(^Terminal) : nil
	waited := time.tick_since(tc.since) > CLOSE_LIMIT

	switch tc.step {
	case .Starting:
		if !terminal_shows(t, ">") && !waited {
			return false
		}
		check(p, "a new terminal shows its prompt", terminal_shows(t, ">"))
		if waited do return close_phase_end()

		// About 3 s
		command := "ping -n 4 127.0.0.1\r"
		term.session_input(&t.session, transmute([]u8)command)
		next_step(.Running)

	case .Running:
		// Its output names the address too, in any language
		if pings_shown(t) < 2 && !waited {
			return false
		}

		pane_close(tc.pane)
		next_step(.Asking)

	case .Asking:
		d := &g.dialog
		_, ending := d.purpose.(Ending_Programs)
		asked := d.open && ending
		if !asked && !waited {
			return false
		}
		check(p, "closing a terminal that runs a program asks first", asked && open)
		if !asked do return close_phase_end()

		names_it := strings.contains(strings.to_lower(d.message, context.temp_allocator), "ping")
		check(p, "naming the program", names_it)
		d.choice = d.cancel
		next_step(.Cancelled)

	case .Cancelled:
		if g.dialog.open do return false

		check(p, "Cancel keeps the terminal", open && terminal_alive(tc.pane))
		if !open do return close_phase_end()
		next_step(.Ending)

	case .Ending:
		if !prompt_after_ping(t) && !waited {
			return false
		}

		pane_close(tc.pane)
		next_step(.Closing)

	case .Closing:
		if open && !g.dialog.open && !waited {
			return false
		}
		check(p, "an idle terminal closes without asking", !open && !g.dialog.open)
		return close_phase_end()
	}
	return false
}


@(private = "file")
PING_ADDRESS :: "127.0.0.1"


// The terminal's screen as one string, its rows joined: a narrow pane wraps
// a line onto several
@(private = "file")
screen_text :: proc(t: ^Terminal) -> string {
	if t == nil do return ""

	b := strings.builder_make(context.temp_allocator)
	for row in t.rows[:min(t.grid_rows, len(t.rows))] {
		strings.write_string(&b, string(row.text[:]))
	}
	return strings.to_string(b)
}


// How many times the screen shows ping's address
@(private = "file")
pings_shown :: proc(t: ^Terminal) -> int {
	return strings.count(screen_text(t), PING_ADDRESS)
}


// Whether ping has ended: after the last text naming its address, the shell's
// prompt (ending with '>') is back
@(private = "file")
prompt_after_ping :: proc(t: ^Terminal) -> bool {
	screen := screen_text(t)
	last := strings.last_index(screen, PING_ADDRESS)
	if last < 0 do return false

	after := strings.trim_space(screen[last + len(PING_ADDRESS):])
	return strings.has_suffix(after, ">")
}


@(private = "file")
next_step :: proc(step: Close_Step) {
	tc.step = step
	tc.since = time.tick_now()
}


// Closes what is left of the phase's terminal and any dialog
@(private = "file")
close_phase_end :: proc() -> bool {
	dialog_close()
	if slice.contains(g.panes.open[:], tc.pane) {
		pane_close(tc.pane, ask = false)
	}
	tc = {}
	return true
}
