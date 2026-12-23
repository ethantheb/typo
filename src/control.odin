package editor

// Control requests: `typo ctl <command>` run in one of this window's terminals
// (docs/agent_control.md). A request is answered on its connection's thread
// (ipc.Control_Handler): it is refused unless the caller runs under one of the
// window's terminals or a process a plugin pane started with `control` (the
// Agent pane's agent), which the UI thread publishes (`roots`), and the
// settings let that caller do it (control_permissions.odin); else it is
// decoded there and queued for the UI thread, which applies it at the start of
// a frame and fills its slot

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "ipc"
import "plugins"
import "safejson"
import "term"
import "uitime"


// How far up from the caller its terminal's shell is looked for
CONTROL_MAX_ANCESTORS :: 32

// How long a caller started by this window waits to be under one of its
// terminals, as a shell's process is published a frame after it starts
@(private = "file")
ROOTS_WAIT :: 300 * time.Millisecond

// The UI thread's share of control requests (perf)
control_ui: uitime.Share

// A request waiting for the UI thread, or in the flow it started
Control_Job :: struct {
	args:  ipc.Control_Args, // its strings in `arena`
	using caller: Control_Caller,
	slot:  ^ipc.Slot,
	exe:   string,           // restart: what to start, in `arena`
	arena: virtual.Arena,

	// Once the user allowed it (the "ask" permission), and the panes they were
	// told of
	approved: bool,
	asked:    Asked_About,

	// Requests that take frames (click, wait, screenshot)
	step:  int,
	frame: u64,       // the frame it was applied in
	start: time.Tick, // when it was applied
	pos:   [2]f32,    // click: where; drag: from
	to:    [2]f32,    // drag: to
}

// Who sent a request: the pane it runs under, and whose that is
Control_Caller :: struct {
	self:   u32,
	origin: Control_Origin,
}

// The terminals whose shells may control the window, by their shell's process
@(private)
Control_Root :: struct {
	using caller: Control_Caller,
	pid:          int,
}

@(private)
roots: struct {
	mutex: sync.Mutex,
	list:  [dynamic]Control_Root,
}

@(private)
jobs: struct {
	mutex:  sync.Mutex,
	queue:  [dynamic]^Control_Job,
	active: ^Control_Job, // UI thread: a request that takes frames, under way
}

// A restart under way: the connection's thread starts the new typo, then the
// window quits
@(private = "file")
restart: struct {
	mutex:  sync.Mutex,
	result: enum {
		None,
		Launched,
		Failed,
	},
}

// The new typo, for `restart --exe`, runs from a copy here
@(private = "file")
RESTART_RUN_DIR :: "run"


// --- The connection's thread -------------------------------------------------------

