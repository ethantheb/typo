package plugins

// A plugin's thread and its Lua state. The state is sandboxed: no io, debug,
// package, ffi or newproxy, os only for time (and a checked os.date), text-only
// `load`, `require` only from the plugin's own files, memory capped
// (MEMORY_LIMIT) and each callback given CALLBACK_LIMIT and NATIVE_STACK_LIMIT
// (an instruction hook, which also ends a callback when the plugin is
// stopped). The jit library
// isn't opened, so LuaJIT runs as its interpreter: compiled traces wouldn't
// run the hook. Every callback runs in a coroutine of its own (a task); a call
// of typo's API yields the task to the host, which hands the call over, and
// the answer resumes it. The host's own work on the state (pushing an event,
// a result) runs in a protected call, so a Lua error there (out of memory)
// is logged rather than ending typo

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

import lua "../../vendor/luajit"


@(private)
CALLBACK_LIMIT :: 5 * time.Second
@(private)
MEMORY_LIMIT :: 512 * 1024 * 1024
@(private)
HOOK_INSTRUCTIONS :: 100_000

// The largest JSON a call's arguments may be
@(private)
CALL_ARGS_MAX :: 1024 * 1024

// Starts the errors the hook raises; the prelude's pcall, xpcall and coroutine
// wrappers pass them on rather than catch them
@(private)
STOP_MARK :: "[typo]"

// typo's Lua, run before the plugin's own
@(private = "file")
PRELUDE :: #load("prelude.lua", string)

// The plugin whose thread this is
@(private, thread_local)
current: ^Plugin

// Its address tags the values a task yields for a call of typo's API
@(private)
host_tag: u8

// Its address keys typo.json.array's metatable in a state's registry
@(private)
array_tag: u8

Lua_Host :: struct {
	L:          ^lua.State,
	bytes:      int,               // what its state holds
	memory:     int,               // what it may hold
	limit:      time.Duration,     // a callback's time
	next_call:  u64,
	pending:    map[u64]c.int,     // calls waiting for the app: the waiting task's ref
	started:    time.Tick,         // when the callback under way started
	over:       bool,              // it ran out of time or stack: every instruction raises
	deep:       bool,              // it ran out of native stack, not time
	children:   map[u32]^Child,    // processes it started
	next_child: u32,
	dispatch:   c.int,             // ref of typo._dispatch
	render:     c.int,             // ref of typo._render
	problems:   map[u32]string,    // owned; per view, the problem its last tree had
	later:      [dynamic]c.int,    // refs of functions to run as tasks of their own (typo._later)
	timers:     [dynamic]Timer,    // typo._after's, soonest first
	next_timer: u32,
}

// A function to run as a task once its time comes (typo._after)
Timer :: struct {
	id:  u32,
	due: time.Tick,
	ref: c.int,
}

// The most timers a plugin has waiting, and the longest wait
TIMERS_MAX :: 64
TIMER_MAX_WAIT :: 24 * time.Hour


// --- The thread --------------------------------------------------------------------

// The plugin's thread: sets up its state, runs its entry, then answers what
// arrives until it is stopped. A plugin whose entry failed runs nothing more:
// its thread ends, and with it its state and processes
@(private)
plugin_thread :: proc(p: ^Plugin) {
	current = p

	if problem := host_open(p); problem != "" {
		stopped(p, problem)
	} else if run_entry(p) {
		run_later(p)
		render_dirty(p)
		serve(p)
	}
	host_close(p)
	free_all(context.temp_allocator)

	// Done; destroy may have stopped waiting, leaving the plugin to free here
	sync.lock(&p.mutex)
	p.done = true
	abandoned := p.abandoned
	sync.unlock(&p.mutex)
	if abandoned {
		plugin_free(p)
		return
	}
	sync.sema_post(&p.exited)
}


