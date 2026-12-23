package editor

// Files for plugins with the `fs` capability (typo.files, docs/plugins.md),
// read and written on the plugin's thread, never the UI thread's. The
// "files.open" call checks the path on the plugin's thread (where it really
// leads, inside the project unless fs = "any") and hands the plugin a token:
// for a file open in an editor, a snapshot of its text as it is (taken on the
// UI thread, which copies only the piece list); for any other, its path. The
// plugin's thread then reads through the token (the snapshot, or the disk as
// read_file_shared reads it), or writes: to a file no editor shows with
// savefile.save, to an open one as edits it works out from the snapshot (a
// line diff), which "files.apply" applies on the UI thread as one undo step
// if the text hasn't changed since, then saves through editor_save. An open
// file is written only while it has no unsaved edits of the user's (they
// would be saved with it) and no change on disk waiting for the user. Text
// that isn't UTF-8 isn't read: it couldn't cross as JSON unchanged

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

import "bom"
import "buffer"
import "diff"
import "localpath"
import "longpath"
import "plugins"
import "savefile"
import "textedit"


// The most tokens a plugin holds at once (it takes each as it goes)
@(private = "file")
FILE_TOKENS_MAX :: 32

// The largest file a plugin reads or writes through an editor
@(private)
FILE_READ_MAX :: 64 * 1024 * 1024

// The most text a plugin's edits waiting for files.apply hold in all: copies
// on the heap, outside its Lua state's memory limit
@(private)
FILE_STAGED_MAX :: 64 * 1024 * 1024

@(private = "file")
File_Token_Kind :: enum u8 {
	Disk,     // a file no editor shows: its path
	Snapshot, // an open file's text
	Edits,    // edits to an open file, waiting for files.apply (with its snapshot)
}

@(private = "file")
File_Token :: struct {
	plugin:  ^plugins.Plugin,
	kind:    File_Token_Kind,
	write:   bool,
	path:    string,                // on the heap, as everything here
	snap:    buffer.Snapshot,       // kept, its buffer's stores with it, for Edits too
	version: u64,                   // the buffer's, when the snapshot was taken
	edits:   []textedit.Text_Edit,  // their texts on the heap
	staged:  int,                   // the bytes of those texts
}

@(private = "file")
file_tokens: struct {
	mutex:  sync.Mutex,
	next:   u64,
	tokens: map[u64]File_Token,
}


// --- Calls (plugin_api.odin) -------------------------------------------------------

@(private = "file")
Files_Open_Args :: struct {
	path:  string,
	write: bool,
}


// On the plugin's thread: the path made absolute (relative to the project) and
// resolved to where it really leads, inside the project unless fs = "any". A
// file read must exist; one written needs its folder
prepare_files_open :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Files_Open_Args
	decoded := json.unmarshal_string(args, &a, allocator = context.temp_allocator) == nil
	if !decoded || a.path == "" || len(a.path) > PATH_ARG_MAX {
		return "", "files.open takes {path}"
	}

	path, why := plugin_real_path(p, a.path)
	if why != "" do return "", why

	switch {
	case os.is_dir(path):
		return "", fmt.tprintf("%s is a folder", a.path)
	case !a.write && !os.is_file(path):
		return "", fmt.tprintf("%s doesn't exist", a.path)
	case a.write && !os.is_dir(filepath.dir(path)):
		return "", fmt.tprintf("%s: its folder doesn't exist", a.path)
	}

	a.path = path
	data, _ := json.marshal(a, allocator = context.temp_allocator)
	return string(data), ""
}


// Where a plugin's path really leads (temp), or why the plugin can't reach it:
// anywhere on this computer with fs = "any", else inside the project. One
// outside it as written is refused before the disk is asked about it, so the
// answer never says what is there. Reads the disk: on the plugin's thread
plugin_real_path :: proc(p: ^plugins.Plugin, path: string) -> (real: string, problem: string) {
	root := plugin_api_root()
	full, why := plugin_local_path(root, path)
	if why != "" do return "", why

	if p.manifest.caps.fs == .Any {
		why = plugin_links_problem(root, full, path)
		if why != "" do return "", why
		return resolved_path(full), ""
	}

	// As written: under the project's folder as it was opened, or as it leads
	outside := fmt.tprintf(`%s is outside the project, which needs fs = "any"`, path)
	if root == "" do return "", outside
	real_root := resolved_path(root)
	if !written_within(full, root) && !written_within(full, real_root) {
		return "", outside
	}

	// Where it really is
	why = plugin_links_problem(root, full, path)
	if why != "" do return "", why

	real = resolved_path(full)
	if !path_within(real, real_root) do return "", outside
	return real, ""
}