// Answers a control request (ipc.Control_Handler)
control_answer :: proc(call: ipc.Control_Call, userdata: rawptr) -> ipc.Control_Reply {
	// Who is calling
	caller, mine := find_caller(call.caller)
	if !mine {
		return {.Not_Mine, ipc.error_json("not run in one of this window's terminals")}
	}

	// The request
	job := new(Control_Job)
	job.caller = caller
	arena := virtual.arena_allocator(&job.arena)
	if safejson.unmarshal(call.json, &job.args, arena) != .None {
		job_free(job)
		return {.Error, ipc.error_json("typo could not read the request")}
	}
	if job.args.cmd == "permissions" {
		job_free(job)
		return permissions_reply(caller.origin)
	}

	// Refused before anything is done for it, if the settings say so
	kind := control_permission(&job.args)
	access := published_access(caller.origin, kind)
	if _, known := control_command(job.args.cmd); known && access == .Deny {
		job_free(job)
		return denied_reply(caller.origin, kind)
	}
	if problem := job_prepare(job); problem != "" {
		job_free(job)
		return {.Error, ipc.error_json(problem)}
	}

	// The log needs nothing of the UI thread, unless the user is asked first
	if job.args.cmd == "log" && access == .Allow {
		reply := ipc.Control_Reply{.Ok, log_json(job.args.lines)}
		job_free(job)
		return reply
	}

	// The UI thread takes it next frame (and frees it)
	cmd := strings.clone(job.args.cmd, context.temp_allocator)
	out := strings.clone(job.args.out, context.temp_allocator)
	lines := job.args.lines
	job.start = time.tick_now()
	job.slot = ipc.slot_new()
	slot := job.slot
	sync.lock(&jobs.mutex)
	append(&jobs.queue, job)
	sync.unlock(&jobs.mutex)
	wake_main_loop(nil)

	answered := ipc.slot_wait(call, slot)
	reply := ipc.slot_reply(slot)
	data := ipc.slot_data(slot)
	ipc.slot_release(slot)
	if !answered do return {.Error, ipc.error_json("the request was dropped")}

	// What the UI thread handed over, read as the request it answers (never by
	// a reply's text, which a plugin's answer may be): a screenshot's pixels,
	// the panes, a restart the window agreed to (the new typo starts here)
	if data != nil {
		switch cmd {
		case "screenshot":
			return screenshot_save(data, out)
		case "ls":
			return ls_encode((^Ls_Data)(data))
		case "restart":
			return restart_launch(call, (^Restart_Plan)(data))
		}
	}

	// The log, once the user allowed it
	if cmd == "log" && reply.status == .Ok {
		return {.Ok, log_json(lines)}
	}
	return reply
}


// Who the process `pid` is to this window: the pane whose shell (or process
// started with `control`) it runs under, and whose that is. Asks the system
// about every process: off the UI thread
find_caller :: proc(pid: int) -> (caller: Control_Caller, mine: bool) {
	chain := term.process_ancestors(pid, CONTROL_MAX_ANCESTORS, CORE_NAMES, context.temp_allocator)
	windows, listed := ipc.window_processes()
	if !listed do return {}, false

	start := time.tick_now()
	for {
		if sync.guard(&roots.mutex) {
			caller, mine = caller_in_chain(chain, windows, roots.list[:])
		}
		if mine || !started_here(chain, windows) || time.tick_since(start) > ROOTS_WAIT {
			return
		}

		// Its shell may have started just now: its process is published next frame
		wake_main_loop(nil)
		time.sleep(5 * time.Millisecond)
	}
}


// Whether this window is the first above a caller: it runs in something started
// here, though none of the roots
@(private)
started_here :: proc(chain, windows: []int) -> bool {
	for p, i in chain {
		if i == 0 do continue
		if p == os.get_pid() do return true
		if slice.contains(windows, p) do return false
	}
	return false
}

// herdr-core's program. It is started by whatever needed it first, a program
// in one of this window's terminals too, but what it runs isn't that
// terminal's: the walk up from a caller ends there
@(private = "file")
CORE_NAMES := []string{"hc", "herdr-core"}


// The nearest root on the way up from a caller. The walk ends at a typo
// window (`windows`), as what runs in it is its own to answer: a window
// started in a terminal here isn't that terminal's program, nor is its agent
@(private)
caller_in_chain :: proc(
	chain, windows: []int,
	list: []Control_Root,
) -> (
	caller: Control_Caller,
	mine: bool,
) {
	for p, i in chain {
		if i > 0 && slice.contains(windows, p) {
			break
		}
		for r in list {
			if r.pid == p do return r.caller, true
		}
	}
	return {}, false
}


// What the caller may do, by kind: "allow", "ask" or "deny" (temp)
@(private = "file")
permissions_reply :: proc(origin: Control_Origin) -> ipc.Control_Reply {
	Reply :: struct {
		caller:      string,
		permissions: Permission_List,
	}
	reply := Reply{ORIGIN_NAMES[origin], permission_list(origin)}

	data, err := json.marshal(reply, allocator = context.temp_allocator)
	if err != nil do return {.Error, ipc.error_json("typo couldn't encode the permissions")}
	return {.Ok, string(data)}
}


