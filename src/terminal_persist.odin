package editor

// Persistent terminals: shells that run in herdr-core (docs/terminal_persistence.md)
// and keep running after typo quits. typo still draws them with its own
// terminal; term.Session's Remote backend carries the bytes. This file holds
// the app's side: the herdr client, starting and attaching terminals, what the
// session keeps of them, and what the settings say about herdr-core.
//
// The client's thread looks for hc at launch and connects only once a
// terminal needs it

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import "gfx"
import "herdr"
import "term"


// The labels typo's terminals carry (and the events typo follows), and the
// key of the one naming their project's folder
@(private = "file")
LABEL_TYPO :: "typo=1"
@(private = "file")
LABEL_PROJECT :: "typo.project"

// How long quitting waits for pinned terminals to have started
@(private = "file")
PERSIST_START_WAIT :: 2 * time.Second

// The label of one an agent opened: what runs in it keeps the agent's typo ctl
// permissions, whatever typo shows it (terminal_origin)
@(private)
LABEL_ORIGIN :: "typo.origin"

@(private = "file")
persist: struct {
	client:  herdr.Client,
	started: bool,
}


// Starts the client's threads, which look for hc
persist_init :: proc() {
	if persist.started do return

	herdr.client_start(&persist.client, {LABEL_TYPO}, wake_main_loop, nil)
	persist.started = true
}


// Stops the client. Terminals were detached before (panes_destroy), so their
// shells go on; closing panes just before still reaches herdr-core
persist_destroy :: proc() {
	if !persist.started do return

	herdr.client_stop(&persist.client)
	persist = {}
}


// As typo quits, its window gone: a pinned terminal still starting has no
// address yet for the session to name, so its program would end with typo.
// Waits for it (at most PERSIST_START_WAIT) and saves the session again
persist_quitting :: proc() {
	if !persist.started do return

	waited := herdr.client_wait_started(&persist.client, PERSIST_START_WAIT)
	if waited do session_save(leaving = false)
}


// Looks for hc again, if it wasn't found: it may have been installed since
persist_look_again :: proc() {
	if !persist.started do return

	if herdr.client_status(&persist.client).status == .Not_Found {
		herdr.client_look_again(&persist.client)
	}
}


// Whether new terminals run in herdr-core (the terminal backend setting)
persist_wanted :: proc() -> bool {
	return g.settings.terminal_backend == "herdr"
}


// Whether a terminal can be pinned here: only in a project, whose session names
// it. Elsewhere nothing would attach it again once the window closed
persist_possible :: proc() -> bool {
	return unpinnable_reason() == ""
}


// Why no terminal can be pinned here, or ""
@(private = "file")
unpinnable_reason :: proc() -> string {
	switch {
	case g.workspace.root == "": return "No project was open"
	case !g.project.keeps:       return "This folder wasn't a project (no .typo folder)"
	}
	return ""
}


// As the first shell of a local terminal starts: notes why it isn't pinned
// where the setting asks for it (an empty window's terminals are always local)
persist_note_local :: proc(t: ^Terminal) {
	if persist_wanted() && g.workspace.root != "" {
		t.why_local = unpinnable_reason()
	}
}


// Beside a terminal's title, faded: that it ends with typo, where it was to be
// pinned and couldn't be, the reason in a tooltip. Not a line in the terminal,
// which ConPTY clears as a shell starts
persist_title_note :: proc(p: ^Pane) {
	t, is_terminal := p.content.(^Terminal)
	if !is_terminal || t.persistent || t.why_local == "" {
		return
	}

	id := clay.ID("TerminalEndsWithTypo", p.id)
	if clay.UI(id)({}) {
		label("ends with typo", gfx.theme.text_faint, FONT_SIZE_SMALL)
	}
	tip := fmt.tprintf("Not pinned when it started. %s", t.why_local)
	tooltip(id, tip)
}


// Whether a new terminal here runs in herdr-core
persist_new :: proc() -> bool {
	return persist_wanted() && persist_possible()
}


