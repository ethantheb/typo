package editor

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import sdl "../vendor/sdl3"
import "listing"
import "process"
import "savefile"

// The settings files and the projects' state are read and written on one
// thread, the config thread, in the order asked, so a read after a write sees
// it; a write still waiting is replaced by a newer one to the same file, and
// a settings file's edits still waiting are joined by newer ones.
// Finished results wait for the UI thread (config_frame). A timer on SDL's
// timer thread looks at the watched files' write times (the user's
// settings.toml, the project's .typo/settings.toml) and has a file read again
// when it changed, but not after the thread's own writes, so an idle editor
// isn't woken just to look. A read that typo's own write to the file overtook
// is dropped, and the file read again once that write is done: what was read
// may hold another program's change that typo doesn't have.
//
// A settings file that couldn't be read is read again, each time after a
// longer wait (`retry_wait`). An edit that couldn't read or write its file
// (another program holds it) is kept and tried again the same way, holding
// the file meanwhile, and at once when another change joins it.
//
// Without the thread (unit tests that don't start it) a job runs at once on
// the calling thread, which applies its result; a kept edit isn't tried again


CONFIG_POLL_MS :: 500

// The longest wait before a file that couldn't be read, or an edit that
// couldn't read or write its file, is tried again
CONFIG_RETRY_MAX :: 16 * time.Second

// The files whose changes on disk are read again
Watched_File :: enum {
	User_Settings,
	Project_Settings,
}

// Writes a file in place of the one there (a temp file, then a rename)
Config_Write :: struct {
	path:     string, // owned
	text:     string, // owned
	watched:  Maybe(Watched_File), // its new write time isn't a change
	typo_dir: bool,   // in a project's .typo folder: made, with its .gitignore, if missing
	open:     bool,   // opened in an editor once written
}

// Edits a settings file in place: the keys a change in typo set or removed,
// made in the file's text as it is when the job runs (settings_file.odin)
Config_Edit :: struct {
	path:    string,              // owned
	edits:   [dynamic]File_Entry, // owned
	scope:   Settings_Scope,      // the user's file, or a project's (in its .typo folder)
	writes:  u64,                 // the file's Watch.writes once asked
	open:    bool,                // opened in an editor once written (made if there is none)
	tries:   int,                 // tries that couldn't read or write the file
	counted: bool,                // in its Watch.writing: not while kept for a file not watched
}

// Reads a watched settings file
Config_Read :: struct {
	file:   Watched_File,
	path:   string, // owned
	writes: u64,    // the file's Watch.writes when asked: a write since makes it stale
}

// Reads a project's settings and its last state
Config_Read_Project :: struct {
	root:       string, // owned
	serial:     u64,
	state_path: string, // owned; the state.json marked while restoring it, or ""
}

// The session being restored was: its mark goes (restore_mark.odin)
Config_Restored :: struct {}

Config_Job :: union {
	Config_Write,
	Config_Edit,
	Config_Read,
	Config_Read_Project,
	Config_State,
	Config_State_Read,
	Config_Restored,
}

Settings_Read :: struct {
	file:   Watched_File,
	path:   string, // owned
	writes: u64,
	loaded: Loaded_Settings,
}

// A project's files, read
Project_Read :: struct {
	root:           string,         // owned
	real_root:      string,         // owned; where it leads (resolved_path)
	serial:         u64,
	settings:       Loaded_Settings,
	settings_mtime: time.Time,      // its settings file's write time as read
	session:        Maybe(Session), // in `arena`; none without a readable session.json
	arena:          ^virtual.Arena, // owned
	has_dir:        bool,           // it has a .typo folder
	marked:         bool,           // state.json is marked until it is restored
	skipped:        bool,           // restoring it ended typo each time: it wasn't read
	session_held:   bool,           // it can't be read, nor kept aside: not to be written over
}

Config_Written :: struct {
	path:     string, // owned
	ok:       bool,
	typo_dir: bool, // it went in a project's .typo folder
	open:     bool,
}

