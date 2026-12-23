package editor

// The threads diffs are loaded on. The UI thread posts a job per diff view
// (diff_load_post) and per document's change marks (marks_load_post), a newer
// job for the same one replacing one still waiting, and takes finished results
// (diff_load_take, marks_load_take). What takes long holds up only its own kind:
// diff views (diff_load.odin), change marks (git_marks.odin) and large files'
// change marks each have a thread, with the repository open for itself.
//
// A view closed or loaded again cancels its job under way (diff_load_cancel).
// Quitting cancels them all and waits LOADER_STOP_WAIT at most: a thread still
// in a step that can't be cut short (libgit2 reading a huge blob) is left to
// end with the process

import "base:runtime"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

import "git"


// Quitting waits this long for the threads
LOADER_STOP_WAIT :: 500 * time.Millisecond

// Marks of a file with a version over this load on the thread for large files
MARKS_QUICK_BYTES :: 1 << 20

Load_Lane :: enum u8 {
	Diffs,
	Marks,
	Large_Marks,
}

@(private = "file")
Loader_Thread :: struct {
	loader: ^Loader,
	lane:   Load_Lane,
	thread: ^thread.Thread,
	cancel: bool, // atomic: what it does isn't wanted anymore

	// Under the loader's mutex
	view:   u64, // the diff view it loads, 0 for none
	ended:  bool,
}

@(private = "file")
Loader :: struct {
	threads:       [Load_Lane]Loader_Thread,

	// Shared, under the mutex
	mutex:         sync.Mutex,
	work:          sync.Cond, // something to do, or stopping
	ended:         sync.Cond, // a thread ended
	stop:          bool,
	working:       int, // jobs under way
	jobs:          [dynamic]Diff_Job,
	results:       [dynamic]Diff_Result,
	retired:       [dynamic]Diff_Result, // what views showed, to free
	marks_jobs:    [dynamic]Marks_Job,
	marks_results: [dynamic]Marks_Result,
}

// Nil while it isn't running (UI thread only)
@(private = "file")
loader: ^Loader

// Runs before each job on its thread (tests: a job that takes long). Set while
// the threads aren't running
@(private)
before_load: proc(lane: Load_Lane, cancel: ^bool)


// --- UI thread ---------------------------------------------------------------------

diff_load_init :: proc() {
	if loader != nil do return
	loader = new(Loader)

	ctx := runtime.default_context()
	ctx.allocator = context.allocator
	for &t, lane in loader.threads {
		t.loader = loader
		t.lane = lane
		t.thread = thread.create_and_start_with_poly_data(&t, loader_proc, ctx)
	}
}


diff_load_destroy :: proc() {
	l := loader
	if l == nil do return
	loader = nil

	if sync.guard(&l.mutex) {
		l.stop = true
		for &t in l.threads do sync.atomic_store(&t.cancel, true)
	}
	sync.cond_broadcast(&l.work)

	// One that doesn't end in time keeps what they share
	if !threads_ended(l) do return
	for &t in l.threads {
		thread.join(t.thread)
		thread.destroy(t.thread)
	}

	for &job in l.jobs do diff_job_destroy(&job)
	delete(l.jobs)
	for &r in l.results do diff_result_destroy(&r)
	delete(l.results)
	for &r in l.retired do diff_result_destroy(&r)
	delete(l.retired)
	for &job in l.marks_jobs do marks_job_destroy(&job)
	delete(l.marks_jobs)
	for &r in l.marks_results do marks_result_destroy(&r)
	delete(l.marks_results)
	free(l)
}


// Waits for the threads to end, LOADER_STOP_WAIT at most. Whether they did
@(private = "file")
threads_ended :: proc(l: ^Loader) -> bool {
	since := time.tick_now()

	sync.guard(&l.mutex)
	for {
		running := false
		for t in l.threads do running |= !t.ended
		if !running do return true

		left := LOADER_STOP_WAIT - time.tick_since(since)
		if left <= 0 do return false
		sync.cond_wait_with_timeout(&l.ended, &l.mutex, left)
	}
}


// Frees what a view showed (taking it) on a loader thread: a large file's two
// texts take the UI thread too long to free. At once without the threads
diff_load_retire :: proc(r: Diff_Result) {
	r := r
	if loader == nil {
		diff_result_destroy(&r)
		return
	}

	if sync.guard(&loader.mutex) {
		append(&loader.retired, r)
	}
	sync.cond_broadcast(&loader.work)
}


// Queues a job (taking it), in place of one for the same view. Without the
// threads (unit tests that don't start them) it runs at once: `done`, with its
// result
diff_load_post :: proc(job: Diff_Job) -> (r: Diff_Result, done: bool) {
	job := job
	if loader == nil {
		r = load_diff(&job)
		diff_job_destroy(&job)
		return r, true
	}

	diff_load_cancel(job.view)
	if sync.guard(&loader.mutex) {
		append(&loader.jobs, job)
	}
	sync.cond_broadcast(&loader.work)
	return
}


// Drops a view's job, waiting or under way: its result isn't wanted
diff_load_cancel :: proc(view: u64) {
	if loader == nil do return

	sync.guard(&loader.mutex)
	#reverse for &job, i in loader.jobs {
		if job.view != view do continue
		diff_job_destroy(&job)
		ordered_remove(&loader.jobs, i)
	}

	t := &loader.threads[.Diffs]
	if t.view == view && view != 0 {
		sync.atomic_store(&t.cancel, true)
	}
}


