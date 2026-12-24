package editor

// A project's session file (.typo/session.json, which may come with its
// repository) names the herdr-core terminals its panes show: only the ones typo
// started for the project are attached, typed into or ended. And the file is
// read as untrusted

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import "git"
import "herdr"
import "term"


// A pinned terminal typo started in the project comes back from the session
// it wrote, and a pane of it closed before it was shown ends it. A session
// written by hand naming the user's own terminal, another project's or this
// project's with no core id gets panes that attach to none of them: what is
// typed there reaches none, and closing them, shown or not, ends none. A
// terminal named twice gets one pane; a size past what a grid takes is
// dropped. Skipped without herdr-core
@(test)
test_session_names_only_the_projects_terminals :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "session") do return
	defer pinned_end(&p)
	root := p.root
	others := &p.others

	// The user's own terminal, and another project's, outside typo
	own := watch_new(others, {})
	other := watch_new(others, {"typo=1", "typo.project=C:\\another"})
	defer watch_close(others, own)
	defer watch_close(others, other)
	testing.expect(t, watch_shows(others, own, ">"), "the user's terminal didn't start")
	testing.expect(t, watch_shows(others, other, ">"), "the other project's didn't start")

	// A pinned terminal typo starts here, let go of as quitting does
	open_project(root)
	mine, core := pinned_start()
	if !testing.expect(t, mine != "", "typo's terminal didn't start") do return

	project_leave()
	session_text := read_in(project_file(root, ""), PROJECT_SESSION)
	written := strings.clone(session_text, context.temp_allocator)
	testing.expectf(t, strings.contains(written, mine), "the session doesn't name it: %s", written)

	// Watched from outside typo, as this project's
	mine_watch := watch_typos(&p, mine, core)
	defer watch_close(others, mine_watch)
	testing.expect(t, watch_shows(others, mine_watch, ">"), "typo's terminal can't be watched")

	// A session written by hand: the user's terminal (with a size no grid
	// takes), the other project's (never shown), this project's with no core,
	// and the user's again
	forged := fmt.tprintf(
		`{{"panes": [` +
		`{{"herdr": %q, "herdr_core": %q, "herdr_size": [65535, 65535]}},` +
		`{{"herdr": %q, "herdr_core": %q}},` +
		`{{"herdr": %q, "herdr_core": ""}},` +
		`{{"herdr": %q, "herdr_core": %q}}]}}`,
		own.address, core, other.address, core, mine, own.address, core,
	)
	write_in(project_file(root, ""), PROJECT_SESSION, forged)
	open_project(root)
	restored := terminal_panes()
	testing.expect_value(t, len(restored), 3)
	if len(restored) == 3 {
		testing.expect_value(t, restored[0].content.(^Terminal).let_go_at, [2]u16{})
	}

	// Shown and typed into: refused, and nothing goes out
	for pane, i in restored {
		if i == 1 do continue

		tm := pane.content.(^Terminal)
		terminal_start_shell(tm)
		term.session_input(&tm.session, transmute([]u8)string("echo FORGED" + ENTER))
		state := settled_state(tm)
		testing.expectf(t, state == .Refused, "pane %d: %v", i, state)
		term.session_input(&tm.session, transmute([]u8)string("echo FORGED" + ENTER))
	}

	// Closed, shown or not: none ends
	for pane in restored do pane_close(pane, ask = false)
	project_leave()
	watched := [?]^Watch{own, other, mine_watch}
	for w, i in watched {
		testing.expectf(t, still_runs(others, w, fmt.tprintf("ALIVE-%d", i)), "%d ended", i)
		testing.expectf(t, !strings.contains(w.seen, "FORGED"), "terminal %d got: %s", i, w.seen)
	}

	// The session typo wrote: attached again, and typed into
	write_in(project_file(root, ""), PROJECT_SESSION, written)
	open_project(root)
	again := terminal_panes()
	if !testing.expect_value(t, len(again), 1) do return

	tm := again[0].content.(^Terminal)
	terminal_start_shell(tm)
	testing.expect_value(t, settled_state(tm), herdr.Stream_State.Attached)
	term.session_input(&tm.session, transmute([]u8)string("echo VIA-TYPO" + ENTER))
	testing.expect(t, watch_shows(others, mine_watch, "VIA-TYPO"), "typing didn't reach it")
	project_leave()

	// Closed before it is shown: it ends
	open_project(root)
	again = terminal_panes()
	if !testing.expect_value(t, len(again), 1) do return
	pane_close(again[0], ask = false)
	testing.expect(t, watch_ends(others, mine_watch), "closing its pane didn't end it")
}


