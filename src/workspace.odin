package editor

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import sdl "../vendor/sdl3"
import "listing"

// A lazily loaded directory tree. Directory contents are read the first time a
// directory is expanded, so opening a large folder (or a drive root) is cheap.
//
// The disk is read on the lister thread (file_io.odin): a folder is asked for
// (ask_folders) and its rows come when its listing lands (workspace_listed), the
// folder shown open from then on, so a quick disk shows both at once. Folders to
// open that the tree doesn't know yet are kept by path until their parents'
// listings bring them. Without the threads (unit tests) it is read at once


Node :: struct {
	name:     string,
	path:     string, // full path
	is_dir:   bool,
	expanded: bool,   // as the user has it; shown so once its entries are there (node_open)
	loaded:   bool,
	asked:    bool,   // its first listing is on its way
	listed:   time.Tick, // when its entries were read, or typo changed them itself
	depth:    int,
	children: [dynamic]int,
}

Workspace :: struct {
	root:           string,
	nodes:          [dynamic]Node, // nodes[0] is the root directory
	visible:        [dynamic]int,  // flattened, in display order; rebuilt when the tree changes
	loaded_version: int,           // counts changes to the folders loaded (kept across opens)

	opened:         u64,             // counts opens (kept across them): whose listings these are
	listing:        int,             // batches of folders asked for, not landed yet
	asked_at:       time.Tick,       // when the first of them was
	expand:         [dynamic]string, // owned; folders to open once a listing brings them
}

// Folders whose entries are asked for, listed in order
List_Job :: struct {
	opened: u64,      // Workspace.opened
	dirs:   []string, // owned
}

List_Result :: struct {
	opened:   u64,
	listings: []Folder_Listing, // owned; of those that could be read
	failed:   []string,         // owned; the others
}


// A folder's display name: its last path element, or the path itself for a
// drive root like "C:\"
folder_name :: proc(path: string) -> string {
	name := filepath.base(strings.trim_right(path, "/\\"))
	is_drive := name == "" || name == "." || strings.has_suffix(name, ":")
	return is_drive ? path : name
}


// `path` relative to the workspace root, or unchanged if outside it
relative_to_root :: proc(path: string) -> string {
	root := g.workspace.root
	if root == "" || len(path) <= len(root) || !strings.has_prefix(path, root) {
		return path
	}

	if is_separator(root[len(root) - 1]) do return path[len(root):] // a drive root like "C:\"
	if is_separator(path[len(root)]) do return path[len(root) + 1:]
	return path
}


workspace_open :: proc(ws: ^Workspace, root: string) {
	workspace_destroy(ws)

	ws.root = strings.clone(root)
	root_node := Node {
		name   = strings.clone(folder_name(root)),
		path   = strings.clone(root),
		is_dir = true,
	}
	append(&ws.nodes, root_node)

	workspace_toggle(ws, 0)
}


workspace_destroy :: proc(ws: ^Workspace) {
	for &n in ws.nodes {
		delete(n.name)
		delete(n.path)
		delete(n.children)
	}
	delete(ws.nodes)
	delete(ws.visible)
	delete(ws.root)

	expand_clear(ws)
	delete(ws.expand)

	version, opened := ws.loaded_version, ws.opened
	ws^ = {}
	ws.loaded_version = version + 1
	ws.opened = opened + 1
	if ws == &g.workspace do io_lists_only(ws.opened)
}


// Reads the tree again after files changed, keeping open folders open. With no
// folder open there is no tree to read
workspace_refresh :: proc(ws: ^Workspace) {
	if ws.root == "" do return

	// And those on their way, which may have been read before the change
	dirs := make([dynamic]string, context.temp_allocator)
	append(&dirs, ..workspace_loaded_dirs(ws))
	for n in ws.nodes {
		if n.asked do append(&dirs, n.path)
	}
	ask_folders(ws, dirs[:])
}


