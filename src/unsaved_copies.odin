package editor

// Copies of unsaved text, for when typo ends without the user having saved or
// discarded it: a crash, the task manager, the power, Windows ending the session.
// They are kept in the user's folder for what stays on this computer (copies_path,
// package recovery), not in the project, and offered at the next start
// (unsaved_offer.odin).
//
// Every document with unsaved edits has one, made from a snapshot on a thread of
// its own: not the save writer's, as a save to a slow share would hold copies up,
// and a copy of a large file saves. It is made COPY_REST after the last edit, and
// at least every COPY_EVERY while edits go on; a large file's less often
// (copy_pace). It goes as soon as the document has nothing unsaved (saved, undone,
// reloaded) or closes, the user having chosen to lose them (copy_wanted): however
// else a document closes, its copy stays, for the next start.
//
// Two threads do the work (Copy_Lane): one writes and deletes copies, the other
// looks for those left by typos that are gone and compares them with the files,
// which can wait on a drive. Without them (unit tests) nothing is copied

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "buffer"
import "recovery"
import "uitime"


// The folder's name (copies_path)
COPIES_FOLDER :: "unsaved"

// A copy is made once edits rest this long, and at least this often while they
// don't
COPY_REST  :: 1 * time.Second
COPY_EVERY :: 5 * time.Second

// A document isn't copied again before this many of its bytes would have been
// written each second: only files of tens of megabytes and more wait longer
// than COPY_EVERY for it
COPY_BYTES_A_SECOND :: 16 << 20

// How long a copy that couldn't be written waits before it is tried again
COPY_RETRY :: 30 * time.Second

// The user is told of a copy that couldn't be written this many times in a row: once
// can be a virus scanner
@(private = "file")
FAILURES_TOLD :: 2

// Quitting waits this long for looking to end, then for the last copies to be written
// and deleted: their folder can be on a computer that went away
@(private = "file")
LOOKER_STOP_WAIT :: 500 * time.Millisecond
@(private = "file")
WRITER_STOP_WAIT :: 3 * time.Second

// How often a copy to delete or set aside that another program holds is tried again
@(private = "file")
COPIES_HELD_RETRY :: 10 * time.Second


// What a document's copy is of
Copied :: struct {
	version: u64,       // the text's
	disk:    Disk_Seen, // the version on disk it comes from
	moves:   int,       // Copy_State.moves
}

// A document's copies (Document.copy)
Copy_State :: struct {
	document:  u64,       // its number in the folder, 0 until it has one
	kept:      bool,      // it has a copy, or is getting one
	writing:   bool,
	copied:    Copied,    // what the last copy asked for is of
	seen:      Copied,    // what it was last frame
	edited:    time.Tick, // when that changed last
	since:     time.Tick, // the first change since the last copy; {} when there is none
	asked:     time.Tick, // when the last copy was asked for
	failed:    bool,      // it couldn't be written
	failures:  int,       // times in a row that it couldn't
	moves:     int,       // times the file got another path
	looked:    bool,      // copies of it left by other typos were looked for
}

// Asks for a document's copy, deletes them, or makes one taken over its own
Copy_Write :: struct {
	document: u64,
	facts:    recovery.Facts,  // owned
	text:     buffer.Snapshot, // owned
}
Copy_Drop :: struct {
	document: u64,
}
Copy_Adopt :: struct {
	document, taken: u64,
}

Copy_Job :: union {
	Copy_Write,
	Copy_Drop,
	Copy_Adopt,
	Copies_Look,     // unsaved_offer.odin's
	Copies_Compare,
	Copies_Settle,
	Copies_Give_Back,
	Copies_Set_Aside,
	Copies_Tell,
}

Copy_Written :: struct {
	document: u64,
	problem:  string, // owned; "" when it was
}

Copy_Result :: union {
	Copy_Written,
	Copies_Found,
	Copies_Compared,
}

Copy_Lane :: enum {
	Writer, // writes and deletes copies: local disk only
	Looker, // looks for others' and compares them, which can take a while
}

// Tests: has a thread wait before its next job
@(private)
Copies_Hold :: enum {
	No,
	Until_Stopped, // typo quits
	Stuck,         // as in a call that doesn't return
}
@(private)
copies_hold: [Copy_Lane]Copies_Hold

@(private = "file")
Lane :: struct {
	thread: ^thread.Thread,
	cond:   sync.Cond,
	jobs:   [dynamic]Copy_Job, // under the mutex, as the rest here
	busy:   bool,
	stop:   bool, // to end once its jobs are done
}

