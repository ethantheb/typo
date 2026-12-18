package plugins

// Processes a plugin starts (the `process` capability): started on the
// plugin's thread, each output stream read by a thread of its own that posts
// whole lines to the plugin's inbox, and the end posted once both streams
// close. What the plugin writes to one is written by a thread of its own too,
// so a process that doesn't read never holds up the plugin's thread. They end
// with the plugin, even one whose thread is stuck (and, being in a job object,
// with typo)

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import lua "../../vendor/luajit"
import "../process"


// What a child's readers may have waiting in the inbox before they wait in
// turn, so the pipe pushes back on a process writing faster than the plugin
// reads. A line longer than the child's `line_max` (CHILD_LINE_MAX unless
// spawn asks for more, up to CHILD_LINE_LIMIT) comes cut: its start, marked
// cut, the rest dropped
@(private = "file")
CHILD_QUEUE_LINES :: 256
@(private = "file")
CHILD_QUEUE_BYTES :: 16 * 1024 * 1024
@(private = "file")
CHILD_LINE_MAX :: 4 * 1024 * 1024
@(private = "file")
CHILD_LINE_LIMIT :: 128 * 1024 * 1024

// What may wait to be written to a process's stdin; past it a write waits for
// the process to read, within the callback's time (one always fits when
// nothing waits). A wait looks at the time and the order to stop this often
@(private = "file")
CHILD_INPUT_MAX :: 16 * 1024 * 1024
@(private = "file")
INPUT_POLL :: 20 * time.Millisecond

Child :: struct {
	id:      u32,
	plugin:  ^Plugin,
	handle:  process.Process,
	readers: [process.Stream]^thread.Thread,
	writer:  ^thread.Thread,
	open:    int, // readers still reading (atomic)
	line_max: int, // the longest line it posts whole
	control: u32, // the view whose pane it controls the window as, or 0

	// Its lines in the inbox, under the plugin's mutex
	queued_lines: int,
	queued_bytes: int,

	// What waits for its writer, under `input_mutex`
	input_mutex:  sync.Mutex,
	input_cond:   sync.Cond,   // the writer waits for text or the end; writes for room
	input:        [dynamic]u8, // on the heap
	input_queued: int,         // bytes not written yet, those being written included
	input_closed: bool,        // close_stdin asked, or the process is ending
	input_broken: bool,        // a write failed: nothing more goes
}

// A process started with `control`: it and what runs under it may control the
// window as `typo ctl` does, as the pane of the plugin's view `view`. Its
// handle stays open until it is taken off, so its id isn't reused meanwhile
Control_Root :: struct {
	plugin: ^Plugin,
	view:   u32,
	pid:    int,
}

@(private = "file")
control: struct {
	mutex: sync.Mutex,
	roots: [dynamic]Control_Root, // on the heap allocator
}


