package editor

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"
import "ipc"

// What typo ctl may do: every command has a kind, the settings decide for each
// origin, the user is asked in a dialog only they answer, an agent's terminals
// stay the agent's, and no other request gets around it


@(private)
Permissions_Fixture :: struct {
	saved: [Control_Origin][Permission]string,
}


// The settings' defaults in effect, and published, as in a running typo
@(private)
permissions_begin :: proc(f: ^Permissions_Fixture) {
	f.saved = g.settings.permissions
	for x in Setting {
		info := SETTINGS[x]
		if info.section != .Permissions do continue
		setting_value(&g.settings.values, x).(^string)^ = info.default.(string)
	}
	permissions_publish()
}


@(private)
permissions_end :: proc(f: ^Permissions_Fixture) {
	dialog_destroy()
	permissions_destroy()
	g.settings.permissions = f.saved

	// The queue, grown by this test
	sync.guard(&jobs.mutex)
	delete(jobs.queue)
	jobs.queue = nil
}


@(private = "file")
allow :: proc(origin: Control_Origin, kind: Permission, access: Access) {
	g.settings.permissions[origin][kind] = ACCESS_NAMES[access]
	permissions_publish()
}


// A request as control_answer queues it; the test holds its slot as a client
@(private = "file")
request :: proc(origin: Control_Origin, args: ipc.Control_Args) -> (^Control_Job, ^ipc.Slot) {
	job := new(Control_Job)
	job.origin = origin
	job.args = args
	job.slot = ipc.slot_new()

	sync.guard(&jobs.mutex)
	append(&jobs.queue, job)
	return job, job.slot
}


@(private = "file")
key :: proc(k: sdl.Keycode) {
	event := key_event(k)
	_ = dialog_handle_event(&event)
	dialog_frame()
}


// --- Kinds -------------------------------------------------------------------------

// Each command's kind, written out: one added to CONTROL_COMMANDS, or moved to
// another kind, has to be decided here too
@(test)
test_every_control_command_has_its_kind :: proc(t: ^testing.T) {
	want := []Control_Command {
		{name = "ls",         permission = .Look},
		{name = "ui",         permission = .Look},
		{name = "screenshot", permission = .Look},
		{name = "wait",       permission = .Look},
		{name = "log",        permission = .Look},
		{name = "open",       permission = .Open},
		{name = "diff",       permission = .Open},
		{name = "git",        permission = .Open},
		{name = "move",       permission = .Open},
		{name = "focus",      permission = .Open},
		{name = "maximize",   permission = .Open},
		{name = "rename",     permission = .Open},
		{name = "close",      permission = .Close},
		{name = "restart",    permission = .Restart},
		{name = "terminal",   permission = .Run},
		{name = "type",       permission = .Run},
		{name = "keys",       permission = .Run},
		{name = "plugin",     permission = .Run},
		{name = "do",         permission = .Run},
		{name = "click",      permission = .Run},
		{name = "drag",       permission = .Run},
		{name = "hover",      permission = .Run},
	}

	testing.expect_value(t, len(CONTROL_COMMANDS), len(want))
	for w in want {
		c, known := control_command(w.name)
		testing.expectf(t, known && c.permission == w.permission, "%s: %v", w.name, c.permission)
	}

	// What isn't classified is the most restricted kind
	args := ipc.Control_Args {
		cmd = "something_new",
	}
	testing.expect_value(t, control_permission(&args), Permission.Run)
	args = {cmd = "do", command = "something_new"}
	testing.expect_value(t, control_permission(&args), Permission.Run)
}


