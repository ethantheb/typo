package term

// A shell on a pty here. Starting one (ConPTY's files written out, its host and
// the shell started) and ending one (its last output drained, its threads
// joined) take from milliseconds to seconds, so a thread of its own does both
// (shell_proc) and the UI thread never waits: input typed before it runs is
// queued, a resize is taken once it does, and one let go of ends on its own.
// The shell's memory is counted by the session showing it and that thread, and
// is the heap's, as the thread can outlive what started it

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"


// A local terminal's backend
Local :: struct {
	shell: ^Shell,
}

Shell_State :: enum {
	Starting,
	Running,
	Ending, // it exited or is let go of: its last output is read
	Ended,
	Failed, // it couldn't be started
}

Shell :: struct {
	// What to start (owned)
	command: string,
	cwd:     string,
	env:     []string,
	bundled: bool, // through the bundled ConPTY when possible

	wake:      Notify_Proc,
	wake_data: rawptr,
	pty:       Pty,
	reader:    ^thread.Thread,
	writer:    ^thread.Thread,
	closing:   bool, // for the threads: stop (atomic; set under the mutex)

	// Under the mutex
	mutex:    sync.Mutex,
	state:    Shell_State,
	users:    int,         // the session showing it, and its thread
	let_go:   bool,        // the session left: its output and end interest nobody
	done:     bool,        // its thread is through with it
	size:    [2]u16,      // columns and rows, as last asked for
	pid:      int,         // the shell's process, once it runs
	incoming: [dynamic]u8, // read, not taken yet
	outgoing: [dynamic]u8, // input not written yet
	out_cond: sync.Cond,   // the writer: input came, or closing
	over:     sync.Cond,   // the shell's thread: it exited, or closing
}

// Shells let go of whose threads still end them (shells_wait)
@(private = "file")
leaving: struct {
	mutex: sync.Mutex,
	cond:  sync.Cond,
	count: int,
}

// Stands in for what takes long in starting and ending a shell, in tests and
// the perf suite: run on the shell's thread before each, with its command line
shell_delay: proc(command: string)


// Starts a shell on a thread of its own, at `size`
@(private)
shell_start :: proc(
	command, cwd: string,
	env: []string,
	bundled: bool,
	size: [2]u16,
	wake: Notify_Proc,
	wake_data: rawptr,
) -> ^Shell {
	context.allocator = runtime.heap_allocator()

	sh := new(Shell)
	sh.command = strings.clone(command)
	sh.cwd = strings.clone(cwd)
	sh.env = make([]string, len(env))
	for entry, i in env do sh.env[i] = strings.clone(entry)
	sh.bundled = bundled
	sh.size = size
	sh.wake, sh.wake_data = wake, wake_data
	sh.incoming = make([dynamic]u8)
	sh.outgoing = make([dynamic]u8)
	sh.users = 2

	thread.create_and_start_with_poly_data(sh, shell_proc, self_cleanup = true)
	return sh
}


// The session leaves the shell, which ends if it runs, on its thread. What was
// read of its output goes to `work`
@(private)
shell_let_go :: proc(sh: ^Shell, work: ^[dynamic]u8) {
	if sync.guard(&sh.mutex) {
		append(work, ..sh.incoming[:])
		clear(&sh.incoming)
		sh.let_go = true
		if !sh.done do leaving_add(1)
		shell_close(sh)
	}
	shell_release(sh)
}


// Its state, and once it ended the rest of its output, moved to `work`
@(private)
shell_check :: proc(sh: ^Shell, work: ^[dynamic]u8) -> Shell_State {
	sync.guard(&sh.mutex)
	if sh.state == .Ended {
		append(work, ..sh.incoming[:])
		clear(&sh.incoming)
	}
	return sh.state
}


// Swaps the output read with `work`, which is empty
@(private)
shell_take :: proc(sh: ^Shell, work: ^[dynamic]u8) {
	sync.guard(&sh.mutex)
	work^, sh.incoming = sh.incoming, work^
}


// Queues input; the writer thread writes it, once the shell runs
@(private)
shell_write :: proc(sh: ^Shell, data: []u8) {
	sync.guard(&sh.mutex)
	append(&sh.outgoing, ..data)
	sync.cond_signal(&sh.out_cond)
}


// Sizes its pty: now, or as it starts
@(private)
shell_resize :: proc(sh: ^Shell, cols, rows: u16) {
	sync.guard(&sh.mutex)
	sh.size = {cols, rows}
	if sh.state == .Running do pty_resize(&sh.pty, cols, rows)
}


// Its process, 0 while it doesn't run
@(private)
shell_pid :: proc(sh: ^Shell) -> int {
	sync.guard(&sh.mutex)
	return sh.state == .Running && !pty_exited(&sh.pty) ? sh.pid : 0
}


// Waits until the shells let go of have ended, `limit` at most; false if one
// hasn't. For quitting, and tests
shells_wait :: proc(limit: time.Duration) -> bool {
	start := time.tick_now()
	sync.guard(&leaving.mutex)
	for leaving.count > 0 {
		left := limit - time.tick_since(start)
		if left <= 0 do return false
		sync.cond_wait_with_timeout(&leaving.cond, &leaving.mutex, left)
	}
	return true
}


@(private = "file")
leaving_add :: proc(n: int) {
	sync.guard(&leaving.mutex)
	leaving.count += n
	if leaving.count == 0 do sync.cond_broadcast(&leaving.cond)
}


// --- The shell's threads -----------------------------------------------------------