// A settings file edited, or not (ok false)
Config_Edited :: struct {
	using written: Config_Written,
	scope:         Settings_Scope,
	writes:        u64,
	unreadable:    bool,   // it doesn't parse: it wasn't edited, and the edit was dropped
	pending:       bool,   // it couldn't be read or written: the edit is tried again
	refused:       string, // owned: edits that couldn't be made in it, and why
	problems:      string, // owned: its settings' problems as edited, or why it wasn't
}

Config_Result :: union {
	Settings_Read,
	Project_Read,
	Config_Written,
	Config_Edited,
}

@(private = "file")
Watch :: struct {
	path:    string,    // owned; "" while not watched
	mtime:   time.Time, // as last read, written or seen
	writing: int,       // writes to it waiting, under way or kept: its time isn't looked at
	writes:  u64,       // writes to it asked for, ever
	fails:   int,       // reads of it that failed in a row
	read_at: time.Tick, // after a failed read: not read again before
}

// An edit kept to be tried again, and when
@(private = "file")
Retry :: struct {
	edit: Config_Edit,
	at:   time.Tick,
}

@(private = "file")
config: struct {
	running:   bool, // UI thread only; stays on while its thread couldn't be ended
	worker:    ^thread.Thread,
	timer:     sdl.TimerID,
	allocator: runtime.Allocator, // the app's: the timer's jobs are freed with it

	// Shared, under the mutex
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	stop:     bool,
	jobs:     [dynamic]Config_Job, // waiting
	working:  bool,                // one is under way
	results:  [dynamic]Config_Result,
	watched:  [Watched_File]Watch,
	retrying: [dynamic]Retry, // at most one per file, as edits join it
}


// --- UI thread ---------------------------------------------------------------------

// Starts the config thread and the watch timer, which run until config_destroy
config_init :: proc() {
	if config.running do return
	config.running = true

	ctx := runtime.default_context()
	ctx.allocator = context.allocator
	config.allocator = context.allocator
	config.worker = thread.create_and_start(config_proc, ctx)
	config.timer = sdl.AddTimer(CONFIG_POLL_MS, watch_callback, nil)
}


// Quitting waits this long for the last settings to be written: their folder can be
// on a computer that went away
@(private = "file")
CONFIG_STOP_WAIT :: 3 * time.Second

// Tests: has the thread wait before its next job, as in a call that doesn't return
@(private)
config_hold: bool


// Stops the timer and the thread, once every job asked for is done, waiting only so
// long; edits kept to be tried again get a last try
config_destroy :: proc() {
	if config.running {
		_ = sdl.RemoveTimer(config.timer)
		if sync.guard(&config.mutex) {
			for r in config.retrying do append(&config.jobs, r.edit)
			clear(&config.retrying)
			config.stop = true
		}
		sync.cond_signal(&config.cond)
		if !thread_ended(config.worker, CONFIG_STOP_WAIT) {
			// It still uses all of this, and ends with the process
			log_text("the last settings weren't written: no answer from their folder")
			return
		}
		thread.destroy(config.worker)
	} else {
		restore_end()
		state_file_finish()
	}

	for &job in config.jobs do job_destroy(&job)
	delete(config.jobs)
	for &r in config.retrying {
		job := Config_Job(r.edit)
		job_destroy(&job)
	}
	delete(config.retrying)
	for &r in config.results do config_result_destroy(&r)
	delete(config.results)
	for w in config.watched do delete(w.path)
	config = {}
}


