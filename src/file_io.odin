package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import "bom"
import "buffer"
import "longpath"
import "savefile"
import "syntax"
import "textedit"
import "trash"

// Reading files to open and writing files to save, off the UI thread. Loads go
// to a small pool of loader threads sharing one queue, so one huge file doesn't
// hold up the small ones opened after it; writes (saves, patches, deletes) go
// to one writer thread, in the order they were asked for, so two saves of a
// file land in that order.
// Finished results wait for the UI thread (io_take), which wires them up
// (file_load.odin).
//
// Without the threads (unit tests that don't start them) a job runs at once on
// the calling thread, which gets its result back directly


LOAD_THREADS :: 2

// Asks for a file to be read and made into a document
Load_Job :: struct {
	id:        u64,    // the editor's load (Load_State.id)
	path:      string, // owned
	ask_above: i64,    // a larger file is measured but not read; 0 reads any size
}

Load_Status :: enum {
	Text,      // read, and its buffer and highlighter built
	New_File,  // doesn't exist: opens empty, created on first save
	Binary,
	Error,
	Too_Large, // above the job's ask_above: not read
}

// A file read for an editor
Load_Result :: struct {
	id:     u64,
	status: Load_Status,
	size:   i64,
	stamp:  File_Stamp,         // the file's before it was read
	hash:   u64,                // of the bytes read
	bom:    bool,               // they start with a byte order mark, not in `buf`
	buf:    buffer.Buffer,      // Text, New_File: owned, newline index built
	hl:     syntax.Highlighter, // Text, New_File: owned, tree-sitter's first parse done
	indent: Maybe(textedit.Indent), // how the text indents, if any line is indented
	real:   string,             // owned; where the path really leads (resolved_path)
}

// A file's size, known before it is read (for the loading message)
Load_Sized :: struct {
	id:   u64,
	size: i64,
}

// Asks for a snapshot of a buffer to be written to its file
Write_Job :: struct {
	id:        u64,
	path:      string,          // owned; what the watcher knows the file by too
	text:      buffer.Snapshot, // owned
	bom:       bool,            // written after a byte order mark
	make_dirs: bool,            // create the folders it goes in (a new or deleted file)
	seen:      Maybe(Disk_Seen), // written only over this, else refused with a doubt
	renames:   u64,              // Rename_Job.serial of the last rename landed when asked
}

Write_Result :: struct {
	id:         u64,
	path:       string, // owned
	ok:         bool,
	hash:       u64,        // of what was written
	stamp:      File_Stamp, // the file's after the write
	generation: u32,        // the watcher's, told of the write before this was handed over
	problem:    string,     // owned; why it failed
	doubt:      Disk_Doubt, // why it was refused: the file isn't the one in Write_Job.seen
}

// A file on disk as typo last read or wrote it
Disk_Seen :: struct {
	stamp: File_Stamp,
	hash:  u64,
	gone:  bool, // it wasn't there: opened as new, or deleted since
}

// Why a save would go over a file on disk typo hasn't read
Disk_Doubt :: enum {
	None,
	Changed, // its size or time differ, and its bytes, or a version waits for an answer
	There,   // a file opened as new, or deleted, is there now
	Unseen,  // one of those can't be looked at, so it may be
}

// Asks for the spaces and tabs at the ends of a snapshot's lines, which a save
// trims before it writes
Trim_Job :: struct {
	id:   u64,             // the save (Save_State.id)
	text: buffer.Snapshot, // owned
}

Trim_Result :: struct {
	id:      u64,
	version: u64,      // the buffer's when the snapshot was taken
	ranges:  [][2]int, // owned; [lo, hi) of each line's, in order
}

// Asks for bytes [lo, hi) of the text of a file no editor has open (after its
// byte order mark, if it has one) to be replaced with `text` (a diff view
// reverting a hunk), if the file is still as it was read: `size` bytes with
// hash `hash`
Patch_Job :: struct {
	id:     u64,
	path:   string, // owned
	size:   int,
	hash:   u64,
	lo, hi: int,
	text:   []u8, // owned
}

Patch_Result :: struct {
	id:      u64,
	path:    string, // owned
	problem: string, // owned; why it wasn't patched, "" when it was
}