// Checks a request before it is queued and does what it needs off the UI
// thread; returns why it can't go, or ""
@(private = "file")
job_prepare :: proc(job: ^Control_Job) -> string {
	if job.origin == .Agent {
		for path in ([]string{job.args.path, job.args.out, job.args.exe}) {
			problem := agent_path_problem(path)
			if problem != "" do return problem
		}
	}

	switch job.args.cmd {
	case "ls", "keys", "type", "click", "drag", "hover", "wait", "ui", "log":
		return ""

	case "do", "open", "terminal", "move", "focus", "maximize", "close", "rename", "diff",
	     "git":
		return panes_prepare(job)

	case "screenshot":
		if !filepath.is_abs(job.args.out) do return "screenshot needs --out <file.png>"
		return screenshot_out_problem(job.args.out)

	case "plugin":
		if job.args.pane == "" do return "plugin needs a plugin's pane"
		return ""

	case "restart":
		return restart_prepare(job)
	}
	return fmt.tprintf("typo doesn't know the command %q", job.args.cmd)
}


@(private = "file")
job_free :: proc(job: ^Control_Job) {
	virtual.arena_destroy(&job.arena)
	free(job)
}


// --- The UI thread -----------------------------------------------------------------

// Per frame, from ipc_frame: publishes which terminals may control the window,
// goes on with a request that takes frames, else applies the next request
// unless the user is being asked something
control_frame :: proc() {
	uitime.timed(&control_ui)
	permissions_publish()
	publish_roots()
	restart_frame()
	plugin_control_frame()
	control_ask_frame()

	// One that takes frames comes first, and holds up the rest
	if jobs.active != nil {
		active_frame()
		return
	}

	// None goes on while the user is asked something; while a pane shows them
	// a decision, only those that leave input, the focus and the layout alone
	if user_asked() {
		turn_away_queued(all = true)
		return
	}
	if decision_shown() do turn_away_queued(all = false)
	if control_waits() do return

	// The next request, one a frame
	sync.lock(&jobs.mutex)
	job: ^Control_Job
	if len(jobs.queue) > 0 do job = pop_front(&jobs.queue)
	sync.unlock(&jobs.mutex)
	if job == nil do return

	if ipc.slot_abandoned(job.slot) {
		job_done(job)
		return
	}

	// Not allowed, or the user is asked first
	if !control_gate(job) do return

	job.frame = g.frame
	control_feed(job)
	switch job.args.cmd {
	case "ls":
		ls_reply(job)
	case "restart":
		restart_begin(job)
	case "keys":
		keys_apply(job)
	case "type":
		type_apply(job)
	case "hover":
		hover_apply(job)
	case "ui":
		job_reply(job, .Ok, ui_json(job.args.ids))
	case "plugin":
		plugin_control_begin(job)
	case "log":
		job_reply(job, .Ok, "{}") // its lines are added on the connection's thread
	case "click", "drag", "wait", "screenshot":
		jobs.active = job
		active_frame()
	case:
		panes_apply(job)
	}
}


// Puts a request the user allowed back at the front of the queue
control_requeue :: proc(job: ^Control_Job) {
	sync.guard(&jobs.mutex)
	inject_at(&jobs.queue, 0, job)
	wake_main_loop(nil)
}