// Expands the folders at `paths`, parents listed before their children
workspace_expand :: proc(ws: ^Workspace, paths: []string) {
	if len(ws.nodes) == 0 do return

	nodes := make(map[string]int, context.temp_allocator)
	for n, i in ws.nodes {
		if n.is_dir do nodes[n.path] = i
	}

	// One not in the tree comes with its parent's entries, if those are asked for
	dirs := make([dynamic]string, context.temp_allocator)
	coming := make(map[string]bool, context.temp_allocator)
	for path in paths {
		if index, found := nodes[path]; found {
			if expand_node(ws, index) {
				append(&dirs, ws.nodes[index].path)
			}
			if !ws.nodes[index].loaded do coming[path] = true
			continue
		}

		parent := filepath.dir(path)
		if parent in coming || (ws.nodes[0].asked && same_path(parent, ws.root)) {
			append(&ws.expand, strings.clone(path))
			append(&dirs, path)
			coming[path] = true
		}
	}

	rebuild_visible(ws)
	ask_folders(ws, dirs[:])
}


// Expands or collapses a directory, reading its contents on first expand
workspace_toggle :: proc(ws: ^Workspace, index: int) {
	if index >= len(ws.nodes) || !ws.nodes[index].is_dir {
		return
	}

	if ws.nodes[index].expanded {
		ws.nodes[index].expanded = false
		shown_changed(ws, index)
		rebuild_visible(ws)
		return
	}

	asks := expand_node(ws, index)
	rebuild_visible(ws)
	if asks do ask_folders(ws, {ws.nodes[index].path})
}


// Expands a folder. Whether its entries are still to be asked for
@(private = "file")
expand_node :: proc(ws: ^Workspace, index: int) -> (asks: bool) {
	n := &ws.nodes[index]
	if !n.expanded {
		n.expanded = true
		shown_changed(ws, index)
	}

	asks = !n.loaded && !n.asked
	if asks do n.asked = true
	return asks
}


// Whether a folder's row shows it open: once its entries are there, or are
// long in coming
node_open :: proc(ws: ^Workspace, n: Node) -> bool {
	return n.expanded && (n.loaded || listing_slow(ws))
}


// Whether folders asked for are still to be listed
workspace_listing :: proc(ws: ^Workspace) -> bool {
	return ws.listing > 0
}


// Whether listings are awaited that should be there any moment, which the
// window's first frame waits for
workspace_busy :: proc(ws: ^Workspace) -> bool {
	return ws.listing > 0 && !listing_slow(ws)
}


@(private = "file")
listing_slow :: proc(ws: ^Workspace) -> bool {
	wait := time.Duration(EDITOR_SHOW_WAIT)
	return ws.listing > 0 && time.tick_since(ws.asked_at) > wait
}


// Waits for the tree's folders asked for, applying results meanwhile: for tests
// and the perf suite
workspace_wait :: proc() {
	for workspace_listing(&g.workspace) {
		file_load_frame()
		if workspace_listing(&g.workspace) do time.sleep(time.Millisecond)
	}
}


// After a folder was expanded or collapsed: an ignored one is followed on disk
// only while it is shown open (workspace_loaded_dirs)
@(private = "file")
shown_changed :: proc(ws: ^Workspace, index: int) {
	_, ignored := ignored_folder(ws.root, ws.nodes[index].path)
	if ignored do ws.loaded_version += 1
}


// Whether the tree knows `path` as a folder (from its listings: no disk access)
workspace_is_folder :: proc(ws: ^Workspace, path: string) -> bool {
	for node in ws.nodes {
		if node.is_dir && same_path(node.path, path) {
			return true
		}
	}
	return false
}