@(private)
copies: struct {
	running: bool,
	folder:  recovery.Folder,
	keep:    bool, // the session ends with unsaved text: copies stay whatever closes

	mutex:   sync.Mutex,
	lanes:   [Copy_Lane]Lane,
	results: [dynamic]Copy_Result,
	stop:    bool, // typo quits: looking ends

	// The UI thread's
	on:       bool,          // the setting, as last seen
	homeless: bool,          // there is no folder for copies: none are made
	failing:  bool,          // the user was told that none can be written
	wake:     time.Tick,     // when a frame comes for a copy
	closing:  [dynamic]Closing_Save,
	offer:    Offer_State,   // unsaved_offer.odin

	// The looker's
	unread:  [dynamic]recovery.Name, // copies that couldn't be read, to be looked at again
}

// A document closed while its save was under way: its copy goes once that lands
@(private = "file")
Closing_Save :: struct {
	save, document: u64,
}

// The purpose of the notice that copies can't be written
Copies_Failing :: struct {}

// The UI thread's time spent on copies and offering them
@(thread_local)
copies_ui: uitime.Share


// --- Starting and stopping ---------------------------------------------------------

// Where copies are kept (temp): %LOCALAPPDATA%\typo\unsaved, which a company's
// roaming profile doesn't take elsewhere, or the system's state folder. With
// another settings file than the user's (TYPO_SETTINGS: a test's), beside that.
// "" if there is no such folder
copies_path :: proc(settings: string) -> string {
	if settings != "" {
		beside, _ := os.join_path({os.dir(settings), COPIES_FOLDER}, context.temp_allocator)
		return beside
	}

	base, err := os.user_state_dir(context.temp_allocator)
	if err != nil || base == "" {
		return ""
	}
	folder, _ := os.join_path({base, "typo", COPIES_FOLDER}, context.temp_allocator)
	return folder
}


// Starts keeping copies in a folder
copies_init :: proc(folder: string) {
	if copies.lanes[.Writer].thread != nil do return

	if folder == "" {
		copies.homeless = true // said once there is something to copy
		return
	}
	copies.running = true
	copies.on = true
	recovery.folder_init(&copies.folder, folder)

	ctx := runtime.default_context()
	ctx.allocator = context.allocator
	copies.lanes[.Writer].thread = thread.create_and_start(copies_writer, ctx)
	copies.lanes[.Looker].thread = thread.create_and_start(copies_looker, ctx)
}


// typo quits, the user having answered for every unsaved file: no copy of those is
// left, whatever ending the rest comes to. All stay when the session ended first
copies_quitting :: proc() {
	for d in all_documents() {
		if !copy_wanted(d) do copy_drop(d)
	}
}


// Whether a document that closes, or typo with it, leaves text to be offered again:
// neither saved nor given up by the user
@(private = "file")
copy_wanted :: proc(d: ^Document) -> bool {
	return copies.keep || document_unsaved(d) && !changes_given_up(d)
}


// Finishes the copies asked for and stops, waiting only so long. Copies the user
// wasn't done with are given back, for the next start
copies_destroy :: proc() {
	if copies.lanes[.Writer].thread == nil do return
	copies.running = false

	offers_destroy()
	sync.atomic_store(&copies.stop, true)
	looked := lane_stop(.Looker, LOOKER_STOP_WAIT)
	written := lane_stop(.Writer, WRITER_STOP_WAIT) // last, as it gives back what is left
	if !looked || !written {
		// Its thread still uses all of this, and ends with the process
		log_text(fmt.tprintf("copies of unsaved text: no answer from %s", copies.folder.path))
		return
	}

	for &lane in copies.lanes {
		thread.destroy(lane.thread)
		for &job in lane.jobs do copy_job_destroy(&job)
		delete(lane.jobs)
	}
	for &r in copies.results do copy_result_destroy(&r)
	delete(copies.results)
	delete(copies.closing)
	delete(copies.unread)
	recovery.folder_destroy(&copies.folder)
	copies = {}
}


// Has a thread end once its jobs are done. False if it hasn't after a while
@(private = "file")
lane_stop :: proc(lane: Copy_Lane, wait: time.Duration) -> bool {
	l := &copies.lanes[lane]
	if sync.guard(&copies.mutex) {
		l.stop = true
	}
	sync.cond_broadcast(&l.cond)
	return thread_ended(l.thread, wait)
}


// --- Per frame ---------------------------------------------------------------------