// Asks for a file or folder to be deleted: to the trash, or permanently
Delete_Job :: struct {
	path:      string, // owned
	permanent: bool,
}

Delete_Result :: struct {
	path:    string, // owned
	outcome: trash.Result,
}

// Asks for a file or folder to be renamed: after the writes asked before it,
// so a save on its way can't bring the old name back
Rename_Job :: struct {
	from, to: string, // owned
	serial:   u64,    // set as it is posted
}

Rename_Result :: struct {
	from, to: string, // owned
	serial:   u64,
	problem:  string, // owned; why it wasn't renamed, "" when it was
}

// Asks for a new file or folder at `path`, in `dir`, a folder of the tree, or
// deeper: the folders between are made too
Create_Job :: struct {
	id:     u64,
	opened: u64,    // Workspace.opened
	dir:    string, // owned
	path:   string, // owned
	folder: bool,
}

Create_Result :: struct {
	id:       u64,
	opened:   u64,
	path:     string, // owned
	folder:   bool,
	problem:  string, // owned; why it wasn't made, "" when it was
	listings: []Folder_Listing, // owned; the folders from `dir` to the one it is in
}

// Files whose save an earlier typo ended in the middle of, left as they are
// (savefile.recover)
Recover_Result :: struct {
	told:    string,   // owned; what the user should know, or ""
	records: []string, // owned; kept until they have seen it
}

// The user saw it: the records go
Told_Job :: struct {
	records: []string, // owned
}

IO_Result :: union {
	Load_Result,
	Load_Sized,
	Write_Result,
	Trim_Result,
	Patch_Result,
	Delete_Result,
	Rename_Result,
	Recover_Result,
	Create_Result,
	List_Result,
}

// What the writer thread does, in the order asked
@(private = "file")
Write_Request :: union {
	Write_Job,
	Trim_Job,
	Patch_Job,
	Delete_Job,
	Rename_Job,
	Told_Job,
	Create_Job,
}

@(private = "file")
io: struct {
	running:    bool, // UI thread only
	owner:      int,  // the thread that started them
	loaders:    [LOAD_THREADS]^thread.Thread,
	writer:     ^thread.Thread,
	lister:     ^thread.Thread,
	recoverer:  ^thread.Thread, // once asked for (io_post_recover)
	recovered:  bool,           // it is done with files on this computer

	// Shared, under the mutex
	mutex:      sync.Mutex,
	load_cond:  sync.Cond,
	write_cond: sync.Cond,
	list_cond:  sync.Cond,
	stop:       bool,
	loads:      [dynamic]Load_Job,  // waiting
	loading:    [dynamic]u64,       // loads under way
	cancelled:  [dynamic]u64,           // of those, ones nobody waits for anymore
	writes:     [dynamic]Write_Request, // waiting
	writing:    int,                    // writes waiting or under way
	held:       bool,                   // the writer starts none (io_hold_writes)
	lists:      [dynamic]List_Job,      // folders of the tree waiting to be listed
	listing:    u64,                    // the job's under way: Workspace.opened, or 0
	results:    [dynamic]IO_Result,
}

// A rename the writer was asked for, or made
@(private)
Renaming :: struct {
	from, to: string, // owned
	serial:   u64,
}

// Renames asked for, the last that landed and those on their way (UI thread)
@(private = "file")
renames: struct {
	asked, landed: u64,
	under_way:     [dynamic]Renaming,
}

// The tree whose folders are listed (Workspace.opened); another's are dropped.
// Under the mutex
@(private = "file")
lists_for: u64


// --- UI thread ---------------------------------------------------------------------

// Starts the loader, writer and lister threads, which run until io_destroy
io_init :: proc() {
	if io.running do return
	io.running = true
	io.owner = sync.current_thread_id()

	ctx := runtime.default_context()
	ctx.allocator = context.allocator
	for &t in io.loaders {
		t = thread.create_and_start(loader_proc, ctx)
	}
	io.writer = thread.create_and_start(writer_proc, ctx)
	io.lister = thread.create_and_start(lister_proc, ctx)
}