// Sets what new terminals are (the terminal backend setting): pinned ones run
// in herdr-core. It changes the value in effect: the project's, if it sets
// one, else the user's
persist_set_wanted :: proc(pinned: bool) {
	s := &g.settings
	value := pinned ? "herdr" : "local"
	if .Terminal_Backend in s.project.set {
		set_string(&s.project.values.terminal_backend, value)
		project_settings_changed()
		return
	}

	set_string(&s.user.terminal_backend, value)
	settings_changed()
}


// Whether herdr-core is known not to be installed (so nothing can be pinned)
persist_missing :: proc() -> bool {
	if !persist.started do return true
	return herdr.client_status(&persist.client).status == .Not_Found
}


// What the settings window says under the terminal backend setting (temp)
persist_status_note :: proc() -> string {
	if !persist.started do return ""

	info := herdr.client_status(&persist.client)
	unpinned_here := persist_wanted() && g.workspace.root != "" && !persist_possible()
	if unpinned_here && info.status != .Not_Found {
		return "This folder isn't a project (no .typo folder): new terminals here end with typo."
	}

	switch info.status {
	case .Stopped, .Looking:
		return "Looking for herdr-core…"
	case .Not_Found:
		return "herdr-core isn't installed: new terminals end with typo."
	case .Found:
		return "herdr-core is installed"
	case .Connecting:
		return "Connecting to herdr-core…"
	case .Connected:
		return fmt.tprintf("Connected to herdr-core %s", info.version)
	case .Failed:
		return "herdr-core didn't answer; trying again…"
	}
	return ""
}


// Starts `line` (the shell's command line) in herdr-core, or attaches the
// terminal the session had. Without herdr-core, or where no session would name
// it (`typo ctl terminal --pinned` in a folder that isn't a project), it says
// so and asks for a local shell instead (`local`): the terminal is then a
// local one
persist_start :: proc(t: ^Terminal, line: string) -> (started, local: bool) {
	s := &t.session
	display := persist_display()

	// The terminal the session had, at the size it was let go at, if herdr-core
	// shows it is one typo started for this project
	if t.address != "" {
		term.session_attach_remote(
			s,
			&persist.client,
			t.address,
			persist_expect(t.core_id),
			display,
			herdr.DEFAULT_HISTORY,
			herdr.Size{t.let_go_at.x, t.let_go_at.y},
		)
		delete(t.address)
		delete(t.core_id)
		t.address, t.core_id = "", ""
		return true, false
	}

	// Not installed, or no project to come back to: a local shell, which the
	// caller starts
	why := persist_missing() ? "herdr-core wasn't found" : unpinnable_reason()
	if why != "" {
		t.persistent = false
		t.why_local = why
		return false, true
	}

	spec := herdr.Spec {
		argv   = command_argv(line),
		cwd    = terminal_cwd(t),
		env    = terminal_env(t, persist_env()),
		labels = persist_labels(t.origin),
	}
	if len(spec.argv) == 0 do spec.line = line
	term.session_start_remote(s, &persist.client, spec, display, herdr.DEFAULT_HISTORY)
	return true, false
}


// The ids the session keeps for a persistent terminal: its address and the
// core it is on. A terminal not shown since the session opened keeps the ones
// it had, and one refused the ones it was named by
persist_ids :: proc(t: ^Terminal) -> (address, core_id: string) {
	if !t.persistent do return "", ""
	if t.address != "" do return t.address, t.core_id
	if !persist.started do return "", ""

	return term.session_remote_ids(&t.session)
}


// The columns and rows a persistent terminal has in herdr-core, for the
// session: attached again at that size, its repaint matches its ConPTY's
// screen. {} for a local one
persist_size :: proc(t: ^Terminal) -> [2]u16 {
	if !t.persistent do return {}
	if t.address != "" do return t.let_go_at
	return {t.session.cols, t.session.rows}
}


// Ends a herdr-core terminal no pane shows: one from the session whose pane
// closed before it was shown, if herdr-core shows it is one typo started for
// this project
persist_kill :: proc(address, core_id: string) {
	if !persist.started do return
	herdr.client_kill(&persist.client, address, persist_expect(core_id))
}


