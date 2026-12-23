package editor

// What typo ctl may do (docs/agent_control.md, Permissions). Every request has
// a kind (Permission) and comes from an origin (Control_Origin), and the user's
// settings say whether that origin may do it: at once, after asking the user,
// or not at all. What isn't classified is the most restricted kind, and a
// caller that isn't clear gets the stricter setting.
//
// An origin goes with what it starts: a terminal an agent opened, and all that
// runs in it, stays the agent's (Terminal.origin), across restarts too (the
// session's `origin`, and for a pinned terminal a label herdr-core keeps).
//
// This closes the way around an agent's own permission prompts. It is no
// sandbox: what an agent runs or edits itself is as free as the user

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"

import "ipc"
import "localpath"
import "term"


// Who asks
Control_Origin :: enum u8 {
	Terminal, // a program in a terminal the user opened
	Agent,    // what a plugin started with `control` (the Agent pane's agent)
}

// What a request does. The first is what one not classified counts as: it
// reaches everything the others do
Permission :: enum u8 {
	Run,     // start terminals, type, press, click, run editor commands
	Restart, // restart typo, as another program too
	Close,
	Open,    // open files and diffs, arrange panes
	Look,
}

// What the settings say of it, the strictest first
Access :: enum u8 {
	Deny,
	Ask,
	Allow,
}

ACCESS_NAMES := [Access]string {
	.Deny  = "deny",
	.Ask   = "ask",
	.Allow = "allow",
}

// Their settings are permissions.<origin>_<permission>
@(private)
ORIGIN_NAMES := [Control_Origin]string {
	.Terminal = "terminal",
	.Agent    = "agent",
}

@(private)
PERMISSION_NAMES := [Permission]string {
	.Run     = "run",
	.Restart = "restart",
	.Close   = "close",
	.Open    = "open",
	.Look    = "look",
}

@(private)
Control_Command :: struct {
	name:       string,
	permission: Permission,
	unnamed:    bool, // what it would do can't be told, so it is never asked about
}

// typo ctl's commands: one not here isn't taken. `do` is its command's kind
// (do_permission); `permissions` needs none and isn't listed
@(private)
CONTROL_COMMANDS := [?]Control_Command {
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
	{name = "click",      permission = .Run, unnamed = true},
	{name = "drag",       permission = .Run, unnamed = true},
	{name = "hover",      permission = .Run, unnamed = true},
}

// `do`'s commands that only show, arrange or move through what is open. Every
// other one runs or edits something, starts a shell, or takes the user's next
// keys (a selection they would type over, a list Enter chooses from)
@(private)
DO_OPEN :: bit_set[Command]{
	.Toggle_Sidebar,
	.Maximize_Pane,
	.Focus_Next_Pane,
	.Toggle_Markdown_View,
	.Toggle_Inline_Diff,
	.Toggle_All_Inline_Diffs,
	.Go_To_Definition,
	.Go_Back,
	.Go_Forward,
	.Show_Hover,
	.Show_Signature_Help,
	.Next_Problem,
	.Previous_Problem,
	.Zoom_In,
	.Zoom_Out,
	.Reset_Zoom,
	.Open_Git,
}

@(private)
DO_CLOSE :: bit_set[Command]{.Close_Pane}

@(private)
DO_RESTART :: bit_set[Command]{.Restart_App, .Quit}

// What the settings say, for the connections' threads, and the project's
// folder, which an agent's paths are checked against
@(private = "file")
published: struct {
	mutex:  sync.Mutex,
	access: [Control_Origin][Permission]Access,
	folder: string, // owned
}

// The request the dialog asks about (UI thread): one of typo ctl's, or files
// `typo <file>` sent
@(private = "file")
asking: struct {
	job:   ^Control_Job,
	files: Maybe(Queued_Open),
	look:  time.Tick, // when its client was last looked at
}

// An agent's terminal is one made while it feeds typo input, and as long after
// (a menu's choice runs the frame after its press)
@(private = "file")
feeding_until: u64

@(private = "file")
FEED_FRAMES :: 2

// The most characters a dialog shows of what is asked: a longer request is
// refused, never cut, as what isn't seen would run too
@(private)
ASK_MAX :: 600

// The most characters of a pane's title it shows
@(private = "file")
ASK_TITLE_MAX :: 40

// How often the client of a request asked about is looked at: the dialog goes
// with it
@(private = "file")
ASK_LOOK :: time.Second