// Answers what arrives until the plugin is stopped
@(private = "file")
serve :: proc(p: ^Plugin) {
	batch: [dynamic]Message
	defer delete(batch)

	for {
		// What arrived, the order to stop, or the next timer's time
		sync.lock(&p.mutex)
		for len(p.inbox) == 0 && !p.stopping {
			if len(p.host.timers) == 0 {
				sync.cond_wait(&p.cond, &p.mutex)
				continue
			}
			wait := time.tick_diff(time.tick_now(), p.host.timers[0].due)
			if wait <= 0 do break
			_ = sync.cond_wait_with_timeout(&p.cond, &p.mutex, wait)
		}
		stopping := p.stopping
		append(&batch, ..p.inbox[:])
		clear(&p.inbox)
		sync.unlock(&p.mutex)

		if stopping {
			for &m in batch do message_free(&m)
			return
		}

		for &m in batch {
			dispatch(p, &m)
			message_free(&m)
		}
		clear(&batch)
		timers_due(p)
		run_later(p)

		render_dirty(p)
		free_all(context.temp_allocator)
	}
}


// The timers whose time came go to run as tasks, in the order they were due
@(private = "file")
timers_due :: proc(p: ^Plugin) {
	h := &p.host
	now := time.tick_now()
	due := 0
	for due < len(h.timers) && time.tick_diff(h.timers[due].due, now) >= 0 {
		append(&h.later, h.timers[due].ref)
		due += 1
	}
	remove_range(&h.timers, 0, due)
}


// Records why the plugin stopped working, and logs it
@(private)
stopped :: proc(p: ^Plugin, problem: string) {
	sync.lock(&p.mutex)
	delete(p.failed, runtime.heap_allocator())
	p.failed = strings.clone(problem, runtime.heap_allocator())
	sync.unlock(&p.mutex)

	log_line(p, true, "%s: %s", p.name, problem)
}


// Starts the state and runs the prelude; "" or why not
@(private = "file")
host_open :: proc(p: ^Plugin) -> string {
	h := &p.host
	h.memory = p.limits.memory > 0 ? p.limits.memory : MEMORY_LIMIT
	h.limit = p.limits.callback > 0 ? p.limits.callback : CALLBACK_LIMIT

	h.L = lua.newstate(lua_alloc, h)
	if h.L == nil do return "Lua couldn't start"
	lua.sethook(h.L, lua_hook, lua.MASKCOUNT, HOOK_INSTRUCTIONS)

	return protect(p, open_step)
}


// The libraries, typo's functions and the prelude, which defines typo.*,
// ui.* and require
@(private = "file")
open_step :: proc(p: ^Plugin, _: rawptr) -> string {
	h := &p.host
	L := h.L

	open_libraries(L)
	register_functions(p)

	callback_begin(p)
	if !load_chunk(L, PRELUDE, "=prelude") do lua.error(L)
	lua.call(L, 0, 0)

	lua.getglobal(L, "typo")
	lua.getfield(L, -1, "_dispatch")
	h.dispatch = lua.L_ref(L, lua.REGISTRYINDEX)
	lua.getfield(L, -1, "_render")
	h.render = lua.L_ref(L, lua.REGISTRYINDEX)
	lua.pop(L, 1)
	return ""
}


// Runs `require(entry)` as a task; its failure stops the plugin. Whether it
// went
@(private = "file")
run_entry :: proc(p: ^Plugin) -> bool {
	if problem := protect(p, entry_step); problem != "" {
		stopped(p, problem)
		return false
	}

	sync.guard(&p.mutex)
	p.running = true
	return true
}


@(private = "file")
entry_step :: proc(p: ^Plugin, _: rawptr) -> string {
	L := p.host.L
	lua.getglobal(L, "require")
	push_string(L, p.manifest.entry)
	return run_task(p, 1)
}


// Ends its processes, then its state
@(private = "file")
host_close :: proc(p: ^Plugin) {
	h := &p.host
	children_close(p)
	if h.L != nil do lua.close(h.L)
	delete(h.pending)
	delete(h.later)
	delete(h.timers)
	delete(h.children)
	for _, problem in h.problems do delete(problem)
	delete(h.problems)
	h^ = {}
}