// Each of `do`'s commands is decided on here: one added to the editor belongs
// to one list, and counts as running until it is moved
@(test)
test_every_do_command_has_its_kind :: proc(t: ^testing.T) {
	runs := bit_set[Command] {
		// They edit, save, or start a shell or a program
		.Save, .Undo, .Redo, .Cut, .Paste, .Copy, .Toggle_Terminal, .New_Terminal,
		.Split_Right, .Split_Down, .Move_Line_Up, .Move_Line_Down, .Copy_Line_Up,
		.Copy_Line_Down, .Delete_Line, .Join_Lines, .Insert_Line_Below, .Insert_Line_Above,
		.Indent_Lines, .Outdent_Lines, .Sort_Lines, .Toggle_Line_Comment,
		.Toggle_Block_Comment, .Upper_Case, .Lower_Case, .Title_Case, .Transpose,
		.Trim_Trailing_Whitespace, .Indent_With_Spaces, .Indent_With_Tabs,
		.Markdown_Bold, .Markdown_Italic, .Markdown_Strikethrough, .Markdown_Inline_Code,
		.Markdown_Link, .Markdown_Table, .Markdown_Code_Block, .Markdown_Rule,
		.Markdown_Task, .Markdown_Bullets, .Markdown_Numbers, .Markdown_Heading_Up,
		.Markdown_Heading_Down, .New_File, .New_Window, .Open_Project, .Open_Folder,

		// They take the user's next keys: a field, a list, settings, a selection
		.Find_File, .Find, .Find_Next, .Find_Previous, .Find_Match_Case, .Find_Whole_Word,
		.Find_Regex, .Rename, .Rename_Symbol, .Open_Settings, .Command_Palette,
		.Go_To_File_Symbol, .Go_To_Symbol, .Go_To_Line, .Find_References,
		.Trigger_Completion, .Select_All, .Add_Cursor_Above, .Add_Cursor_Below,
		.Add_Next_Occurrence, .Select_All_Occurrences, .Skip_Occurrence,
		.Remove_Last_Cursor, .Add_Cursors_To_Line_Ends, .Column_Select_Up,
		.Column_Select_Down, .Column_Select_Left, .Column_Select_Right,
		.Expand_Selection, .Shrink_Selection, .Go_To_Bracket, .Subword_Left,
		.Subword_Right, .Select_Subword_Left, .Select_Subword_Right,
	}

	for cmd in Command {
		listed := int(cmd in runs) + int(cmd in DO_OPEN)
		listed += int(cmd in DO_CLOSE) + int(cmd in DO_RESTART)
		testing.expectf(t, listed == 1, "%v is in %d kinds: decide on one", cmd, listed)
		testing.expect_value(t, do_permission(cmd) == .Run, cmd in runs)
	}
}


// --- Settings ----------------------------------------------------------------------

// The Agent pane's agent may look and arrange, is asked about closing, and may
// not run or restart; programs in the user's terminals may do all. A value
// typo can't read is no permission, and a project's file gives none
@(test)
test_permission_settings :: proc(t: ^testing.T) {
	l := settings_parse("", .User)
	want := [Control_Origin][Permission]string {
		.Agent = {
			.Look    = "allow",
			.Open    = "allow",
			.Close   = "ask",
			.Run     = "deny",
			.Restart = "deny",
		},
		.Terminal = {
			.Look    = "allow",
			.Open    = "allow",
			.Close   = "allow",
			.Run     = "allow",
			.Restart = "allow",
		},
	}
	testing.expect_value(t, l.values.permissions, want)
	loaded_settings_destroy(&l)

	// Each is where its key says, and the user's only
	count := 0
	for info, x in SETTINGS {
		if info.section != .Permissions do continue

		count += 1
		testing.expectf(t, project_policy(x) == .Never, "a project could set %v", x)
		for origin in Control_Origin {
			for kind in Permission {
				if setting_path(x) != permission_key(origin, kind) do continue

				value := setting_value(&g.settings.values, x).(^string)
				testing.expect(t, value == &g.settings.permissions[origin][kind])
				count -= 1
			}
		}
	}
	testing.expect(t, count == 0, "a setting is named otherwise than its permission")

	// Not one of the three, or not text: denied, and said
	bad := "[permissions]\nterminal_run = \"always\"\nterminal_look = true\nagent_look = \"ask\"\n"
	l = settings_parse(bad, .User)
	testing.expect_value(t, l.values.permissions[.Terminal][.Run], "deny")
	testing.expect_value(t, l.values.permissions[.Terminal][.Look], "deny")
	testing.expect_value(t, l.values.permissions[.Agent][.Look], "ask")
	testing.expect(t, strings.contains(l.problems, "permissions.terminal_run"))
	loaded_settings_destroy(&l)

	// A project's
	l = settings_parse("[permissions]\nagent_run = \"allow\"\n", .Project)
	testing.expect(t, .Agent_Run not_in l.set, "a project gave its agent leave to run")
	testing.expect(t, strings.contains(l.problems, "permissions.agent_run"))
	loaded_settings_destroy(&l)
}