// --- Kinds -------------------------------------------------------------------------

// The kind of a request
control_permission :: proc(args: ^ipc.Control_Args) -> Permission {
	if args.cmd == "do" {
		cmd, known := command_from_key(args.command)
		return known ? do_permission(cmd) : .Run
	}

	c, _ := control_command(args.cmd)
	return c.permission
}


@(private)
do_permission :: proc(cmd: Command) -> Permission {
	switch {
	case cmd in DO_OPEN:    return .Open
	case cmd in DO_CLOSE:   return .Close
	case cmd in DO_RESTART: return .Restart
	}
	return .Run
}


@(private)
control_command :: proc(name: string) -> (c: Control_Command, known: bool) {
	for command in CONTROL_COMMANDS {
		if command.name == name do return command, true
	}
	return {}, false
}


// --- Settings ----------------------------------------------------------------------

// On the UI thread: what the settings say of a kind of request from an origin.
// What they say otherwise than typo writes it isn't given
control_access :: proc(origin: Control_Origin, kind: Permission) -> Access {
	value := g.settings.permissions[origin][kind]
	for name, access in ACCESS_NAMES {
		if value == name do return access
	}
	return .Deny
}


// Per frame, and before the window listens: what the settings say now, for the
// connections' threads
permissions_publish :: proc() {
	sync.guard(&published.mutex)
	for &row, origin in published.access {
		for &access, kind in row do access = control_access(origin, kind)
	}
	set_string(&published.folder, g.workspace.root)
}


permissions_destroy :: proc() {
	ask_drop("typo is closing")

	sync.guard(&published.mutex)
	delete(published.folder)
	published.folder = ""
	published.access = {}
}


// On any thread: what the settings said when they were last published
published_access :: proc(origin: Control_Origin, kind: Permission) -> Access {
	sync.guard(&published.mutex)
	return published.access[origin][kind]
}


// What a caller may do, by kind, for it to read
@(private)
Permission_List :: struct {
	look:    string,
	open:    string,
	close:   string,
	run:     string,
	restart: string,
}


// On any thread
@(private)
permission_list :: proc(origin: Control_Origin) -> Permission_List {
	sync.guard(&published.mutex)
	row := &published.access[origin]
	return {
		look    = ACCESS_NAMES[row[.Look]],
		open    = ACCESS_NAMES[row[.Open]],
		close   = ACCESS_NAMES[row[.Close]],
		run     = ACCESS_NAMES[row[.Run]],
		restart = ACCESS_NAMES[row[.Restart]],
	}
}


// "permissions.agent_run" (temp)
@(private)
permission_key :: proc(origin: Control_Origin, kind: Permission) -> string {
	section := SECTION_KEYS[.Permissions]
	return fmt.tprintf("%s.%s_%s", section, ORIGIN_NAMES[origin], PERMISSION_NAMES[kind])
}


// The reply to a request the settings don't allow: one line for the agent to
// pass on, and the setting's name (temp)
@(private)
denied_reply :: proc(origin: Control_Origin, kind: Permission) -> ipc.Control_Reply {
	key := permission_key(origin, kind)
	message := fmt.tprintf(
		"not allowed: %s is \"deny\" (the user can change it in Settings, Permissions)",
		key,
	)
	return {.Error, denied_json(message, key)}
}


@(private)
denied_json :: proc(message, key: string) -> string {
	parts := []string {
		`{"message":`, ipc.json_string(message),
		`,"denied":`, ipc.json_string(key), "}",
	}
	return strings.concatenate(parts, context.temp_allocator)
}


// --- Origins -----------------------------------------------------------------------

// Whose a terminal is: an agent's if one opened it, as typo knows or the
// session said, or as herdr-core's label says of a pinned one. The label counts
// whatever the session says, as an agent could have edited that file. False
// while herdr-core hasn't said yet, and then it counts as an agent's
terminal_origin :: proc(t: ^Terminal) -> (origin: Control_Origin, known: bool) {
	if t.origin == .Agent do return .Agent, true
	if !t.persistent do return .Terminal, true
	if !t.initialized do return .Agent, false

	label, said := term.session_remote_label(&t.session, LABEL_ORIGIN)
	if !said do return .Agent, false

	// Kept with the terminal from then on
	if label != "" do t.origin = .Agent
	return t.origin, true
}