// A pinned terminal restored from the session but not shown goes on when the
// project is left, when typo quits and when it restarts (the session it
// saves still names it, and it attaches then). Skipped without herdr-core
@(test)
test_unshown_terminals_go_on :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "unshown") do return
	defer pinned_end(&p)

	open_project(p.root)
	mine, core := pinned_start()
	if !testing.expect(t, mine != "", "typo's terminal didn't start") do return
	project_leave()
	w := watch_typos(&p, mine, core)
	defer watch_close(&p.others, w)

	// Restored, not shown, and left
	open_project(p.root)
	testing.expect_value(t, len(terminal_panes()), 1)
	project_leave()
	testing.expect(t, still_runs(&p.others, w, "LEFT"), "leaving the project ended it")

	// Restored, not shown, and typo quits as it does
	open_project(p.root)
	save_on_leaving()
	panes_destroy()
	persist_destroy()
	testing.expect(t, still_runs(&p.others, w, "QUIT"), "quitting ended it")

	// Started again, as a restart does: attached from the session it saved
	persist_init()
	open_project(p.root)
	restored := terminal_panes()
	if !testing.expect_value(t, len(restored), 1) do return

	tm := restored[0].content.(^Terminal)
	terminal_start_shell(tm)
	testing.expect_value(t, settled_state(tm), herdr.Stream_State.Attached)
	term.session_input(&tm.session, transmute([]u8)string("echo VIA-TYPO" + ENTER))
	testing.expect(t, watch_shows(&p.others, w, "VIA-TYPO"), "typing didn't reach it")
}


// Restarts one after another, each before the panes of the one before have
// settled, keep both of two pinned terminals side by side: one still starting
// (its address not known yet), ones whose attach isn't answered or not even
// asked for, and one not shown, with the focus moved just before. Skipped
// without herdr-core
@(test)
test_restarts_keep_unsettled_terminals :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "restarts") do return
	defer pinned_end(&p)

	// One running, the other's shell only asked for
	open_project(p.root)
	first, core := pinned_start()
	if !testing.expect(t, first != "", "the first didn't start") do return
	set_string(&g.settings.terminal_backend, "herdr")
	starting := panes_new_terminal()
	set_string(&g.settings.terminal_backend, "local")
	terminal_start_shell(starting.content.(^Terminal))
	pane_focus(starting)
	restart_as_quitting(p.root)

	// Both come back, named, and run
	addresses := pinned_addresses()
	if !testing.expect_value(t, len(addresses), 2) do return
	second := addresses[0] == first ? addresses[1] : addresses[0]
	started := second != "" && second != first
	if !testing.expect(t, started, "the one starting came back without its address") do return
	watches := [2]^Watch{watch_typos(&p, first, core), watch_typos(&p, second, core)}
	defer for w in watches do watch_close(&p.others, w)

	// Which panes have their shells attached when the next restart comes
	Restart :: struct {
		attach:  [2]bool,
		settled: bool, // once answered
	}
	restarts := []Restart {
		{{true, false}, false},
		{{true, true}, false},
		{{}, false},
		{{true, true}, true},
	}
	for r, i in restarts {
		for address, j in ([2]string{first, second}) {
			pane := pane_named(address)
			if !testing.expectf(t, pane != nil, "restart %d: %d isn't there", i, j) do return
			if !r.attach[j] do continue

			tm := pane.content.(^Terminal)
			terminal_start_shell(tm)
			if r.settled {
				testing.expect_value(t, settled_state(tm), herdr.Stream_State.Attached)
			}
			pane_focus(pane)
		}
		restart_as_quitting(p.root)
	}
	for w, i in watches {
		running := still_runs(&p.others, w, fmt.tprintf("RUNS-%d", i))
		testing.expectf(t, running, "%d ended", i)
	}
	testing.expect_value(t, len(pinned_addresses()), 2)
}


// typo quits as app_quit does and starts again in the project, as a restart
@(private = "file")
restart_as_quitting :: proc(root: string) {
	save_on_leaving()
	persist_quitting()
	panes_destroy()
	persist_destroy()

	persist_init()
	open_project(root)
}


// The herdr-core addresses the terminals' panes have, in their order (temp)
@(private = "file")
pinned_addresses :: proc() -> []string {
	addresses := make([dynamic]string, context.temp_allocator)
	for pane in terminal_panes() {
		address, _ := persist_ids(pane.content.(^Terminal))
		append(&addresses, strings.clone(address, context.temp_allocator))
	}
	return addresses[:]
}