// --- Requests ----------------------------------------------------------------------

// On the UI thread: an agent's request to run is refused naming the setting,
// even one approved before the setting changed; the user's terminal's goes on
@(test)
test_denied_requests :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)

	for cmd in ([]string{"type", "keys", "terminal", "click", "plugin", "restart"}) {
		job, slot := request(.Agent, {cmd = cmd, text = "x"})
		job.approved = true
		control_frame()

		reply := ipc.slot_reply(slot)
		setting := cmd == "restart" ? "permissions.agent_restart" : "permissions.agent_run"
		testing.expectf(t, reply.status == .Error, "%s went on", cmd)
		denied := fmt.tprintf(`"denied":"%s"`, setting)
		testing.expectf(t, strings.contains(reply.json, denied), "%s: %s", cmd, reply.json)
		testing.expect(t, !strings.contains(reply.json, `\n`), "more than a line")
		ipc.slot_release(slot)
	}
	testing.expect(t, !g.dialog.open && jobs.active == nil)

	// Allowed for terminals
	job, slot := request(.Terminal, {cmd = "plugin", pane = "p999"})
	_ = job
	control_frame()
	testing.expect(t, strings.contains(ipc.slot_reply(slot).json, "no pane"))
	ipc.slot_release(slot)
}


// "ask": a dialog names what would run; typo ctl's keys and those in the first
// moment don't answer it, Enter denies, and once the user allows it the
// request goes on; a change of the panes meanwhile, or of the setting, stops it
@(test)
test_asked_requests :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)
	allow(.Agent, .Look, .Ask)

	// Shown, and Enter at once or from typo ctl does nothing
	_, slot := request(.Agent, {cmd = "log"})
	control_frame()
	testing.expect(t, g.dialog.open, "nothing was asked")
	testing.expectf(t, strings.contains(g.dialog.message, "log"), "%s", g.dialog.message)
	key(sdl.K_LEFT)
	key(sdl.K_RETURN)
	testing.expect(t, g.dialog.open, "answered as it showed")

	dialog_seen_a_while()
	g.control_input = true
	key(sdl.K_LEFT)
	key(sdl.K_RETURN)
	g.control_input = false
	testing.expect(t, g.dialog.open, "typo ctl answered it")
	testing.expect_value(t, g.dialog.focus, g.dialog.cancel)

	// The user's Enter alone denies
	dialog_seen_a_while()
	key(sdl.K_RETURN)
	testing.expect(t, !g.dialog.open)
	testing.expect_value(t, ipc.slot_reply(slot).status, ipc.Control_Status.Declined)
	ipc.slot_release(slot)

	// Allowed: it goes on
	_, slot = request(.Agent, {cmd = "log"})
	ask_and_allow()
	control_frame()
	testing.expect_value(t, ipc.slot_reply(slot).status, ipc.Control_Status.Ok)
	testing.expect(t, !g.dialog.open)
	ipc.slot_release(slot)

	// Allowed, but another pane has the focus by then
	_, slot = request(.Agent, {cmd = "log"})
	ask_and_allow()
	saved := g.panes.focused
	other := Pane {
		id = 4242,
	}
	g.panes.focused = &other
	control_frame()
	g.panes.focused = saved
	reply := ipc.slot_reply(slot)
	testing.expectf(t, strings.contains(reply.json, "panes changed"), "%s", reply.json)
	ipc.slot_release(slot)

	// Allowed, but denied in the settings by then
	_, slot = request(.Agent, {cmd = "log"})
	ask_and_allow()
	allow(.Agent, .Look, .Deny)
	control_frame()
	testing.expect(t, strings.contains(ipc.slot_reply(slot).json, "denied"))
	ipc.slot_release(slot)

	// Its client gone: the dialog goes too
	allow(.Agent, .Look, .Ask)
	_, slot = request(.Agent, {cmd = "log"})
	control_frame()
	testing.expect(t, g.dialog.open)
	slot.abandoned = true
	ipc.slot_release(slot)
	control_frame()
	testing.expect(t, !g.dialog.open, "still asks for a client that is gone")

	// The same while the unsaved-changes flow asks over it: only its own goes
	_, slot = request(.Agent, {cmd = "log"})
	control_frame()
	step := []Dialog_Button{{"Cancel", .Normal}}
	dialog_show("Unsaved changes", "", .Alert, step, 0, 0, Unsaved_Step(nil))
	testing.expect_value(t, len(g.dialogs), 1)
	slot.abandoned = true
	ipc.slot_release(slot)
	control_frame()
	_, flow := g.dialog.purpose.(Unsaved_Step)
	testing.expect(t, flow, "the unsaved-changes question went with it")
	testing.expect_value(t, len(g.dialogs), 0)
	dialog_close()

	// Shown again after the flow's question, it takes no answer at once
	_, slot = request(.Agent, {cmd = "log"})
	control_frame()
	dialog_seen_a_while()
	dialog_show("Unsaved changes", "", .Alert, step, 0, 0, Unsaved_Step(nil))
	dialog_close()
	dialog_frame()
	testing.expect(t, dialog_asks(Control_Asking) && !dialog_takes_answer(), "answered too early")
	dialog_close()
	ipc.slot_release(slot)
}