// An agent's request that runs or types is being applied: terminals made
// meanwhile are the agent's
control_feed :: proc(job: ^Control_Job) {
	if job.origin == .Agent && control_permission(&job.args) == .Run {
		feeding_until = g.frame + FEED_FRAMES
	}
}


// Whose a terminal made now is
new_terminal_origin :: proc() -> Control_Origin {
	return feeding_until > 0 && g.frame <= feeding_until ? .Agent : .Terminal
}


// --- Paths -------------------------------------------------------------------------

// On a connection's thread: why an agent's request can't name a path, or "".
// Only looking at a path on another machine sends it the user's credentials,
// which no prompt of the agent's covers
@(private)
agent_path_problem :: proc(path: string) -> string {
	if path == "" do return ""

	sync.lock(&published.mutex)
	folder := strings.clone(published.folder, context.temp_allocator)
	sync.unlock(&published.mutex)

	full, ok := localpath.resolve(folder, path)
	if ok && localpath.links_stay_local(folder, full) {
		return ""
	}
	return fmt.tprintf("%s: an agent's paths must be on this computer", path)
}


// --- typo <file> -------------------------------------------------------------------

// On the server's thread: whether `typo <file>` from the process `pid` may open
// files, and for whom. A caller under none of the terminals (detached from one,
// or outside typo) gets the stricter setting, as it may be an agent's
files_access :: proc(pid: int) -> (access: Access, caller: Control_Caller, known: bool) {
	caller, known = find_caller(pid)
	if known do return published_access(caller.origin, .Open), caller, true

	agent := published_access(.Agent, .Open)
	terminal := published_access(.Terminal, .Open)
	caller.origin = agent <= terminal ? .Agent : .Terminal
	return min(agent, terminal), caller, false
}


// Why files `typo <file>` sent aren't opened (temp)
files_denied :: proc(caller: Control_Caller, known: bool) -> string {
	key := permission_key(caller.origin, .Open)
	who := known ? "" : " (typo can't tell which terminal this runs in)"
	return fmt.tprintf(
		"not allowed: %s is \"deny\"%s; the user can change it in Settings, Permissions",
		key,
		who,
	)
}


// The files as the dialog lists them, and whether it can show them all (temp)
files_shown :: proc(paths: []string) -> (text: string, fits: bool) {
	lines := make([]string, len(paths), context.temp_allocator)
	for path, i in paths do lines[i] = shown_text(path)

	text = strings.join(lines, "\n", context.temp_allocator)
	return text, len(lines) <= ASK_FILES_MAX && utf8.rune_count_in_string(text) <= ASK_MAX
}

// The most files it lists, a line each
@(private = "file")
ASK_FILES_MAX :: 8


// Asks about files `typo <file>` sent (taking them): opened once allowed
files_ask :: proc(q: Queued_Open) {
	text, _ := files_shown(q.paths)
	who := caller_name(q.caller, q.known)
	ask_show(.Open, fmt.tprintf("%s wants to open:\n%s", who, text))
	asking.files = q
}


// --- Asking ------------------------------------------------------------------------

// On the UI thread, before a request is applied: whether it goes on. If not it
// was refused, or the user is asked, and it comes back approved
control_gate :: proc(job: ^Control_Job) -> bool {
	kind := control_permission(&job.args)

	switch control_access(job.origin, kind) {
	case .Allow:
		return true

	case .Ask:
		if job.approved do return approved_holds(job)
		control_ask(job, kind)

	case .Deny:
		reply := denied_reply(job.origin, kind)
		job_reply(job, reply.status, reply.json)
	}
	return false
}


// Whether what the user approved is still what would happen: it was named with
// the pane focused then, and the pane the request names
@(private = "file")
approved_holds :: proc(job: ^Control_Job) -> bool {
	if job.asked == asked_about(job) do return true

	problem := "the panes changed while the user was asked; try again"
	job_reply(job, .Error, ipc.error_json(problem))
	return false
}


// The panes a request is about: the one focused and the one it names (0: none)
@(private)
Asked_About :: struct {
	focused: u32,
	named:   u32,
}


@(private = "file")
asked_about :: proc(job: ^Control_Job) -> (a: Asked_About) {
	if g.panes.focused != nil do a.focused = g.panes.focused.id
	if job.args.pane != "" {
		p := control_pane(job.args.pane, job.self)
		if p != nil do a.named = p.id
	}
	return
}


