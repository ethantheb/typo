package plugins

// Plugins (docs/plugins.md): each runs Lua (LuaJIT) on a thread of its own, so
// a slow, looping or crashing plugin can't stall a frame. The UI thread and a
// plugin's thread only hand messages over: the UI thread posts events, UI
// events and call results to the plugin's inbox (`post_*`, `answer`) and takes
// its calls and UI trees from its outbox (`take`). Nothing here knows the app:
// calls are run by the app's API table, and the app is reached only through
// `env`. What crosses between threads (plugins, messages, trees) is on the
// heap allocator, whatever each thread's context allocator is

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../process"
import "../uitime"


// The UI thread's share of plugins' work (perf)
ui_share: uitime.Share

// What the app tells and is told
Env :: struct {
	// From any thread: run a frame
	wake:    proc(),
	// From a plugin's thread: a line for the app's log
	log:     proc(line: string, error: bool),
	// From a plugin's thread, before a call is handed over: checks that need
	// the disk (paths). The arguments to send instead (temp; "" keeps them), or
	// why the call can't go
	prepare: proc(p: ^Plugin, name, args: string) -> (out: string, problem: string),

	// From a plugin's thread, with the `fs` capability (typo.files): a file the
	// app handed a token for (the "files.open" call). Its text (temp); its
	// text changed to `text` as edits staged for "files.apply" (a new token);
	// or `text` written to it. Each says why not, if it can't
	file_text:  proc(p: ^Plugin, token: u64) -> (text: string, problem: string),
	file_edits: proc(p: ^Plugin, token: u64, text: string) -> (edits: u64, problem: string),
	file_write: proc(p: ^Plugin, token: u64, text: string) -> (problem: string),

	// From a plugin's thread, with the `control` capability: what a process
	// started with `control` adds to its environment ("NAME=value" entries,
	// temp), so it and what it runs reach the window as `typo ctl` does
	control_env: proc() -> []string,

	// From a plugin's thread: the folder a process it starts runs in (spawn's
	// `cwd`), as a full path relative to the project (temp), or why it can't
	// be used (another machine's, a link to one). Reads the disk
	folder_path: proc(path: string) -> (full: string, problem: string),

	// From a plugin's thread: the project's folder, "" without one (temp)
	project_root: proc() -> string,
}

env: Env

// The most outputs waiting for the UI thread, and the most bytes they hold
// (calls' names and arguments, trees' arenas); past either the plugin's thread
// waits, though one output always fits an empty outbox (a view's newer tree
// replaces its older one, so trees don't pile up)
OUTBOX_MAX :: 256
OUTBOX_BYTES :: 32 * 1024 * 1024

// The log lines kept per plugin, and the longest kept whole
LOG_KEEP :: 200
LOG_LINE_MAX :: 8 * 1024

// How long stopping a plugin waits for its thread. Lua's C code (a pattern
// search) can't be interrupted; past this the thread is left to end on its own
STOP_WAIT :: 500 * time.Millisecond

Plugin :: struct {
	name:      string, // owned
	manifest:  Manifest,
	source:    Source,
	thread:    Os_Thread,        // on a large native stack (stack.odin)
	limits:    Limits,

	// Handed over between the threads, under `mutex`
	mutex:     sync.Mutex,
	cond:      sync.Cond,        // its thread waits for the inbox or the order to stop
	room:      sync.Cond,        // its thread waits for room in the outbox
	line_room: sync.Cond,        // its processes' readers wait for room in the inbox
	inbox:     [dynamic]Message, // to its thread
	outbox:    [dynamic]Output,  // to the UI thread
	outbox_bytes: int,           // what the outbox holds (output_size)
	stopping:  bool,             // atomic too: the instruction hook reads it
	running:   bool,             // its entry ran without an error
	failed:    string,           // owned; why it stopped, if it did
	settings_problems: string,   // owned; what is wrong with its user settings, or ""
	log:       [dynamic]Log_Line, // its latest lines, a ring of LOG_KEEP
	log_next:  int,              // where the next line goes once the ring is full
	done:      bool,             // its thread has finished
	abandoned: bool,             // destroy stopped waiting: the thread frees the plugin
	exited:    sync.Sema,        // posted when its thread finishes
	processes: [dynamic]^Child,  // its processes, which destroy ends when it can't wait

	// Its thread's alone
	host:      Lua_Host,
}

// What a plugin's state may take; zero values are the defaults (tests set
// smaller ones)
Limits :: struct {
	callback: time.Duration, // CALLBACK_LIMIT
	memory:   int,           // MEMORY_LIMIT, in bytes
}