// In a lone file's folder, which isn't a project, no session would name a
// terminal: new ones run here and say so, one asked to be pinned (typo ctl
// terminal --pinned) too, and the settings say it. Once the folder is a
// project (a pinned file makes its .typo) new ones are pinned; those there
// stay local. Skipped without herdr-core
@(test)
test_no_pinned_terminals_outside_a_project :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "lone-file") do return
	defer pinned_end(&p)

	// Opened as `typo <file>` opens the file's folder
	file := write_in(p.root, "lone.txt", "x\n")
	_ = os.remove(project_file(p.root, ""))
	saved := strings.clone(g.settings.user.terminal_backend, context.temp_allocator)
	set_string(&g.settings.user.terminal_backend, "herdr")
	defer {
		set_string(&g.settings.user.terminal_backend, saved)
		settings_file_destroy(&g.settings.files[.Project])
	}
	settings_resolve(&g.settings)
	workspace_open(&g.workspace, p.root)
	project_open(p.root, as_folder = false)
	testing.expect(t, persist_wanted() && !persist_possible(), "terminals can be pinned here")
	note := persist_status_note()
	testing.expectf(t, strings.contains(note, "isn't a project"), "the settings say %q", note)

	local := panes_new_terminal().content.(^Terminal)
	asked := panes_new_terminal().content.(^Terminal)
	asked.persistent = true
	for tm in ([]^Terminal{local, asked}) {
		terminal_start_shell(tm)
		_, remote := tm.session.backend.(term.Remote)
		testing.expect(t, !tm.persistent && !remote, "it runs in herdr-core")

		said := strings.contains(tm.why_local, "wasn't a project")
		testing.expect(t, said, "its title doesn't say why it runs here")
	}

	// A project from here on
	project_pin(file)
	testing.expect(t, persist_new(), "terminals still can't be pinned")
	testing.expect(t, !local.persistent && !asked.persistent, "one changed where it runs")
	address, _ := started_ids_of_new()
	testing.expect(t, address != "", "a new one isn't pinned")
}


// The ids of a new terminal's program in herdr-core, as the setting has it run
@(private = "file")
started_ids_of_new :: proc() -> (address, core: string) {
	tm := panes_new_terminal().content.(^Terminal)
	terminal_start_shell(tm)
	if !tm.persistent do return "", ""
	return started_ids(tm)
}


// A pinned terminal an agent opened stays the agent's once typo starts again,
// even with the session edited not to say so: herdr-core's label does. The
// user's stays the user's, and neither is taken for the user's before
// herdr-core said. Skipped without herdr-core
@(test)
test_pinned_terminals_keep_their_origin :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "origin") do return
	defer pinned_end(&p)

	// One made while an agent's request is applied, one by the user
	open_project(p.root)
	feed := Control_Job {
		caller = {origin = .Agent},
	}
	feed.args.cmd = "terminal"
	control_feed(&feed)
	agents, _ := pinned_start()
	g.frame += 10
	users, _ := pinned_start()
	started := agents != "" && users != ""
	if !testing.expect(t, started, "typo's terminals didn't start") do return
	project_leave()

	// The session names the agent's; without it the label is what's left
	path := project_file(p.root, "")
	saved := read_in(path, PROJECT_SESSION)
	named := strings.contains(saved, `"agent"`)
	testing.expectf(t, named, "the session doesn't name the origin: %s", saved)
	edited, _ := strings.replace_all(saved, `"agent"`, `""`, context.temp_allocator)
	write_in(path, PROJECT_SESSION, edited)

	open_project(p.root)
	for address in ([]string{agents, users}) {
		pane := pane_named(address)
		if !testing.expect(t, pane != nil, "a terminal wasn't restored") do return

		tm := pane.content.(^Terminal)
		origin, known := terminal_origin(tm)
		testing.expect(t, origin == .Agent && !known, "taken for the user's too early")
		terminal_start_shell(tm)
		testing.expect_value(t, settled_state(tm), herdr.Stream_State.Attached)

		origin, known = terminal_origin(tm)
		want := address == agents ? Control_Origin.Agent : .Terminal
		testing.expect(t, known)
		testing.expect_value(t, origin, want)
	}
	project_leave()
}


// A pinned terminal's pane closed just before typo quits still ends it: one
// restored and not shown (checked first, by a client still connecting), and
// one shown (ended at once). Skipped without herdr-core
@(test)
test_closed_just_before_quitting_ends :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "quitting") do return
	defer pinned_end(&p)

	// Two pinned terminals, left with the project; typo starts again
	open_project(p.root)
	first, core := pinned_start()
	second, _ := pinned_start()
	started := first != "" && second != ""
	if !testing.expect(t, started, "typo's terminals didn't start") do return
	project_leave()
	persist_destroy()
	persist_init()
	first_watch := watch_typos(&p, first, core)
	second_watch := watch_typos(&p, second, core)
	defer watch_close(&p.others, first_watch)
	defer watch_close(&p.others, second_watch)

	// The first's pane closed before it is shown, and typo quits at once
	open_project(p.root)
	unshown := pane_named(first)
	if !testing.expect(t, unshown != nil, "the first wasn't restored") do return
	pane_close(unshown, ask = false)
	persist_destroy()
	testing.expect(t, watch_ends(&p.others, first_watch), "the one not shown goes on")
	panes_destroy()

	// The second shown, its pane closed, and typo quits at once
	persist_init()
	open_project(p.root)
	shown := pane_named(second)
	if !testing.expect(t, shown != nil, "the second wasn't restored") do return
	tm := shown.content.(^Terminal)
	terminal_start_shell(tm)
	testing.expect_value(t, settled_state(tm), herdr.Stream_State.Attached)
	pane_close(shown, ask = false)
	persist_destroy()
	testing.expect(t, watch_ends(&p.others, second_watch), "the one shown goes on")
}