// Takes what the threads did, has the copies due made and those of documents
// with nothing unsaved deleted
copies_frame :: proc() {
	if copies.homeless do copies_say_homeless()
	if !copies.running do return
	uitime.timed(&copies_ui)

	copies_take()
	offers_frame()

	// Turned off: this window's go
	wanted := g.settings.keep_unsaved
	turned_off := copies.on && !wanted
	copies.on = wanted

	now := time.tick_now()
	next: time.Tick
	for d in all_documents() {
		if turned_off || !document_unsaved(d) {
			copy_drop(d)
			continue
		}
		if !wanted do continue

		due := copy_step(d, now)
		if due != {} && (next == {} || time.tick_diff(due, next) > 0) {
			next = due
		}
	}
	copies_wake_at(next, now)
}


// Says that nothing is copied for want of a folder, once a file has unsaved changes
@(private = "file")
copies_say_homeless :: proc() {
	if copies.failing || !g.settings.keep_unsaved {
		return
	}
	for d in all_documents() {
		if !document_unsaved(d) do continue

		copies_say_failing("this computer has no folder for them")
		return
	}
}


// Tells the user, once until copies can be written again
@(private = "file")
copies_say_failing :: proc(why: string) {
	if copies.failing do return
	copies.failing = true

	message := fmt.tprintf(
		"Unsaved changes can't be copied: %s.\n\n%s",
		why,
		"Until they can, a crash loses what you haven't saved.",
	)
	dialog_show(
		"Unsaved changes aren't copied",
		message,
		.Alert,
		{{"OK", .Primary}},
		focus = 0,
		cancel = 0,
		purpose = Copies_Failing{},
	)
}


// Whether closing the document would lose text
@(private)
document_unsaved :: proc(d: ^Document) -> bool {
	return d.status == .Text && (buffer.is_modified(&d.text) || d.disk.missing)
}


// Whether its file isn't on disk: never saved yet, or deleted
@(private)
document_gone :: proc(d: ^Document) -> bool {
	return d.new_file || d.disk.missing
}


// Has a document's copy made if it is due. Returns when it will be, {} when
// there is nothing to wait for
@(private = "file")
copy_step :: proc(d: ^Document, now: time.Tick) -> (due: time.Tick) {
	c := &d.copy
	is := copied_of(d)
	if is == c.copied && c.kept && !c.failed {
		c.since = {}
		return
	}
	if buffer.length(&d.text) > recovery.TEXT_MAX do return

	if is != c.seen || c.since == {} {
		c.seen = is
		c.edited = now
		if c.since == {} do c.since = now
	}
	if c.writing do return // a frame comes as it lands

	// After a rest, or long enough into steady typing
	due = time.tick_add(c.edited, COPY_REST)
	latest := time.tick_add(c.since, COPY_EVERY)
	if time.tick_diff(latest, due) > 0 do due = latest

	// But not too soon after the last
	if c.asked != {} {
		pace := c.failed ? COPY_RETRY : copy_pace(buffer.length(&d.text))
		soonest := time.tick_add(c.asked, pace)
		if time.tick_diff(due, soonest) > 0 do due = soonest
	}
	if time.tick_diff(now, due) > 0 do return due

	copy_write(d)
	return {}
}


// The least time between two copies of a text this long
copy_pace :: proc(length: int) -> time.Duration {
	return time.Duration(f64(length) / COPY_BYTES_A_SECOND * f64(time.Second))
}


@(private = "file")
copied_of :: proc(d: ^Document) -> Copied {
	return {version = d.text.version, disk = disk_seen(d), moves = d.copy.moves}
}


// Hands a snapshot of the document to the writer
@(private = "file")
copy_write :: proc(d: ^Document) {
	c := &d.copy
	if c.document == 0 do c.document = recovery.new_document(&copies.folder)

	c.copied = copied_of(d)
	c.kept, c.writing, c.failed = true, true, false
	c.since = {}
	c.asked = time.tick_now()

	job := Copy_Write {
		document = c.document,
		text     = buffer.snapshot(&d.text),
		facts    = {
			path  = strings.clone(d.file),
			root  = strings.clone(g.project.keeps ? g.project.root : ""),
			gone  = c.copied.disk.gone,
			bom   = d.bom,
			hash  = c.copied.disk.hash,
			size  = c.copied.disk.stamp.size,
			mtime = c.copied.disk.stamp.mtime,
			time  = time.to_unix_nanoseconds(time.now()),
		},
	}
	copies_post(.Writer, job)
}


// Deletes a document's copies, if it has any
@(private)
copy_drop :: proc(d: ^Document) {
	c := &d.copy
	if !c.kept do return

	copies_post(.Writer, Copy_Drop{c.document})
	c^ = {document = c.document, moves = c.moves, looked = c.looked}
}