// Stops the threads: writes are all finished first; loads and folders to list
// not started are dropped, a call one is blocked in cancelled, and saves not
// recovered wait for the next start
io_destroy :: proc() {
	if !io_here() do return

	if sync.guard(&io.mutex) {
		sync.atomic_store(&io.stop, true) // the recoverer reads it as it is
	}
	sync.cond_broadcast(&io.load_cond)
	sync.cond_broadcast(&io.write_cond)
	sync.cond_broadcast(&io.list_cond)
	for t in io.loaders {
		platform_join(t)
		thread.destroy(t)
	}
	platform_join(io.lister)
	thread.destroy(io.lister)
	if io.recoverer != nil {
		platform_join(io.recoverer)
		thread.destroy(io.recoverer)
	}
	thread.join(io.writer)
	thread.destroy(io.writer)

	// What was left
	for job in io.loads do delete(job.path)
	delete(io.loads)
	delete(io.loading)
	delete(io.cancelled)
	for &w in io.writes do write_request_destroy(&w)
	delete(io.writes)
	for job in io.lists do list_job_destroy(job)
	delete(io.lists)
	for r in io.results do io_result_destroy(r)
	delete(io.results)
	for n in renames.under_way do renaming_destroy(n)
	delete(renames.under_way)
	renames.under_way = {}

	io = {}
}


// Whether the threads run for the calling thread. Only the thread that started
// them (the UI thread, or a test's own) posts to them and takes their results;
// any other runs its jobs at once, as without the threads
@(private = "file")
io_here :: proc() -> bool {
	return io.running && io.owner == sync.current_thread_id()
}


// Queues a load (taking the job). Without the threads it runs at once: `done`,
// with its result
io_post_load :: proc(job: Load_Job) -> (r: Load_Result, done: bool) {
	if !io_here() {
		r, _ = load_file(job, report = false)
		delete(job.path)
		return r, true
	}

	if sync.guard(&io.mutex) {
		append(&io.loads, job)
	}
	sync.cond_signal(&io.load_cond)
	return
}


// Nobody waits for the load anymore: a waiting one is dropped, one under way
// stops at its next step and its result is freed
io_cancel_load :: proc(id: u64) {
	if !io_here() do return

	sync.guard(&io.mutex)
	for job, i in io.loads {
		if job.id == id {
			delete(job.path)
			ordered_remove(&io.loads, i)
			return
		}
	}
	if slice.contains(io.loading[:], id) {
		append(&io.cancelled, id)
	}
}


// Queues a job for the writer (taking it), after those asked for before it.
// Without the threads it runs at once: `done`, with its result
@(private = "file")
io_post_request :: proc(request: Write_Request) -> (r: IO_Result, done: bool) {
	if !io_here() {
		request := request
		return run_request(&request), true
	}

	if sync.guard(&io.mutex) {
		append(&io.writes, request)
		io.writing += 1
	}
	sync.cond_signal(&io.write_cond)
	return
}


// Queues a write, as io_post_request
io_post_write :: proc(job: Write_Job) -> (r: Write_Result, done: bool) {
	job := job
	job.renames = renames.landed
	result := io_post_request(job) or_return
	return result.(Write_Result), true
}


// Queues a search for a save's spaces to trim, as io_post_request
io_post_trim :: proc(job: Trim_Job) -> (r: Trim_Result, done: bool) {
	result := io_post_request(job) or_return
	return result.(Trim_Result), true
}


// Queues a patch, as io_post_request
io_post_patch :: proc(job: Patch_Job) -> (r: Patch_Result, done: bool) {
	result := io_post_request(job) or_return
	return result.(Patch_Result), true
}


io_post_delete :: proc(job: Delete_Job) -> (r: Delete_Result, done: bool) {
	result := io_post_request(job) or_return
	return result.(Delete_Result), true
}


// Queues a rename, as io_post_request; it is on its way until io_rename_landed
io_post_rename :: proc(job: Rename_Job) -> (r: Rename_Result, done: bool) {
	job := job
	renames.asked += 1
	job.serial = renames.asked
	from, to := strings.clone(job.from), strings.clone(job.to)
	append(&renames.under_way, Renaming{from, to, job.serial})

	result := io_post_request(job) or_return
	return result.(Rename_Result), true
}