// Opens the safe libraries; of os only the clock (the prelude checks os.date)
@(private = "file")
open_libraries :: proc(L: ^lua.State) {
	opens := [?]lua.CFunction{
		lua.open_base,
		lua.open_table,
		lua.open_string,
		lua.open_math,
		lua.open_bit,
		lua.open_os,
	}
	for open in opens {
		lua.pushcclosure(L, open, 0)
		lua.call(L, 0, 0)
	}

	// No files or bytecode from Lua itself, and no finalizers (they run
	// without the instruction hook)
	for name in ([]cstring{"dofile", "loadfile", "newproxy"}) {
		lua.pushnil(L)
		lua.setglobal(L, name)
	}
	lua.getglobal(L, "string")
	lua.pushnil(L)
	lua.setfield(L, -2, "dump")
	lua.pop(L, 1)

	lua.getglobal(L, "os")
	unsafe := []cstring{"execute", "remove", "rename", "exit", "getenv", "tmpname", "setlocale"}
	for name in unsafe {
		lua.pushnil(L)
		lua.setfield(L, -2, name)
	}
	lua.pop(L, 1)
}


// --- Protected host work -----------------------------------------------------------

// Host work on the state: what went wrong, or ""
@(private)
Step_Proc :: #type proc(p: ^Plugin, data: rawptr) -> string

@(private = "file")
Step :: struct {
	p:       ^Plugin,
	run:     Step_Proc,
	data:    rawptr,
	problem: string,
}


// Runs `run` on the plugin's state inside a protected call. Returns the Lua
// error that stopped it, or what `run` returned ("" when all went well)
@(private)
protect :: proc(p: ^Plugin, run: Step_Proc, data: rawptr = nil) -> string {
	L := p.host.L
	step := Step{p = p, run = run, data = data}
	if lua.cpcall(L, step_protected, &step) == 0 {
		return step.problem
	}

	problem := strings.clone(error_text(L, -1), context.temp_allocator)
	lua.pop(L, 1)
	return problem
}


@(private = "file")
step_protected :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	step := (^Step)(lua.touserdata(L, 1))
	lua.pop(L, 1)
	step.problem = step.run(step.p, step.data)
	return 0
}


// --- Tasks -------------------------------------------------------------------------

// Runs the function under its `nargs` arguments on top of the main stack in a
// coroutine of its own. Returns why it failed, or "" (it may be waiting for a
// call)
@(private)
run_task :: proc(p: ^Plugin, nargs: c.int) -> string {
	L := p.host.L
	co := lua.newthread(L)
	lua.insert(L, -(nargs + 2))
	lua.xmove(L, co, nargs + 1)
	ref := lua.L_ref(L, lua.REGISTRYINDEX)
	return resume_task(p, co, ref, nargs)
}


// Resumes a task with `nargs` values on its stack, handing over each call it
// yields for, until it waits for an answer, ends or fails. `ref` kept it alive
// until now: a call it waits on keeps the ref (`pending`), otherwise it is let
// go. Returns why it failed, or ""
@(private)
resume_task :: proc(p: ^Plugin, co: ^lua.State, ref: c.int, nargs: c.int) -> string {
	h := &p.host
	L := h.L
	callback_begin(p)

	nargs := nargs
	for {
		status := lua.resume(co, nargs)
		#partial switch status {
		case .OK:
			lua.L_unref(L, lua.REGISTRYINDEX, ref)
			return ""

		case .YIELD:
			if !yielded_call(co) {
				lua.L_unref(L, lua.REGISTRYINDEX, ref)
				return ""
			}

			// Handed over, it waits for the answer; refused, it hears why at once
			id, problem := hand_yielded_call(p, co)
			if problem == "" {
				h.pending[id] = ref
				return ""
			}
			lua.pushboolean(L, false)
			push_string(L, problem)
			lua.xmove(L, co, 2)
			nargs = 2

		case:
			problem := task_error(p, co)
			lua.L_unref(L, lua.REGISTRYINDEX, ref)
			return problem
		}
	}
}