// Asks the user about a request, naming all it would do; refused if the dialog
// can't
@(private = "file")
control_ask :: proc(job: ^Control_Job, kind: Permission) {
	what, problem := ask_text(job)
	if problem == "" && utf8.rune_count_in_string(what) > ASK_MAX {
		problem = fmt.tprintf("it is too long to ask the user about (%d characters)", ASK_MAX)
	}
	if problem != "" {
		key := permission_key(job.origin, kind)
		message := fmt.tprintf("not allowed: %s is \"ask\", and %s", key, problem)
		job_reply(job, .Error, denied_json(message, key))
		return
	}

	who := caller_name({job.self, job.origin}, known = true)
	ask_show(kind, fmt.tprintf("%s wants to %s", who, what))
	job.asked = asked_about(job)
	asking.job = job
}


// The dialog: only the user's own input answers it, once it has shown a moment
// (dialog_takes_answer), and the button with the focus is the one that refuses
@(private = "file")
ask_show :: proc(kind: Permission, message: string) {
	titles := [Permission]string {
		.Run     = "Allow running this?",
		.Restart = "Allow restarting typo?",
		.Close   = "Allow closing this?",
		.Open    = "Allow this?",
		.Look    = "Allow looking?",
	}
	dialog_show(
		titles[kind],
		message,
		.Shield,
		{{"Allow once", .Normal}, {"Deny", .Primary}},
		focus = 1,
		cancel = 1,
		purpose = Control_Asking{},
	)
	asking.look = time.tick_now()
	wake_after(u32(time.duration_milliseconds(ASK_LOOK)) + 20)
}


// The user's answer: what was asked goes to the front of its queue, or is
// declined
control_ask_answer :: proc(allowed: bool) {
	job, files := asking.job, asking.files
	asking = {}

	if job != nil {
		if allowed {
			job.approved = true
			control_requeue(job)
		} else {
			job_reply(job, .Declined, ipc.error_json("the user didn't allow it"))
		}
	}
	if q, sent := files.?; sent {
		if allowed {
			files_approved(q)
		} else {
			queued_open_destroy(q)
		}
	}
}


// The dialog closed without an answer (another took its place)
control_ask_dropped :: proc() {
	ask_drop("typo had something else to ask the user; try again")
}


@(private = "file")
ask_drop :: proc(why: string) {
	job, files := asking.job, asking.files
	asking = {}

	if job != nil do job_reply(job, .Error, ipc.error_json(why))
	q, sent := files.?
	if sent do queued_open_destroy(q)
}


// Per frame: the dialog goes once the client that asked did
control_ask_frame :: proc() {
	if asking.job == nil do return

	if ipc.slot_abandoned(asking.job.slot) {
		dialogs_drop(Control_Asking)
		return
	}
	if time.tick_since(asking.look) >= ASK_LOOK {
		asking.look = time.tick_now()
		wake_after(u32(time.duration_milliseconds(ASK_LOOK)) + 20)
	}
}


// Who asks, for the dialog (temp)
@(private = "file")
caller_name :: proc(caller: Control_Caller, known: bool) -> string {
	if !known do return "A program outside typo's terminals"

	p := control_pane("self", caller.self)
	title := pane_quoted(p)
	switch {
	case p != nil && !is_terminal(p):  return fmt.tprintf("The agent in %s", title)
	case caller.origin == .Agent:      return fmt.tprintf("An agent's program in %s", title)
	}
	return fmt.tprintf("A program in %s", title)
}