// The renames on their way, in the order asked
@(private)
io_renaming :: proc() -> []Renaming {
	return renames.under_way[:]
}


// A rename's outcome is being applied: saves asked for from here on know the
// file by the name it has
@(private)
io_rename_landed :: proc(serial: u64) {
	renames.landed = serial
	for n, i in renames.under_way {
		if n.serial == serial {
			renaming_destroy(n)
			ordered_remove(&renames.under_way, i)
			break
		}
	}

	// Nothing kept while none is on its way
	if len(renames.under_way) == 0 {
		delete(renames.under_way)
		renames.under_way = {}
	}
}


@(private = "file")
renaming_destroy :: proc(n: Renaming) {
	delete(n.from)
	delete(n.to)
}


io_post_create :: proc(job: Create_Job) -> (r: Create_Result, done: bool) {
	result := io_post_request(job) or_return
	return result.(Create_Result), true
}


// Queues folders for the lister thread (taking the job). Without the threads,
// or when asked for `here`, they are read at once: `done`, with the result
io_post_list :: proc(job: List_Job, here: bool) -> (r: List_Result, done: bool) {
	if here || !io_here() {
		r, _ = list_folders(job)
		return r, true
	}

	if sync.guard(&io.mutex) {
		append(&io.lists, job)
	}
	sync.cond_signal(&io.list_cond)
	return
}


// The tree opened anew: folders asked for before aren't listed anymore, and a call
// the lister is blocked in for one (a drive gone) is cancelled
io_lists_only :: proc(opened: u64) {
	sync.guard(&io.mutex)
	lists_for = opened
	#reverse for job, i in io.lists {
		if job.opened == opened do continue

		list_job_destroy(job)
		ordered_remove(&io.lists, i)
	}
	unblock_lister()
}


// Under the mutex, as past it the lister may be at a folder that is wanted
@(private = "file")
unblock_lister :: proc() {
	if io.listing != 0 && io.listing != lists_for {
		platform_interrupt(io.lister)
	}
}


// Whether a folder of this tree is still to be listed
@(private = "file")
list_wanted :: proc(opened: u64) -> bool {
	sync.guard(&io.mutex)
	return !io.stop && opened == lists_for
}


// Ends the saves an earlier typo left half way, on a thread of its own: a drive
// that doesn't answer holds up no save
io_post_recover :: proc() {
	if !io_here() || io.recoverer != nil {
		return
	}
	ctx := runtime.default_context()
	ctx.allocator = context.allocator
	io.recoverer = thread.create_and_start(recover_proc, ctx)
}


// Whether saves cut short of files on this computer are still being finished
io_recovering :: proc() -> bool {
	if !io_here() || io.recoverer == nil {
		return false
	}
	return !sync.atomic_load(&io.recovered)
}


// The user saw what was told of saves cut short (taking the job)
io_post_told :: proc(job: Told_Job) {
	_, _ = io_post_request(job)
}


// Whether writes are waiting or under way
io_writing :: proc() -> bool {
	if !io_here() do return false

	sync.guard(&io.mutex)
	return io.writing > 0
}


// For tests and the perf suite: the writer starts nothing until let go
io_hold_writes :: proc(held: bool) {
	if sync.guard(&io.mutex) {
		io.held = held
	}
	sync.cond_signal(&io.write_cond)
}


// Whether every load asked for has finished: its result waits, or was taken
io_loads_done :: proc() -> bool {
	sync.guard(&io.mutex)
	return len(io.loads) == 0 && len(io.loading) == 0
}


// Takes the results handed over since the last call (the caller owns them),
// in the temp allocator
io_take :: proc() -> []IO_Result {
	if !io_here() do return nil

	sync.guard(&io.mutex)
	unblock_lister() // it may have been between looking and the call before
	results := slice.clone(io.results[:], context.temp_allocator)
	clear(&io.results)
	return results
}