// Shows the dialog for the queued request, and has the user allow it
@(private = "file")
ask_and_allow :: proc() {
	control_frame()
	dialog_seen_a_while()
	key(sdl.K_LEFT)

	// Not right after another key, as text has them
	key(sdl.K_RETURN)
	dialog_seen_a_while()
	key(sdl.K_RETURN)
}


// As if the dialog had been up, and no key pressed, for a while
@(private)
dialog_seen_a_while :: proc() {
	d := &g.dialog
	for tick in ([]^time.Tick{&d.shown, &d.typed, &d.pressed}) {
		if tick^ != {} do tick^ = time.tick_add(tick^, -2 * ANSWER_SETTLE)
	}
}


// What can't be shown whole isn't asked: a long command, and a click, whose
// target typo can't tell; and what is shown hides nothing
@(test)
test_asking_shows_all :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)
	allow(.Agent, .Run, .Ask)

	long := strings.repeat("echo hi & ", 200, context.temp_allocator)
	for args in ([]ipc.Control_Args {
			{cmd = "terminal", command = long},
			{cmd = "click", target = "Main"},
			{cmd = "drag", target = "Main", to = "1,1"},
			{cmd = "hover", target = "Main"},
		}) {
		_, slot := request(.Agent, args)
		control_frame()
		testing.expectf(t, !g.dialog.open, "%s was asked about", args.cmd)
		reply := ipc.slot_reply(slot)
		named := strings.contains(reply.json, `"denied":"permissions.agent_run"`)
		testing.expectf(t, named, "%s: %s", args.cmd, reply.json)
		ipc.slot_release(slot)
	}

	// The command as it is, and what it hides written out
	_, slot := request(.Agent, {cmd = "terminal", command = "echo a\r\nrm \u202eb"})
	control_frame()
	shown := strings.contains(g.dialog.message, `echo a\r\nrm \u{202e}b`)
	testing.expectf(t, shown, "%s", g.dialog.message)
	dialog_close()
	testing.expect_value(t, ipc.slot_reply(slot).status, ipc.Control_Status.Error)
	ipc.slot_release(slot)

	testing.expect_value(t, shown_text("a  b"), `a \x20b`)
	testing.expect_value(t, shown_text("a\u00a0\u200bb"), `a\u{a0}\u{200b}b`)
	testing.expect_value(t, shown_text("a\xffb"), `a\xffb`)
	testing.expect_value(t, shown_text("naïve 日本"), "naïve 日本")
}