// Queues a job (taking it); without the thread it runs at once and its result
// applies. A write replaces one to the same file still waiting; an edit joins
// one waiting
config_post :: proc(job: Config_Job) {
	job := job
	switch &x in job {
	case Config_Write:
		note_write(x.watched)
	case Config_Edit:
		x.writes = note_write(scope_file(x.scope))
		x.counted = true
	case Config_Read, Config_Read_Project, Config_State, Config_State_Read, Config_Restored:
	}

	if !config.running {
		result := run_job(&job)
		config_apply(&result)
		return
	}

	if sync.guard(&config.mutex) {
		replaced := false
		#partial switch x in job {
		case Config_Write: replaced = replace_waiting_write(x)
		case Config_Edit:  replaced = join_waiting_edit(x)
		}
		if !replaced do append(&config.jobs, job)
	}
	sync.cond_signal(&config.cond)
}


// The watched file a layer's settings file is
scope_file :: proc(scope: Settings_Scope) -> Watched_File {
	return scope == .User ? .User_Settings : .Project_Settings
}


// A write time no file has (one missing has none): a watched file with it is
// read again at the timer's next look, whatever is there
CONFIG_READ_AGAIN :: time.Time{_nsec = 1}


// Watches a settings file for changes made by others, from its write time as
// last read; "" stops watching it
config_watch :: proc(file: Watched_File, path: string, mtime: time.Time) {
	sync.guard(&config.mutex)
	w := &config.watched[file]
	delete(w.path)
	w.path = strings.clone(path)
	w.mtime = mtime
	w.fails = 0

	// An edit kept to be tried again holds the file while it is watched
	for &r in config.retrying {
		e := &r.edit
		if scope_file(e.scope) != file do continue

		mine := e.path == path
		if mine != e.counted {
			w.writing += mine ? 1 : -1
			e.counted = mine
		}
	}
}


// A watched file's write time as last read or written; CONFIG_READ_AGAIN for
// one the timer reads again at its next look
config_watched_time :: proc(file: Watched_File) -> time.Time {
	sync.guard(&config.mutex)
	return config.watched[file].mtime
}


// Writes to a watched file waiting, under way or kept to be tried again
config_writing :: proc(file: Watched_File) -> int {
	sync.guard(&config.mutex)
	return config.watched[file].writing
}


// Whether jobs wait or one is under way (edits kept to be tried again don't
// count)
config_busy :: proc() -> bool {
	sync.guard(&config.mutex)
	return config.working || len(config.jobs) > 0
}


// Reads of a watched file that failed in a row
config_read_failures :: proc(file: Watched_File) -> int {
	sync.guard(&config.mutex)
	return config.watched[file].fails
}


// Takes the results handed over since the last call (the caller owns them),
// in the temp allocator
config_take :: proc() -> []Config_Result {
	sync.guard(&config.mutex)
	results := make([]Config_Result, len(config.results), context.temp_allocator)
	copy(results, config.results[:])
	clear(&config.results)
	return results
}


// Per frame: applies what the config thread read and wrote
config_frame :: proc() {
	for &r in config_take() do config_apply(&r)
}


// Applies a result (taking it): a settings file read again, a project's files
// read, a file written
@(private = "file")
config_apply :: proc(r: ^Config_Result) {
	switch &x in r {
	case Settings_Read:
		if current(x.file, x.path, x.writes) {
			settings_file_read(x.file, &x.loaded)
		} else {
			read_again(x.file, x.path)
		}
	case Project_Read:
		if !project_read(&x) {
			read_again(.Project_Settings, project_file(x.root, PROJECT_SETTINGS))
		}
	case Config_Written:
		project_written(x)
	case Config_Edited:
		project_written(x.written)
		if current(scope_file(x.scope), x.path, x.writes) {
			settings_file_edited(&x)
		}
	}
	config_result_destroy(r)
}


config_result_destroy :: proc(r: ^Config_Result) {
	switch &x in r {
	case Settings_Read:
		delete(x.path)
		loaded_settings_destroy(&x.loaded)
	case Project_Read:
		delete(x.root)
		delete(x.real_root)
		loaded_settings_destroy(&x.settings)
		if x.arena != nil {
			virtual.arena_destroy(x.arena)
			free(x.arena)
		}
	case Config_Written:
		delete(x.path)
	case Config_Edited:
		delete(x.path)
		delete(x.refused)
		delete(x.problems)
	}
	r^ = nil
}