// Starts the shell, waits for its end or for the session to leave, and ends it
@(private = "file")
shell_proc :: proc(sh: ^Shell) {
	defer {
		sync.lock(&sh.mutex)
		sh.done = true
		waited_for := sh.let_go
		sync.unlock(&sh.mutex)

		shell_release(sh)
		if waited_for do leaving_add(-1)
	}

	if !shell_run(sh) do return

	// Until it exits, or is let go of
	if sync.guard(&sh.mutex) {
		for !sh.closing && !pty_exited(&sh.pty) {
			sync.cond_wait(&sh.over, &sh.mutex)
		}
		shell_close(sh)
		sh.state = .Ending
	}

	// Closing the console ends a write in progress; only then is the input
	// handle closed. The reader drains the last output meanwhile
	if shell_delay != nil do shell_delay(sh.command)
	pty_close(&sh.pty)
	thread.join(sh.writer)
	thread.destroy(sh.writer)
	pty_close_input(&sh.pty)
	thread.join(sh.reader)
	thread.destroy(sh.reader)
	pty_close_output(&sh.pty)
	shell_over(sh, .Ended)
}


// Starts the shell's process and the threads reading and writing for it. False
// if it couldn't be started, or was let go of first
@(private = "file")
shell_run :: proc(sh: ^Shell) -> bool {
	sync.lock(&sh.mutex)
	size := sh.size
	sync.unlock(&sh.mutex)
	if shell_delay != nil do shell_delay(sh.command)
	if sync.atomic_load(&sh.closing) {
		shell_over(sh, .Ended)
		return false
	}

	spawned := pty_spawn(
		&sh.pty,
		sh.command,
		sh.cwd,
		size.x,
		size.y,
		shell_exited,
		sh,
		sh.bundled,
		sh.env,
	)
	if !spawned {
		shell_over(sh, .Failed)
		return false
	}

	// It runs, at the size asked for meanwhile
	if sync.guard(&sh.mutex) {
		if sh.size != size do pty_resize(&sh.pty, sh.size.x, sh.size.y)
		sh.pid = pty_pid(&sh.pty)
		sh.state = .Running
	}
	sh.reader = thread.create_and_start_with_poly_data(sh, reader_proc)
	sh.writer = thread.create_and_start_with_poly_data(sh, writer_proc)
	shell_wake(sh)
	return true
}


@(private = "file")
shell_over :: proc(sh: ^Shell, state: Shell_State) {
	// At once: the session may go as soon as it sees it
	sync.guard(&sh.mutex)
	sh.state = state
	if !sh.let_go do sh.wake(sh.wake_data)
}


// The shell exited (on a thread of the system's, or the reader's)
@(private = "file")
shell_exited :: proc "contextless" (userdata: rawptr) {
	// Under the mutex, so shell_proc can't miss it between its check and its wait
	sh := (^Shell)(userdata)
	sync.lock(&sh.mutex)
	sync.cond_signal(&sh.over)
	sync.unlock(&sh.mutex)
}


// Tells the threads to stop. Under the mutex
@(private = "file")
shell_close :: proc(sh: ^Shell) {
	sync.atomic_store(&sh.closing, true)
	sync.cond_signal(&sh.over)
	sync.cond_signal(&sh.out_cond)
}


// Has the session look, unless it left (what `wake` was given may be gone)
@(private = "file")
shell_wake :: proc(sh: ^Shell) {
	sync.guard(&sh.mutex)
	if !sh.let_go do sh.wake(sh.wake_data)
}


// The session or the shell's thread is done with it: the last frees it
@(private)
shell_release :: proc(sh: ^Shell) {
	sync.lock(&sh.mutex)
	sh.users -= 1
	last := sh.users == 0
	sync.unlock(&sh.mutex)
	if !last do return

	context.allocator = runtime.heap_allocator()
	delete(sh.command)
	delete(sh.cwd)
	for entry in sh.env do delete(entry)
	delete(sh.env)
	delete(sh.incoming)
	delete(sh.outgoing)
	free(sh)
}


// Writes queued input to the pty, in order, until the shell ends: a program not
// reading its input holds up only this thread. The first reply is to what the
// console asks as it starts (CONSOLE_REPLY): left unanswered, as by a session
// that let go first, the console would wait for seconds before it can close
@(private = "file")
writer_proc :: proc(sh: ^Shell) {
	batch := make([dynamic]u8)
	defer delete(batch)
	replied := false

	for {
		// The next input, or the end
		sync.lock(&sh.mutex)
		for len(sh.outgoing) == 0 && !sh.closing {
			sync.cond_wait(&sh.out_cond, &sh.mutex)
		}
		if sh.closing {
			sync.unlock(&sh.mutex)
			if !replied do pty_write(&sh.pty, transmute([]u8)CONSOLE_REPLY)
			return
		}
		batch, sh.outgoing = sh.outgoing, batch
		sync.unlock(&sh.mutex)

		pty_write(&sh.pty, batch[:])
		replied ||= strings.contains(string(batch[:]), REPLY_START)
		clear(&batch)
	}
}


@(private = "file")
reader_proc :: proc(sh: ^Shell) {
	buf := make([]u8, READ_CHUNK)
	defer delete(buf)

	for {
		n := pty_read(&sh.pty, buf)
		if n <= 0 do break
		trace("<", buf[:n])

		// Nobody takes it once let go of: read on, as the pty may only close
		// once its output is drained
		sync.lock(&sh.mutex)
		if !sh.let_go do append(&sh.incoming, ..buf[:n])
		pending := len(sh.incoming)
		sync.unlock(&sh.mutex)
		shell_wake(sh)

		// Back-pressure: let the UI thread catch up before reading more. Not
		// while closing, for the same reason
		for pending > MAX_PENDING && !sync.atomic_load(&sh.closing) {
			time.sleep(time.Millisecond)
			sync.lock(&sh.mutex)
			pending = len(sh.incoming)
			sync.unlock(&sh.mutex)
		}
	}
}