// Whether a task yielded for a call of typo's API (fn_call): its tag, name and
// arguments
@(private = "file")
yielded_call :: proc(co: ^lua.State) -> bool {
	if lua.gettop(co) < 3 do return false
	return lua.touserdata(co, -3) == &host_tag
}


// Takes the call a task yielded and hands it over; its id, or why it can't go
@(private = "file")
hand_yielded_call :: proc(p: ^Plugin, co: ^lua.State) -> (id: u64, problem: string) {
	L := p.host.L
	lua.xmove(co, L, 3)
	defer lua.pop(L, 3)

	top := lua.gettop(L)
	return hand_call(p, L, top - 1, top, true)
}


// Hands over the call named at `name` with the arguments at `args`; its id (0
// when no answer is wanted), or why it can't go
@(private)
hand_call :: proc(
	p: ^Plugin,
	L: ^lua.State,
	name, args: c.int,
	answered: bool,
) -> (
	id: u64,
	problem: string,
) {
	heap := runtime.heap_allocator()
	if lua.type(L, name) != .STRING do return 0, "a call needs a name"
	call := lua_string(L, name)

	text, encode_problem := json_encode(L, args, heap, CALL_ARGS_MAX)
	if encode_problem != "" do return 0, encode_problem

	// What needs the disk is checked here, not on the UI thread
	if env.prepare != nil {
		out, refused := env.prepare(p, call, text)
		if refused != "" {
			delete(text, heap)
			return 0, refused
		}
		if out != "" {
			delete(text, heap)
			text = strings.clone(out, heap)
		}
	}

	if answered {
		p.host.next_call += 1
		id = p.host.next_call
	}
	hand_over(p, Out_Call{id, strings.clone(call, heap), text})
	return id, ""
}


// A failed task's error with its traceback (temp)
@(private = "file")
task_error :: proc(p: ^Plugin, co: ^lua.State) -> string {
	L := p.host.L
	lua.xmove(co, L, 1)

	message := strings.clone_to_cstring(error_text(L, -1), context.temp_allocator)
	lua.L_traceback(L, co, message, 0)
	return strings.clone(error_text(L, -1), context.temp_allocator)
}


// A callback starts: its time from now, and the hook back to its pace
@(private = "file")
callback_begin :: proc(p: ^Plugin) {
	h := &p.host
	h.started = time.tick_now()
	if h.over {
		h.over = false
		lua.sethook(h.L, lua_hook, lua.MASKCOUNT, HOOK_INSTRUCTIONS)
	}
}


// Hands a message to the plugin's Lua: an answer resumes its task, the rest
// go to typo._dispatch as a new task
@(private = "file")
dispatch :: proc(p: ^Plugin, m: ^Message) {
	h := &p.host
	problem := ""

	switch x in m {
	case Msg_Result:
		ref, found := h.pending[x.call]
		if !found do return
		delete_key(&h.pending, x.call)

		step := Result_Step{ref = ref, msg = x}
		problem = protect(p, result_step, &step)
		if problem != "" && !step.resumed {
			protect(p, unref_step, &step.ref)
		}

	case Msg_Line:
		line_taken(p, x.child, len(x.line))
		problem = protect(p, dispatch_step, m)

	case Msg_Exit:
		child_ended(p, x.child)
		problem = protect(p, dispatch_step, m)

	case Msg_Event, Msg_Ui:
		problem = protect(p, dispatch_step, m)

	case Msg_Free_Tree: // message_free frees it, here on the plugin's thread
	}

	if problem != "" do log_line(p, true, "%s: %s", p.name, problem)
}


@(private = "file")
Result_Step :: struct {
	ref:     c.int,
	msg:     Msg_Result,
	resumed: bool,
}


