package git

// The worker thread: it owns the repository and does everything that reads or
// changes it, in the order asked. The UI thread sets the folder, queues
// requests and takes events (worker_take). Each change is followed by a fresh
// status. Refreshes asked for while one runs are done once after it, and never
// closer together than the last one took (REFRESH_GAP at least), so a huge
// repository doesn't keep a core busy. Between requests the worker looks at the
// files that describe the repository (watched_files) every POLL, and refreshes
// when they change: a commit or checkout made in a terminal shows up. What the
// poll compares them with is noted before a status is read, so a change made
// while it was read is seen by the next poll.
// A status that fails is tried again, after STATUS_RETRY and then twice as long
// each time up to STATUS_RETRY_MAX, until one succeeds: a file rewritten while it
// was hashed (a short read) or held open by another program fails one status,
// not the next, and nothing else would ask again once it is let go. The failure
// is handed over (Status_Failed) once STATUS_TRIES have failed in a row, and
// again only if the reason changes; a refresh asked for or polled after that
// starts the tries over. Requests run meanwhile

import "base:runtime"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import lg "../../vendor/libgit2"

import "../owned"


POLL             :: 500 * time.Millisecond
REFRESH_GAP      :: 100 * time.Millisecond
STATUS_TRIES     :: 3                      // failed in a row before it is handed over
STATUS_RETRY     :: 250 * time.Millisecond // the first wait before a failed status's retry
STATUS_RETRY_MAX :: 30 * time.Second       // the longest

Notify_Proc :: #type proc "contextless" (userdata: rawptr)

Worker :: struct {
	ctx:            runtime.Context,
	thread:         ^thread.Thread,
	wake:           Notify_Proc, // from the worker's threads: events are waiting
	wake_data:      rawptr,

	// Shared, under the mutex
	mutex:          sync.Mutex,
	cond:           sync.Cond,
	stop:           bool,
	folder:         string, // owned; the workspace folder, "" for none
	folder_gen:     int,    // counts folder changes
	workdir:        string, // owned; the repository's work tree, "" for none
	requests:       [dynamic]Request,
	refresh_wanted: bool,
	working:        bool, // requests or a refresh under way
	retrying:       bool, // a failed status not handed over yet waits for its retry
	events:         [dynamic]Event,
	cli:            Cli,
	posted:         u64,    // requests asked for so far
	settled:        u64,    // of those, done and followed by a status (worker_settled)
	fail_statuses:  int,    // tests: how many of the statuses to come fail
	fail_why:       string, // a literal; why they do
	files_listed:   proc(r: ^Repo), // tests: runs in the next status (status_files_listed)
}

// What the UI thread asks for. Paths are relative to the work tree; every
// string is owned and taken by worker_post. A change asked with `notice` (from
// outside the Git pane, whose note says how requests went) has its failure
// shown in a dialog too (Op_Failed.title)
Stage :: struct {
	paths:  []string,
	notice: bool,
}
Unstage :: struct {
	paths:  []string,
	notice: bool,
}
// Files checked out from the index, each only if it is still as `seen` (what
// the status showed when the discard was asked)
Discard :: struct {
	paths:  []string,
	seen:   []Seen,
	notice: bool,
}
// Files deleted, each only if it is still untracked
Delete_Untracked :: struct {
	paths:    []string,
	to_trash: bool, // else deleted for good
	notice:   bool,
}
// Replaces [lo, hi) of a file's staged text, which must still be `base`
Splice_Index :: struct {
	path:   string,
	base:   lg.Oid,
	lo, hi: int,
	text:   []u8,
}

// Reads, which change nothing: the history, a commit's files
Read_Log :: struct {
	limit: int,
}
Read_Commit :: struct {
	id: lg.Oid,
}

Request :: union {
	Stage,
	Unstage,
	Discard,
	Delete_Untracked,
	Splice_Index,
	Read_Log,
	Read_Commit,
}

// What the worker hands over. The UI thread owns each event it takes
Repo_Opened :: struct {
	info: Repo_Info,
}
Repo_None :: struct {
	problem: string, // owned; why it couldn't open, "" for no repository
}
Status_Ready :: struct {
	status: Status,
}
// A status that failed STATUS_TRIES times in a row, handed over again only for
// another reason; the next Status_Ready means it is over
Status_Failed :: struct {
	message: string, // owned
}
Op_Failed :: struct {
	message: string, // owned
	title:   string, // a literal; a dialog's title for it, "" if the Git pane's note is enough
}
Remote_Done :: struct {
	op:        Remote_Op,
	ok:        bool,
	output:    string,   // owned
	auth:      bool,     // failed for want of credentials
	line:      string,   // owned; the command line it ran, as typed (to show)
	program:   string,   // owned; git's full path, "" if not found
	args:      []string, // owned; git's arguments, to run it again
	cwd:       string,   // owned; the folder it ran in
	cancelled: bool,     // ended by worker_cancel
	left:      bool,     // the folder changed since: it ran in the repository before
}