io_result_destroy :: proc(r: IO_Result) {
	r := r
	switch &r in r {
	case Load_Result:
		load_result_destroy(&r)
	case Load_Sized:
	case Write_Result:
		delete(r.path)
		delete(r.problem)
	case Trim_Result:
		delete(r.ranges)
	case Patch_Result:
		delete(r.path)
		delete(r.problem)
	case Delete_Result:
		delete(r.path)
	case Rename_Result:
		delete(r.from)
		delete(r.to)
		delete(r.problem)
	case Recover_Result:
		delete(r.told)
		delete_paths(r.records)
	case Create_Result:
		delete(r.path)
		delete(r.problem)
		for l in r.listings do folder_listing_destroy(l)
		delete(r.listings)
	case List_Result:
		list_result_destroy(r)
	}
}


load_result_destroy :: proc(r: ^Load_Result) {
	if r.status == .Text || r.status == .New_File {
		syntax.highlighter_close(&r.hl)
		buffer.buffer_destroy(&r.buf)
	}
	delete(r.real)
	r^ = {}
}


// --- Loader threads ----------------------------------------------------------------

@(private = "file")
loader_proc :: proc() {
	for {
		job, ok := next_load()
		if !ok do return

		r, done := load_file(job, report = true)
		finish_load(job.id, r, done)
		delete(job.path)
		free_all(context.temp_allocator)
	}
}


// Waits for a load to do; false once stopping
@(private = "file")
next_load :: proc() -> (job: Load_Job, ok: bool) {
	sync.guard(&io.mutex)
	for !io.stop && len(io.loads) == 0 {
		sync.cond_wait(&io.load_cond, &io.mutex)
	}
	if io.stop do return

	job = io.loads[0]
	ordered_remove(&io.loads, 0)
	append(&io.loading, job.id)
	return job, true
}


// Hands the result over, unless the load was cancelled meanwhile
@(private = "file")
finish_load :: proc(id: u64, r: Load_Result, done: bool) {
	r := r
	cancelled := false

	if sync.guard(&io.mutex) {
		remove_id(&io.loading, id)
		cancelled = remove_id(&io.cancelled, id)
		if done && !cancelled {
			append(&io.results, r)
		}
	}

	if !done do return

	if cancelled {
		load_result_destroy(&r)
	} else {
		wake_main_loop(nil)
	}
}


@(private = "file")
load_cancelled :: proc(id: u64) -> bool {
	sync.guard(&io.mutex)
	return slice.contains(io.cancelled[:], id)
}


@(private = "file")
remove_id :: proc(ids: ^[dynamic]u64, id: u64) -> bool {
	i, found := slice.linear_search(ids[:], id)
	if found do unordered_remove(ids, i)
	return found
}


// Reads a file and makes its document: the buffer with its newline index, and
// the highlighter with tree-sitter's first parse. `report` hands the file's
// size over first and stops early once the load is cancelled (on the loader
// threads); `done` is false then, with nothing owned
@(private = "file")
load_file :: proc(job: Load_Job, report: bool) -> (r: Load_Result, done: bool) {
	r.id = job.id
	real := strings.clone(resolved_path(job.path))
	r.real = real
	defer if !done do delete(real) // a cancelled load hands nothing over

	// A path that doesn't exist opens as an empty, new file. One that can't be
	// looked at (a network error, access denied) may well exist: it isn't
	// opened, or saving would write over it
	stamp, stamp_err := file_stamp(job.path)
	switch stamp_err {
	case .None:
	case .Missing:
		r.status = .New_File
		r.hash = file_hash(nil)
		buffer.buffer_init(&r.buf, nil)
		syntax.highlighter_open(&r.hl, &r.buf, job.path)
		return r, true
	case .Busy, .Failed:
		r.status = .Error
		return r, true
	}

	// Its size first: a large file waits for the user before it is read
	r.stamp, r.size = stamp, stamp.size
	if job.ask_above > 0 && stamp.size > job.ask_above {
		r.status = .Too_Large
		return r, true
	}
	if report {
		post_result(Load_Sized{job.id, stamp.size})
		if load_cancelled(job.id) do return {}, false
	}

	// The text. Anything with a NUL byte in its first 8 KB is binary
	data, err := read_file_shared(job.path)
	if err != .None {
		r.status = .Error
		return r, true
	}
	if slice.contains(data[:min(len(data), 8192)], 0) {
		delete(data)
		r.status = .Binary
		return r, true
	}
	if report && load_cancelled(job.id) {
		delete(data)
		return {}, false
	}

	// The document
	r.hash = file_hash(data)
	data, r.bom = bom.strip(data)
	if indent, found := textedit.detect_indent(data); found {
		r.indent = indent
	}
	buffer.buffer_init(&r.buf, data)
	syntax.highlighter_open(&r.hl, &r.buf, job.path)
	r.status = .Text
	return r, true
}