// Whether a full path is `dir`'s or below it as both are written, in any case
// on Windows
@(private)
written_within :: proc(path, dir: string) -> bool {
	dir, _ := filepath.clean(dir, context.temp_allocator)
	return path_names(path, dir)
}


// A path a plugin gave as a full path, relative to the project's folder
// `root` (temp), or why it can't be used, before anything else looks at it:
// only this computer's files and those on the project's own share, whatever
// the plugin's `fs`, and nothing through a link to another machine below the
// project's folder. A path often comes from what the plugin shows (an agent's
// request, a document), and looking at another machine's path signs in there
// with the user's credentials (localpath). Reads the disk (the links on the
// path's way): on the plugin's thread
plugin_full_path :: proc(root, path: string) -> (full: string, problem: string) {
	why: string
	full, why = plugin_local_path(root, path)
	if why == "" do why = plugin_links_problem(root, full, path)
	if why != "" do return "", why
	return full, ""
}


// plugin_full_path's first step, on the path as written: the disk isn't asked
@(private = "file")
plugin_local_path :: proc(root, path: string) -> (full: string, problem: string) {
	if root == "" && localpath.needs_base(path) {
		return "", "a relative path needs a project open"
	}

	local: bool
	full, local = localpath.resolve(root, path)
	if !local do return "", fmt.tprintf("%s isn't a path to a file on this computer", path)
	return full, ""
}


// plugin_full_path's second: why the links on the way of `full`, given as
// `path`, rule it out, or "". Reads the disk
@(private = "file")
plugin_links_problem :: proc(root, full, path: string) -> string {
	if localpath.links_stay_local(root, full) do return ""
	return fmt.tprintf("%s leads through a link to another computer", path)
}


// From a plugin's thread (plugins.env): the folder a process the plugin
// starts runs in, as plugin_full_path takes a path
plugin_process_folder :: proc(path: string) -> (full: string, problem: string) {
	return plugin_full_path(plugin_api_root(), path)
}


// On the UI thread: a token for the file, a snapshot of its editor's text if
// one shows it -> {token, open}
api_files_open :: proc(p: ^plugins.Plugin, args: string) -> (result: string, problem: string) {
	a: Files_Open_Args
	ok := json.unmarshal_string(args, &a, allocator = context.temp_allocator) == nil
	if !ok || !filepath.is_abs(a.path) {
		return "", "files.open takes {path}"
	}

	// An editor showing the file, whatever path it was opened by; one still
	// loading is read from the disk, and not written under it
	e := editor_of_file(a.path, a.path)
	if e != nil && e.status == .Loading && a.write {
		return "", fmt.tprintf("%s is still loading", relative_to_root(a.path))
	}
	if e != nil && e.status == .Text && a.write {
		if why := open_file_unwritable(e); why != "" {
			return "", why
		}
	}

	t := File_Token{plugin = p, kind = .Disk, write = a.write}
	t.path = strings.clone(e != nil ? e.path : a.path, runtime.heap_allocator())
	if e != nil && e.status == .Text {
		t.kind = .Snapshot
		t.snap = buffer.snapshot(e.buf, runtime.heap_allocator())
		t.version = e.buf.version
	}

	open := t.kind == .Snapshot
	id, why := token_add(t)
	if why != "" do return "", why
	return fmt.tprintf(`{{"token":%d,"open":%v}}`, id, open), ""
}


@(private = "file")
Files_Apply_Args :: struct {
	edits: u64,
}


// On the plugin's thread: the edits' token alone
prepare_files_apply :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Files_Apply_Args
	if json.unmarshal_string(args, &a, allocator = context.temp_allocator) != nil {
		return "", "files.apply takes {edits}"
	}
	return fmt.tprintf(`{{"edits":%d}}`, a.edits), ""
}


// On the UI thread: edits a plugin worked out (files.edits) applied to the
// file's editor as one undo step, then saved as they leave it (the save's own
// trimming and final line break would change what the plugin wrote); refused
// if the text changed since its snapshot -> {}
api_files_apply :: proc(p: ^plugins.Plugin, args: string) -> (result: string, problem: string) {
	a: Files_Apply_Args
	if json.unmarshal_string(args, &a, allocator = context.temp_allocator) != nil {
		return "", "files.apply takes {edits}"
	}

	t, found := token_take(p, a.edits, {.Edits}, write = true)
	if !found do return "", "no such edits"
	defer token_free(&t)

	// The same buffer, unchanged: an editor opened again has a new one
	e := editor_of_file(t.path, t.path)
	current := e != nil && e.status == .Text && e.buf.version == t.version
	if !current || !snapshot_of(&t.snap, e.buf) {
		return "", "the file changed since it was read"
	}
	if why := open_file_unwritable(e); why != "" {
		return "", why
	}

	textedit.apply_edits(e, .Other, t.edits, reveal = false)
	editor_save(e, exact = true)
	return "{}", ""
}