// A terminal from the session: attached to its herdr-core terminal once
// shown, at `size` (its columns and rows when typo let go of it; {} if not
// known, or not a size a grid takes). The session is the project's file, so
// nothing is sent to that terminal, or ends it, before herdr-core shows it is
// one typo started for this project, on the core named (persist_expect)
persist_restore :: proc(t: ^Terminal, address, core_id: string, size: [2]u16) {
	t.persistent = true
	t.address = strings.clone(address)
	t.core_id = strings.clone(core_id)
	t.let_go_at = term.remote_size_valid({size.x, size.y}) ? size : {}
}


// What a terminal named by the session must be (temp): on the core it names,
// and labeled as typo labels the terminals it starts in this project
// (persist_labels). The project's folder compares without case on Windows
// (not on macOS, whose volumes usually don't care either), or by where it
// leads: the project opened another way (an 8.3 name, a subst or mapped
// drive, a junction, a link) still has its terminals
@(private = "file")
persist_expect :: proc(core_id: string) -> herdr.Expect {
	folder := herdr.Folder {
		key     = LABEL_PROJECT,
		real    = g.project.real_root,
		resolve = persist_resolve,
	}
	return {
		core   = core_id,
		labels = persist_labels(),
		fold   = ODIN_OS == .Windows,
		folder = folder,
	}
}


// Where a project's folder a terminal's label names leads (temp), for
// herdr.Expect on the client's thread: "" for a path typo never labels a
// terminal with (not absolute, or a device's)
@(private = "file")
persist_resolve :: proc(path: string) -> string {
	if !filepath.is_abs(path) || device_path(path) {
		return ""
	}
	return resolved_path(path)
}


// Whether a path names a device or the system's namespace rather than a
// folder (`\\.\`, `\\?\`, `\??\`)
@(private = "file")
device_path :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		if len(path) < 4 || !is_separator(path[0]) || !is_separator(path[3]) {
			return false
		}

		win32 := is_separator(path[1]) && (path[2] == '.' || path[2] == '?')
		nt := path[1] == '?' && path[2] == '?'
		return win32 || nt
	} else {
		return false
	}
}


// The pane's colors, which herdr-core answers display queries with (the
// session adds the cell size) (temp)
@(private = "file")
persist_display :: proc() -> herdr.Display {
	return {
		fg = hex_color(gfx.theme.text),
		bg = hex_color(gfx.theme.bg),
		cursor = hex_color(gfx.theme.caret),
	}
}


// "#rrggbb" (temp)
@(private = "file")
hex_color :: proc(c: clay.Color) -> string {
	return herdr.hex_color(u8(c.r), u8(c.g), u8(c.b), context.temp_allocator)
}


// A persistent shell's environment (temp): what local shells get, typo's
// name as the terminal (herdr-core would give Ghostty's), and the stable
// name of the project's typo window for `typo <file>`. A shell in herdr-core
// starts from the core's environment, which is whatever started the core
// (some tools set NO_COLOR, which turns colors off in most programs); a local
// shell starts from typo's, so NO_COLOR follows typo's own. Empty counts as
// unset (no-color.org)
@(private = "file")
persist_env :: proc() -> []string {
	env := make([dynamic]string, context.temp_allocator)
	append(&env, ..term.shell_identity())
	append(&env, ..ipc_persistent_env())

	no_color := os.get_env("NO_COLOR", context.temp_allocator)
	append(&env, fmt.tprintf("NO_COLOR=%s", no_color))
	return env[:]
}


// The labels of a terminal started here (temp); for an agent's, whose it is too
@(private = "file")
persist_labels :: proc(origin := Control_Origin.Terminal) -> []string {
	labels := make([dynamic]string, context.temp_allocator)
	append(&labels, LABEL_TYPO)
	append(&labels, fmt.tprintf("%s=%s", LABEL_PROJECT, g.workspace.root))
	if origin == .Agent {
		append(&labels, fmt.tprintf("%s=%s", LABEL_ORIGIN, ORIGIN_NAMES[origin]))
	}
	return labels[:]
}