@(private = "file")
post_result :: proc(r: IO_Result) {
	if sync.guard(&io.mutex) {
		append(&io.results, r)
	}
	wake_main_loop(nil)
}


// --- Writer thread -----------------------------------------------------------------

@(private = "file")
writer_proc :: proc() {
	made: [dynamic]Renaming
	defer {
		for n in made do renaming_destroy(n)
		delete(made)
	}

	for {
		request, ok := next_write()
		if !ok do return

		if job, is_write := &request.(Write_Job); is_write {
			write_to_new_name(job, &made)
		}
		r := run_request(&request)
		if renamed, is_rename := r.(Rename_Result); is_rename && renamed.problem == "" {
			from, to := strings.clone(renamed.from), strings.clone(renamed.to)
			append(&made, Renaming{from, to, renamed.serial})
		}
		if sync.guard(&io.mutex) {
			append(&io.results, r)
			io.writing -= 1
		}
		wake_main_loop(nil)
		free_all(context.temp_allocator)
	}
}


// A save asked for while its file's rename was on its way names the old path: it
// follows the file. Forgets the renames that had landed when it was asked
@(private = "file")
write_to_new_name :: proc(job: ^Write_Job, made: ^[dynamic]Renaming) {
	#reverse for n, i in made {
		if n.serial <= job.renames {
			renaming_destroy(n)
			ordered_remove(made, i)
			continue
		}
		if !path_names(job.path, n.from) do continue

		moved := strings.concatenate({n.to, job.path[len(n.from):]})
		delete(job.path)
		job.path = moved
	}
}


// Does a job of the writer's, then frees it
@(private = "file")
run_request :: proc(request: ^Write_Request) -> (r: IO_Result) {
	switch &job in request {
	case Write_Job:  r = write_file(&job)
	case Trim_Job:   r = trailing_spaces(&job)
	case Patch_Job:  r = patch_file(&job)
	case Delete_Job: r = delete_item(&job)
	case Rename_Job: r = rename_item(&job)
	case Told_Job:
		for record in job.records do savefile.told_seen(record)
	case Create_Job: r = create_item(&job)
	}
	write_request_destroy(request)
	return
}


// Waits for a write to do; false once stopping with none left
@(private = "file")
next_write :: proc() -> (job: Write_Request, ok: bool) {
	sync.guard(&io.mutex)
	for !io.stop && (len(io.writes) == 0 || io.held) {
		sync.cond_wait(&io.write_cond, &io.mutex)
	}
	if len(io.writes) == 0 do return

	job = io.writes[0]
	ordered_remove(&io.writes, 0)
	return job, true
}


// Writes the file through savefile.save (a temporary file put in its place, so
// a failed write never leaves it half written, keeping its links, permissions
// and attributes). The watcher is told what was written before the result is
// handed over, so it never takes the write for a change
@(private = "file")
write_file :: proc(job: ^Write_Job) -> (r: Write_Result) {
	r.id = job.id
	r.path = strings.clone(job.path)
	if seen, checks := job.seen.?; checks {
		r.doubt = disk_doubt(job.path, seen)
		if r.doubt != .None do return
	}
	if job.make_dirs {
		_ = os.make_directory_all(longpath.utf8(os.dir(job.path)))
	}

	// The byte order mark and the text, hashed as they are written
	parts := make([][]u8, len(job.text.spans) + 1, context.temp_allocator)
	parts[0] = bom.prefix(job.bom)
	for span, i in job.text.spans do parts[i + 1] = span.text

	hasher := savefile.hash_begin()
	for part in parts do savefile.hash_add(hasher, part)
	if problem := savefile.save(job.path, parts); problem != "" {
		r.problem = strings.clone(problem)
		return
	}

	r.ok = true
	r.hash = savefile.hash_end(hasher)
	r.stamp, _ = file_stamp(job.path)
	r.generation = watch_file_synced(job.path, r.hash, r.stamp)
	return
}