// Answers the queued requests the user's question holds back, so no client
// waits on them (holding a connection) and none answers it for them: all of
// them, or those that don't pass while a pane shows a decision
@(private = "file")
turn_away_queued :: proc(all: bool) {
	refused := make([dynamic]^Control_Job, context.temp_allocator)

	sync.lock(&jobs.mutex)
	kept := 0
	for job in jobs.queue {
		if !all && passes_decision(job.args.cmd) {
			jobs.queue[kept] = job
			kept += 1
		} else {
			append(&refused, job)
		}
	}
	resize(&jobs.queue, kept)
	sync.unlock(&jobs.mutex)

	asked := "typo is asking the user something; try again once they answer"
	deciding := "typo is asking the user to decide something in a pane; until they " +
		"answer only ls, ui, screenshot, wait, log and plugin go on"
	problem := all ? asked : deciding
	for job in refused do job_reply(job, .Error, ipc.error_json(problem))
}


// Whether a request goes on while a pane shows the user a decision: it only
// looks, or reaches a plugin's own commands (none of which answers a decision).
// Those that move input, the focus or the layout could put the decision under
// the user's pointer or Enter, so they wait for the answer
@(private = "file")
passes_decision :: proc(cmd: string) -> bool {
	switch cmd {
	case "ls", "ui", "screenshot", "wait", "log", "plugin":
		return true
	}
	return false
}


// Requests can be applied, or one under way takes frames (frames keep coming
// until they are done; `wait` lets the loop sleep, as that's what it waits for)
control_busy :: proc() -> bool {
	if jobs.active != nil do return jobs.active.args.cmd != "wait"
	if control_waits() do return false

	sync.guard(&jobs.mutex)
	return len(jobs.queue) > 0
}


// Whether requests wait: for the project to load or an action pending
@(private = "file")
control_waits :: proc() -> bool {
	return project_loading() || g.pending != nil
}


// Whether the user is being asked something (a dialog, up or about to show, the
// unsaved-changes flow)
user_asked :: proc() -> bool {
	return g.unsaved.then != nil || g.dialog.open || len(g.dialogs) > 0
}


// Whether a plugin pane shows the user a decision: a decision's button (the
// Agent pane's permission prompt) or the open menu of a decision's select
decision_shown :: proc() -> bool {
	if g.menu.open && g.menu.choice.decision {
		return true
	}

	for p in g.panes.open {
		v, is_view := p.content.(^Plugin_View)
		if is_view && v.tree != nil && v.tree.asks {
			return true
		}
	}
	return false
}


// Whether the user is asked or decides something: typo ctl's keys stop there
user_decides :: proc() -> bool {
	return user_asked() || decision_shown()
}


control_destroy :: proc() {
	if jobs.active != nil do job_done(jobs.active)
	jobs.active = nil
	plugin_control_destroy()
	permissions_destroy()

	// A restart still in the unsaved-changes flow (typo quit meanwhile)
	if r, restarting := g.unsaved.then.(Restarting); restarting {
		g.unsaved.then = nil
		restart_declined((^Control_Job)(r))
	}

	sync.guard(&jobs.mutex)
	for job in jobs.queue do job_done(job)
	delete(jobs.queue)
	jobs.queue = nil

	sync.guard(&roots.mutex)
	delete(roots.list)
	roots.list = nil
}


// Answers a request and lets it go
job_reply :: proc(job: ^Control_Job, status: ipc.Control_Status, json: string) {
	ipc.slot_fill(job.slot, status, json)
	job_done(job)
}


// Lets a request go (its slot, its memory); the reply, if any, was given
job_done :: proc(job: ^Control_Job) {
	if jobs.active == job do jobs.active = nil
	ipc.slot_fill(job.slot, .Error, ipc.error_json("typo dropped the request"))
	ipc.slot_release(job.slot)
	job_free(job)
}


// The terminals whose shells are alive, by shell process, and the processes
// plugin panes started with `control` (an agent), when that changed
@(private)
publish_roots :: proc() {
	list := make([dynamic]Control_Root, context.temp_allocator)
	for p in g.panes.open {
		if !terminal_alive(p) do continue

		t := p.content.(^Terminal)
		pid := term.session_pid(&t.session)
		if pid <= 0 do continue
		origin, _ := terminal_origin(t)
		append(&list, Control_Root{{p.id, origin}, pid})
	}
	plugin_roots(&list)

	sync.guard(&roots.mutex)
	if slice_equal(list[:], roots.list[:]) do return

	clear(&roots.list)
	append(&roots.list, ..list[:])
}