// Whether a read of a watched file still holds: the file is still watched as
// `path` (not a project left since), and typo hasn't asked to write it since
// (its write replaces what was read)
@(private = "file")
current :: proc(file: Watched_File, path: string, writes: u64) -> bool {
	sync.guard(&config.mutex)
	w := config.watched[file]
	return w.path == path && w.writes == writes
}


// A read of a watched file was dropped, as typo asked to write it since: it is
// read again once that write is done, as what was read may hold another
// program's change that typo doesn't have
@(private = "file")
read_again :: proc(file: Watched_File, path: string) {
	sync.guard(&config.mutex)
	w := &config.watched[file]
	if w.path == path do w.mtime = CONFIG_READ_AGAIN
}


// A write to a watched file was asked for: the writes to it asked for, ever
@(private = "file")
note_write :: proc(file: Maybe(Watched_File)) -> u64 {
	f, ok := file.?
	if !ok do return 0

	sync.guard(&config.mutex)
	config.watched[f].writing += 1
	config.watched[f].writes += 1
	return config.watched[f].writes
}


// Puts a write's text in place of a waiting write's to the same file (taking
// the new write); false if none waits. Under the mutex
@(private = "file")
replace_waiting_write :: proc(new_write: Config_Write) -> bool {
	for &waiting in config.jobs {
		w, is_write := &waiting.(Config_Write)
		if !is_write || w.path != new_write.path || w.typo_dir != new_write.typo_dir {
			continue
		}

		delete(w.text)
		w.text = new_write.text
		w.open ||= new_write.open
		delete(new_write.path)

		// Counted once, for the waiting one
		if file, watched := new_write.watched.?; watched {
			config.watched[file].writing -= 1
		}
		return true
	}
	return false
}


// Adds an edit's changes to a waiting edit of the same file, after its own
// (taking the new edit); false if none waits. One kept to be tried again is
// tried at once, the new changes with it. Under the mutex
@(private = "file")
join_waiting_edit :: proc(new_edit: Config_Edit) -> bool {
	for &waiting in config.jobs {
		w, is_edit := &waiting.(Config_Edit)
		if is_edit && same_file(w^, new_edit) {
			join_edit(w, new_edit)
			return true
		}
	}

	for r, i in config.retrying {
		if !same_file(r.edit, new_edit) do continue

		kept := r.edit
		ordered_remove(&config.retrying, i)
		join_edit(&kept, new_edit)
		append(&config.jobs, kept)
		return true
	}
	return false
}


// Adds a newer edit's changes to an edit's, after its own (taking the newer).
// Under the mutex
@(private = "file")
join_edit :: proc(e: ^Config_Edit, newer: Config_Edit) {
	append(&e.edits, ..newer.edits[:])
	delete(newer.edits)
	delete(newer.path)
	e.writes = newer.writes
	e.open ||= newer.open

	// Counted once, for the one that stays
	if e.counted && newer.counted {
		config.watched[scope_file(e.scope)].writing -= 1
	}
	e.counted ||= newer.counted
}


@(private = "file")
same_file :: proc(a, b: Config_Edit) -> bool {
	return a.path == b.path && a.scope == b.scope
}


@(private = "file")
job_destroy :: proc(job: ^Config_Job) {
	switch &x in job {
	case Config_Write:
		delete(x.path)
		delete(x.text)
	case Config_Edit:
		delete(x.path)
		file_entries_delete(x.edits)
	case Config_Read:
		delete(x.path)
	case Config_Read_Project:
		delete(x.root)
		delete(x.state_path)
	case Config_State:
		delete(x.path)
		state_changes_delete(x.changes)
	case Config_State_Read:
		delete(x.path)
		delete(x.text)
	case Config_Restored:
	}
	job^ = nil
}


// --- Config thread -----------------------------------------------------------------