// Where a plugin's files are: a folder, or embedded in typo
Source :: struct {
	dir:   string, // owned; "" when embedded
	files: []runtime.Load_Directory_File,
	owned: bool,   // `files` (not their data) freed with the plugin
}

Log_Line :: struct {
	text:  string,
	error: bool,
}


// --- Messages ----------------------------------------------------------------------

// To a plugin's thread. Strings are owned by the message
Message :: union {
	Msg_Result,
	Msg_Event,
	Msg_Ui,
	Msg_Line,
	Msg_Exit,
	Msg_Free_Tree,
}

// The answer to a call the plugin made
Msg_Result :: struct {
	call: u64,
	ok:   bool,
	json: string, // the result, or the error's message (a JSON string)
}

// Something that happened in the app: "view_open", "view_close", ...
Msg_Event :: struct {
	name: string,
	json: string, // its details, an object
}

// A widget of one of its views was used
Msg_Ui :: struct {
	view:  u32,
	node:  string,
	event: Ui_Event,
	value: string,
}

// A tree the UI thread is done with, freed on the plugin's thread (freeing its
// arena takes milliseconds)
Msg_Free_Tree :: struct {
	tree: ^Tree,
}

// A line a process it started wrote
Msg_Line :: struct {
	child:   u32,
	stream:  process.Stream,
	line:    string,
	cut:     bool, // longer than the child's line_max: its start, the rest dropped
}

// A process it started ended (both its streams closed)
Msg_Exit :: struct {
	child:   u32,
	code:    int,
}

Ui_Event :: enum u8 {
	Click,
	Submit,
	Change,
	Show,  // a ring's tooltip came up
	Close, // a popup is to close: a press outside it, or Esc
}

// To the UI thread. Strings are owned by the output
Output :: union {
	Out_Call,
	Out_Tree,
}

// A call of the app's API table; `id` 0 wants no answer
Out_Call :: struct {
	id:   u64,
	name: string,
	json: string, // its arguments, an object
}

// A view's new UI tree, replacing the one shown
Out_Tree :: struct {
	view: u32,
	tree: ^Tree,
}


// --- The UI thread -----------------------------------------------------------------

// Starts a plugin's thread, which runs its entry. One the system can't start
// is a plugin that failed
start :: proc(p: ^Plugin) {
	if thread_start(p) do return

	p.failed = strings.clone("its thread couldn't start", runtime.heap_allocator())
	p.done = true
}


// Stops a plugin's thread (its processes are ended) and frees it. Its thread
// stops at its next instruction hook or wait; one stuck in Lua's C code past
// STOP_WAIT is left to finish and free the plugin itself, its processes ended
// at once
destroy :: proc(p: ^Plugin) {
	context.allocator = runtime.heap_allocator()

	if thread_started(p.thread) {
		order_stop(p)

		// Left to end on its own, unless it finished meanwhile; under the
		// mutex, as once abandoned its thread may free it at any time
		if !sync.sema_wait_with_timeout(&p.exited, STOP_WAIT) {
			sync.lock(&p.mutex)
			done := p.done
			if !done {
				p.abandoned = true
				for child in p.processes do process.process_kill(&child.handle)
				thread_detach(&p.thread)
			}
			sync.unlock(&p.mutex)
			if !done do return
		}

		thread_join(&p.thread)
	}

	plugin_free(p)
}


// The order to stop, which wakes every wait of the plugin's thread
@(private = "file")
order_stop :: proc(p: ^Plugin) {
	sync.lock(&p.mutex)
	sync.atomic_store(&p.stopping, true)
	sync.cond_broadcast(&p.cond)
	sync.cond_broadcast(&p.room)
	sync.cond_broadcast(&p.line_room)
	sync.unlock(&p.mutex)
}


// Stops a plugin as destroy does without waiting for it (the UI thread): it
// is told to stop now, and the reaper's thread waits for it and frees it.
// The plugin isn't the caller's anymore
destroy_later :: proc(p: ^Plugin) {
	context.allocator = runtime.heap_allocator()
	if thread_started(p.thread) do order_stop(p)

	sync.guard(&reaper.mutex)
	append(&reaper.list, p)
	if reaper.thread == nil {
		reaper.thread = thread.create_and_start(reap)
	}
	sync.cond_signal(&reaper.cond)
}


@(private = "file")
reaper: struct {
	mutex:  sync.Mutex,
	cond:   sync.Cond,
	list:   [dynamic]^Plugin, // on the heap
	thread: ^thread.Thread,
	quit:   bool,
}