// Each process a plugin started with `control`, as its view's pane
@(private = "file")
plugin_roots :: proc(list: ^[dynamic]Control_Root) {
	started := plugins.control_roots()
	if len(started) == 0 do return

	for p in g.panes.open {
		v, is_view := p.content.(^Plugin_View)
		if !is_view || v.plugin == nil {
			continue
		}

		for r in started {
			if r.plugin == v.plugin && r.view == v.id {
				append(list, Control_Root{{p.id, .Agent}, r.pid})
			}
		}
	}
}


@(private = "file")
slice_equal :: proc(a, b: []Control_Root) -> bool {
	if len(a) != len(b) do return false
	for x, i in a {
		if x != b[i] do return false
	}
	return true
}


// The pane a request names: "self", "focused", "p<id>" or an open file's path
control_pane :: proc(ref: string, self: u32) -> ^Pane {
	id: u32
	switch {
	case ref == "self":
		id = self
	case ref == "focused":
		return g.panes.focused
	case strings.has_prefix(ref, "p"):
		n, ok := strconv.parse_uint(ref[1:], 10)
		if !ok do return pane_with_file(ref)
		id = u32(n)
	case:
		return pane_with_file(ref)
	}

	for p in g.panes.open {
		if p.id == id do return p
	}
	return nil
}


// --- ls ----------------------------------------------------------------------------

@(private = "file")
Ls :: struct {
	project: string,
	window:  int, // typo's process
	self:    string,

	// Whose permissions the caller has ("terminal" or "agent"), and them
	caller:      string,
	permissions: Permission_List,

	focused: string,
	panes:   []Ls_Pane,
	layout:  Ls_Tile, // empty when nothing is shown
	shelf:   []string,
}

@(private = "file")
Ls_Pane :: struct {
	id:        string,
	kind:      string,
	title:     string,
	shown:     bool,
	focused:   bool,
	maximized: bool,
	rect:      [4]f32, // x, y, width, height in the layout's units, as last laid out
	path:      string `json:",omitempty"`, // an editor's or a diff's file
	modified:  bool `json:",omitempty"`,
	pinned:    bool `json:",omitempty"`,   // a terminal in herdr-core
	address:   string `json:",omitempty"`, // its herdr-core terminal
	origin:    string `json:",omitempty"`, // "agent" for a terminal an agent opened
	message:   string `json:",omitempty"`, // the Git pane's commit message
}

@(private = "file")
Ls_Tile :: struct {
	pane:     string `json:",omitempty"`, // a leaf
	axis:     string `json:",omitempty"`, // a split: "row" or "column"
	ratio:    f32 `json:",omitempty"`,    // the first child's share
	children: []Ls_Tile `json:",omitempty"`,
}


// The window's panes and layout, gathered here and encoded on the connection's
// thread (ls_encode)
Ls_Data :: struct {
	arena: virtual.Arena, // holds `ls` and its strings
	ls:    Ls,
}


// Gathers the window's panes and layout and hands them to the connection's
// thread with the reply
@(private = "file")
ls_reply :: proc(job: ^Control_Job) {
	data := new(Ls_Data)
	a := virtual.arena_allocator(&data.arena)
	ps := &g.panes

	data.ls = Ls {
		project = strings.clone(g.workspace.root, a),
		window  = os.get_pid(),
		self    = pane_ref(job.self, a),
		caller  = ORIGIN_NAMES[job.origin],

		permissions = permission_list(job.origin),
	}
	if ps.focused != nil do data.ls.focused = pane_ref(ps.focused.id, a)

	// The panes, and those on the shelf
	panes := make([dynamic]Ls_Pane, a)
	shelf := make([dynamic]string, a)
	for p in ps.open {
		append(&panes, ls_pane(p, a))
		if !pane_shown(p) do append(&shelf, pane_ref(p.id, a))
	}
	data.ls.panes = panes[:]
	data.ls.shelf = shelf[:]
	if ps.root != nil do data.ls.layout = ls_tile(ps.root, a)

	if !ipc.slot_fill(job.slot, .Ok, "", data) do ls_free(data)
	job_done(job)
}