// Expands every directory between the root and `path` so it shows in the tree
workspace_reveal :: proc(ws: ^Workspace, path: string) {
	if len(ws.nodes) == 0 do return // no project (an empty window)

	// Those the tree has
	dirs := make([dynamic]string, context.temp_allocator)
	index := 0
	outer: for ws.nodes[index].loaded {
		for child in ws.nodes[index].children {
			node := ws.nodes[child]
			if !node.is_dir || !is_path_prefix(node.path, path) {
				continue
			}

			if expand_node(ws, child) do append(&dirs, node.path)
			index = child
			continue outer
		}
		break
	}

	// Those in one not listed yet
	from := strings.trim_right(ws.nodes[index].path, `/\`)
	if !ws.nodes[index].loaded && is_path_prefix(from, path) {
		for i in len(from) + 1 ..< len(path) {
			if !is_separator(path[i]) do continue

			append(&ws.expand, strings.clone(path[:i]))
			append(&dirs, path[:i])
		}
	}

	rebuild_visible(ws)
	ask_folders(ws, dirs[:])
}


@(private = "file")
is_path_prefix :: proc(dir, path: string) -> bool {
	return len(path) > len(dir) &&
	       strings.has_prefix(path, dir) &&
	       is_separator(path[len(dir)])
}


is_separator :: proc(c: u8) -> bool {
	return c == '/' || c == '\\'
}


// Asks the lister thread for folders' entries, parents before what is in them
@(private = "file")
ask_folders :: proc(ws: ^Workspace, dirs: []string) {
	if len(dirs) == 0 do return

	job := List_Job{opened = ws.opened, dirs = make([]string, len(dirs))}
	for dir, i in dirs do job.dirs[i] = strings.clone(dir)

	if ws.listing == 0 do ws.asked_at = time.tick_now()
	ws.listing += 1
	if r, done := io_post_list(job, here = ws != &g.workspace); done {
		workspace_listed(ws, r)
	}
}


// Reads the folders of a job (taken), on the lister thread. Ends early, not
// `whole`, once `wanted` says nobody waits for them
list_folders :: proc(
	job: List_Job,
	wanted: proc(opened: u64) -> bool = nil,
) -> (
	r: List_Result,
	whole: bool,
) {
	listings := make([dynamic]Folder_Listing, 0, len(job.dirs))
	failed := make([dynamic]string)
	whole = true
	for dir in job.dirs {
		whole = whole && (wanted == nil || wanted(job.opened))
		if !whole {
			delete(dir)
			continue
		}

		if l, ok := folder_listing_read(dir); ok {
			append(&listings, l)
			delete(dir)
		} else {
			append(&failed, dir)
		}
	}
	delete(job.dirs)
	return {job.opened, listings[:], failed[:]}, whole
}


list_result_destroy :: proc(r: List_Result) {
	for l in r.listings do folder_listing_destroy(l)
	delete(r.listings)
	for dir in r.failed do delete(dir)
	delete(r.failed)
}


// Folders asked for were listed (taking the result): their rows show. One that
// can't be read has none, or keeps those it had
workspace_listed :: proc(ws: ^Workspace, r: List_Result) {
	defer list_result_destroy(r)
	if r.opened != ws.opened do return

	ws.listing -= 1
	workspace_apply_listings(ws, r.listings, asked = true)
	for dir in r.failed {
		for &n in ws.nodes {
			if n.asked && n.path == dir {
				node_loaded(ws, &n)
			}
		}
	}

	// What no listing brought isn't there
	if ws.listing == 0 do expand_clear(ws)
}


@(private = "file")
expand_clear :: proc(ws: ^Workspace) {
	for path in ws.expand do delete(path)
	clear(&ws.expand)
}


@(private = "file")
node_loaded :: proc(ws: ^Workspace, n: ^Node) {
	n.asked = false
	if n.loaded do return

	n.loaded = true
	ws.loaded_version += 1
}


// Adds a node for an entry of the folder at `parent`, not yet among its
// children. Returns its index
@(private = "file")
add_node :: proc(ws: ^Workspace, parent: int, entry: listing.Dir_Entry) -> int {
	dir_path := ws.nodes[parent].path
	depth := ws.nodes[parent].depth + (parent == 0 ? 0 : 1)

	// A drive root like "C:\" already ends in a separator
	sep := is_separator(dir_path[len(dir_path) - 1]) ? "" : os.Path_Separator_String
	append(&ws.nodes, Node {
		name   = strings.clone(entry.name),
		path   = strings.concatenate({dir_path, sep, entry.name}),
		is_dir = entry.is_dir,
		depth  = depth,
	})
	return len(ws.nodes) - 1
}


// --- Changes on disk ---------------------------------------------------------------

// The folders whose entries the tree has read, in the temp allocator, but
// those the finder ignores, and any inside them, only while shown open: a
// build writing there isn't followed for a folder expanded once
workspace_loaded_dirs :: proc(ws: ^Workspace) -> []string {
	dirs := make([dynamic]string, context.temp_allocator)
	if len(ws.nodes) > 0 do add_loaded(ws, 0, true, &dirs)
	return dirs[:]
}


// Adds a folder's path and those of the folders in it. `open` when every
// folder it is in is expanded
@(private = "file")
add_loaded :: proc(ws: ^Workspace, index: int, open: bool, dirs: ^[dynamic]string) {
	n := ws.nodes[index]
	if !n.is_dir || !n.loaded {
		return
	}

	open := open && n.expanded
	_, ignored := ignored_folder(ws.root, n.path)
	if ignored && !open {
		return // nor anything in it
	}

	append(dirs, n.path)
	for child in n.children do add_loaded(ws, child, open, dirs)
}


// Brings loaded folders in line with their entries listed again: new entries
// get rows and gone ones lose theirs, with everything under them. The rest stay
// as they were, expanded or not, keyed by path as before. With `asked` folders
// not loaded yet get their entries too, and those among them to be open open. A
// listing read before the entries the tree has is out of date
workspace_apply_listings :: proc(
	ws: ^Workspace,
	listings: []Folder_Listing,
	asked := false,
) {
	if len(ws.nodes) == 0 || len(listings) == 0 {
		return
	}

	folders := make(map[string]int, allocator = context.temp_allocator)
	for n, i in ws.nodes {
		if n.is_dir do folders[path_key(n.path, context.temp_allocator)] = i
	}

	removed := false
	for l in listings {
		index, found := folders[path_key(l.dir, context.temp_allocator)]
		if !found do continue

		n := &ws.nodes[index]
		newer := time.tick_diff(n.listed, l.at) >= 0
		if !newer || !(n.loaded || asked) {
			continue
		}
		n.listed = l.at
		node_loaded(ws, n)

		count := len(ws.nodes)
		if update_children(ws, index, l.entries) do removed = true

		// The folders new in it, which may have their listing next
		for i in count ..< len(ws.nodes) {
			child := &ws.nodes[i]
			if !child.is_dir do continue

			folders[path_key(child.path, context.temp_allocator)] = i
			if at, wanted := slice.linear_search(ws.expand[:], child.path); wanted {
				delete(ws.expand[at])
				unordered_remove(&ws.expand, at)
				child.expanded = true
				child.asked = true
			}
		}
	}

	// Those loaded may have gone
	if removed {
		drop_unreachable(ws)
		ws.loaded_version += 1
	}
	rebuild_visible(ws)
}


// Gives a folder's node the listed entries as children, keeping the nodes of
// those it had. Returns true if some are gone (left unreachable)
@(private = "file")
update_children :: proc(ws: ^Workspace, index: int, entries: []listing.Dir_Entry) -> bool {
	old := ws.nodes[index].children
	by_name := make(map[string]int, allocator = context.temp_allocator)
	for child in old {
		by_name[ws.nodes[child].name] = child
	}

	children := make([dynamic]int, 0, len(entries))
	for entry in entries {
		child, had := by_name[entry.name]
		if had && ws.nodes[child].is_dir == entry.is_dir {
			delete_key(&by_name, entry.name)
		} else {
			child = add_node(ws, index, entry)
		}
		append(&children, child)
	}

	delete(old)
	ws.nodes[index].children = children
	return len(by_name) > 0
}


// A file or folder has a new name in its folder: its row takes it at once, and
// what is open in it stays, before the disk is read again
workspace_renamed :: proc(ws: ^Workspace, from, to: string) {
	index, parent, found := child_with_path(ws, from)
	if !found do return

	for &n in ws.nodes {
		if !path_within(n.path, from) do continue

		path := strings.concatenate({to, n.path[len(from):]})
		delete(n.path)
		n.path = path
	}
	delete(ws.nodes[index].name)
	ws.nodes[index].name = strings.clone(filepath.base(to))
	sort_children(ws, parent)

	// A listing read before this has the old name
	ws.nodes[parent].listed = time.tick_now()
	ws.loaded_version += 1
	rebuild_visible(ws)
}


// A file or folder was deleted: its row goes at once, with those under it
workspace_removed :: proc(ws: ^Workspace, path: string) {
	index, parent, found := child_with_path(ws, path)
	if !found do return

	children := &ws.nodes[parent].children
	at, _ := slice.linear_search(children[:], index)
	ordered_remove(children, at)

	ws.nodes[parent].listed = time.tick_now()
	drop_unreachable(ws)
	ws.loaded_version += 1
	rebuild_visible(ws)
}


// Whether the tree has a file or folder at `path` (from its listings: no disk
// access)
workspace_has :: proc(ws: ^Workspace, path: string) -> bool {
	for node in ws.nodes {
		if same_path(node.path, path) do return true
	}
	return false
}


@(private = "file")
child_with_path :: proc(ws: ^Workspace, path: string) -> (index, parent: int, found: bool) {
	for n, i in ws.nodes {
		for child in n.children {
			if ws.nodes[child].path == path do return child, i, true
		}
	}
	return
}


// Puts a folder's children in the order a listing has them
@(private = "file")
sort_children :: proc(ws: ^Workspace, parent: int) {
	Child :: struct {
		using entry: listing.Dir_Entry,
		index:       int,
	}

	children := ws.nodes[parent].children[:]
	sorted := make([]Child, len(children), context.temp_allocator)
	for index, i in children {
		n := ws.nodes[index]
		sorted[i] = {{name = n.name, is_dir = n.is_dir}, index}
	}
	slice.stable_sort_by(sorted, proc(a, b: Child) -> bool {
		return listing.dir_entry_less(a, b)
	})
	for child, i in sorted do children[i] = child.index
}


// Frees the nodes no longer reachable from the root, keeping the order of the
// rest (the root stays first)
@(private = "file")
drop_unreachable :: proc(ws: ^Workspace) {
	// Reachable from the root
	reachable := make([]bool, len(ws.nodes), context.temp_allocator)
	stack := make([dynamic]int, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		i := pop(&stack)
		reachable[i] = true
		append(&stack, ..ws.nodes[i].children[:])
	}

	// Kept nodes move down; the rest are freed
	new_index := make([]int, len(ws.nodes), context.temp_allocator)
	kept := 0
	for i in 0 ..< len(ws.nodes) {
		n := ws.nodes[i]
		if !reachable[i] {
			delete(n.name)
			delete(n.path)
			delete(n.children)
			continue
		}

		new_index[i] = kept
		ws.nodes[kept] = n
		kept += 1
	}
	resize(&ws.nodes, kept)

	for &n in ws.nodes {
		for &child in n.children do child = new_index[child]
	}
}


@(private = "file")
rebuild_visible :: proc(ws: ^Workspace) {
	clear(&ws.visible)
	add_visible(ws, 0)
}


// Adds the children of a node to the visible list, and theirs while expanded
@(private = "file")
add_visible :: proc(ws: ^Workspace, index: int) {
	for child in ws.nodes[index].children {
		append(&ws.visible, child)
		if ws.nodes[child].expanded do add_visible(ws, child)
	}
}


// --- The system's dialogs ----------------------------------------------------------

// A path chosen in one of the system's dialogs. SDL may call the dialog's
// callback on another thread, so the path is handed over through a mutex and
// taken on the main thread
Dialog_Pick :: struct {
	mutex: sync.Mutex,
	path:  string,
}


// The dialogs' callback: hands the path chosen to the ^Dialog_Pick in `userdata`
dialog_picked :: proc "c" (userdata: rawptr, filelist: [^]cstring, filter: i32) {
	context = g.ctx

	// An error, or cancelled
	if filelist == nil || filelist[0] == nil {
		return
	}

	pick := (^Dialog_Pick)(userdata)
	sync.lock(&pick.mutex)
	delete(pick.path)
	pick.path = strings.clone_from_cstring(filelist[0])
	sync.unlock(&pick.mutex)

	wake_main_loop(nil)
}


// The path chosen since the last call, if any; owned
dialog_take :: proc(pick: ^Dialog_Pick) -> (path: string, ok: bool) {
	sync.guard(&pick.mutex)
	path, pick.path = pick.path, ""
	return path, path != ""
}


@(private = "file")
picked_folder: Dialog_Pick

// What the folder dialog was shown for: the folder opens in another window
@(private = "file")
picked_for_new_window: bool


// Shows the system's folder dialog; the folder chosen opens in this window,
// or with `new_window` in another (take_picked_folder)
show_open_folder_dialog :: proc(new_window := false) {
	picked_for_new_window = new_window
	location := strings.clone_to_cstring(g.workspace.root, context.temp_allocator)
	sdl.ShowOpenFolderDialog(dialog_picked, &picked_folder, g.window, location, false)
}


// Returns a folder chosen in the dialog since the last call, if any, and
// whether it is for another window. Caller owns the string
take_picked_folder :: proc() -> (path: string, new_window, ok: bool) {
	path, ok = dialog_take(&picked_folder)
	return path, picked_for_new_window, ok
}