Log_Ready :: struct {
	log: Log,
}
Commit_Ready :: struct {
	detail: Commit_Detail,
}

Event :: union {
	Repo_Opened,
	Repo_None,
	Status_Ready,
	Status_Failed,
	Op_Failed,
	Remote_Done,
	Log_Ready,
	Commit_Ready,
}


// --- UI thread ---------------------------------------------------------------------

// Starts the worker; `wake` is called from its threads when events wait
worker_start :: proc(w: ^Worker, wake: Notify_Proc, wake_data: rawptr) {
	library_init()

	w.ctx = runtime.default_context()
	w.ctx.allocator = context.allocator
	w.wake = wake
	w.wake_data = wake_data
	w.thread = thread.create_and_start_with_poly_data(w, worker_proc, w.ctx)
}


// Stops the worker after what it is doing, waiting for a command under way
worker_stop :: proc(w: ^Worker) {
	if w.thread == nil do return

	if sync.guard(&w.mutex) {
		w.stop = true
		sync.cond_signal(&w.cond)
	}
	thread.destroy(w.thread)
	cli_stop(&w.cli)

	for &r in w.requests do request_destroy(&r)
	delete(w.requests)
	for &e in w.events do event_destroy(&e)
	delete(w.events)
	delete(w.folder)
	delete(w.workdir)
	w^ = {}

	library_shutdown()
}


// Follows the repository `folder` is in ("" for none). Requests and events
// still queued are the old repository's: their paths mean other files in the
// new one, so they are dropped. A command goes on, and how it ended is handed
// over still, marked `left`
worker_set_folder :: proc(w: ^Worker, folder: string) {
	sync.guard(&w.mutex)
	delete(w.folder)
	w.folder = strings.clone(folder)
	w.folder_gen += 1

	for &r in w.requests do request_destroy(&r)
	clear(&w.requests)

	kept := 0
	for &e in w.events {
		done, is_done := e.(Remote_Done)
		if !is_done {
			event_destroy(&e)
			continue
		}
		done.left = true
		w.events[kept] = done
		kept += 1
	}
	resize(&w.events, kept)
	sync.cond_signal(&w.cond)
}


// Queues a request, taking what it owns. Returns its number, for worker_settled
worker_post :: proc(w: ^Worker, r: Request) -> u64 {
	sync.guard(&w.mutex)
	append(&w.requests, r)
	w.posted += 1
	sync.cond_signal(&w.cond)
	return w.posted
}


// The number of the last request that is over: done, and the status that shows
// it handed over, or failed through its quick retries. Asked before worker_take,
// that status is among the events taken
worker_settled :: proc(w: ^Worker) -> u64 {
	sync.guard(&w.mutex)
	return w.settled
}


// Asks for a fresh status (the work tree changed)
worker_refresh :: proc(w: ^Worker) {
	sync.guard(&w.mutex)
	w.refresh_wanted = true
	sync.cond_signal(&w.cond)
}


// Runs a git command (git and its arguments) in the work tree, with `input` on
// its stdin. False if another command still runs, or there is no repository
worker_run :: proc(w: ^Worker, op: Remote_Op, args: []string, input := "") -> bool {
	sync.guard(&w.mutex)
	if w.workdir == "" do return false
	return cli_start(w, op, args, input, w.workdir)
}


// Ends the git command under way, if any, with what it started (a credential
// window included). Its Remote_Done comes as cancelled
worker_cancel :: proc(w: ^Worker) {
	sync.guard(&w.mutex)
	if !w.cli.busy do return

	w.cli.cancelled = true
	running_end(&w.cli.running)
}


// Whether a git command runs
worker_running :: proc(w: ^Worker) -> bool {
	sync.guard(&w.mutex)
	return w.cli.busy
}


// Whether anything is asked for or under way (for tests and the perf suite). A
// failed status's quick retries count; the slow ones after it was handed over
// don't, as they go on until it succeeds
worker_busy :: proc(w: ^Worker) -> bool {
	sync.guard(&w.mutex)
	asked := w.refresh_wanted || len(w.requests) > 0
	return w.working || w.retrying || asked || w.cli.busy
}


