package editor

// `typo <file>` in typo's own terminals opens the file in that window. The
// running typo listens on its endpoint (ipc.Server, on its own thread) and
// names it in its shells' environment (ipc.ENV_NAME); a typo started there
// sends the files it was given, prints what the window answers and exits
// (cli/open.odin). A folder, --new, or an endpoint that doesn't answer (that
// typo has exited) start a new window as usual.
//
// Persistent shells (terminal_persist.odin) outlive their typo, so they get
// the project's name instead (ipc/projects.odin): each window lists its
// endpoint under the project it shows, written by the registry thread here,
// and `typo <file>` there reaches whichever window shows the project. Another
// typo about to open that project in a new window asks this one to come to
// the front instead (answer_raise, launch_window)

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import "ipc"
import "owned"


@(private = "file")
remote: struct {
	server:  ipc.Server,
	running: bool,
	mutex:   sync.Mutex,
	queue:   [dynamic]Queued_Open, // each request's files, from the server's thread
	raise:   bool,                 // another typo asked this window to come to the front
}

// Files a typo started in a terminal asked to open
Queued_Open :: struct {
	paths:  []string,    // owned
	places: []ipc.Place, // owned; one per path, or none
	wait:   ^ipc.Slot,   // typo --wait: filled once their panes have closed

	// The user is asked first (files_ask), and who sent them
	ask:    bool,
	caller: Control_Caller,
	known:  bool, // the caller is one of this window's
}

// typo --wait: the panes a waiting typo opened, its slot filled once all of
// them have closed (UI thread)
@(private = "file")
waiters: [dynamic]Waiter

@(private = "file")
Waiter :: struct {
	panes: []u32, // owned; Pane.id, which a closed pane's file never gets back
	slot:  ^ipc.Slot,
}

// Lists this window's endpoint under its project, off the UI thread
@(private = "file")
registry: struct {
	thread:   ^thread.Thread,
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	wanted:   string, // owned; the project to be listed under ("" for none)
	shown:    string, // owned, UI thread: the folder `wanted` was made from
	stopping: bool,
}


// --- The window's side -------------------------------------------------------------

// Starts listening for typo started in this window's terminals: files to open,
// and control requests (control.odin)
ipc_init :: proc() {
	permissions_publish()
	remote.running = ipc.server_start(&remote.server, answer_request, nil, control_answer)
	if remote.running {
		// Its own temp allocator
		ctx := runtime.default_context()
		ctx.allocator = context.allocator
		registry.thread = thread.create_and_start(registry_proc, ctx)
	}
}


ipc_destroy :: proc() {
	// The registry thread takes this window off its project's list first
	if registry.thread != nil {
		sync.lock(&registry.mutex)
		registry.stopping = true
		sync.cond_signal(&registry.cond)
		sync.unlock(&registry.mutex)
		thread.join(registry.thread)
		thread.destroy(registry.thread)
	}
	delete(registry.wanted)
	delete(registry.shown)
	registry = {}

	// The waiting typo's are let go as the window closes
	for w in waiters do waiter_release(w)
	delete(waiters)
	waiters = {}

	if remote.running do ipc.server_stop(&remote.server)
	control_destroy()

	for q in remote.queue do queued_open_destroy(q)
	delete(remote.queue)
	remote = {}
}


// The variables a terminal's shell gets, in the temp allocator: the endpoint.
// Only shells get it, not language servers or other programs typo starts
ipc_shell_env :: proc() -> []string {
	if !remote.running do return nil

	env := make([]string, 1, context.temp_allocator)
	env[0] = fmt.tprintf("%s=%s", ipc.ENV_NAME, remote.server.endpoint)
	return env
}


// The variables a persistent shell gets (temp): the project's name, which
// outlives this window's endpoint
ipc_persistent_env :: proc() -> []string {
	if !remote.running || g.workspace.root == "" {
		return nil
	}

	env := make([]string, 1, context.temp_allocator)
	env[0] = fmt.tprintf("%s=%s", ipc.ENV_NAME, ipc.project_name(g.workspace.root))
	return env
}