// The project opened another way (through a junction, or by its 8.3 name)
// still has its terminals: their labels name its folder as it was opened
// then, which leads to the same place. A terminal refused stays in the
// session all the same: it is refused again each time. Windows only, and
// skipped without herdr-core
@(test)
test_project_terminals_by_another_spelling :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	p: Pinned_Test
	if !pinned_begin(&p, "spelling") do return
	defer pinned_end(&p)

	// Another project's terminal, and a pinned one typo starts here
	other := watch_new(&p.others, {"typo=1", "typo.project=C:\\another"})
	defer watch_close(&p.others, other)
	testing.expect(t, watch_shows(&p.others, other, ">"), "the other project's didn't start")
	open_project(p.root)
	mine, core := pinned_start()
	if !testing.expect(t, mine != "", "typo's terminal didn't start") do return
	project_leave()
	w := watch_typos(&p, mine, core)
	defer watch_close(&p.others, w)

	// Other names of the project's folder
	link := fmt.tprintf("%s-link", p.root)
	code, output := git.run({"cmd", "/c", "mklink", "/J", link, p.root}, p.root, nil)
	defer delete(output)
	if !testing.expectf(t, code == 0, "mklink: %s", output) do return
	defer os.remove(link)
	spellings := make([dynamic]string, context.temp_allocator)
	append(&spellings, link)
	when ODIN_OS == .Windows {
		short := eight_dot_three(p.root)
		if short != "" && !strings.equal_fold(short, p.root) {
			append(&spellings, short)
		} else {
			log.info("no 8.3 name here")
		}
	}

	session := fmt.tprintf(
		`{{"panes": [{{"herdr": %q, "herdr_core": %q}}, {{"herdr": %q, "herdr_core": %q}}]}}`,
		mine, core, other.address, core,
	)
	for spelling in spellings {
		write_in(project_file(p.root, ""), PROJECT_SESSION, session)
		open_project(spelling)
		restored := terminal_panes()
		if !testing.expect_value(t, len(restored), 2) do return

		// Its own attached, the other project's refused
		wanted := [2]herdr.Stream_State{.Attached, .Refused}
		for pane, i in restored {
			tm := pane.content.(^Terminal)
			terminal_start_shell(tm)
			state := settled_state(tm)
			testing.expectf(t, state == wanted[i], "%s, pane %d: %v", spelling, i, state)
		}
		typed := fmt.tprintf("echo VIA-%d%s", len(spelling), ENTER)
		term.session_input(&restored[0].content.(^Terminal).session, transmute([]u8)typed)
		reached := watch_shows(&p.others, w, fmt.tprintf("VIA-%d", len(spelling)))
		testing.expectf(t, reached, "%s: typing didn't reach it", spelling)

		// Both kept in the session it saves
		project_leave()
		saved := read_in(project_file(p.root, ""), PROJECT_SESSION)
		kept := strings.contains(saved, mine) && strings.contains(saved, other.address)
		testing.expectf(t, kept, "%s: the session saved is %s", spelling, saved)
	}
}


