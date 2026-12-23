package editor

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import sdl "../vendor/sdl3"
import "longpath"
import "process"
import "safejson"
import "savefile"

// A session that ends typo as it is restored would end it at every start. So
// before a session is read, state.json is given a mark (`restoring`: the
// project, and which typo it is), taken out once the restored window has run
// for RESTORE_SETTLE with its files loaded, or typo leaves the project or
// quits. A mark whose typo is gone means that one ended in between: once can
// be the user ending it (the task manager, signing out), so the session gets
// another try; after RESTORE_TRIES in a row the project opens without its
// session, which is kept aside (keep_aside), and says so.
//
// Other windows have marks of their own: one whose typo still runs is left
// alone, and a restarted typo reads the file once the one before it has ended.
// Only the config thread reads and writes the marks, in the file as it is
// then, so a window's other writes of state.json don't take them out
// (state_file_write)

// How long a restored window runs before its session counts as restored
RESTORE_SETTLE :: 5 * time.Second

// Restores of a project in a row that ended typo before its session is left out
RESTORE_TRIES :: 2

// A project whose session a typo is restoring (App_State.restoring)
Restoring :: struct {
	root:    string,
	pid:     int, // that typo
	started: u64, // when it started: a process id is used again
	times:   int, // restores that ended typo in a row, if this one does too
}

// Marks of typos that are gone kept for projects not opened again, at most
@(private = "file")
MARKS_MAX :: 16

// What a session or state.json that can't be read is kept as, beside it: one
// copy, the last
KEPT_ASIDE :: ".bad"

// The state.json holding this typo's mark; "" without one. Config thread only
@(private = "file")
marked: string // owned


// --- The UI thread -----------------------------------------------------------------

// Per frame: has the mark taken out once the restored window has run a while
// with its files loaded
restore_settle_frame :: proc() {
	p := &g.project
	if !p.marked do return

	if !g.window_shown || project_loading() || files_loading() {
		p.settling = {}
		return
	}

	// A frame comes once it has settled, even if the loop is idle by then
	now := time.tick_now()
	if p.settling == {} {
		p.settling = now
		wake_after(u32(time.duration_milliseconds(RESTORE_SETTLE)) + 50)
		return
	}
	if time.tick_diff(p.settling, now) < RESTORE_SETTLE do return

	restore_over()
}


// The project's session was restored, or isn't to be: its mark is taken out
restore_over :: proc() {
	p := &g.project
	if !p.marked do return

	p.marked = false
	config_post(Config_Restored{})
}


// Whether an open file is still being read
@(private = "file")
files_loading :: proc() -> bool {
	for p in g.panes.open {
		e, is_file := p.content.(^Editor)
		if is_file && e.status == .Loading {
			return true
		}
	}
	return false
}


// Says that a project opened without its session, and where that is
restore_skipped_notice :: proc(kept: bool) {
	where_it_is := "The session is kept as .typo/session.json" + KEPT_ASIDE + "."
	if !kept {
		where_it_is = "The session couldn't be moved: it stays in .typo/session.json, and " +
		              "this window's isn't saved."
	}
	show_notice(
		"The project opened without its last session",
		fmt.tprintf(
			"typo ended unexpectedly the last %d times it restored it. %s",
			RESTORE_TRIES,
			where_it_is,
		),
	)
}


// --- The config thread -------------------------------------------------------------

// Before a project's session is read: marks it as being restored, in the
// state.json at `path` ("" for none). `skip` if restoring it ended typo
// RESTORE_TRIES times in a row: the mark goes, and it isn't to be restored
restore_begin :: proc(path, root: string) -> (skip, is_marked: bool) {
	restore_end()
	if path == "" do return

	text, valid, _ := state_text(path)
	if !valid do return

	// The marks that stay: other windows', and other projects'
	times := 0
	marks := make([dynamic]Restoring, context.temp_allocator)
	for m in marks_in(text) {
		switch {
		case mark_running(m):
			append(&marks, m)
		case same_path(m.root, root):
			times = max(times, m.times)
		case len(marks) < MARKS_MAX:
			append(&marks, m)
		}
	}

	skip = times >= RESTORE_TRIES
	if !skip {
		pid := os.get_pid()
		started, _ := process.process_running(pid)
		append(&marks, Restoring{root, pid, started, times + 1})
	}

	written := state_compose(path, text, text, marks[:])
	is_marked = written && !skip
	if is_marked do marked = strings.clone(path)
	return
}


// The session was restored, or won't be: takes this typo's mark out
restore_end :: proc() {
	if marked == "" do return
	defer {
		delete(marked)
		marked = ""
	}

	text, valid, _ := state_text(marked)
	if !valid do return

	// Its own only
	pid := os.get_pid()
	started, _ := process.process_running(pid)
	marks := make([dynamic]Restoring, context.temp_allocator)
	for m in marks_in(text) {
		mine := m.pid == pid && m.started == started
		if !mine do append(&marks, m)
	}
	state_compose(marked, text, text, marks[:])
}