// For tests: the next `n` statuses fail, as though the work tree changed while
// they were read, saying `why` (a literal)
worker_fail_statuses :: proc(w: ^Worker, n: int, why := "the status failed, as a test asked") {
	sync.guard(&w.mutex)
	w.fail_statuses = n
	w.fail_why = why
}


// Takes the events handed over since the last call; the caller owns them
// (destroy each with event_destroy). The slice is in the temp allocator
worker_take :: proc(w: ^Worker) -> []Event {
	sync.guard(&w.mutex)
	events := slice.clone(w.events[:], context.temp_allocator)
	clear(&w.events)
	return events
}


event_destroy :: proc(e: ^Event) {
	switch &x in e {
	case Repo_Opened:   repo_info_destroy(&x.info)
	case Repo_None:     delete(x.problem)
	case Status_Ready:  status_destroy(&x.status)
	case Status_Failed: delete(x.message)
	case Op_Failed:     delete(x.message)
	case Remote_Done:
		delete(x.output)
		delete(x.line)
		delete(x.program)
		owned.delete_all(x.args)
		delete(x.cwd)
	case Log_Ready:     log_destroy(&x.log)
	case Commit_Ready:  commit_detail_destroy(&x.detail)
	}
	e^ = nil
}


request_destroy :: proc(r: ^Request) {
	switch &x in r {
	case Stage:            owned.delete_all(x.paths)
	case Unstage:          owned.delete_all(x.paths)
	case Discard:
		owned.delete_all(x.paths)
		delete(x.seen)
	case Delete_Untracked: owned.delete_all(x.paths)
	case Splice_Index:
		delete(x.path)
		delete(x.text)
	case Read_Log, Read_Commit:
	}
	r^ = nil
}


// --- Worker thread -----------------------------------------------------------------

// The worker's own state
@(private = "file")
Work :: struct {
	repo:         Repo,
	opened:       bool,
	folder_gen:   int,
	taken:        u64,       // requests taken so far (Worker.posted)
	generation:   u64,
	next_refresh: time.Tick, // refreshes wait for this
	next_poll:    time.Tick,
	watched:      u64,       // the watched files' signature at the last refresh
	branch:       string,    // owned; the last refresh's branch and upstream, whose
	upstream:     string,    // refs the poll looks at

	// The status failing
	failures:     int,              // in a row since the tries started
	retry_at:     Maybe(time.Tick), // when it is tried again
	reported:     string,           // owned; the failure handed over since one was read
}


@(private = "file")
worker_proc :: proc(w: ^Worker) {
	// Started with a context: its temp arena is freed here, not by core:thread
	defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)

	work := Work{folder_gen = -1}
	defer {
		repo_close(&work.repo)
		forget_branch(&work)
		delete(work.reported)
	}

	for {
		defer free_all(context.temp_allocator)

		// What the UI thread asked for, waiting until something is due
		requests: []Request
		folder: string
		folder_changed, refresh: bool
		if sync.guard(&w.mutex) {
			for !w.stop && !has_work(w, &work) {
				timeout := time.tick_diff(time.tick_now(), next_due(w, &work))
				if timeout <= 0 do break
				sync.cond_wait_with_timeout(&w.cond, &w.mutex, timeout)
			}
			if w.stop do return

			if w.folder_gen != work.folder_gen {
				work.folder_gen = w.folder_gen
				folder = strings.clone(w.folder, context.temp_allocator)
				folder_changed = true
			}
			requests = slice.clone(w.requests[:], context.temp_allocator)
			clear(&w.requests)
			work.taken = w.posted

			due := time.tick_diff(work.next_refresh, time.tick_now()) >= 0
			refresh = w.refresh_wanted && due
			if refresh do w.refresh_wanted = false
			w.working = true
		}

		if folder_changed {
			open_folder(w, &work, folder)
			refresh = work.opened
		}

		// The requests, in order; each but a read changes the repository
		for &r in requests {
			switch {
			case !work.opened:
			case do_read(w, &work, r):
			case:
				problem, partly := do_request(&work.repo, r)
				if problem != "" {
					failed := Op_Failed{strings.clone(problem), failure_title(r, partly)}
					hand_over(w, &work, failed)
				}
				refresh = true
			}
			request_destroy(&r)
		}

		// The files that describe the repository
		now := time.tick_now()
		if work.opened && time.tick_diff(work.next_poll, now) >= 0 {
			work.next_poll = time.tick_add(now, POLL)
			if watched_signature(&work) != work.watched do refresh = true
		}

		// A refresh asked for or polled once a failure was handed over starts the
		// tries over (before, it counts as one)
		if refresh && work.failures >= STATUS_TRIES {
			work.failures = 0
		}
		if (refresh || retry_due(&work, now)) && work.opened {
			refresh_status(w, &work)
		}

		if sync.guard(&w.mutex) {
			w.working = false
			if work.failures == 0 || work.failures >= STATUS_TRIES {
				w.settled = work.taken
			}
		}
	}
}