// The reaper's thread: destroys the plugins handed to it, until told to quit
// with none left
@(private = "file")
reap :: proc() {
	context.allocator = runtime.heap_allocator()
	for {
		sync.lock(&reaper.mutex)
		for len(reaper.list) == 0 && !reaper.quit {
			sync.cond_wait(&reaper.cond, &reaper.mutex)
		}
		if len(reaper.list) == 0 {
			sync.unlock(&reaper.mutex)
			return
		}
		p := pop(&reaper.list)
		sync.unlock(&reaper.mutex)

		destroy(p)
	}
}


// Waits for the plugins being destroyed, then ends the reaper (typo is ending)
reaper_shutdown :: proc() {
	context.allocator = runtime.heap_allocator()
	sync.lock(&reaper.mutex)
	reaper.quit = true
	sync.cond_signal(&reaper.cond)
	t := reaper.thread
	sync.unlock(&reaper.mutex)

	if t != nil {
		thread.join(t)
		thread.destroy(t)
	}
	delete(reaper.list)
	reaper = {}
}


// Moves up to `most` of what the plugin handed over into `out`, oldest first;
// the caller frees each output. Returns whether more waits
take :: proc(p: ^Plugin, out: ^[dynamic]Output, most := max(int)) -> (more: bool) {
	uitime.timed(&ui_share)
	sync.guard(&p.mutex)

	n := min(most, len(p.outbox))
	for o in p.outbox[:n] do p.outbox_bytes -= output_size(o)
	append(out, ..p.outbox[:n])
	remove_range(&p.outbox, 0, n)
	if n > 0 do sync.cond_broadcast(&p.room)
	return len(p.outbox) > 0
}


// Why the plugin stopped ("" while it runs)
failure :: proc(p: ^Plugin, allocator := context.temp_allocator) -> string {
	sync.guard(&p.mutex)
	return strings.clone(p.failed, allocator)
}


// Whether the plugin is stopping (destroy was called)
stopping :: proc(p: ^Plugin) -> bool {
	return sync.atomic_load(&p.stopping)
}


// What is wrong with the plugin's user settings, "; "-separated ("" if nothing)
settings_problems :: proc(p: ^Plugin, allocator := context.temp_allocator) -> string {
	sync.guard(&p.mutex)
	return strings.clone(p.settings_problems, allocator)
}


// Tells a running plugin its user settings changed (the JSON of its table)
post_settings :: proc(p: ^Plugin, json: string) {
	post_event(p, "settings", json != "" ? json : "{}")
}


// The plugin's latest log lines, oldest first (copies, with `allocator`)
log_lines :: proc(p: ^Plugin, allocator := context.temp_allocator) -> []Log_Line {
	sync.guard(&p.mutex)

	n := len(p.log)
	out := make([]Log_Line, n, allocator)
	for i in 0 ..< n {
		line := p.log[(p.log_next + i) % n]
		out[i] = {strings.clone(line.text, allocator), line.error}
	}
	return out
}


// Answers a call the plugin made (copies the strings)
answer :: proc(p: ^Plugin, call: u64, ok: bool, json: string) {
	if call == 0 do return
	context.allocator = runtime.heap_allocator()
	post(p, Msg_Result{call, ok, strings.clone(json)})
}


// Tells the plugin something happened (copies the strings)
post_event :: proc(p: ^Plugin, name, json: string) {
	context.allocator = runtime.heap_allocator()
	post(p, Msg_Event{strings.clone(name), strings.clone(json)})
}


// Tells the plugin a widget of one of its views was used (copies the strings)
post_ui :: proc(p: ^Plugin, view: u32, node: string, event: Ui_Event, value: string) {
	context.allocator = runtime.heap_allocator()
	post(p, Msg_Ui{view, strings.clone(node), event, strings.clone(value)})
}


// Hands a tree the UI thread is done with back to its plugin's thread to free
release_tree :: proc(p: ^Plugin, tree: ^Tree) {
	if tree == nil do return
	post(p, Msg_Free_Tree{tree})
}


// Frees what an output owns (its tree too)
output_free :: proc(o: ^Output) {
	context.allocator = runtime.heap_allocator()
	switch &x in o {
	case Out_Call:
		delete(x.name)
		delete(x.json)
	case Out_Tree:
		tree_destroy(x.tree)
	}
}


// --- Between the threads -----------------------------------------------------------

// Hands a message to the plugin's thread; one stopping or ended (its entry
// failed) takes none
@(private)
post :: proc(p: ^Plugin, m: Message) {
	sync.guard(&p.mutex)
	if p.stopping || p.done {
		m := m
		message_free(&m)
		return
	}
	append(&p.inbox, m)
	sync.cond_signal(&p.cond)
}