// Whether a snapshot is of this buffer: its stores are the buffer's (the
// snapshot keeps them, so no other buffer can have them)
@(private = "file")
snapshot_of :: proc(snap: ^buffer.Snapshot, b: ^buffer.Buffer) -> bool {
	for source in buffer.Source {
		if snap.memory[source] != b.stores[source].mem do return false
	}
	return true
}


// Why a plugin can't write an open file now, or "": saving would take the
// user's unsaved edits with it, or overwrite a change on disk they haven't
// answered for
@(private = "file")
open_file_unwritable :: proc(e: ^Editor) -> string {
	name := relative_to_root(e.path)
	switch {
	case e.disk.pending != nil || e.disk.reload != 0:
		return fmt.tprintf("%s changed on disk, and typo is waiting for the user", name)
	case editor_is_modified(e):
		return fmt.tprintf("%s has unsaved changes; the user saves or reverts them first", name)
	}
	return ""
}


// --- The plugin's thread (plugins.env) ---------------------------------------------

// A file's text through its token (temp): the snapshot's, or the disk's. Not
// past FILE_READ_MAX, and only UTF-8
plugin_file_text :: proc(p: ^plugins.Plugin, token: u64) -> (text: string, problem: string) {
	t, found := token_take(p, token, {.Snapshot, .Disk}, write = false)
	if !found do return "", "no such file token"
	defer token_free(&t)

	data: []u8
	if t.kind == .Snapshot {
		if t.snap.length > FILE_READ_MAX do return "", too_large(t.path)
		data = buffer.snapshot_read_alloc(&t.snap, 0, t.snap.length, context.temp_allocator)
	} else {
		// Its size first: a file too large isn't read at all
		info, stat_err := os.stat(t.path, context.temp_allocator)
		if stat_err != nil do return "", fmt.tprintf("couldn't read %s", t.path)
		if info.size > FILE_READ_MAX do return "", too_large(t.path)

		err: Read_Error
		data, err = read_file_shared(t.path, context.temp_allocator)
		if err != nil do return "", fmt.tprintf("couldn't read %s", t.path)
		if len(data) > FILE_READ_MAX do return "", too_large(t.path)
		data, _ = bom.strip(data)
	}

	if !utf8.valid_string(string(data)) {
		return "", fmt.tprintf("%s isn't UTF-8 text", t.path)
	}
	return string(data), ""
}


@(private = "file")
too_large :: proc(path: string) -> string {
	return fmt.tprintf("%s is larger than %d MB", path, FILE_READ_MAX / (1024 * 1024))
}


// An open file's text made `text`: the edits from its snapshot, as a token for
// files.apply
plugin_file_edits :: proc(
	p: ^plugins.Plugin,
	token: u64,
	text: string,
) -> (
	edits: u64,
	problem: string,
) {
	t, found := token_take(p, token, {.Snapshot}, write = true)
	if !found do return 0, "no such file token"
	defer token_free(&t)
	if len(text) > FILE_READ_MAX do return 0, too_large(t.path)
	text := text[bom.length(transmute([]u8)text):]

	// A line diff, so carets and undo see the lines that changed
	old := buffer.snapshot_read_alloc(&t.snap, 0, t.snap.length, context.temp_allocator)
	hunks := diff.lines(old, transmute([]u8)text, context.temp_allocator)

	// Copied to the heap only within what the plugin may keep staged
	bytes := 0
	for h in hunks do bytes += h.new_hi - h.new_lo
	if staged_bytes(p) + bytes > FILE_STAGED_MAX {
		return 0, staged_too_large()
	}

	heap := runtime.heap_allocator()
	list := make([]textedit.Text_Edit, len(hunks), heap)
	for h, i in hunks {
		replacement := strings.clone(text[h.new_lo:h.new_hi], heap)
		list[i] = {lo = h.old_lo, hi = h.old_hi, text = replacement}
	}

	// The snapshot goes with the edits: files.apply knows its buffer by it
	staged := File_Token {
		plugin  = p,
		kind    = .Edits,
		write   = true,
		path    = strings.clone(t.path, heap),
		snap    = t.snap,
		version = t.version,
		edits   = list,
		staged  = bytes,
	}
	t.snap = {}
	return token_add(staged)
}