// Resumes the task waiting on a call with (ok, result)
@(private = "file")
result_step :: proc(p: ^Plugin, data: rawptr) -> string {
	step := (^Result_Step)(data)
	L := p.host.L

	lua.rawgeti(L, lua.REGISTRYINDEX, step.ref)
	co := lua.tothread(L, -1)
	lua.pop(L, 1)

	// A task the plugin resumed itself (coroutine.running), which has ended
	// since, waits for nothing
	if lua.status(co) != .YIELD {
		lua.L_unref(L, lua.REGISTRYINDEX, step.ref)
		step.resumed = true
		return ""
	}

	// Built on the main stack (a suspended task can't raise), then moved
	// over: text that isn't JSON as it is, one too large as a failed call
	lua.pushboolean(L, b32(step.msg.ok))
	pushed, problem := json_push(L, step.msg.json)
	switch {
	case problem == JSON_TOO_LARGE:
		lua.pop(L, 1)
		lua.pushboolean(L, false)
		push_string(L, problem)
	case !pushed:
		push_string(L, step.msg.json)
	}
	lua.xmove(L, co, 2)

	step.resumed = true
	return resume_task(p, co, step.ref, 2)
}


@(private = "file")
unref_step :: proc(p: ^Plugin, data: rawptr) -> string {
	lua.L_unref(p.host.L, lua.REGISTRYINDEX, (^c.int)(data)^)
	return ""
}


// typo._dispatch(kind, ...) as a new task
@(private = "file")
dispatch_step :: proc(p: ^Plugin, data: rawptr) -> string {
	L := p.host.L
	lua.checkstack(L, 8)
	lua.rawgeti(L, lua.REGISTRYINDEX, p.host.dispatch)

	#partial switch x in (^Message)(data) {
	case Msg_Event:
		push_string(L, "event")
		push_string(L, x.name)
		pushed, problem := json_push(L, x.json)
		if problem == JSON_TOO_LARGE do return fmt.tprintf("%s: %s", x.name, problem)
		if !pushed do lua.newtable(L)
		return run_task(p, 3)

	case Msg_Ui:
		push_string(L, "ui")
		lua.pushinteger(L, lua.Integer(x.view))
		push_string(L, x.node)
		push_string(L, UI_EVENT_NAMES[x.event])
		push_string(L, x.value)
		return run_task(p, 5)

	case Msg_Line:
		push_string(L, "line")
		lua.pushinteger(L, lua.Integer(x.child))
		push_string(L, x.stream == .Stdout ? "stdout" : "stderr")
		push_string(L, x.line)
		lua.pushboolean(L, b32(x.cut))
		return run_task(p, 5)

	case Msg_Exit:
		push_string(L, "exit")
		lua.pushinteger(L, lua.Integer(x.child))
		lua.pushinteger(L, lua.Integer(x.code))
		return run_task(p, 3)
	}
	return ""
}


@(private)
UI_EVENT_NAMES := [Ui_Event]string {
	.Click  = "click",
	.Submit = "submit",
	.Change = "change",
	.Show   = "show",
	.Close  = "close",
}


// Runs what was put off for tasks of its own (typo._later), in order
@(private = "file")
run_later :: proc(p: ^Plugin) {
	for len(p.host.later) > 0 {
		ref := p.host.later[0]
		ordered_remove(&p.host.later, 0)
		if problem := protect(p, later_step, &ref); problem != "" {
			log_line(p, true, "%s: %s", p.name, problem)
		}
	}
}


@(private = "file")
later_step :: proc(p: ^Plugin, data: rawptr) -> string {
	L := p.host.L
	ref := (^c.int)(data)^
	lua.rawgeti(L, lua.REGISTRYINDEX, ref)
	lua.L_unref(L, lua.REGISTRYINDEX, ref)
	return run_task(p, 0)
}


// Renders the views that asked to be (typo._render, which calls typo._tree)
@(private = "file")
render_dirty :: proc(p: ^Plugin) {
	if problem := protect(p, render_step); problem != "" {
		log_line(p, true, "%s: %s", p.name, problem)
	}
}


@(private = "file")
render_step :: proc(p: ^Plugin, _: rawptr) -> string {
	L := p.host.L
	callback_begin(p)

	lua.rawgeti(L, lua.REGISTRYINDEX, p.host.render)
	if lua.pcall(L, 0, 0, 0) != 0 {
		return strings.clone(error_text(L, -1), context.temp_allocator)
	}
	return ""
}