// Whether something can be done now. Called under the mutex
@(private = "file")
has_work :: proc(w: ^Worker, work: ^Work) -> bool {
	if w.folder_gen != work.folder_gen || len(w.requests) > 0 {
		return true
	}

	now := time.tick_now()
	refresh_due := w.refresh_wanted && time.tick_diff(work.next_refresh, now) >= 0
	poll_due := work.opened && time.tick_diff(work.next_poll, now) >= 0
	return refresh_due || poll_due || retry_due(work, now)
}


// When the next thing falls due without being asked: a refresh waiting for its
// gap, a failed status's retry, or the next poll
@(private = "file")
next_due :: proc(w: ^Worker, work: ^Work) -> time.Tick {
	at := time.tick_add(time.tick_now(), time.Hour)
	if work.opened do at = work.next_poll
	if w.refresh_wanted && time.tick_diff(work.next_refresh, at) > 0 {
		at = work.next_refresh
	}
	if retry, waiting := work.retry_at.?; waiting && time.tick_diff(retry, at) > 0 {
		at = retry
	}
	return at
}


// Whether a failed status's retry is due
@(private = "file")
retry_due :: proc(work: ^Work, now: time.Tick) -> bool {
	retry, waiting := work.retry_at.?
	return waiting && work.opened && time.tick_diff(retry, now) >= 0
}


// Opens the repository of a new folder, handing over what was found
@(private = "file")
open_folder :: proc(w: ^Worker, work: ^Work, folder: string) {
	repo_close(&work.repo)
	forget_branch(work)
	work.opened = false
	status_succeeded(work)

	found, problem := false, ""
	if folder != "" {
		found, problem = repo_open(&work.repo, folder)
	}

	if sync.guard(&w.mutex) {
		delete(w.workdir)
		w.workdir = found ? strings.clone(work.repo.info.workdir) : ""
		w.retrying = false
	}

	if !found {
		hand_over(w, work, Repo_None{strings.clone(problem)})
		return
	}
	work.opened = true
	hand_over(w, work, Repo_Opened{repo_info_clone(work.repo.info)})
}


// A dialog's title for a failed change asked with `notice`, else "". `partly`:
// some files took it
@(private = "file")
failure_title :: proc(req: Request, partly: bool) -> string {
	#partial switch x in req {
	case Stage:            if x.notice do return "Staging failed"
	case Unstage:          if x.notice do return "Unstaging failed"
	case Discard:
		if !x.notice do return ""
		return partly ? "Some changes were kept" : "Discarding failed"
	case Delete_Untracked: if x.notice do return "Deleting failed"
	}
	return ""
}


// Makes a change; what went wrong, and whether some files took it anyway
@(private = "file")
do_request :: proc(r: ^Repo, req: Request) -> (problem: string, partly: bool) {
	#partial switch x in req {
	case Stage:            return stage(r, x.paths), false
	case Unstage:          return unstage(r, x.paths), false
	case Discard:          return discard(r, x.paths, x.seen)
	case Delete_Untracked: return delete_untracked(r, x.paths, x.to_trash), false
	case Splice_Index:     return splice_index(r, x.path, x.base, x.lo, x.hi, x.text), false
	}
	return "", false
}


// Does a read and hands over what it found; false if the request isn't one
@(private = "file")
do_read :: proc(w: ^Worker, work: ^Work, req: Request) -> bool {
	#partial switch x in req {
	case Read_Log:
		log, problem := read_log(&work.repo, x.limit)
		if problem != "" {
			log_destroy(&log)
			hand_over(w, work, Op_Failed{message = strings.clone(problem)})
		} else {
			hand_over(w, work, Log_Ready{log})
		}
		return true

	case Read_Commit:
		// One that can't be read still comes back (failed), so it closes
		detail, problem := read_commit(&work.repo, x.id)
		if problem != "" {
			commit_detail_destroy(&detail)
			detail = {id = x.id, failed = true}
			hand_over(w, work, Op_Failed{message = strings.clone(problem)})
		}
		hand_over(w, work, Commit_Ready{detail})
		return true
	}
	return false
}