// From the plugin's thread: hands something to the UI thread. A tree replaces
// the view's tree not taken yet; past OUTBOX_MAX or OUTBOX_BYTES this waits
// for the UI thread
@(private)
hand_over :: proc(p: ^Plugin, o: Output) {
	o := o
	size := output_size(o)
	replaced: ^Tree

	sync.lock(&p.mutex)
	if tree, is_tree := o.(Out_Tree); is_tree {
		for q, i in p.outbox {
			old, is_old_tree := q.(Out_Tree)
			if is_old_tree && old.view == tree.view {
				replaced = old.tree
				p.outbox_bytes -= output_size(q)
				ordered_remove(&p.outbox, i)
				break
			}
		}
	}
	waiting := time.tick_now()
	for !p.stopping && outbox_full(p, size) {
		sync.cond_wait(&p.room, &p.mutex)
	}
	stopping := p.stopping
	if !stopping {
		append(&p.outbox, o)
		p.outbox_bytes += size
	}
	sync.unlock(&p.mutex)

	// Waiting for the UI thread isn't the callback's time
	p.host.started = time.tick_add(p.host.started, time.tick_since(waiting))

	// Freed here, on the plugin's thread
	tree_destroy(replaced)
	if stopping {
		output_free(&o)
		return
	}
	if env.wake != nil do env.wake()
}


// Puts an output in the outbox, counted, without waiting for room: for tests
// that stand in for the plugin's thread
outbox_push :: proc(p: ^Plugin, o: Output) {
	sync.guard(&p.mutex)
	append(&p.outbox, o)
	p.outbox_bytes += output_size(o)
}


// Whether an output of `size` bytes waits for room (under the mutex)
@(private = "file")
outbox_full :: proc(p: ^Plugin, size: int) -> bool {
	if len(p.outbox) == 0 do return false
	if len(p.outbox) >= OUTBOX_MAX do return true
	return p.outbox_bytes + size > OUTBOX_BYTES
}


// What an output holds, as the outbox counts it
@(private)
output_size :: proc(o: Output) -> int {
	switch x in o {
	case Out_Call:
		return len(x.name) + len(x.json)
	case Out_Tree:
		if x.tree == nil do return 0
		return int(x.tree.arena.total_used)
	}
	return 0
}


// From the plugin's thread: a line for its log (kept, and written to the
// app's log from here, not the UI thread)
@(private)
log_line :: proc(p: ^Plugin, error: bool, format: string, args: ..any) {
	context.allocator = runtime.heap_allocator()
	text := fmt.aprintf(format, ..args)
	if len(text) > LOG_LINE_MAX {
		cut := strings.clone(utf8_cut(text, LOG_LINE_MAX))
		delete(text)
		text = cut
	}

	// What it says while stopping is about stopping
	stopping := sync.atomic_load(&p.stopping)
	if env.log != nil && !stopping {
		env.log(text, error)
	}

	sync.guard(&p.mutex)
	if len(p.log) < LOG_KEEP {
		append(&p.log, Log_Line{text, error})
		return
	}
	delete(p.log[p.log_next].text)
	p.log[p.log_next] = {text, error}
	p.log_next = (p.log_next + 1) % LOG_KEEP
}


// `s` cut to at most `n` bytes, not inside a UTF-8 sequence
utf8_cut :: proc(s: string, n: int) -> string {
	if len(s) <= n do return s

	end := n
	for end > 0 && s[end] & 0xC0 == 0x80 {
		end -= 1
	}
	return s[:end]
}


// Frees the plugin and what it holds; its thread has finished
@(private)
plugin_free :: proc(p: ^Plugin) {
	context.allocator = runtime.heap_allocator()

	for &m in p.inbox do message_free(&m)
	for &o in p.outbox do output_free(&o)
	for line in p.log do delete(line.text)
	delete(p.inbox)
	delete(p.outbox)
	delete(p.log)
	delete(p.processes)
	manifest_destroy(&p.manifest)
	delete(p.source.dir)
	if p.source.owned do delete(p.source.files)
	delete(p.name)
	delete(p.failed)
	delete(p.settings_problems)
	free(p)
}


@(private)
message_free :: proc(m: ^Message) {
	context.allocator = runtime.heap_allocator()
	switch &x in m {
	case Msg_Result:
		delete(x.json)
	case Msg_Event:
		delete(x.name)
		delete(x.json)
	case Msg_Ui:
		delete(x.node)
		delete(x.value)
	case Msg_Line:
		delete(x.line)
	case Msg_Exit:
	case Msg_Free_Tree:
		tree_destroy(x.tree)
	}
}