// --- The state's allocator and hook ------------------------------------------------

// Lua's memory, capped (Lua raises "not enough memory" past it)
@(private = "file")
lua_alloc :: proc "c" (ud: rawptr, ptr: rawptr, osize, nsize: c.size_t) -> rawptr {
	h := (^Lua_Host)(ud)
	if nsize == 0 {
		if ptr != nil {
			h.bytes -= int(osize)
			libc.free(ptr)
		}
		return nil
	}

	grow := int(nsize) - (ptr == nil ? 0 : int(osize))
	over := grow > 0 && h.bytes + grow > h.memory
	if over do return nil

	out := libc.realloc(ptr, nsize)
	if out != nil do h.bytes += grow
	return out
}


// Ends a callback that has run past its time or uses too much of the native
// stack (stack.odin), or any once the plugin is stopping. From then on it
// raises at every instruction until the next callback, so a pcall that
// catches the error can't carry on
@(private = "file")
lua_hook :: proc "c" (L: ^lua.State, ar: ^lua.Debug) {
	context = runtime.default_context()
	p := current
	if p == nil do return
	h := &p.host

	stopping := sync.atomic_load(&p.stopping)
	late := time.tick_since(h.started) > h.limit
	deep := native_stack_used() > NATIVE_STACK_LIMIT
	if !stopping && !late && !deep && !h.over {
		return
	}

	if !h.over {
		h.over = true
		h.deep = deep && !late
		lua.sethook(L, lua_hook, lua.MASKCOUNT, 1)
	}

	why: string
	switch {
	case stopping:
		why = "the plugin is stopping"
	case h.deep:
		why = "the plugin's callback nested too deep (Lua's C functions calling back)"
	case:
		why = fmt.tprintf("the plugin's callback took longer than %v", h.limit)
	}
	message := fmt.ctprintf("%s %s", STOP_MARK, why)
	lua.L_error(L, "%s", message)
}


// --- Lua helpers -------------------------------------------------------------------

// What the plugin's state may still take: the most the host's own work for it
// (a decode, a file's text) may hold, as the state's cap doesn't count it.
// Without limit outside a plugin's thread
@(private)
state_room :: proc() -> int {
	p := current
	if p == nil do return max(int)
	return max(p.host.memory - p.host.bytes, 0)
}


// The string at `idx` (Lua's memory: valid while the value is on the stack)
@(private)
lua_string :: proc(L: ^lua.State, idx: c.int) -> string {
	n: c.size_t
	s := lua.tolstring(L, idx, &n)
	if s == nil do return ""
	return strings.string_from_ptr((^u8)(s), int(n))
}


// An error value as text, up to LOG_LINE_MAX, without converting it in place
// (which allocates, and could raise outside a protected call)
@(private)
error_text :: proc(L: ^lua.State, idx: c.int) -> string {
	#partial switch t := lua.type(L, idx); t {
	case .STRING:
		return utf8_cut(lua_string(L, idx), LOG_LINE_MAX)
	case .NUMBER:
		return fmt.tprintf("%v", f64(lua.tonumber(L, idx)))
	case .NIL, .NONE:
		return "nil"
	case:
		return fmt.tprintf("an error that is a %s", lua.typename(L, t))
	}
}


@(private)
push_string :: proc(L: ^lua.State, s: string) {
	lua.pushlstring(L, cstring(raw_data(s)), c.size_t(len(s)))
}


// Compiles a chunk of Lua source (never bytecode); its error on the stack if not
@(private)
load_chunk :: proc(L: ^lua.State, source, name: string) -> bool {
	name := strings.clone_to_cstring(name, context.temp_allocator)
	status := lua.L_loadbufferx(L, raw_data(source), c.size_t(len(source)), name, "t")
	return status == .OK
}


// Raises a Lua error with `message` from a C function (never returns)
@(private)
raise :: proc(L: ^lua.State, message: string) -> c.int {
	push_string(L, message)
	return c.int(lua.error(L))
}