// A document closes: its copies go, or once its save under way landed, unless it
// has unsaved text nobody asked the user about
copy_closing :: proc(d: ^Document) {
	if !copies.running || copies.keep || !d.copy.kept {
		return
	}

	// What a save under way writes: a text still searched for spaces to trim is
	// written as it is now
	saving := d.save.id != 0
	written := saving && (d.save.trimming || buffer.is_being_saved(&d.text))
	switch {
	case copy_wanted(d) && !written:
		log_text(fmt.tprintf("%s closed with unsaved text: its copy is kept", d.file))
	case saving:
		append(&copies.closing, Closing_Save{d.save.id, d.copy.document})
	case:
		copy_drop(d)
	}
}


// The save of a document closed meanwhile landed: its copy goes, or stays for
// the next start if the text couldn't be saved
copy_save_landed :: proc(save: u64, ok: bool) {
	for c, i in copies.closing {
		if c.save != save do continue

		if ok do copies_post(.Writer, Copy_Drop{c.document})
		unordered_remove(&copies.closing, i)
		return
	}
}


// Copies every document whose last copy isn't of its text as it is, at once:
// the session may end any moment
copies_now :: proc() {
	if !copies.running || !g.settings.keep_unsaved {
		return
	}
	for d in all_documents() {
		copied := d.copy.kept && !d.copy.failed && d.copy.copied == copied_of(d)
		if copied || !document_unsaved(d) || buffer.length(&d.text) > recovery.TEXT_MAX {
			continue
		}
		copy_write(d)
	}
}


// The session ends with whatever is unsaved: its copies are made, and stay
copies_session_ends :: proc() {
	copies.keep = true
	copies_now()
}


// Whether copies are still to be written
copies_writing :: proc() -> bool {
	return copies_busy(.Writer)
}


@(private)
copies_busy :: proc(lane: Copy_Lane) -> bool {
	if !copies.running do return false

	sync.guard(&copies.mutex)
	return copies.lanes[lane].busy || len(copies.lanes[lane].jobs) > 0
}


// A frame comes when the next copy is due, even if the loop is idle by then
@(private = "file")
copies_wake_at :: proc(due, now: time.Tick) {
	if due == {} do return

	// One comes by then already
	waiting := copies.wake != {} && time.tick_diff(now, copies.wake) > 0
	if waiting && time.tick_diff(copies.wake, due) >= 0 {
		return
	}
	copies.wake = due
	wake_after(u32(time.duration_milliseconds(time.tick_diff(now, due))) + 1)
}


// --- Jobs and results --------------------------------------------------------------

// Queues a job for a thread (taking it)
@(private)
copies_post :: proc(lane: Copy_Lane, job: Copy_Job) {
	if !copies.running {
		job := job
		copy_job_destroy(&job)
		return
	}
	if sync.guard(&copies.mutex) {
		append(&copies.lanes[lane].jobs, job)
	}
	sync.cond_signal(&copies.lanes[lane].cond)
}


// Applies the threads' results
@(private = "file")
copies_take :: proc() {
	results: []Copy_Result
	if sync.guard(&copies.mutex) {
		if len(copies.results) == 0 do return

		results = make([]Copy_Result, len(copies.results), context.temp_allocator)
		copy(results, copies.results[:])
		clear(&copies.results)
	}

	for &r in results {
		switch &r in r {
		case Copy_Written:    copy_written(r)
		case Copies_Found:    copies_found(&r)
		case Copies_Compared: copies_compared(&r)
		}
		copy_result_destroy(&r)
	}
}


@(private = "file")
copy_written :: proc(r: Copy_Written) {
	for d in all_documents() {
		if d.copy.document != r.document || !d.copy.writing {
			continue
		}
		d.copy.writing = false
		if r.problem == "" {
			d.copy.failures = 0
			break
		}

		d.copy.failed = true
		d.copy.failures += 1
		log_text(fmt.tprintf("the unsaved text of %s isn't kept: %s", d.file, r.problem))
		if d.copy.failures >= FAILURES_TOLD {
			copies_say_failing(fmt.tprintf("in %s, %s", copies.folder.path, r.problem))
		}
		return
	}
	if r.problem != "" do return

	// One was written: a failure from here on is said again, unless another
	// document's still fails
	for d in all_documents() {
		if d.copy.failures > 0 do return
	}
	copies.failing = false
}