// The registry thread: lists the endpoint under the project wanted, until
// told to stop, then takes it off
@(private = "file")
registry_proc :: proc() {
	listed := ""
	defer delete(listed)

	sync.lock(&registry.mutex)
	defer sync.unlock(&registry.mutex)
	for {
		for !registry.stopping && registry.wanted == listed {
			sync.cond_wait(&registry.cond, &registry.mutex)
		}
		wanted := registry.stopping ? "" : strings.clone(registry.wanted)
		sync.unlock(&registry.mutex)

		// Off the old project's list, onto the new one's
		if listed != "" do ipc.project_unregister(listed)
		if wanted != "" do ipc.project_register(wanted, remote.server.endpoint)
		delete(listed)
		listed = wanted
		free_all(context.temp_allocator)

		sync.lock(&registry.mutex)
		if registry.stopping && listed == "" {
			return
		}
	}
}


// Has the registry thread list this window under the folder it shows
@(private = "file")
registry_follow :: proc() {
	if registry.thread == nil || registry.shown == g.workspace.root {
		return
	}
	set_string(&registry.shown, g.workspace.root)

	name := g.workspace.root != "" ? ipc.project_name(g.workspace.root) : ""
	sync.guard(&registry.mutex)
	set_string(&registry.wanted, name)
	sync.cond_signal(&registry.cond)
}


// On the server's thread: queues the files that can open, and says why the
// others can't (or answers a raise)
@(private = "file")
answer_request :: proc(req: ipc.Request, userdata: rawptr) -> ipc.Reply {
	// Who asks, and whether they may: a raise is another typo's, unless it comes
	// from one of this window's callers
	access, caller, known := files_access(req.caller)
	if access == .Deny && (known || req.command == .Open) {
		messages := make([]string, 1, context.temp_allocator)
		messages[0] = files_denied(caller, known)
		return {ok = false, messages = messages}
	}
	if req.command == .Raise do return answer_raise(req.paths[0])

	accepted := make([dynamic]string)
	places: [dynamic]ipc.Place // only if it has any
	problems := make([dynamic]string, context.temp_allocator)
	for path, i in req.paths {
		problem: string
		if caller.origin == .Agent && known {
			problem = agent_path_problem(path)
		}
		if problem == "" do problem = open_problem(path)
		if problem != "" {
			append(&problems, fmt.tprintf("%s: %s", path, problem))
			continue
		}
		append(&accepted, strings.clone(path))
		if i < len(req.places) do append(&places, req.places[i])
	}

	// Waiting for files of which some can't open would wait for less than
	// was asked, and the user is asked only about all they can be shown: none
	// open
	_, fits := files_shown(accepted[:])
	too_long := access == .Ask && !fits
	if too_long do append(&problems, "too many files to ask the user about at once")
	if too_long || req.wait && len(problems) > 0 {
		for path in accepted do delete(path)
		clear(&accepted)
	}

	// The UI thread takes them next frame
	all_open := len(problems) == 0
	if access == .Ask && len(accepted) > 0 {
		append(&problems, "typo is asking the user whether to open this")
	}
	reply := ipc.Reply{ok = all_open, messages = problems[:]}
	if len(accepted) == 0 {
		delete(accepted)
		delete(places)
		return reply
	}

	q := Queued_Open {
		paths  = accepted[:],
		places = places[:],
		ask    = access == .Ask,
		caller = caller,
		known  = known,
	}
	if req.wait {
		q.wait = ipc.slot_new() // held by the connection too, through the reply
		reply.wait = q.wait
	}

	sync.guard(&remote.mutex)
	append(&remote.queue, q)
	wake_main_loop(nil)
	return reply
}


// On the server's thread: comes to the front next frame if this window shows
// the project at `root`, as listed under it
@(private = "file")
answer_raise :: proc(root: string) -> ipc.Reply {
	sync.lock(&registry.mutex)
	shows := registry.wanted != "" && registry.wanted == ipc.project_name(root)
	sync.unlock(&registry.mutex)

	if !shows {
		messages := make([]string, 1, context.temp_allocator)
		messages[0] = "this window shows another project"
		return {ok = false, messages = messages}
	}

	sync.guard(&remote.mutex)
	remote.raise = true
	wake_main_loop(nil)
	return {ok = true}
}