// typo._spawn({cmd = {...}, cwd = ..., env = {NAME = value}, stderr = false,
// line_max = bytes, control = view}) -> its id, or nil and why not
@(private)
fn_spawn :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	p := current
	if lua.type(L, 1) != .TABLE do return raise(L, "process.spawn takes a table")

	// What to run, where, with what added to the environment
	command := string_list(L, 1, "cmd")
	if len(command) == 0 do return raise(L, "process.spawn needs cmd = {program, args...}")
	lua.getfield(L, 1, "cwd")
	cwd := strings.clone(lua_string(L, -1), context.temp_allocator)
	lua.pop(L, 1)
	if cwd == "" {
		cwd = spawn_folder()
	} else if env.folder_path != nil {
		full, why := env.folder_path(cwd)
		if why != "" {
			lua.pushnil(L)
			push_string(L, why)
			return 2
		}
		cwd = full
	}
	vars := env_list(L, 1)
	lua.getfield(L, 1, "stderr")
	discard_stderr := lua.type(L, -1) == .BOOLEAN && !lua.toboolean(L, -1)
	lua.pop(L, 1)
	lua.getfield(L, 1, "line_max")
	line_max := int(lua.tointeger(L, -1))
	lua.pop(L, 1)
	line_max = line_max > 0 ? min(line_max, CHILD_LINE_LIMIT) : CHILD_LINE_MAX

	// One that controls the window as one of the plugin's views
	lua.getfield(L, 1, "control")
	control_view := u32(max(lua.tointeger(L, -1), 0))
	lua.pop(L, 1)
	if control_view != 0 {
		if !p.manifest.caps.control {
			return raise(L, "process.spawn's control needs the control capability")
		}
		vars = control_vars(vars)
	}

	// Started, then read
	child := new(Child)
	child.plugin = p
	child.line_max = line_max
	options := process.Spawn_Options{env = vars, discard_stderr = discard_stderr}
	ok, reason := process.process_spawn(&child.handle, command, cwd, options)
	if !ok {
		free(child)
		lua.pushnil(L)
		push_string(L, reason)
		return 2
	}

	p.host.next_child += 1
	child.id = p.host.next_child
	p.host.children[child.id] = child
	if control_view != 0 {
		child.control = control_view
		control_add({p, control_view, process.process_pid(&child.handle)})
	}

	// One destroy ends, should the plugin's thread be stuck
	sync.lock(&p.mutex)
	append(&p.processes, child)
	sync.unlock(&p.mutex)

	start_readers(child, discard_stderr)
	child.writer = thread.create_and_start_with_poly_data(child, write_input)

	lua.pushinteger(L, lua.Integer(child.id))
	return 1
}


// Where a process starts without a `cwd`, as servers do: the project's folder,
// else the user's home folder, never typo's own (the system folder) (temp)
@(private = "file")
spawn_folder :: proc() -> string {
	if env.project_root != nil {
		root := env.project_root()
		if root != "" do return root
	}

	home, _ := os.user_home_dir(context.temp_allocator)
	return home
}


// The environment's entries with what reaches the window added (temp)
@(private = "file")
control_vars :: proc(vars: []string) -> []string {
	if env.control_env == nil do return vars

	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..vars)
	append(&out, ..env.control_env())
	return out[:]
}


// From any thread: the processes started with `control`
control_roots :: proc(allocator := context.temp_allocator) -> []Control_Root {
	sync.guard(&control.mutex)
	out := make([]Control_Root, len(control.roots), allocator)
	copy(out, control.roots[:])
	return out
}


@(private = "file")
control_add :: proc(root: Control_Root) {
	if root.pid <= 0 do return

	sync.guard(&control.mutex)
	if control.roots == nil {
		control.roots = make([dynamic]Control_Root, runtime.heap_allocator())
	}
	append(&control.roots, root)
}


// Takes a child off the roots, if it was one; the list goes with its last
@(private = "file")
control_remove :: proc(child: ^Child) {
	if child.control == 0 do return
	pid := process.process_pid(&child.handle)

	sync.guard(&control.mutex)
	for r, i in control.roots {
		if r.plugin == child.plugin && r.pid == pid {
			unordered_remove(&control.roots, i)
			break
		}
	}
	if len(control.roots) == 0 {
		delete(control.roots)
		control.roots = nil
	}
}


// typo._write(id, text) -> whether it went (to its writer)
@(private)
fn_write :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	child := child_at(L)
	ok := child != nil && input_queue(current, child, lua_string(L, 2))
	lua.pushboolean(L, b32(ok))
	return 1
}


// Queues text for the child's writer. False if it can't go: its stdin is
// closed or broken, or the process doesn't read and the callback's time ran
// out (or the plugin is stopping) while this waited for room
@(private = "file")
input_queue :: proc(p: ^Plugin, child: ^Child, text: string) -> bool {
	sync.guard(&child.input_mutex)

	for child.input_queued > 0 && child.input_queued + len(text) > CHILD_INPUT_MAX {
		ended := child.input_closed || child.input_broken
		if ended do return false
		if sync.atomic_load(&p.stopping) do return false
		if time.tick_since(p.host.started) > p.host.limit do return false

		_ = sync.cond_wait_with_timeout(&child.input_cond, &child.input_mutex, INPUT_POLL)
	}
	ended := child.input_closed || child.input_broken
	if ended do return false

	append(&child.input, ..transmute([]u8)text)
	child.input_queued += len(text)
	sync.cond_broadcast(&child.input_cond)
	return true
}