// On the connection's thread: the panes as JSON, freeing what was handed over
@(private)
ls_encode :: proc(data: ^Ls_Data) -> ipc.Control_Reply {
	defer ls_free(data)

	encoded, err := json.marshal(data.ls, allocator = context.temp_allocator)
	if err != nil do return {.Error, ipc.error_json("typo couldn't encode the panes")}
	return {.Ok, string(encoded)}
}


@(private = "file")
ls_free :: proc(data: ^Ls_Data) {
	virtual.arena_destroy(&data.arena)
	free(data)
}


@(private = "file")
ls_pane :: proc(p: ^Pane, a: runtime.Allocator) -> Ls_Pane {
	ps := &g.panes
	out := Ls_Pane {
		id        = pane_ref(p.id, a),
		title     = strings.clone(pane_title(p), a),
		shown     = pane_shown(p),
		focused   = ps.focused == p,
		maximized = ps.maximized == p,
		rect      = {p.rect.x, p.rect.y, p.rect.w, p.rect.h},
	}

	switch c in p.content {
	case ^Editor:
		out.kind = "editor"
		out.path = strings.clone(c.path, a)
		out.modified = pane_modified(p)
	case ^Terminal:
		out.kind = "terminal"
		out.pinned = c.persistent
		out.address = strings.clone(c.address, a)
		if origin, known := terminal_origin(c); known && origin == .Agent {
			out.origin = ORIGIN_NAMES[.Agent]
		}
	case ^Git_View:
		out.kind = "git"
		out.message = strings.clone(text_area_string(&c.message), a)
	case ^Diff_View:
		out.kind = "diff"
		out.path = strings.clone(c.path, a)
		out.modified = pane_modified(p)
	case ^Plugin_View:
		out.kind = strings.concatenate({"plugin:", c.name, "/", c.kind}, a)
	}
	return out
}


// A tile and those under it
@(private = "file")
ls_tile :: proc(t: ^Tile, a: runtime.Allocator) -> (out: Ls_Tile) {
	if t.pane != nil {
		out.pane = pane_ref(t.pane.id, a)
		return
	}

	out.axis = t.axis == .Row ? "row" : "column"
	out.ratio = t.ratio
	out.children = make([]Ls_Tile, 2, a)
	for child, i in t.children {
		if child != nil do out.children[i] = ls_tile(child, a)
	}
	return
}


// "p<id>"
@(private = "file")
pane_ref :: proc(id: u32, a: runtime.Allocator) -> string {
	return fmt.aprintf("p%d", id, allocator = a)
}


// --- restart -----------------------------------------------------------------------

// On the connection's thread: the executable the new typo runs. One given is
// copied (and older copies removed), so the build folder's stays free for the
// next build
@(private = "file")
restart_prepare :: proc(job: ^Control_Job) -> string {
	arena := virtual.arena_allocator(&job.arena)
	if job.args.exe == "" {
		own, ok := restart_own_program(arena)
		if !ok do return "typo can't find its own executable"
		job.exe = own
		return ""
	}

	if !os.is_file(job.args.exe) do return fmt.tprintf("%s isn't a file", job.args.exe)
	dir := restart_run_dir()
	if dir == "" do return "typo can't make a folder to run the new build from"
	remove_old_runs(dir)

	stamp := time.to_unix_nanoseconds(time.now())
	copy_path, _ := filepath.join({dir, fmt.tprintf("typo-%d.exe", stamp)}, arena)
	if os.copy_file(copy_path, job.args.exe) != nil {
		return fmt.tprintf("typo couldn't copy %s to %s", job.args.exe, dir)
	}
	job.exe = copy_path
	return ""
}