@(private = "file")
config_proc :: proc() {
	for {
		job, ok := next_job()
		if !ok {
			// Quitting: a session still being restored didn't end typo
			restore_end()
			state_file_finish()
			return
		}

		when ODIN_TEST {
			for sync.atomic_load(&config_hold) do time.sleep(time.Millisecond)
		}
		result := run_job(&job)
		if sync.guard(&config.mutex) {
			if result != nil do append(&config.results, result)
			config.working = false
		}
		if result != nil do wake_main_loop(nil)
		free_all(context.temp_allocator)
	}
}


// Waits for a job; false once stopping with none left
@(private = "file")
next_job :: proc() -> (job: Config_Job, ok: bool) {
	sync.guard(&config.mutex)
	for !config.stop && len(config.jobs) == 0 {
		sync.cond_wait(&config.cond, &config.mutex)
	}
	if len(config.jobs) == 0 do return

	job = config.jobs[0]
	ordered_remove(&config.jobs, 0)
	config.working = true
	return job, true
}


// Does a job (taking it)
@(private = "file")
run_job :: proc(job: ^Config_Job) -> (result: Config_Result) {
	defer job_destroy(job)

	switch &x in job {
	case Config_Write:
		result = write_config(x)

	case Config_Edit:
		edited, outcome := edit_config(x)
		result = edited
		if edit_done(&x, outcome) do job^ = nil // kept to be tried again

	case Config_Read:
		mtime, err := os.last_write_time_by_name(x.path)
		if err != nil do mtime = {}
		loaded := settings_read_file(x.path, x.file == .User_Settings ? .User : .Project)
		read_done(x.file, x.path, mtime, loaded.unread)
		result = Settings_Read{x.file, strings.clone(x.path), x.writes, loaded}

	case Config_Read_Project:
		result = read_project(x.root, x.serial, x.state_path)

	case Config_State:
		path := strings.clone(x.path)
		result = Config_Written{path = path, ok = state_change_file(&x)}

	case Config_State_Read:
		state_hold(x.path, x.text)

	case Config_Restored:
		restore_end()
	}
	return
}


// Writes a file; one in a project's .typo folder makes the folder first if
// there is none, with a .gitignore keeping the personal state out of git
@(private = "file")
write_config :: proc(job: Config_Write) -> Config_Written {
	if job.typo_dir do make_typo_dir(job.path)
	mtime, ok := write_file_atomic(job.path, job.text)

	// Its own write isn't a change for the watcher to report
	if file, watched := job.watched.?; watched {
		sync.guard(&config.mutex)
		w := &config.watched[file]
		if ok && w.path == job.path {
			w.mtime = mtime
		}
		w.writing -= 1
	}

	return {path = strings.clone(job.path), ok = ok, typo_dir = job.typo_dir, open = job.open}
}


// A project's .typo folder, for a file in it: made if missing, with a
// .gitignore keeping the personal state out of git
@(private = "file")
make_typo_dir :: proc(path: string) {
	dir := filepath.dir(path)
	if os.is_dir(dir) do return

	_ = os.make_directory_all(dir)
	ignore := filepath.join({dir, ".gitignore"}, context.temp_allocator) or_else ""
	_ = os.write_entire_file(ignore, transmute([]u8)string(TYPO_GITIGNORE))
}


// What a new .typo folder's .gitignore says: the personal state (and a copy
// of it kept aside) stays out, the settings are shared
TYPO_GITIGNORE :: "session.json*\n"


// Tries at reading a file another program holds locked, and the wait between
// them
FILE_READ_TRIES :: 5
FILE_READ_WAIT  :: 50 * time.Millisecond

// How long opening a project waits for another typo's save of its session (a
// test waits less)
SESSION_SAVE_WAIT :: 15 * time.Second

@(private)
session_save_wait := SESSION_SAVE_WAIT