// Tells the child's writer its stdin ends once what waits is written
@(private = "file")
input_close :: proc(child: ^Child) {
	sync.guard(&child.input_mutex)
	child.input_closed = true
	sync.cond_broadcast(&child.input_cond)
}


// typo._close_stdin(id)
@(private)
fn_close_stdin :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	if child := child_at(L); child != nil {
		input_close(child)
	}
	return 0
}


// typo._kill(id): ends it and what it started; its end is posted as usual
@(private)
fn_kill :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	if child := child_at(L); child != nil {
		process.process_kill(&child.handle)
	}
	return 0
}


// The child whose id is at 1, if it is still running
@(private = "file")
child_at :: proc(L: ^lua.State) -> ^Child {
	id := u32(lua.tointeger(L, 1))
	return current.host.children[id]
}


// On the plugin's thread: a line of the child's left the inbox, making room
@(private)
line_taken :: proc(p: ^Plugin, id: u32, size: int) {
	child, found := p.host.children[id]
	if !found do return

	sync.guard(&p.mutex)
	child.queued_lines -= 1
	child.queued_bytes -= size
	sync.cond_broadcast(&p.line_room)
}


// On the plugin's thread: a child's end was posted; its readers are done
@(private)
child_ended :: proc(p: ^Plugin, id: u32) {
	child, found := p.host.children[id]
	if !found do return

	delete_key(&p.host.children, id)
	child_free(child)
}


// Ends every child of the plugin's (it is stopping)
@(private)
children_close :: proc(p: ^Plugin) {
	for _, child in p.host.children {
		process.process_kill(&child.handle)
	}
	for _, child in p.host.children {
		child_free(child)
	}
	clear(&p.host.children)
}


// Frees a child whose process ended or is ending: what is left of its process
// tree ends (as closing its job would end it), so a write under way fails and
// its threads finish
@(private = "file")
child_free :: proc(child: ^Child) {
	p := child.plugin
	sync.lock(&p.mutex)
	for c, i in p.processes {
		if c == child {
			unordered_remove(&p.processes, i)
			break
		}
	}
	sync.unlock(&p.mutex)

	input_close(child)
	process.process_kill(&child.handle)
	for t in child.readers {
		if t == nil do continue
		thread.join(t)
		thread.destroy(t)
	}
	if child.writer != nil {
		thread.join(child.writer)
		thread.destroy(child.writer)
	}

	control_remove(child)
	process.process_close(&child.handle)
	delete(child.input)
	free(child)
}


// --- Reading -----------------------------------------------------------------------

@(private = "file")
start_readers :: proc(child: ^Child, discard_stderr: bool) {
	streams := discard_stderr ? []process.Stream{.Stdout} : []process.Stream{.Stdout, .Stderr}
	child.open = len(streams)
	for s in streams {
		child.readers[s] = thread.create_and_start_with_poly_data2(child, s, read_stream)
	}
}


// A reader's thread: posts each line (without its line ending) until the
// stream closes; the last reader to finish waits for the process and posts its
// end
@(private = "file")
read_stream :: proc(child: ^Child, stream: process.Stream) {
	p := child.plugin
	buf: [16 * 1024]u8
	line := strings.builder_make()
	defer strings.builder_destroy(&line)
	skipping := false // the rest of a line too long, after its start went

	for {
		n := process.process_read(&child.handle, stream, buf[:])
		if n <= 0 do break

		for b in buf[:n] {
			switch {
			case b == '\n':
				if !skipping do post_line(child, stream, &line, cut = false)
				skipping = false
			case skipping:
			case strings.builder_len(line) >= child.line_max:
				post_line(child, stream, &line, cut = true)
				skipping = true
			case:
				strings.write_byte(&line, b)
			}
		}
	}
	if strings.builder_len(line) > 0 && !skipping {
		post_line(child, stream, &line, cut = false)
	}

	// The last stream closed: the process is ending
	if sync.atomic_sub(&child.open, 1) == 1 {
		process.process_wait(&child.handle, -1)
		post(p, Msg_Exit{child.id, process.process_exit_code(&child.handle)})
	}
}