// A session file past what typo writes is refused, nested past its split
// tree's depth without going down that deep, and what a file holds is kept
// to what typo could have written
@(test)
test_session_file_read_as_untrusted :: proc(t: ^testing.T) {
	// Too large, too deep
	large := make([]u8, SESSION_MAX_BYTES + 1, context.temp_allocator)
	for &b in large do b = ' '
	_, ok := session_parse(large, context.temp_allocator)
	testing.expect(t, !ok, "a file past SESSION_MAX_BYTES was read")

	opening := strings.repeat("[", 100_000, context.temp_allocator)
	closing := strings.repeat("]", 100_000, context.temp_allocator)
	deep := strings.concatenate({opening, closing}, context.temp_allocator)
	_, ok = session_parse(transmute([]u8)deep, context.temp_allocator)
	testing.expect(t, !ok, "a file nested past SESSION_MAX_DEPTH was read")

	// Values past what typo writes; the name's limit falls inside a character
	accents := strings.repeat("é", SESSION_NAME_MAX, context.temp_allocator)
	long_name := strings.concatenate({"x", accents}, context.temp_allocator)
	filler := strings.repeat("y", PLUGIN_STATE_MAX, context.temp_allocator)
	big_state := fmt.tprintf(`{{"x": "%s"}}`, filler)
	numbers := `"caret": -5, "scroll_y": -7, "scroll_x": -1.5`
	panes := make([dynamic]string, context.temp_allocator)
	append(&panes, fmt.tprintf(`{{"name": %q, %s}}`, long_name, numbers))
	append(&panes, `{"file": "\\\\server\\share\\x.txt"}`)
	append(&panes, `{"file": "//server/share/y.txt"}`)
	append(&panes, `{"diff": "changes", "file": "a.txt", "from": "\\\\?\\UNC\\server\\s\\b"}`)
	append(&panes, `{"herdr": "machine/t1", "herdr_core": "c"}`)
	append(&panes, `{"herdr": "t1", "herdr_core": "c"}`)
	append(&panes, `{"herdr": "t1", "herdr_core": "c"}`)
	append(&panes, fmt.tprintf(`{{"plugin": "p", "kind": "k", "state": %q}}`, big_state))
	append(&panes, `{"file": "src/main.odin"}`)
	append(&panes, `{"file": "\\??\\UNC\\localhost\\C$\\Windows\\win.ini"}`)
	append(&panes, `{"file": "\\Windows\\win.ini"}`)
	append(&panes, `{"file": "C:\\Windows\\win.ini"}`)
	append(&panes, `{"file": "CON"}`)
	append(&panes, `{"file": "src\\nul.txt"}`)
	append(&panes, `{"diff": "changes", "file": "a.txt", "from": "C:x.txt"}`)
	for len(panes) < SESSION_PANES_MAX + 10 do append(&panes, `{"name": "more"}`)
	text := fmt.tprintf(
		`{{"window": {{"w": 2147483647, "h": -4}}, ` +
		`"expanded": ["src", "\\\\server\\share", "\\??\\UNC\\localhost\\C$"], ` +
		`"recent_files": ["\\\\.\\pipe\\x", "notes.md", "\\??\\UNC\\h\\s\\f.txt"], ` +
		`"layout": [{{"pane": -1, "ratio": 0.5, "children": [{{"pane": 0}}, {{"pane": 8}}]}}], ` +
		`"panes": [%s]}}`,
		strings.join(panes[:], ", ", context.temp_allocator),
	)
	s: Session
	s, ok = session_parse(transmute([]u8)text, context.temp_allocator)
	if !testing.expect(t, ok, "the session wasn't read") do return

	testing.expect_value(t, s.window.w, i32(SESSION_WINDOW_MAX))
	testing.expect_value(t, s.window.h, i32(0))
	testing.expect_value(t, len(s.panes), SESSION_PANES_MAX)

	first := s.panes[0]
	testing.expect(t, len(first.name) <= SESSION_NAME_MAX, "the name wasn't cut")
	whole := strings.has_prefix(long_name, first.name) && utf8.valid_string(first.name)
	testing.expect(t, whole, "the name was cut inside a character")
	testing.expect_value(t, first.caret, 0)
	testing.expect_value(t, first.scroll_y, 0)
	testing.expect_value(t, first.scroll_x, 0)

	// Paths typo doesn't write are dropped before anything looks at them
	when ODIN_OS == .Windows {
		dropped := []bool {
			false, true, true, true, true, false, true, false, false, true, true, false,
			true, true, true,
		}
		testing.expect_value(t, len(s.expanded), 1)
		testing.expect_value(t, len(s.recent_files), 1)
	} else {
		dropped := []bool {
			false, false, false, false, true, false, true, false, false, false, false, false,
			false, false, false,
		}
	}
	for want, i in dropped {
		testing.expectf(t, s.panes[i].dropped == want, "pane %d dropped: %v", i, s.panes[i].dropped)
	}
	testing.expect_value(t, s.panes[7].state, "")
	session_mark_gone(&s, `C:\nowhere`)
	testing.expect(t, !s.panes[9].gone, "a path dropped was looked at")

	// A size no grid takes is left out: attached at its pane's size
	huge, fits: Terminal
	defer terminal_destroy(&huge)
	defer terminal_destroy(&fits)
	persist_restore(&huge, "", "", {65535, 65535})
	persist_restore(&fits, "", "", {120, 40})
	testing.expect_value(t, huge.let_go_at, [2]u16{})
	testing.expect_value(t, fits.let_go_at, [2]u16{120, 40})
}