// Writes state.json as this window has it, keeping what isn't this window's in
// the file: the marks, and fields of a newer typo's. A file that is there but
// can't be read is left as it is
state_file_write :: proc(path, text: string) -> bool {
	current, _, err := state_text(path)
	if err != .None && err != .Missing {
		return false
	}

	return state_compose(path, text, current, marks_in(current))
}


// Whether the typo that made a mark still runs
@(private = "file")
mark_running :: proc(m: Restoring) -> bool {
	started, running := process.process_running(m.pid)
	return running && started == m.started
}


// state.json's text (temp), "" without the file. Not `valid`, and "", if it
// can't be read or isn't an object
@(private = "file")
state_text :: proc(path: string) -> (text: string, valid: bool, err: Read_Error) {
	data: []u8
	data, err = read_file_waiting(path, context.temp_allocator)
	if err != .None do return "", err == .Missing, err

	nothing: struct {}
	_, valid = safejson.unmarshal_fields(string(data), &nothing)
	return valid ? string(data) : "", valid, .None
}


@(private = "file")
marks_in :: proc(text: string) -> []Restoring {
	saved: struct {
		restoring: []Restoring,
	}
	_, _ = safejson.unmarshal_fields(text, &saved)
	return saved.restoring
}


// Writes state.json: the fields of `text`, those of `current` this typo
// doesn't know, and the marks
@(private = "file")
state_compose :: proc(path, text, current: string, marks: []Restoring) -> bool {
	MARKS :: "restoring"

	sb := strings.builder_make(context.temp_allocator)
	it := safejson.items(text)
	for key, value in safejson.next(&it) {
		if key != MARKS do write_member(&sb, key, value)
	}

	if text != current {
		it = safejson.items(current)
		for key, value in safejson.next(&it) {
			known := safejson.has_field(App_State, key)
			_, there := safejson.member(text, key)
			if !known && !there {
				write_member(&sb, key, value)
			}
		}
	}

	if len(marks) > 0 {
		value, err := json.marshal(marks, {}, context.temp_allocator)
		if err == nil do write_member(&sb, MARKS, string(value))
	}
	strings.write_string(&sb, strings.builder_len(sb) > 0 ? "\n}" : "{}")

	_, ok := write_file_atomic(path, strings.to_string(sb))
	return ok
}


@(private = "file")
write_member :: proc(sb: ^strings.Builder, key, value: string) {
	strings.write_string(sb, strings.builder_len(sb^) == 0 ? "{" : ",")
	strings.write_string(sb, "\n\t\"")
	strings.write_string(sb, key)
	strings.write_string(sb, "\": ")
	strings.write_string(sb, value)
}


// --- Kept aside --------------------------------------------------------------------

// Keeps a project's session file beside itself, in place of the one kept there
// before, and out of git where the session is: `data` written there, or
// without it, or if `move`, the file moved. Logs why. False if it is neither
// kept nor gone, so it mustn't be written over
keep_aside :: proc(path: string, data: []u8, move: bool, why: string) -> (kept: bool) {
	aside := strings.concatenate({path, KEPT_ASIDE}, context.temp_allocator)

	// The one before goes first: a link a repository put there isn't written
	// through
	err := os.remove(longpath.utf8(aside))
	free_name := err == nil || err == .Not_Exist
	ignore_kept(filepath.dir(path))

	if move || data == nil {
		move_err, _ := savefile.move(path, aside)
		kept = move_err == .None
	}
	if !kept && free_name && data != nil {
		_, kept = write_file_atomic(aside, string(data))
		if kept && move {
			kept = os.remove(longpath.utf8(path)) == nil
		}
	}

	said := kept ? "is kept as" : "couldn't be kept, so isn't written over, as"
	log_text(fmt.tprintf("%s: %s; it %s %s", path, why, said, aside))
	return kept
}


// Has a .typo folder's .gitignore, if it leaves session.json out of git, leave
// out the one kept aside too
@(private = "file")
ignore_kept :: proc(dir: string) {
	path := filepath.join({dir, ".gitignore"}, context.temp_allocator) or_else ""
	data, err := read_bounded(path, GITIGNORE_MAX_BYTES)
	if err != .None do return

	ignored := false
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		switch strings.trim_space(line) {
		case PROJECT_SESSION, "/" + PROJECT_SESSION:
			ignored = true
		case PROJECT_SESSION + "*", PROJECT_SESSION + KEPT_ASIDE, "*":
			return
		}
	}
	if !ignored do return

	text := strings.trim_right(string(data), "\r\n")
	added := strings.concatenate(
		{text, "\n", PROJECT_SESSION + KEPT_ASIDE, "\n"},
		context.temp_allocator,
	)
	_, _ = write_file_atomic(path, added)
}

@(private = "file")
GITIGNORE_MAX_BYTES :: 64 * 1024


// Logs a line, from any thread
log_text :: proc(text: string) {
	sdl.Log("%s", strings.clone_to_cstring(text, context.temp_allocator))
}