// Reads a file, waiting a moment for another program that holds it
read_file_waiting :: proc(
	path: string,
	allocator := context.allocator,
) -> (
	data: []u8,
	err: Read_Error,
) {
	for _ in 0 ..< FILE_READ_TRIES {
		data, err = read_file_shared(path, allocator)
		if err != .Busy do return
		time.sleep(FILE_READ_WAIT)
	}
	return
}


// What an edit of a settings file did, for its watch
@(private = "file")
Edit_Outcome :: struct {
	before:  time.Time, // the file's write time before
	mtime:   time.Time, // as written
	written: bool,
	failed:  bool, // it couldn't be read or written: the edit is tried again
	refused: bool, // edits that couldn't be made in it were left out
}


// Edits a settings file in place (settings_file.odin): its text as it is now,
// with the edits made, written if that changed it. One that doesn't parse
// isn't touched and the edit is dropped; one that couldn't be read or written
// keeps the edit to be tried again (edit_done). Edits that can't be made in
// it are left out, the others made.
//
// Two outside writes can still be lost: one landing between this read and the
// rename of the new text into place (this write replaces it), and one between
// that rename and the look at the file's time after it (taken for this write,
// so it isn't read in). Both are a few milliseconds wide
@(private = "file")
edit_config :: proc(job: Config_Edit) -> (r: Config_Edited, o: Edit_Outcome) {
	r.path = strings.clone(job.path)
	r.typo_dir = job.scope == .Project
	r.open = job.open
	r.scope = job.scope
	r.writes = job.writes

	before, stat_err := os.last_write_time_by_name(job.path)
	if stat_err == nil do o.before = before

	// Its text now
	data, read_err := read_file_waiting(job.path, context.temp_allocator)
	missing := read_err == .Missing
	if read_err != .None && !missing {
		o.failed = true
		r.pending = true
		r.problems = fmt.aprintf("could not read %s: changes are saved once it can be", job.path)
		return
	}

	text := string(data)
	edited := settings_edit_text(text, job.edits[:], job.scope)
	r.problems = edited.problems
	r.refused = edited.refused
	o.refused = edited.refused != ""
	if !edited.ok {
		r.unreadable = true
		return
	}

	// Written if that changed it, or to be opened (as it is, when it is there)
	out := edited.text
	if out == text && !(missing && job.open) {
		r.ok = !missing
		return
	}
	if r.typo_dir do make_typo_dir(job.path)
	o.mtime, r.ok = write_file_atomic(job.path, out)
	o.written = r.ok
	if !r.ok {
		o.failed = true
		r.pending = true
		delete(r.problems)
		r.problems = fmt.aprintf("could not write %s: changes are saved once it can be", job.path)
	}
	return
}


// After an edit of a settings file: its own write isn't a change for the
// watcher to report, unless the file changed since typo last saw it. One
// with edits left out, or that needed more than one try, has the file read
// again, so what typo has is what it says. One that couldn't read or write
// the file is kept to be tried again (true), unless typo is stopping
@(private = "file")
edit_done :: proc(job: ^Config_Edit, o: Edit_Outcome) -> (kept: bool) {
	sync.guard(&config.mutex)
	w := &config.watched[scope_file(job.scope)]
	watched := w.path == job.path

	// Kept, holding the file only while it is watched
	if o.failed && !config.stop {
		if job.counted && !watched {
			w.writing -= 1
			job.counted = false
		}
		job.tries += 1
		keep_edit(job^)
		return true
	}

	if watched {
		ours_only := o.written && w.mtime == o.before
		if ours_only do w.mtime = o.mtime

		read_again := o.refused || job.tries > 0
		if read_again do w.mtime = CONFIG_READ_AGAIN
	}
	if job.counted do w.writing -= 1
	return false
}