// A number past what a float holds never reaches a view, and loses no more than
// what holds it: made finite where core's parser reads it as infinity, else (since
// Odin 2026-12) its pane isn't restored, or for a split's the layout
@(test)
test_session_numbers_past_a_float :: proc(t: ^testing.T) {
	Case :: struct {
		numbers: string, // the first pane's
		ratio:   string,
	}
	cases := []Case {
		{`"scroll_y": 1e999`, "0.25"},
		{`"scroll_y": -1e999`, "0.25"},
		{`"scroll_x": 1e999`, "0.25"},
		{`"scroll_x": 1e200`, "0.25"},
		{`"scroll_y": 3`, "1e999"},
		{`"scroll_y": 3`, "-1e999"},
	}
	for c in cases {
		text := fmt.tprintf(
			`{{"expanded": ["src"], "layout": [{{"pane": -1, "ratio": %s, ` +
			`"children": [{{"pane": 0}}, {{"pane": 1}}]}}], ` +
			`"panes": [{{"file": "a.txt", %s}}, {{"file": "b.txt", "scroll_y": 12}}]}}`,
			c.ratio, c.numbers,
		)
		s, ok := session_parse(transmute([]u8)text, context.temp_allocator)
		testing.expectf(t, ok && len(s.expanded) == 1, "%v: the rest wasn't read", c)

		for p in s.panes {
			testing.expectf(t, finite(p.scroll_y) && finite(f64(p.scroll_x)), "%v", c)
		}
		for tile in s.layout {
			testing.expectf(t, finite(f64(tile.ratio)), "%v", c)
		}

		// The pane beside it stays, and so does the layout
		if c.ratio != "0.25" do continue
		both := len(s.panes) == 2 && len(s.layout) == 1
		if !testing.expectf(t, both, "%v: the other pane was lost", c) do continue
		testing.expect_value(t, s.panes[1].file, "b.txt")
		testing.expect_value(t, s.panes[1].scroll_y, 12)
	}
}


@(private = "file")
finite :: proc(x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}


// A session file is read no further than SESSION_MAX_BYTES and a byte more,
// and one with more objects or values than typo writes is refused before
// anything is made of them. The largest session typo plausibly writes is read
@(test)
test_session_file_within_bounds :: proc(t: ^testing.T) {
	dir := temp_project("session-bounds")
	defer os.remove_all(dir)

	// Read no further than the limit
	spaces := strings.repeat(" ", SESSION_MAX_BYTES - 2, context.temp_allocator)
	at_text := strings.concatenate({"{", spaces, "}"}, context.temp_allocator)
	at_limit := write_in(dir, "at.json", at_text)
	data, err := session_read(at_limit)
	whole := err == .None && len(data) == SESSION_MAX_BYTES
	testing.expect(t, whole, "a file at the limit wasn't read")
	past_text := strings.concatenate({"{", spaces, " }"}, context.temp_allocator)
	past := write_in(dir, "past.json", past_text)
	_, err = session_read(past)
	testing.expect_value(t, err, Bounded_Read.Too_Large)
	_, err = session_read(in_dir(dir, "missing.json"))
	testing.expect_value(t, err, Bounded_Read.Missing)

	// As many empty panes, or empty strings, as fit: refused, nothing made
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	fills := [?][2]string{{"panes", "{}"}, {"expanded", `""`}}
	for fill in fills {
		count := (SESSION_MAX_BYTES - 32) / (len(fill[1]) + 1)
		item := strings.concatenate({fill[1], ","}, context.temp_allocator)
		items := strings.repeat(item, count, context.temp_allocator)
		text := fmt.tprintf(`{{"%s": [%s%s]}}`, fill[0], items, fill[1])
		_, read := session_parse(transmute([]u8)text, virtual.arena_allocator(&arena))
		testing.expectf(t, !read, "%d of %s were read", count, fill[1])
	}
	testing.expectf(t, arena.total_used < 64 * 1024, "%d bytes made", arena.total_used)

	// The largest session typo plausibly writes, as it writes it
	text := large_session_text()
	testing.expectf(t, len(text) <= SESSION_MAX_BYTES, "%d bytes", len(text))
	s, read := session_parse(transmute([]u8)text, context.temp_allocator)
	if !testing.expect(t, read, "the largest session wasn't read") do return
	testing.expect_value(t, len(s.panes), SESSION_PANES_MAX)
	testing.expect_value(t, len(s.expanded), SESSION_FOLDERS_MAX)
	log.infof("the largest session: %d bytes", len(text))
}