// Takes the results handed over since the last call (the caller owns them), in
// the temp allocator
diff_load_take :: proc() -> []Diff_Result {
	if loader == nil do return nil

	sync.guard(&loader.mutex)
	results := slice.clone(loader.results[:], context.temp_allocator)
	clear(&loader.results)
	return results
}


// Queues a change marks job (taking it), in place of one for the same document
// still waiting. Without the threads it runs at once: `done`, with its result
marks_load_post :: proc(job: Marks_Job) -> (r: Marks_Result, done: bool) {
	job := job
	if loader == nil {
		job.lane = .Large_Marks
		r, _ = load_marks(&job)
		marks_job_destroy(&job)
		return r, true
	}

	job.lane = job.snap.length > MARKS_QUICK_BYTES ? .Large_Marks : .Marks
	if sync.guard(&loader.mutex) {
		#reverse for &waiting, i in loader.marks_jobs {
			if waiting.id != job.id do continue
			marks_job_destroy(&waiting)
			ordered_remove(&loader.marks_jobs, i)
		}
		append(&loader.marks_jobs, job)
	}
	sync.cond_broadcast(&loader.work)
	return
}


// Takes the change marks handed over since the last call (the caller owns
// them), in the temp allocator
marks_load_take :: proc() -> []Marks_Result {
	if loader == nil do return nil

	sync.guard(&loader.mutex)
	results := slice.clone(loader.marks_results[:], context.temp_allocator)
	clear(&loader.marks_results)
	return results
}


// Whether jobs wait or run (tests and the perf suite wait for them)
diff_load_busy :: proc() -> bool {
	if loader == nil do return false

	sync.guard(&loader.mutex)
	return len(loader.jobs) > 0 || len(loader.marks_jobs) > 0 || loader.working > 0
}


// --- The loader threads ------------------------------------------------------------

@(private = "file")
loader_proc :: proc(t: ^Loader_Thread) {
	repo: git.Repo
	git.library_init()

	for {
		work, ok := next_work(t)
		if !ok do break

		for &r in work.retired do diff_result_destroy(&r)
		delete(work.retired)
		if job, has_job := &work.diff.?; has_job {
			run_diff(t, job, &repo)
		}
		if job, has_job := &work.marks.?; has_job {
			run_marks(t, job, &repo)
		}
		free_all(context.temp_allocator)
	}

	git.repo_close(&repo)
	git.library_shutdown()

	// Told under the mutex: whoever waits may free the loader after it joined
	// this thread
	l := t.loader
	sync.guard(&l.mutex)
	t.ended = true
	sync.cond_broadcast(&l.ended)
}


// What a thread takes at once: what views showed to free (owned), or the next
// job of its lane, or both
@(private = "file")
Loader_Work :: struct {
	retired: []Diff_Result,
	diff:    Maybe(Diff_Job),
	marks:   Maybe(Marks_Job),
}


// Waits for something for the thread to do. False once stopping
@(private = "file")
next_work :: proc(t: ^Loader_Thread) -> (work: Loader_Work, ok: bool) {
	l := t.loader
	sync.guard(&l.mutex)

	for !l.stop {
		if t.lane == .Diffs {
			if len(l.retired) > 0 {
				work.retired = slice.clone(l.retired[:])
				clear(&l.retired)
				ok = true
			}
			if len(l.jobs) > 0 {
				job := pop_front(&l.jobs)
				t.view = job.view
				sync.atomic_store(&t.cancel, false)
				work.diff = job
				ok = true
			}
		}
		for job, i in l.marks_jobs {
			if job.lane != t.lane do continue
			work.marks = job
			ordered_remove(&l.marks_jobs, i)
			ok = true
			break
		}

		if ok {
			has_job := work.diff != nil || work.marks != nil
			if has_job do l.working += 1
			return
		}
		sync.cond_wait(&l.work, &l.mutex)
	}
	return
}


// Loads a diff (taking its job) and hands it over, unless it was canceled
@(private = "file")
run_diff :: proc(t: ^Loader_Thread, job: ^Diff_Job, repo: ^git.Repo) {
	if before_load != nil do before_load(t.lane, &t.cancel)

	l := t.loader
	r := load_diff(job, repo, &t.cancel)
	diff_job_destroy(job)

	wanted: bool
	if sync.guard(&l.mutex) {
		t.view = 0
		l.working -= 1
		wanted = !sync.atomic_load(&t.cancel)
		if wanted do append(&l.results, r)
	}

	if !wanted {
		diff_result_destroy(&r)
		return
	}
	wake_main_loop(nil)
}


// Loads change marks (taking their job) and hands them over; a job that turns
// out to be of a large version goes to the thread for those
@(private = "file")
run_marks :: proc(t: ^Loader_Thread, job: ^Marks_Job, repo: ^git.Repo) {
	if before_load != nil do before_load(t.lane, &t.cancel)

	l := t.loader
	r, large := load_marks(job, repo, &t.cancel)
	if large {
		job.lane = .Large_Marks
		if sync.guard(&l.mutex) {
			append(&l.marks_jobs, job^)
			l.working -= 1
		}
		sync.cond_broadcast(&l.work)
		return
	}

	marks_job_destroy(job)
	stopping: bool
	if sync.guard(&l.mutex) {
		append(&l.marks_results, r)
		l.working -= 1
		stopping = l.stop
	}
	if !stopping do wake_main_loop(nil)
}