// Keeps an edit that couldn't read or write its file, to be tried again
// (taking it). An edit of the same file asked for meanwhile takes its
// changes first, so they land in the order made, and is tried next. Under
// the mutex
@(private = "file")
keep_edit :: proc(job: Config_Edit) {
	for &waiting in config.jobs {
		w, is_edit := &waiting.(Config_Edit)
		if !is_edit || !same_file(w^, job) {
			continue
		}

		edits := job.edits
		append(&edits, ..w.edits[:])
		delete(w.edits)
		w.edits = edits
		w.tries = job.tries
		w.open ||= job.open

		// Counted once, for the one that stays
		if w.counted && job.counted {
			config.watched[scope_file(job.scope)].writing -= 1
		}
		w.counted ||= job.counted
		delete(job.path)
		return
	}

	at := time.tick_add(time.tick_now(), retry_wait(job.tries))
	append(&config.retrying, Retry{job, at})
}


// The wait before a file that couldn't be read, or an edit that couldn't read
// or write its file, is tried again: from the timer's period, doubling with
// each failure in a row, up to CONFIG_RETRY_MAX
@(private)
retry_wait :: proc(failures: int) -> time.Duration {
	wait := CONFIG_POLL_MS * time.Millisecond
	for _ in 1 ..< failures {
		if wait >= CONFIG_RETRY_MAX do break
		wait *= 2
	}
	return min(wait, CONFIG_RETRY_MAX)
}


// Reads a project's .typo/settings.toml and .typo/session.json, and finds
// where its folder leads (its terminals' labels may name it another way)
@(private = "file")
read_project :: proc(root: string, serial: u64, state_path: string) -> (r: Project_Read) {
	r.root = strings.clone(root)
	r.real_root = strings.clone(resolved_path(root))
	r.serial = serial
	r.has_dir = os.is_dir(project_file(root, ""))

	settings_path := project_file(root, PROJECT_SETTINGS)
	mtime, err := os.last_write_time_by_name(settings_path)
	if err == nil do r.settings_mtime = mtime
	r.settings = settings_read_file(settings_path, .Project)
	if r.settings.unread do r.settings_mtime = CONFIG_READ_AGAIN // once watched

	read_project_session(&r, state_path)
	return
}


// Reads a project's session into an arena of its own that goes with the
// result. While it is read and restored state.json is marked, and one whose
// restore ended typo each time is moved aside unread (restore_mark.odin). One
// that can't be read, or not all of it, is kept aside, as the window's own
// state is saved over it
@(private = "file")
read_project_session :: proc(r: ^Project_Read, state_path: string) {
	restore_end() // the last project's
	path := project_file(r.root, PROJECT_SESSION)
	data, err := session_read_saved(path)
	#partial switch err {
	case .Missing:
		return
	case .Too_Large:
		r.session_held = !keep_aside(path, nil, true, "it is longer than any session")
		return
	case .Failed:
		r.session_held = true
		log_text(fmt.tprintf("%s couldn't be read; this window's isn't saved", path))
		return
	}
	if len(strings.trim_space(string(data))) == 0 do return

	r.skipped, r.marked = restore_begin(state_path, r.root)
	if r.skipped {
		r.session_held = !keep_aside(path, data, true, "restoring it ended typo each time")
		return
	}

	r.arena = new(virtual.Arena)
	if virtual.arena_init_growing(r.arena) != nil {
		free(r.arena)
		r.arena = nil
		return
	}

	s, ok := session_parse(data, virtual.arena_allocator(r.arena))
	if !ok {
		r.session_held = !keep_aside(path, data, false, "it can't be read as a session")
		return
	}
	if len(s.unread) > 0 {
		fields := strings.join(s.unread, ", ", context.temp_allocator)
		r.session_held = !keep_aside(path, data, false, fmt.tprintf("can't read its %s", fields))
	}
	session_mark_gone(&s, r.root)
	r.session = s
}