// On the connection's thread: denied before anything is done for a request (a
// restart's program isn't copied, the log isn't read), while what the caller
// may do is always answered
@(test)
test_denied_before_prepared :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)
	allow(.Agent, .Look, .Deny)

	sync.lock(&roots.mutex)
	saved := roots.list
	roots.list = {}
	append(&roots.list, Control_Root{{7, .Agent}, os.get_pid()})
	sync.unlock(&roots.mutex)
	defer {
		sync.guard(&roots.mutex)
		delete(roots.list)
		roots.list = saved
	}

	// The restart names no program that is there: denied first, it isn't looked at
	call := ipc.Control_Call {
		caller = os.get_pid(),
	}
	requests := []string {
		`{"cmd":"log"}`,
		`{"cmd":"restart","exe":"C:\\no such\\typo.exe"}`,
		`{"cmd":"do","command":"save"}`,
	}
	for r in requests {
		call.json = r
		reply := control_answer(call, nil)
		testing.expectf(t, strings.contains(reply.json, `"denied"`), "%s: %s", r, reply.json)
	}

	call.json = `{"cmd":"permissions"}`
	reply := control_answer(call, nil)
	testing.expect_value(t, reply.status, ipc.Control_Status.Ok)
	for part in ([]string{`"caller":"agent"`, `"look":"deny"`, `"open":"allow"`, `"run":"deny"`}) {
		testing.expectf(t, strings.contains(reply.json, part), "no %s: %s", part, reply.json)
	}
	testing.expect_value(t, len(jobs.queue), 0)
	free_all(context.temp_allocator)
}


// --- Origins -----------------------------------------------------------------------

// A caller is the nearest root's above it; the way up ends at another window,
// whose programs aren't this one's
@(test)
test_caller_in_chain :: proc(t: ^testing.T) {
	list := []Control_Root{{{1, .Terminal}, 100}, {{2, .Agent}, 200}}
	Case :: struct {
		chain:   []int,
		windows: []int,
		mine:    bool,
		self:    u32,
		origin:  Control_Origin,
	}
	cases := []Case {
		{{5, 100}, {}, true, 1, .Terminal},
		{{5, 200, 100}, {}, true, 2, .Agent},
		{{5, 6}, {}, false, 0, .Terminal},
		{{}, {}, false, 0, .Terminal},

		// An agent of a typo started in a terminal here
		{{5, 300, 100}, {300}, false, 0, .Terminal},

		// This window's own agent, above which is the window itself
		{{5, 200, 300}, {300}, true, 2, .Agent},
		{{100}, {100}, true, 1, .Terminal},
	}
	for c, i in cases {
		caller, mine := caller_in_chain(c.chain, c.windows, list)
		testing.expectf(t, mine == c.mine, "case %d: mine %v", i, mine)
		testing.expectf(t, caller == {c.self, c.origin}, "case %d: %v", i, caller)
	}
}


// A terminal made while an agent's request is applied is the agent's, and the
// session keeps it so; any origin the file names but the user's is an agent's
@(test)
test_agent_terminals_stay_the_agents :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_frame := g.frame
	defer g.frame = saved_frame

	// Only a request that runs or types, an agent's, and only for its frames
	job := Control_Job {
		caller = {origin = .Agent},
	}
	job.args.cmd = "open"
	g.frame += 100
	control_feed(&job)
	testing.expect_value(t, new_terminal_origin(), Control_Origin.Terminal)
	job.args.cmd = "keys"
	control_feed(&job)
	testing.expect_value(t, new_terminal_origin(), Control_Origin.Agent)
	g.frame += 1
	testing.expect_value(t, new_terminal_origin(), Control_Origin.Agent)
	g.frame += 10
	testing.expect_value(t, new_terminal_origin(), Control_Origin.Terminal)
	job.origin = .Terminal
	control_feed(&job)
	testing.expect_value(t, new_terminal_origin(), Control_Origin.Terminal)

	// Through the session
	root := temp_project("origins")
	defer os.remove_all(root)
	defer close_test_project()
	saved_restore := g.settings.restore_session
	saved_restored := g.project.restored
	g.settings.restore_session = true
	defer {
		g.settings.restore_session = saved_restore
		g.project.restored = saved_restored
	}

	open_project(root)
	agents := panes_add_terminal()
	agents.content.(^Terminal).origin = .Agent
	users := panes_add_terminal()
	users.content.(^Terminal).origin = .Terminal
	session_save()
	data, _ := os.read_entire_file(project_file(root, PROJECT_SESSION), context.temp_allocator)
	text := string(data)
	testing.expect_value(t, strings.count(text, `"agent"`), 1)

	odd, _ := strings.replace_all(text, `"agent"`, `"terminal"`, context.temp_allocator)
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s, ok := session_parse(transmute([]u8)odd, virtual.arena_allocator(&arena))
	testing.expect(t, ok && len(s.panes) == 2)
	if len(s.panes) == 2 {
		first, second := s.panes[0].origin, s.panes[1].origin
		testing.expect(t, session_origin(first) == .Agent, "an odd origin is the user's")
		testing.expect(t, session_origin(second) == .Terminal)
	}
}