// The program a restart starts when none is given: this one, or the typo
// installed (build.py's default folder) if this is a copy in the run folder and
// that is newer. Looks at the disk, so not on the UI thread
@(private = "file")
restart_own_program :: proc(allocator := context.allocator) -> (exe: string, ok: bool) {
	own, own_err := os.get_executable_path(context.temp_allocator)
	if own_err != nil do return "", false

	base, base_err := os.user_data_dir(context.temp_allocator)
	if base_err != nil do return strings.clone(own, allocator), true

	run_dir, _ := filepath.join({base, "typo", RESTART_RUN_DIR}, context.temp_allocator)
	place := "Programs/typo/typo.exe" when ODIN_OS == .Windows else "typo/typo"
	installed, _ := filepath.join({base, place}, context.temp_allocator)
	return strings.clone(newer_program(own, run_dir, installed), allocator), true
}


// `installed` if `own` is a copy in `run_dir` made before it was, else `own`: a
// build copied there since the install, to try it, starts again as it is
@(private)
newer_program :: proc(own, run_dir, installed: string) -> string {
	if !same_path(filepath.dir(own), run_dir) do return own

	own_time, own_err := os.last_write_time_by_name(own)
	installed_time, installed_err := os.last_write_time_by_name(installed)
	if own_err != nil || installed_err != nil {
		return own
	}
	return installed if time.diff(own_time, installed_time) > 0 else own
}


// %LOCALAPPDATA%\typo\run (made if missing); "" if it can't be
@(private = "file")
restart_run_dir :: proc() -> string {
	base, err := os.user_data_dir(context.temp_allocator)
	if err != nil do return ""

	dir, _ := filepath.join({base, "typo", RESTART_RUN_DIR}, context.temp_allocator)
	if !os.is_dir(dir) && os.make_directory_all(dir) != nil {
		return ""
	}
	return dir
}


// Removes the copies no typo runs from anymore (one running can't be removed)
@(private = "file")
remove_old_runs :: proc(dir: string) {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return

	for e in entries {
		if strings.has_prefix(e.name, "typo-") && strings.has_suffix(e.name, ".exe") {
			_ = os.remove(e.fullpath)
		}
	}
}


// A restart asked for: only from a pinned terminal (a local one would end with
// the window) in a project (its session brings the panes back). Then the
// unsaved-changes flow, as quitting has
@(private = "file")
restart_begin :: proc(job: ^Control_Job) {
	p := control_pane("self", job.self)
	t: ^Terminal
	if p != nil do t, _ = p.content.(^Terminal)
	if t == nil || !t.persistent {
		problem := "restart works from a pinned terminal: this one would end with typo"
		job_reply(job, .Error, ipc.error_json(problem))
		return
	}
	if !g.project.keeps {
		problem := "this folder isn't a project (no .typo folder), so nothing would come back"
		job_reply(job, .Error, ipc.error_json(problem))
		return
	}

	resolve_unsaved(g.panes.open[:], Restarting(job))
}


// The unsaved-changes flow agreed: the session is saved and the connection's
// thread starts the new typo, after which the window quits (restart_frame)
restart_go :: proc(job: ^Control_Job) {
	session_save()
	if job == nil {
		restart_app_launch()
		return
	}

	// What to start, handed over with the reply (restart_launch)
	plan := restart_plan(job.exe)
	if !ipc.slot_fill(job.slot, .Ok, "", plan) do restart_plan_free(plan)
	job_done(job)
}


// A restart the window agreed to, for the thread that starts the new typo
// (the connection's, or one of its own): what it starts and where
@(private = "file")
Restart_Plan :: struct {
	exe:     string, // "" for this same program
	project: string, // "" for none
	after:   int,    // this typo's pid, which the new one waits for
}