// What a request would do, after "wants to" (temp); or why it can't be asked
@(private)
ask_text :: proc(job: ^Control_Job) -> (what, problem: string) {
	a := &job.args
	command, known := control_command(a.cmd)
	if !known || command.unnamed {
		return "", "typo can't tell what it would press"
	}

	// The pane it names, which must be there
	named: ^Pane
	if a.pane != "" {
		named = control_pane(a.pane, job.self)
		if named == nil do return "", fmt.tprintf("no pane %q is open", a.pane)
	}
	focused := pane_quoted(g.panes.focused)

	switch a.cmd {
	case "terminal":
		where_to := a.pinned ? "a new pinned terminal" : "a new terminal"
		if a.hidden do where_to = fmt.tprintf("%s on the shelf", where_to)
		if a.command == "" do return fmt.tprintf("start %s", where_to), ""
		return fmt.tprintf("run this in %s:\n%s", where_to, shown_text(a.command)), ""

	case "type":
		text := shown_text(a.text)
		return fmt.tprintf("type this into what has the keys (in %s):\n%s", focused, text), ""

	case "keys":
		keys := shown_text(strings.join(a.keys, "  ", context.temp_allocator))
		return fmt.tprintf("press these keys (in %s):\n%s", focused, keys), ""

	case "do":
		cmd, _ := command_from_key(a.command)
		on := named != nil ? pane_quoted(named) : focused
		return fmt.tprintf("run the command \"%s\" (in %s).", COMMANDS[cmd].name, on), ""

	case "plugin":
		words := make([dynamic]string, context.temp_allocator)
		append(&words, shown_text(a.plugin))
		for word in a.words do append(&words, fmt.tprintf("\"%s\"", shown_text(word)))
		sent := strings.join(words[:], " ", context.temp_allocator)
		return fmt.tprintf("send this to %s:\n%s", pane_quoted(named), sent), ""

	case "restart":
		if a.exe == "" do return "restart typo.", ""
		return fmt.tprintf("restart typo as this program:\n%s", shown_text(a.exe)), ""

	case "close":
		return fmt.tprintf("close %s.", pane_quoted(named)), ""

	case "open":
		return fmt.tprintf("open %s", shown_text(a.path)), ""

	case "diff":
		return fmt.tprintf("open the diff of %s", shown_text(a.path)), ""

	case "git":
		if a.git == "open" do return "open the Git pane.", ""
		return fmt.tprintf("set the commit message to:\n%s", shown_text(a.text)), ""

	case "rename":
		return fmt.tprintf("name %s \"%s\".", pane_quoted(named), shown_text(a.name)), ""

	case "move", "focus", "maximize":
		if named == nil do return "restore the maximized pane.", ""
		return fmt.tprintf("%s %s.", a.cmd, pane_quoted(named)), ""

	case "screenshot":
		of := named != nil ? pane_quoted(named) : "the window"
		return fmt.tprintf("save a screenshot of %s to\n%s", of, shown_text(a.out)), ""

	case "log":
		return "read typo's log.", ""

	case "ls", "ui", "wait":
		return "see which panes are open and where.", ""
	}
	return "", "typo has no words for it"
}


// A pane's title, quoted and cut (temp): typo ctl can name a terminal anything
@(private = "file")
pane_quoted :: proc(p: ^Pane) -> string {
	if p == nil do return "no pane"

	title := shown_text(pane_title(p))
	cut := utf8.rune_offset(title, ASK_TITLE_MAX)
	if cut < 0 do return fmt.tprintf("\"%s\"", title)
	return fmt.tprintf("\"%s…\"", title[:cut])
}


// Text as a dialog shows it, with nothing hidden: line breaks and other
// control characters, bytes that aren't UTF-8, spaces past the first (which
// could push the rest out of sight), and characters that draw nothing or turn
// the text around are written out (temp)
@(private)
shown_text :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r, i in s {
		switch {
		case r == ' ' && i > 0 && s[i - 1] == ' ':
			strings.write_string(&sb, `\x20`)
		case r == '\n':
			strings.write_string(&sb, `\n`)
		case r == '\r':
			strings.write_string(&sb, `\r`)
		case r == '\t':
			strings.write_string(&sb, `\t`)
		case r == utf8.RUNE_ERROR:
			fmt.sbprintf(&sb, `\x%02x`, s[i])
		case hidden_rune(r):
			fmt.sbprintf(&sb, `\u{{%x}}`, i32(r))
		case:
			strings.write_rune(&sb, r)
		}
	}
	return strings.to_string(sb)
}


// Whether a character draws nothing (spaces but the plain one too), or changes
// the order of those around it
@(private = "file")
hidden_rune :: proc(r: rune) -> bool {
	if unicode.is_control(r) do return true
	if unicode.is_space(r) do return r != ' '

	switch r {
	case 0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFEFF, 0xFFA0,
	     0x180B ..= 0x180F, // Mongolian selectors
	     0x200B ..= 0x200F, // zero width, direction marks
	     0x2028 ..= 0x202E, // line separators, direction overrides
	     0x2060 ..= 0x206F, // invisible operators, isolates
	     0xFE00 ..= 0xFE0F, // variation selectors
	     0xFFF0 ..= 0xFFFB,
	     0xE0000 ..= 0xE0FFF: // tags
		return true
	}
	return false
}