// Reads a session (temp), waiting for a save of it under way: a typo that is
// quitting saves it after its window is gone, and on a synced drive the file
// isn't there, or is held, for a while as it is replaced. One still not there
// after SESSION_SAVE_WAIT counts as unreadable, so this window's state isn't
// written over it
@(private = "file")
session_read_saved :: proc(path: string) -> (data: []u8, err: Bounded_Read) {
	started := time.tick_now()
	for {
		// Looked for before reading, so a save done in between is read
		saving := session_being_saved(path)
		data, err = session_read(path)

		empty := err == .None && len(strings.trim_space(string(data))) == 0
		there := err == .Too_Large || (err == .None && !empty)
		if there || !saving {
			return
		}

		if time.tick_since(started) > session_save_wait || config_stopping() {
			return nil, .Failed
		}
		time.sleep(FILE_READ_WAIT)
	}
}


// Whether another process that still runs is saving the file: a temporary
// file of its save is beside it
@(private = "file")
session_being_saved :: proc(path: string) -> bool {
	folder, name := filepath.split(path)
	entries, _ := listing.list_directory(folder)
	for entry in entries {
		pid, temporary := savefile.temporary_owner(entry.name, name)
		if !temporary || pid == os.get_pid() {
			continue
		}

		if _, running := process.process_running(pid); running {
			return true
		}
	}
	return false
}


@(private = "file")
config_stopping :: proc() -> bool {
	sync.guard(&config.mutex)
	return config.stop
}


// A watched file was read at `mtime`: that isn't a change. One that couldn't
// be read is read again, each time after a longer wait
@(private = "file")
read_done :: proc(file: Watched_File, path: string, mtime: time.Time, failed: bool) {
	sync.guard(&config.mutex)
	w := &config.watched[file]
	if w.path != path do return

	if !failed {
		w.mtime = mtime
		w.fails = 0
		return
	}
	w.mtime = CONFIG_READ_AGAIN
	w.fails += 1
	w.read_at = time.tick_add(time.tick_now(), retry_wait(w.fails))
}


// --- Watch timer -------------------------------------------------------------------

// On SDL's timer thread: has each watched file whose write time changed read
// again, unless typo is writing it, and the kept edits whose wait is over
// tried again. A file deleted, or made, changes too. The times are looked up
// without the lock, which the UI thread takes every frame: a slow disk (a
// network drive) must not hold it up
@(private = "file")
watch_callback :: proc "c" (userdata: rawptr, id: sdl.TimerID, interval: u32) -> u32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	// What to look at: not a file whose last read failed, until its wait is over
	now := time.tick_now()
	paths: [Watched_File]string
	if sync.guard(&config.mutex) {
		if config.stop do return 0
		retry_due(now)

		for w, file in config.watched {
			waiting := w.fails > 0 && time.tick_diff(now, w.read_at) > 0
			if w.path != "" && w.writing == 0 && !waiting {
				paths[file] = strings.clone(w.path, context.temp_allocator)
			}
		}
	}

	mtimes: [Watched_File]time.Time
	for path, file in paths {
		if path == "" do continue

		mtime, err := os.last_write_time_by_name(path)
		mtimes[file] = err == nil ? mtime : {} // {} when gone
	}

	// Read again what changed, if it is still watched and not being written
	sync.guard(&config.mutex)
	for &w, file in config.watched {
		changed := paths[file] != "" && mtimes[file] != w.mtime
		if !changed || w.path != paths[file] || w.writing > 0 {
			continue
		}

		w.mtime = mtimes[file]
		read := Config_Read{file, strings.clone(w.path, config.allocator), w.writes}
		append(&config.jobs, read)
		sync.cond_signal(&config.cond)
	}
	return interval
}


// Queues the kept edits whose wait is over. Under the mutex
@(private = "file")
retry_due :: proc(now: time.Tick) {
	due := false
	for i := 0; i < len(config.retrying); {
		r := config.retrying[i]
		if time.tick_diff(now, r.at) > 0 {
			i += 1
			continue
		}

		append(&config.jobs, r.edit)
		ordered_remove(&config.retrying, i)
		due = true
	}
	if due do sync.cond_signal(&config.cond)
}