// The plan, on the heap
@(private = "file")
restart_plan :: proc(exe: string) -> ^Restart_Plan {
	heap := runtime.heap_allocator()
	plan := new(Restart_Plan, heap)
	plan.exe = strings.clone(exe, heap)
	plan.project = strings.clone(g.workspace.root, heap)
	plan.after = os.get_pid()
	return plan
}


@(private = "file")
restart_plan_free :: proc(plan: ^Restart_Plan) {
	heap := runtime.heap_allocator()
	delete(plan.exe, heap)
	delete(plan.project, heap)
	free(plan, heap)
}


// Starts `exe` --after <pid> <project> (--empty without one); its handle goes
// with this process, which quits next
@(private = "file")
restart_start :: proc(plan: ^Restart_Plan, exe: string) -> bool {
	heap := runtime.heap_allocator()
	after := fmt.aprintf("%d", plan.after, allocator = heap)
	defer delete(after, heap)

	project := plan.project != "" ? plan.project : "--empty"
	command := [4]string{exe, "--after", after, project}
	p, err := os.process_start({command = command[:]})
	if err != nil do return false

	// Its window may come to the front as it shows, as this one is: the leave
	// outlasts this typo, until the user's next input elsewhere
	allow_foreground(p.pid)
	return true
}


// The unsaved-changes flow was cancelled or replaced
restart_declined :: proc(job: ^Control_Job) {
	if job == nil do return
	job_reply(job, .Declined, ipc.error_json("the restart was cancelled"))
}


// Quits once the new typo started
@(private = "file")
restart_frame :: proc() {
	sync.guard(&restart.mutex)
	switch restart.result {
	case .None:
	case .Launched:
		// Seen at the start of a frame: the loop may be about to sleep
		g.quit = true
		wake_main_loop(nil)
	case .Failed:
		show_notice("Couldn't restart", "typo couldn't start the new window.")
	}
	restart.result = .None
}


// On the connection's thread: starts the new typo, which waits for this one to
// end, and tells the window to quit; the reply for the client
@(private = "file")
restart_launch :: proc(call: ipc.Control_Call, plan: ^Restart_Plan) -> ipc.Control_Reply {
	defer restart_plan_free(plan)

	if !restart_start(plan, plan.exe) {
		restart_result(.Failed)
		return {.Error, ipc.error_json(fmt.tprintf("typo couldn't start %s", plan.exe))}
	}

	// The window quits once the reply was sent: quitting cuts off what's unsent
	call.after^ = proc() {restart_result(.Launched)}
	project := ipc.json_string(plan.project)
	return {.Ok, strings.concatenate({`{"restarting":`, project, "}"}, context.temp_allocator)}
}


// Restart typo (the command): the unsaved-changes flow, as quitting has, then
// restart_go saves the session and a new typo starts in this project
restart_app :: proc() {
	resolve_unsaved(g.panes.open[:], Restarting(nil))
}


// Starts the new typo from a thread of its own; restart_frame quits once it did
@(private = "file")
restart_app_launch :: proc() {
	plan := restart_plan("")
	start_detached(plan, restart_app_proc)
}


// On the restart's thread: this same program (or the one installed since),
// waiting for this typo to end
@(private = "file")
restart_app_proc :: proc(plan: ^Restart_Plan) {
	defer restart_plan_free(plan)

	heap := runtime.heap_allocator()
	exe, found := restart_own_program(heap)
	defer delete(exe, heap)

	ok := found && restart_start(plan, exe)
	restart_result(.Launched if ok else .Failed)
}


// Tells the window how the launch went, from the connection's thread
@(private = "file")
restart_result :: proc(result: type_of(restart.result)) {
	sync.guard(&restart.mutex)
	restart.result = result
	wake_main_loop(nil)
}