// Whether the file on disk isn't the one typo last read or wrote. One with
// another time and the same bytes is (a synced drive moves times)
@(private = "file")
disk_doubt :: proc(path: string, seen: Disk_Seen) -> Disk_Doubt {
	stamp, err := file_stamp(path)
	switch err {
	case .None:
	case .Missing:       return .None
	case .Busy, .Failed: return seen.gone ? .Unseen : .None
	}
	if !seen.gone && stamp == seen.stamp {
		return .None
	}

	data, read_err := read_file_shared(path, context.allocator)
	defer delete(data)
	if read_err == .None && file_hash(data) == seen.hash {
		return .None
	}
	return seen.gone ? .There : .Changed
}


// The spaces and tabs at the ends of a snapshot's lines (before a \r\n's \r),
// for a save to trim (trim_landed). On the writer thread: it reads the whole
// text
@(private = "file")
trailing_spaces :: proc(job: ^Trim_Job) -> (r: Trim_Result) {
	r.id = job.id
	r.version = job.text.version
	text := buffer.snapshot_read_alloc(&job.text, 0, job.text.length, context.temp_allocator)

	ranges := make([dynamic][2]int)
	i := 0
	for i <= len(text) {
		lo, end, next := textedit.line_trailing(text, i)
		if lo < end do append(&ranges, [2]int{lo, end})
		i = next
	}

	r.ranges = ranges[:]
	return
}


@(private = "file")
write_job_destroy :: proc(job: ^Write_Job) {
	delete(job.path)
	buffer.snapshot_release(&job.text)
	job^ = {}
}


@(private = "file")
patch_job_destroy :: proc(job: ^Patch_Job) {
	delete(job.path)
	delete(job.text)
	job^ = {}
}


@(private = "file")
write_request_destroy :: proc(r: ^Write_Request) {
	switch &job in r {
	case Write_Job:  write_job_destroy(&job)
	case Trim_Job:   buffer.snapshot_release(&job.text)
	case Patch_Job:  patch_job_destroy(&job)
	case Delete_Job: delete(job.path)
	case Rename_Job:
		delete(job.from)
		delete(job.to)
	case Told_Job: delete_paths(job.records)
	case Create_Job:
		delete(job.dir)
		delete(job.path)
	}
}


// Replaces bytes of a file that must still be as it was read, written as a
// save is
@(private = "file")
patch_file :: proc(job: ^Patch_Job) -> (r: Patch_Result) {
	r.id = job.id
	r.path = strings.clone(job.path)

	data, err := read_file_shared(job.path)
	defer delete(data)
	if err != .None {
		r.problem = strings.clone("it can't be read")
		return
	}
	mark := bom.length(data)
	lo, hi := mark + job.lo, mark + job.hi
	changed := len(data) != job.size || file_hash(data) != job.hash
	if changed || lo < mark || hi > len(data) || lo > hi {
		r.problem = strings.clone("it changed on disk meanwhile")
		return
	}

	// The text around the patch, and the patch
	parts := [3][]u8{data[:lo], job.text, data[hi:]}
	if problem := savefile.save(job.path, parts[:]); problem != "" {
		r.problem = strings.clone(problem)
	}
	return
}


// Renames a file or folder, unless something has its new name. The rename
// itself refuses, so a file there that can't be looked at isn't replaced
@(private = "file")
rename_item :: proc(job: ^Rename_Job) -> Rename_Result {
	r := Rename_Result {
		from   = strings.clone(job.from),
		to     = strings.clone(job.to),
		serial = job.serial,
	}

	switch err, problem := savefile.move(job.from, job.to); err {
	case .None:
	case .Exists:
		r.problem = strings.concatenate({filepath.base(job.to), " already exists."})
	case .Failed:
		r.problem = strings.concatenate({"Couldn't rename: ", problem})
	}
	return r
}