@(private = "file")
staged_too_large :: proc() -> string {
	most := FILE_STAGED_MAX / (1024 * 1024)
	return fmt.tprintf("a plugin's edits waiting to be applied are at most %d MB", most)
}


// The bytes of the plugin's edits waiting for files.apply (any thread)
@(private = "file")
staged_bytes :: proc(p: ^plugins.Plugin) -> (bytes: int) {
	sync.guard(&file_tokens.mutex)
	for _, x in file_tokens.tokens {
		if x.plugin == p do bytes += x.staged
	}
	return
}


// `text` written to a file no editor showed (savefile.save keeps its links,
// permissions and attributes), after the byte order mark it has, which the
// plugin wasn't given; the watcher sees it as any change
plugin_file_write :: proc(p: ^plugins.Plugin, token: u64, text: string) -> (problem: string) {
	t, found := token_take(p, token, {.Disk}, write = true)
	if !found do return "no such file token"
	defer token_free(&t)

	text := transmute([]u8)text
	marked := bom.length(text) == 0 && starts_with_mark(t.path)
	parts := [2][]u8{bom.prefix(marked), text}
	if why := savefile.save(t.path, parts[:]); why != "" {
		return fmt.tprintf("couldn't write %s: %s", t.path, why)
	}
	return ""
}


// Whether a file on disk starts with a byte order mark
@(private = "file")
starts_with_mark :: proc(path: string) -> bool {
	f, err := os.open(longpath.utf8(path))
	if err != nil do return false
	defer os.close(f)

	start: [len(bom.MARK)]u8
	n, _ := os.read_full(f, start[:])
	return bom.length(start[:n]) > 0
}


// --- Tokens ------------------------------------------------------------------------

// Keeps a token for its plugin (any thread); its id, or why not. None for a
// plugin stopping: plugin_stop forgets its tokens once it has stopped
@(private = "file")
token_add :: proc(t: File_Token) -> (id: u64, problem: string) {
	t := t
	context.allocator = runtime.heap_allocator()
	sync.guard(&file_tokens.mutex)

	// Checked under the lock plugin_files_forget takes after the order to stop
	if plugins.stopping(t.plugin) {
		token_free(&t)
		return 0, "the plugin is stopping"
	}

	held := 0
	staged := t.staged
	for _, x in file_tokens.tokens {
		if x.plugin != t.plugin do continue

		held += 1
		staged += x.staged
	}
	if held >= FILE_TOKENS_MAX {
		token_free(&t)
		return 0, "too many files open at once"
	}
	if staged > FILE_STAGED_MAX {
		token_free(&t)
		return 0, staged_too_large()
	}

	file_tokens.next += 1
	id = file_tokens.next
	file_tokens.tokens[id] = t
	return id, ""
}


// Takes the plugin's token (any thread), if it is of one of those kinds and
// for writing or not; the caller frees it. A token is taken once: one of
// another kind goes too
@(private = "file")
token_take :: proc(
	p: ^plugins.Plugin,
	id: u64,
	kinds: bit_set[File_Token_Kind],
	write: bool,
) -> (
	t: File_Token,
	found: bool,
) {
	sync.guard(&file_tokens.mutex)
	t, found = file_tokens.tokens[id]
	if !found || t.plugin != p {
		return {}, false
	}
	delete_key(&file_tokens.tokens, id)

	if t.kind not_in kinds || t.write != write {
		token_free(&t)
		return {}, false
	}
	return t, true
}


// The tokens a plugin holds (tests)
@(private)
plugin_file_tokens :: proc(p: ^plugins.Plugin) -> (held: int) {
	sync.guard(&file_tokens.mutex)
	for _, t in file_tokens.tokens {
		if t.plugin == p do held += 1
	}
	return
}


@(private = "file")
token_free :: proc(t: ^File_Token) {
	heap := runtime.heap_allocator()
	buffer.snapshot_release(&t.snap) // none for a Disk token
	for e in t.edits do delete(e.text, heap)
	delete(t.edits, heap)
	delete(t.path, heap)
	t^ = {}
}


// A plugin stopped: its tokens go (`nil`: every plugin's, at the end)
plugin_files_forget :: proc(p: ^plugins.Plugin) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&file_tokens.mutex)

	gone := make([dynamic]u64, context.temp_allocator)
	for id, t in file_tokens.tokens {
		if p == nil || t.plugin == p {
			append(&gone, id)
		}
	}
	for id in gone {
		_, t := delete_key(&file_tokens.tokens, id)
		token_free(&t)
	}
	if p == nil {
		delete(file_tokens.tokens)
		file_tokens.tokens = nil
	}
}