@(private = "file")
copy_job_destroy :: proc(job: ^Copy_Job) {
	switch &job in job {
	case Copy_Write:
		delete(job.facts.path)
		delete(job.facts.root)
		buffer.snapshot_release(&job.text)
	case Copies_Look:      copies_look_destroy(&job)
	case Copies_Compare:   buffer.snapshot_release(&job.text)
	case Copies_Settle:    delete(job.documents)
	case Copies_Give_Back: delete(job.documents)
	case Copies_Set_Aside: delete(job.documents)
	case Copies_Tell:      delete(job.names)
	case Copy_Drop, Copy_Adopt:
	}
}


@(private = "file")
copy_result_destroy :: proc(r: ^Copy_Result) {
	switch &r in r {
	case Copy_Written:    delete(r.problem)
	case Copies_Found:    copies_found_destroy(&r)
	case Copies_Compared: copies_compared_destroy(&r)
	}
}


// --- The threads -------------------------------------------------------------------

@(private = "file")
copies_writer :: proc() {
	copies_run(.Writer)
}


@(private = "file")
copies_looker :: proc() {
	copies_run(.Looker)
}


// A thread's jobs in the order asked. All are finished before it ends, but for
// looking for copies and comparing them
@(private = "file")
copies_run :: proc(lane: Copy_Lane) {
	left := false // files to delete or set aside that another program holds
	for {
		job, state := copies_next(lane, left)
		if state == .Stop {
			if lane == .Writer do recovery.give_back_all(&copies.folder)
			return
		}

		if state == .Job {
			when ODIN_TEST do wait_held(lane)
			copy_job_run(&job)
			copy_job_destroy(&job)
		}
		left = recovery.finish_held(&copies.folder)

		if sync.guard(&copies.mutex) {
			copies.lanes[lane].busy = false
		}
		free_all(context.temp_allocator)
	}
}


@(private = "file")
wait_held :: proc(lane: Copy_Lane) {
	for {
		hold := sync.atomic_load(&copies_hold[lane])
		stopped := hold == .Until_Stopped && sync.atomic_load(&copies.stop)
		if hold == .No do return
		if stopped do return
		time.sleep(time.Millisecond)
	}
}


@(private = "file")
Next_Job :: enum {
	Job,
	Idle, // none came, but files are to be deleted or set aside
	Stop,
}


@(private = "file")
copies_next :: proc(lane: Copy_Lane, held: bool) -> (job: Copy_Job, state: Next_Job) {
	l := &copies.lanes[lane]
	sync.guard(&copies.mutex)
	for !l.stop && len(l.jobs) == 0 {
		if !held {
			sync.cond_wait(&l.cond, &copies.mutex)
		} else if !sync.cond_wait_with_timeout(&l.cond, &copies.mutex, COPIES_HELD_RETRY) {
			return nil, .Idle
		}
	}

	for len(l.jobs) > 0 {
		job = l.jobs[0]
		ordered_remove(&l.jobs, 0)
		if l.stop && can_be_left(job) {
			copy_job_destroy(&job)
			continue
		}
		l.busy = true
		return job, .Job
	}
	return nil, .Stop
}


// Whether a job is for the user to look at only: not begun as typo quits
@(private = "file")
can_be_left :: proc(job: Copy_Job) -> bool {
	#partial switch _ in job {
	case Copies_Look, Copies_Compare: return true
	}
	return false
}


@(private = "file")
copy_job_run :: proc(job: ^Copy_Job) {
	f := &copies.folder
	switch &job in job {
	case Copy_Write:
		parts := make([][]u8, len(job.text.spans), context.temp_allocator)
		for span, i in job.text.spans do parts[i] = span.text
		problem := recovery.put(f, job.document, job.facts, parts)
		copies_hand_over(Copy_Written{job.document, strings.clone(problem)})

	case Copy_Drop:        recovery.drop(f, job.document)
	case Copy_Adopt:       recovery.adopt(f, job.document, job.taken)
	case Copies_Look:      copies_look(&job)
	case Copies_Compare:   copies_compare(&job)
	case Copies_Settle:
		for document in job.documents do recovery.count_tries(f, document, 0)
	case Copies_Give_Back:
		for document in job.documents do recovery.give_back(f, document, job.told)
	case Copies_Set_Aside:
		for document in job.documents do recovery.set_aside(f, document, told = true)
	case Copies_Tell:
		for name in job.names do recovery.tell(f, name)
	}
}


// Hands a result to the UI thread (taking it)
@(private)
copies_hand_over :: proc(r: Copy_Result) {
	if sync.guard(&copies.mutex) {
		append(&copies.results, r)
	}
	wake_main_loop(nil)
}