// Why a path can't open in a pane, or "". A file that doesn't exist opens
// empty and is created when saved, as on the command line
open_problem :: proc(path: string) -> string {
	if os.is_dir(path) do return "is a folder (folders open in a new window)"
	if !os.is_dir(filepath.dir(path)) do return "no such folder"
	return ""
}


// Hands the next queued request to apply_pending_action, when no other action
// waits: a raise, or files to open
ipc_frame :: proc() {
	registry_follow()
	control_frame()
	waiters_frame()
	if g.pending != nil do return

	sync.guard(&remote.mutex)
	if remote.raise {
		remote.raise = false
		defer_action(Open_Files{raise = true})
		return
	}
	if len(remote.queue) == 0 || queue_held() {
		return
	}

	q := pop_front(&remote.queue)
	if q.ask {
		files_ask(q)
		return
	}
	defer_action(Open_Files{paths = q.paths, places = q.places, raise = true, wait = q.wait})
}


// Requests are waiting
ipc_busy :: proc() -> bool {
	if control_busy() do return true

	sync.guard(&remote.mutex)
	return remote.raise || len(remote.queue) > 0 && !queue_held()
}


// Whether the next files wait to ask the user, who is asked something else
@(private = "file")
queue_held :: proc() -> bool {
	return remote.queue[0].ask && user_decides()
}


// The user allowed files to open (files_ask): they are next
files_approved :: proc(q: Queued_Open) {
	q := q
	q.ask = false

	sync.guard(&remote.mutex)
	inject_at(&remote.queue, 0, q)
	wake_main_loop(nil)
}


// Frees files that won't open; a typo waiting for them is answered
queued_open_destroy :: proc(q: Queued_Open) {
	open_files_destroy({paths = q.paths, places = q.places, wait = q.wait})
}


// --- Opening ------------------------------------------------------------------------

// Opens the files of the command line or a typo in a terminal, each in a new
// pane beside the one before, at its place if it has one (when its text is
// there). With a wait, the waiting typo is answered once they have all closed
// (waiters_frame). Takes what `a` owns
open_files_apply :: proc(a: Open_Files) {
	if a.terminal do panes_new_terminal()

	opened := make([dynamic]u32, context.temp_allocator)
	beside: ^Pane
	for path, i in a.paths {
		beside = panes_open_file_beside(path, beside)
		append(&opened, beside.id)

		place := i < len(a.places) ? a.places[i] : {}
		e, is_file := beside.content.(^Editor)
		if is_file && place != {} {
			editor_when_ready(e, {target = Line_Column{place.line, place.column}})
		}
	}

	if a.wait != nil {
		append(&waiters, Waiter{slice.clone(opened[:]), a.wait})
	}
	delete_paths(a.paths)
	delete(a.places)
}


// Frees what an Open_Files owns; a typo waiting for its files is answered
open_files_destroy :: proc(a: Open_Files) {
	delete_paths(a.paths)
	delete(a.places)
	if a.wait != nil do waiter_release({slot = a.wait})
}


// Answers each waiting typo whose files' panes have all closed (or that went
// away)
@(private = "file")
waiters_frame :: proc() {
	#reverse for w, i in waiters {
		open := false
		for id in w.panes {
			if pane_by_id(id) != nil do open = true
		}
		if open && !ipc.slot_abandoned(w.slot) {
			continue
		}
		waiter_release(w)
		ordered_remove(&waiters, i)
	}
}


// Tells a waiting typo its files closed, and lets go of the waiter
@(private = "file")
waiter_release :: proc(w: Waiter) {
	_ = ipc.slot_fill(w.slot, .Ok, "")
	ipc.slot_release(w.slot)
	delete(w.panes)
}


// The open pane with this id, if any
@(private = "file")
pane_by_id :: proc(id: u32) -> ^Pane {
	for p in g.panes.open {
		if p.id == id do return p
	}
	return nil
}


// Frees a list of paths and each path in it (the app's name for owned.delete_all)
delete_paths :: owned.delete_all