// Makes a file or folder that isn't there, and the folders it goes in, then
// lists the folders of the tree it shows in
@(private = "file")
create_item :: proc(job: ^Create_Job) -> Create_Result {
	r := Create_Result {
		id     = job.id,
		opened = job.opened,
		path   = strings.clone(job.path),
		folder = job.folder,
	}

	// As typed after the folder
	name := strings.trim_left(job.path[len(job.dir):], `/\`)
	err: os.Error
	if os.exists(longpath.utf8(job.path)) {
		err = .Exist
	} else {
		err = create_at(job.dir, job.path, job.folder)
	}
	switch {
	case err == .Exist: r.problem = strings.concatenate({name, " already exists."})
	case err != nil:    r.problem = fmt.aprintf("Couldn't create it: %v", err)
	}

	// The folder of the tree, and those named on the way
	listings := make([dynamic]Folder_Listing)
	if l, ok := folder_listing_read(job.dir); ok {
		append(&listings, l)
	}
	for i in len(job.path) - len(name) ..< len(job.path) {
		if !is_separator(job.path[i]) do continue

		if l, ok := folder_listing_read(job.path[:i]); ok {
			append(&listings, l)
		}
	}
	r.listings = listings[:]
	return r
}


// A file is created only if none is there, so one a check missed (a network
// error) is never emptied
@(private = "file")
create_at :: proc(dir, path: string, folder: bool) -> os.Error {
	if folder do return os.make_directory_all(longpath.utf8(path))

	parent := filepath.dir(path)
	if parent != dir {
		os.make_directory_all(longpath.utf8(parent)) or_return
	}

	flags := os.File_Flags{.Write, .Create, .Excl}
	f := os.open(longpath.utf8(path), flags, os.Permissions_Default_File) or_return
	return os.close(f)
}


// --- Lister thread -----------------------------------------------------------------

// Reads the tree's folders, on a thread of its own: a slow drive's holds up no
// file being opened or saved
@(private = "file")
lister_proc :: proc() {
	for {
		job, ok := next_list()
		if !ok do return

		r, whole := list_folders(job, list_wanted)
		if sync.guard(&io.mutex) {
			io.listing = 0
		}
		if whole {
			post_result(r)
		} else {
			list_result_destroy(r)
		}
		free_all(context.temp_allocator)
	}
}


// Waits for folders to list; false once stopping
@(private = "file")
next_list :: proc() -> (job: List_Job, ok: bool) {
	sync.guard(&io.mutex)
	for !io.stop && len(io.lists) == 0 {
		sync.cond_wait(&io.list_cond, &io.mutex)
	}
	if io.stop do return

	job = io.lists[0]
	io.listing = job.opened
	ordered_remove(&io.lists, 0)
	return job, true
}


@(private = "file")
list_job_destroy :: proc(job: List_Job) {
	for dir in job.dirs do delete(dir)
	delete(job.dirs)
}


// --- Recoverer thread --------------------------------------------------------------

// For tests: runs first on the recoverer thread
@(private)
test_recovering: proc()

// Files on this computer first, as others can take a while to answer
@(private = "file")
recover_proc :: proc() {
	if test_recovering != nil do test_recovering()

	for remote in ([]bool{false, true}) {
		told := savefile.recover(remote, &io.stop)
		if len(told) > 0 {
			lines := make([]string, len(told), context.temp_allocator)
			records := make([]string, len(told))
			for t, i in told {
				lines[i] = t.line
				records[i] = strings.clone(t.record)
			}
			post_result(Recover_Result{strings.join(lines, "\n\n"), records})
		}
		if !remote {
			sync.atomic_store(&io.recovered, true)
			wake_main_loop(nil)
		}
		free_all(context.temp_allocator)
	}
}


// Moves a file or folder to the trash, or deletes it for good
@(private = "file")
delete_item :: proc(job: ^Delete_Job) -> Delete_Result {
	r := Delete_Result{path = strings.clone(job.path)}
	switch {
	case !job.permanent:
		r.outcome = trash.move(job.path)
	case !remove_tree(job.path):
		r.outcome = .Failed
	case:
		r.outcome = .Done
	}
	return r
}