// --- typo <file> -------------------------------------------------------------------

// `typo <file>` needs the "open" permission too: refused or asked about for a
// caller of this window's, and for one it can't place by the stricter of the
// two settings
@(test)
test_typo_file_needs_the_permission :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)

	dir := temp_project("permitted")
	defer os.remove_all(dir)
	file := write_in(dir, "a.txt", "a\n")

	ipc_init()
	defer ipc_destroy()
	env := ipc_shell_env()
	if !testing.expect(t, len(env) == 1, "no endpoint") do return
	_, _, endpoint := strings.partition(env[0], "=")
	req := ipc.Request {
		command = .Open,
		paths   = {file},
	}

	// Not run in a terminal of this window's: the agent's setting is stricter
	allow(.Agent, .Open, .Deny)
	reply, err := ipc.send(endpoint, req)
	testing.expect(t, err == .None && !reply.ok, "an unknown caller opened a file")
	said := strings.join(reply.messages, " ", context.temp_allocator)
	testing.expectf(t, strings.contains(said, "permissions.agent_open"), "%s", said)
	testing.expect(t, !ipc_busy())

	// Asked: the files open only once the user allows them
	allow(.Agent, .Open, .Ask)
	reply, err = ipc.send(endpoint, req)
	testing.expect(t, err == .None && reply.ok)
	testing.expect_value(t, len(reply.messages), 1) // that the user is asked
	g.pending = nil
	ipc_frame()
	testing.expect(t, g.dialog.open && g.pending == nil, "it wasn't asked about")
	testing.expectf(t, strings.contains(g.dialog.message, "a.txt"), "%s", g.dialog.message)
	dialog_seen_a_while()
	key(sdl.K_LEFT)
	dialog_seen_a_while()
	key(sdl.K_RETURN)
	ipc_frame()
	a, opens := g.pending.(Open_Files)
	testing.expect(t, opens && len(a.paths) == 1, "the files allowed don't open")
	if opens do open_files_destroy(a)
	g.pending = nil

	// Declined: they don't
	_, _ = ipc.send(endpoint, req)
	ipc_frame()
	testing.expect(t, g.dialog.open)
	dialog_seen_a_while()
	key(sdl.K_RETURN)
	ipc_frame()
	testing.expect(t, g.pending == nil && !ipc_busy(), "declined files open")
}


// --- Paths -------------------------------------------------------------------------

// A screenshot makes a .png or replaces one, never another file; an agent's
// paths stay on this computer
@(test)
test_paths_requests_name :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Permissions_Fixture
	permissions_begin(&f)
	defer permissions_end(&f)

	dir := temp_project("screenshots")
	defer os.remove_all(dir)
	notes := write_in(dir, "notes.txt", "mine\n")
	disguised := write_in(dir, "notes.png", "mine\n")
	image := write_in(dir, "old.png", "\x89PNG\r\n\x1a\nrest")
	fresh, _ := filepath.join({dir, "new.png"}, context.temp_allocator)

	testing.expect(t, screenshot_out_problem(notes) != "", "a text file would be replaced")
	testing.expect(t, screenshot_out_problem(disguised) != "", "one named .png would be")
	testing.expect_value(t, screenshot_out_problem(image), "")
	testing.expect_value(t, screenshot_out_problem(fresh), "")

	saved := g.workspace.root
	g.workspace.root = dir
	defer g.workspace.root = saved
	permissions_publish()
	testing.expect_value(t, agent_path_problem(notes), "")
	when ODIN_OS == .Windows {
		for path in ([]string{`\\host.invalid\share\x.png`, `//host.invalid/x`, `\\.\pipe\x`}) {
			testing.expectf(t, agent_path_problem(path) != "", "%s was taken", path)
		}
	}
}