// A session at what typo keeps of each list: every pane a file with a
// long path and name in a split tree, some plugin panes with a state, a Git
// message, every open folder and recent file with a long path (temp)
@(private = "file")
large_session_text :: proc() -> string {
	s := Session{focused = 0, maximized = -1}
	long := strings.repeat("folder/", 12, context.temp_allocator)

	panes := make([]Session_Pane, SESSION_PANES_MAX, context.temp_allocator)
	for &sp, i in panes {
		sp.file = fmt.tprintf("%sfile-%d.odin", long, i)
		sp.name = strings.repeat("n", 64, context.temp_allocator)
		sp.caret = 123456
		sp.scroll_y = 12345.5
		if i % 8 == 0 {
			sp.plugin = "agent"
			sp.kind = "chat"
			sp.state = strings.repeat("s", 1024, context.temp_allocator)
		}
	}
	panes[1].git = true
	panes[1].message = strings.repeat("m", SESSION_MESSAGE_MAX, context.temp_allocator)
	s.panes = panes

	folders := make([]string, SESSION_FOLDERS_MAX, context.temp_allocator)
	for &folder, i in folders do folder = fmt.tprintf("%s%d", long, i)
	s.expanded = folders
	recent := make([]string, RECENT_MAX_FILES, context.temp_allocator)
	for &file, i in recent do file = fmt.tprintf("%sfile-%d.odin", long, i)
	s.recent_files = recent

	root := tiles_over(0, SESSION_PANES_MAX)
	s.layout = slice_of(root)
	data, _ := json.marshal(s, {pretty = true}, context.temp_allocator)
	return string(data)
}


// A split tree with panes first ..< first + count at its leaves (temp)
@(private = "file")
tiles_over :: proc(first, count: int) -> Session_Tile {
	if count == 1 do return {pane = first}

	half := count / 2
	children := make([]Session_Tile, 2, context.temp_allocator)
	children[0] = tiles_over(first, half)
	children[1] = tiles_over(first + half, count - half)
	return {pane = -1, row = half % 2 == 0, ratio = 0.5, children = children}
}


@(private = "file")
slice_of :: proc(tile: Session_Tile) -> []Session_Tile {
	tiles := make([]Session_Tile, 1, context.temp_allocator)
	tiles[0] = tile
	return tiles
}


// --- Helpers ---------------------------------------------------------------------

when ODIN_OS == .Windows {
	@(private = "file")
	TEST_SHELL :: "cmd.exe /q /k prompt $G"
	@(private = "file")
	ENTER :: "\r"
} else {
	@(private = "file")
	TEST_SHELL :: "/bin/sh"
	@(private = "file")
	ENTER :: "\n"
}

@(private = "file")
WAIT :: 20 * time.Second


// A private herdr-core session, a project in a temp folder whose sessions are
// restored, pinned terminals in a shell whose prompt is known, and a client
// outside typo to watch them from
@(private = "file")
Pinned_Test :: struct {
	sandbox:       herdr.Sandbox,
	root:          string, // temp
	others:        herdr.Client,
	saved_restore: bool,
	saved_shell:   string, // temp
}


// Sets one up; false (and logged) without herdr-core
@(private = "file")
pinned_begin :: proc(p: ^Pinned_Test, name: string) -> bool {
	ok, why := herdr.sandbox_begin(&p.sandbox, fmt.tprintf("typo-herdr-%s", name))
	if !ok {
		log.infof("skipped: %s", why)
		return false
	}

	p.root = strings.clone(temp_project(fmt.tprintf("herdr-%s", name)), context.temp_allocator)
	_ = os.make_directory_all(project_file(p.root, ""))

	// Restored sessions, pinned terminals in a shell whose prompt is known
	p.saved_restore = g.settings.user.restore_session
	p.saved_shell = strings.clone(g.settings.user.terminal_shell, context.temp_allocator)
	g.settings.user.restore_session = true
	set_string(&g.settings.user.terminal_shell, TEST_SHELL)
	g.project.restored = true
	settings_resolve(&g.settings)
	persist_init()

	herdr.client_start(&p.others, {"typo=1"}, quiet, nil)
	return true
}


@(private = "file")
pinned_end :: proc(p: ^Pinned_Test) {
	herdr.client_stop(&p.others)
	close_test_project()
	persist_destroy()
	g.settings.user.restore_session = p.saved_restore
	set_string(&g.settings.user.terminal_shell, p.saved_shell)
	settings_resolve(&g.settings)

	// The core's shells run in the project's folder until it stops
	herdr.sandbox_end(&p.sandbox)
	for _ in 0 ..< 20 {
		_ = os.remove_all(p.root)
		if !os.exists(p.root) do break
		time.sleep(100 * time.Millisecond)
	}
}


// A pinned terminal typo starts in a new pane: its address and core, once
// herdr-core started it ("" after WAIT)
@(private = "file")
pinned_start :: proc() -> (address, core: string) {
	set_string(&g.settings.terminal_backend, "herdr")
	pane := panes_new_terminal()
	set_string(&g.settings.terminal_backend, "local")

	tm := pane.content.(^Terminal)
	terminal_start_shell(tm)
	return started_ids(tm)
}