// Reads the status and hands it over, or schedules its retry if it failed; the
// next refresh waits at least as long as this one took
@(private = "file")
refresh_status :: proc(w: ^Worker, work: ^Work) {
	start := time.tick_now()
	work.generation += 1

	// What the poll compares with, before anything is read: a change made while
	// the status is read may not be in it, and the next poll must see it
	branch, upstream := branch_names(&work.repo)
	forget_branch(work)
	work.branch = strings.clone(branch)
	work.upstream = strings.clone(upstream)
	work.watched = watched_signature(work)

	s: Status
	problem := forced_failure(w)
	if problem == "" {
		status_files_listed = take_files_listed(w)
		s, problem = read_status(&work.repo, work.generation)
		status_files_listed = nil
	}
	took := time.tick_since(start)

	if problem == "" {
		// On another branch or upstream than was asked about before it (a push
		// -u meanwhile): the poll looks at the new one's ref, and reads again
		if s.branch != work.branch || s.upstream != work.upstream {
			forget_branch(work)
			work.branch = strings.clone(s.branch)
			work.upstream = strings.clone(s.upstream)
			work.watched = 0
		}
		status_succeeded(work)
		hand_over(w, work, Status_Ready{s})
	} else {
		status_failed(w, work, problem, took)
	}

	work.next_refresh = time.tick_add(time.tick_now(), max(took, REFRESH_GAP))
	if sync.guard(&w.mutex) {
		w.retrying = work.retry_at != nil && work.failures < STATUS_TRIES
	}
}


// A status failed, most likely as the work tree changed under it: it is tried
// again after retry_wait. Once STATUS_TRIES have failed in a row it is handed
// over, and then again only if it fails for another reason before one succeeds
@(private = "file")
status_failed :: proc(w: ^Worker, work: ^Work, problem: string, took: time.Duration) {
	work.failures += 1
	wait := max(took, retry_wait(work.failures))
	work.retry_at = time.tick_add(time.tick_now(), wait)

	if work.failures < STATUS_TRIES || problem == work.reported {
		return
	}
	delete(work.reported)
	work.reported = strings.clone(problem)
	hand_over(w, work, Status_Failed{strings.clone(problem)})
}


// A status was read, or there is another repository: no failure is under way
@(private = "file")
status_succeeded :: proc(work: ^Work) {
	work.failures = 0
	work.retry_at = nil
	delete(work.reported)
	work.reported = ""
}


// The wait before the retry of a status that failed `failures` times in a row:
// STATUS_RETRY, twice as long each time, at most STATUS_RETRY_MAX
@(private)
retry_wait :: proc(failures: int) -> time.Duration {
	wait := STATUS_RETRY
	for _ in 1 ..< failures {
		wait *= 2
		if wait >= STATUS_RETRY_MAX do return STATUS_RETRY_MAX
	}
	return wait
}


// A failure a test asked for (worker_fail_statuses), else ""
@(private = "file")
forced_failure :: proc(w: ^Worker) -> string {
	sync.guard(&w.mutex)
	if w.fail_statuses <= 0 do return ""

	w.fail_statuses -= 1
	return w.fail_why
}


// What a test has run in one status, once it has listed the files, or nil
@(private = "file")
take_files_listed :: proc(w: ^Worker) -> proc(r: ^Repo) {
	sync.guard(&w.mutex)
	defer w.files_listed = nil
	return w.files_listed
}


@(private = "file")
forget_branch :: proc(work: ^Work) {
	delete(work.branch)
	delete(work.upstream)
	work.branch, work.upstream = "", ""
}


// A hash of the watched files' sizes and times (and whether each is there)
@(private = "file")
watched_signature :: proc(work: ^Work) -> u64 {
	h: u64 = 14695981039346656037
	for path in watched_files(&work.repo, work.branch, work.upstream) {
		stamp: [2]i64
		if info, err := os.stat(path, context.temp_allocator); err == nil {
			stamp = {info.size, time.to_unix_nanoseconds(info.modification_time)}
		}
		h = hash.fnv64a(transmute([]u8)path, h)
		h = hash.fnv64a(([^]u8)(&stamp)[:size_of(stamp)], h)
	}
	return h
}


// Hands an event over, unless the folder changed since the work it comes
// from began: then it is the old repository's, and dropped
@(private = "file")
hand_over :: proc(w: ^Worker, work: ^Work, e: Event) {
	e := e
	if sync.guard(&w.mutex) {
		if work.folder_gen == w.folder_gen {
			append(&w.events, e)
		} else {
			event_destroy(&e)
		}
	}
	w.wake(w.wake_data)
}