// The writer's thread: writes what is queued for the child's stdin, in order,
// until it is closed and written or a write fails; then closes the pipe
@(private = "file")
write_input :: proc(child: ^Child) {
	batch: [dynamic]u8
	defer delete(batch)

	for {
		// What waits, taken whole, or the end
		sync.lock(&child.input_mutex)
		for len(child.input) == 0 && !child.input_closed {
			sync.cond_wait(&child.input_cond, &child.input_mutex)
		}
		if len(child.input) == 0 {
			sync.unlock(&child.input_mutex)
			break
		}
		batch, child.input = child.input, batch
		sync.unlock(&child.input_mutex)

		ok := process.process_write(&child.handle, batch[:])

		// Room for writes waiting; after a failure nothing more goes
		sync.lock(&child.input_mutex)
		child.input_queued -= len(batch)
		if !ok {
			child.input_broken = true
			child.input_queued = 0
			clear(&child.input)
		}
		sync.cond_broadcast(&child.input_cond)
		sync.unlock(&child.input_mutex)

		clear(&batch)
		if !ok do break
	}
	process.process_close_input(&child.handle)
}


// Posts a line once the child's queue has room (or the plugin is stopping)
@(private = "file")
post_line :: proc(child: ^Child, stream: process.Stream, line: ^strings.Builder, cut: bool) {
	p := child.plugin
	text := strings.to_string(line^)
	text = strings.trim_suffix(text, "\r")

	sync.lock(&p.mutex)
	for !p.stopping && child_queue_full(child, len(text)) {
		sync.cond_wait(&p.line_room, &p.mutex)
	}
	child.queued_lines += 1
	child.queued_bytes += len(text)
	sync.unlock(&p.mutex)

	post(p, Msg_Line{child.id, stream, strings.clone(text), cut})
	strings.builder_reset(line)
}


// Whether a line of `size` bytes waits for room (one always fits an empty queue)
@(private = "file")
child_queue_full :: proc(child: ^Child, size: int) -> bool {
	if child.queued_lines == 0 do return false
	if child.queued_lines >= CHILD_QUEUE_LINES do return true
	return child.queued_bytes + size > CHILD_QUEUE_BYTES
}


// --- Arguments ---------------------------------------------------------------------

// The strings of the array field `key` of the table at `idx` (temp)
@(private = "file")
string_list :: proc(L: ^lua.State, idx: c.int, key: cstring) -> []string {
	lua.getfield(L, idx, key)
	defer lua.pop(L, 1)
	if lua.type(L, -1) != .TABLE do return nil

	out := make([dynamic]string, context.temp_allocator)
	n := int(lua.objlen(L, -1))
	for i in 1 ..= n {
		lua.rawgeti(L, -1, c.int(i))
		append(&out, strings.clone(lua_string(L, -1), context.temp_allocator))
		lua.pop(L, 1)
	}
	return out[:]
}


// The `env` field, {NAME = value}, as "NAME=value" entries (temp)
@(private = "file")
env_list :: proc(L: ^lua.State, idx: c.int) -> []string {
	lua.getfield(L, idx, "env")
	defer lua.pop(L, 1)
	if lua.type(L, -1) != .TABLE do return nil

	out := make([dynamic]string, context.temp_allocator)
	table := lua.gettop(L)
	lua.pushnil(L)
	for lua.next(L, table) != 0 {
		lua.pushvalue(L, -2)
		name := strings.clone(lua_string(L, -1), context.temp_allocator)
		lua.pop(L, 1)
		value := lua_string(L, -1)
		append(&out, strings.concatenate({name, "=", value}, context.temp_allocator))
		lua.pop(L, 1)
	}
	return out[:]
}