// One of the project's terminals, watched from outside typo as the project's
@(private = "file")
watch_typos :: proc(p: ^Pinned_Test, address, core: string) -> ^Watch {
	labels := []string{"typo=1", fmt.tprintf("typo.project=%s", p.root)}
	expect := herdr.Expect{core = core, labels = labels, fold = true}
	w := new(Watch, context.temp_allocator)
	w.stream = herdr.stream_attach(&p.others, address, expect, {80, 24}, {}, 100)
	return w
}


// Whether a watched terminal still runs a moment later (a kill under way has
// landed by then): it echoes `text`
@(private = "file")
still_runs :: proc(c: ^herdr.Client, w: ^Watch, text: string) -> bool {
	time.sleep(time.Second)
	command := fmt.tprintf("echo %s%s", text, ENTER)
	herdr.stream_write(w.stream, c, transmute([]u8)command)
	return watch_shows(c, w, text)
}


// The terminal pane restored for a herdr-core address, if any
@(private = "file")
pane_named :: proc(address: string) -> ^Pane {
	for p in g.panes.open {
		tm, is_terminal := p.content.(^Terminal)
		if is_terminal && tm.address == address {
			return p
		}
	}
	return nil
}


// A herdr-core terminal the test watches, and all it has shown
@(private = "file")
Watch :: struct {
	stream:  ^herdr.Stream,
	address: string, // temp
	seen:    string, // temp
}


@(private = "file")
quiet :: proc "contextless" (userdata: rawptr) {}


// Starts a terminal outside typo, with `labels`
@(private = "file")
watch_new :: proc(c: ^herdr.Client, labels: []string) -> ^Watch {
	w := new(Watch, context.temp_allocator)
	when ODIN_OS == .Windows {
		argv := []string{"cmd.exe", "/q", "/k", "prompt $G"}
	} else {
		argv := []string{"/bin/sh"}
	}
	w.stream = herdr.stream_start(c, {argv = argv, labels = labels}, {80, 24}, {}, 100)
	return w
}


// Takes its output until it shows `text`; false after WAIT
@(private = "file")
watch_shows :: proc(c: ^herdr.Client, w: ^Watch, text: string) -> bool {
	out: [dynamic]u8
	defer delete(out)

	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		clear(&out)
		_, _ = herdr.stream_take(w.stream, c, &out)
		if len(out) > 0 {
			w.seen = strings.concatenate({w.seen, string(out[:])}, context.temp_allocator)
		}
		if w.address == "" {
			address := herdr.stream_info(w.stream, c).address
			w.address = strings.clone(address, context.temp_allocator)
		}
		if strings.contains(w.seen, text) do return true

		time.sleep(20 * time.Millisecond)
	}
	return false
}


// Waits until its terminal ended; false after WAIT
@(private = "file")
watch_ends :: proc(c: ^herdr.Client, w: ^Watch) -> bool {
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		state := herdr.stream_info(w.stream, c).state
		if state == .Ended || state == .Gone {
			return true
		}
		time.sleep(20 * time.Millisecond)
	}
	return false
}


@(private = "file")
watch_close :: proc(c: ^herdr.Client, w: ^Watch) {
	herdr.stream_close(w.stream, c, kill = false)
}


// A terminal typo started: its address and core, once herdr-core started it
// ("" after WAIT)
@(private = "file")
started_ids :: proc(tm: ^Terminal) -> (address, core: string) {
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		_ = term.session_pump(&tm.session, 4 * time.Millisecond)
		address, core = persist_ids(tm)
		if address != "" {
			return strings.clone(address, context.temp_allocator),
				strings.clone(core, context.temp_allocator)
		}
		time.sleep(20 * time.Millisecond)
	}
	return "", ""
}


// The state a restored terminal's stream settles in, as its pump sees it
@(private = "file")
settled_state :: proc(tm: ^Terminal) -> herdr.Stream_State {
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		_ = term.session_pump(&tm.session, 4 * time.Millisecond)
		r, is_remote := tm.session.backend.(term.Remote)
		if !is_remote do return .Failed
		if r.state != .Starting do return r.state

		time.sleep(20 * time.Millisecond)
	}
	return .Starting
}


// The terminals' panes, in the order they opened (temp)
@(private = "file")
terminal_panes :: proc() -> []^Pane {
	panes := make([dynamic]^Pane, context.temp_allocator)
	for p in g.panes.open {
		if _, is_terminal := p.content.(^Terminal); is_terminal {
			append(&panes, p)
		}
	}
	return panes[:]
}
