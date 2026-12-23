package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "../vendor/sdl3"

// The tree's folders read on the lister thread, and new files made on the
// writer thread: a folder's rows come with it shown open, folders to open that
// aren't listed yet open as they come, a refresh keeps what is open, and the
// field a new file is named in waits for it


// The tree on a folder holding dir/deep/file.txt, a.txt and b.txt, its first
// listing on its way; and what undoes it
@(private = "file")
tree_open :: proc(name: string) -> (root: string) {
	root = temp_project(name)
	write_in(in_dir(root, "dir", "deep"), "file.txt", "")
	write_in(root, "a.txt", "")
	write_in(root, "b.txt", "")
	io_init()
	workspace_open(&g.workspace, root)
	return root
}


@(private = "file")
tree_close :: proc(root: string) {
	rename_destroy()
	workspace_destroy(&g.workspace)
	g.workspace = {}
	io_destroy()
	_ = os.remove_all(root)
}


@(private = "file")
rows :: proc() -> string {
	names := make([dynamic]string, context.temp_allocator)
	for i in g.workspace.visible do append(&names, g.workspace.nodes[i].name)
	return strings.join(names[:], " ", context.temp_allocator)
}


@(private = "file")
row_index :: proc(path: string) -> int {
	for n, i in g.workspace.nodes {
		if n.path == path do return i
	}
	return -1
}


@(private = "file")
shown_open :: proc(path: string) -> bool {
	i := row_index(path)
	return i >= 0 && node_open(&g.workspace, g.workspace.nodes[i])
}


@(test)
test_tree_folder_opens_with_its_rows :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-lister")
	defer tree_close(root)
	ws := &g.workspace

	testing.expect_value(t, rows(), "")
	testing.expect(t, workspace_busy(ws), "the window wouldn't wait for the tree")
	workspace_wait()
	testing.expect_value(t, rows(), "dir a.txt b.txt")

	// Not shown open before its rows are there
	dir := in_dir(root, "dir")
	workspace_toggle(ws, row_index(dir))
	testing.expect(t, !shown_open(dir), "shown open without its rows")
	testing.expect_value(t, rows(), "dir a.txt b.txt")
	workspace_wait()
	testing.expect(t, shown_open(dir), "it didn't open")
	testing.expect_value(t, rows(), "dir deep a.txt b.txt")

	// Collapsed again before they come: it stays closed
	deep := in_dir(dir, "deep")
	workspace_toggle(ws, row_index(deep))
	workspace_toggle(ws, row_index(deep))
	workspace_wait()
	testing.expect(t, !shown_open(deep), "it opened after all")
	testing.expect_value(t, rows(), "dir deep a.txt b.txt")
}


// Folders restored, and a file revealed, while the tree is still being read
@(test)
test_tree_opens_what_comes :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-coming")
	defer tree_close(root)
	dir, deep := in_dir(root, "dir"), in_dir(root, "dir", "deep")

	workspace_expand(&g.workspace, {dir, deep, in_dir(root, "gone")})
	workspace_wait()
	testing.expect_value(t, rows(), "dir deep file.txt a.txt b.txt")
	testing.expect_value(t, len(g.workspace.expand), 0)

	workspace_open(&g.workspace, strings.clone(root, context.temp_allocator))
	workspace_reveal(&g.workspace, in_dir(deep, "file.txt"))
	workspace_wait()
	testing.expect_value(t, rows(), "dir deep file.txt a.txt b.txt")

	// Another folder opened meanwhile: the first one's listings are dropped
	workspace_open(&g.workspace, strings.clone(root, context.temp_allocator))
	workspace_open(&g.workspace, dir)
	workspace_wait()
	testing.expect_value(t, rows(), "deep")
}


// A refresh keeps the rows until the folders are read again, and what is open;
// a rename and a delete show at once; a listing read before them is dropped
@(test)
test_tree_refreshes_in_place :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-refresh")
	defer tree_close(root)
	ws := &g.workspace
	dir := in_dir(root, "dir")
	workspace_expand(ws, {dir})
	workspace_wait()

	write_in(root, "c.txt", "")
	workspace_refresh(ws)
	testing.expect_value(t, rows(), "dir deep a.txt b.txt")
	workspace_wait()
	testing.expect_value(t, rows(), "dir deep a.txt b.txt c.txt")

	// Read before the changes, landing after them
	old, _ := folder_listing_read(root)
	defer folder_listing_destroy(old)
	time.sleep(time.Millisecond)
	workspace_renamed(ws, dir, in_dir(root, "zone"))
	workspace_removed(ws, in_dir(root, "a.txt"))
	testing.expect_value(t, rows(), "zone deep b.txt c.txt")
	testing.expect(t, row_index(in_dir(root, "zone", "deep")) >= 0, "the paths in it stayed")
	workspace_apply_listings(ws, {old})
	testing.expect_value(t, rows(), "zone deep b.txt c.txt")
}


// Enter on a new entry's name: the field stays until it is made, and its row
// is there as the field goes; a name taken is refused in the field, and Esc
// lets go of one on its way
@(test)
test_new_entry_waits_for_the_writer :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-create")
	defer tree_close(root)
	workspace_wait()
	r := &g.rename

	// Naming it opens its folder, before the folder's rows are there
	dir := in_dir(root, "dir")
	create_start(dir, folder = true)
	workspace_wait()
	testing.expect(t, shown_open(dir), "its folder didn't open")

	enter_name("deep")
	testing.expect(t, r.active && r.creating != 0 && r.error == "", "not made by the writer")
	wait_created()
	refused := r.active && r.creating == 0 && r.error == "deep already exists."
	testing.expectf(t, refused, "%v %q", r.active, r.error)

	line_edit_clear(&r.edit)
	enter_name("new/inner")
	testing.expect(t, r.active, "the field went before its row came")
	wait_created()
	testing.expect(t, !r.active, "the field stayed")
	testing.expect_value(t, rows(), "dir deep new inner a.txt b.txt")
	testing.expect(t, os.is_dir(in_dir(dir, "new", "inner")), "it wasn't made")

	// A file, let go of: made, and not opened
	create_start(root, folder = false)
	enter_name("late.txt")
	escape := sdl.Event{key = {type = .KEY_DOWN, key = sdl.K_ESCAPE}}
	rename_handle_event(&escape)
	testing.expect(t, !r.active, "Esc didn't let go")
	wait_created()
	workspace_wait()
	listed := slice.contains(strings.split(rows(), " ", context.temp_allocator), "late.txt")
	testing.expect(t, listed, fmt.tprintf("rows %s", rows()))
	testing.expect_value(t, len(g.panes.open), 0)
}


// Waits for the writer to finish, and takes what it made
@(private = "file")
wait_created :: proc() {
	wait_for_saves()
	file_load_frame()
}


// Leaving the field with a press while its entry is made: it has no keys from
// then on, and goes once the entry is there
@(test)
test_new_entry_left_with_a_press :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-left")
	defer tree_close(root)
	workspace_wait()
	r := &g.rename

	create_start(root, folder = true)
	enter_name("new")
	testing.expect(t, rename_has_keys(), "the field lost the keys on Enter")

	rename_leave()
	testing.expect(t, r.active && r.creating != 0, "the field went early")
	testing.expect(t, !field_has_keys() && keys_holder() != .Rename, "it keeps the keys")
	x := sdl.Event{key = {type = .KEY_DOWN, key = sdl.K_X}}
	typed := text_event("x")
	testing.expect(t, !rename_handle_event(&x) && !rename_handle_event(&typed), "it takes keys")
	testing.expect_value(t, line_edit_string(&r.edit), "new")

	wait_created()
	testing.expect(t, !r.active, "the field stayed")
	testing.expect(t, row_index(in_dir(root, "new")) >= 0, "it isn't in the tree")
}


// Quitting, and opening another folder, wait for no folder nobody will see
@(test)
test_lister_stops :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := tree_open("tree-stops")
	defer tree_close(root)
	workspace_wait()

	ask_for_many(root)
	start := time.tick_now()
	workspace_open(&g.workspace, strings.clone(root, context.temp_allocator))
	workspace_wait()
	switched := time.tick_since(start)
	testing.expectf(t, switched < MANY_LIMIT, "the next folder's tree took %v", switched)
	testing.expect_value(t, rows(), "dir a.txt b.txt")

	ask_for_many(root)
	start = time.tick_now()
	io_destroy()
	quit := time.tick_since(start)
	testing.expectf(t, quit < MANY_LIMIT, "quitting took %v", quit)
}


@(private = "file")
MANY_LIMIT :: 500 * time.Millisecond // of seconds they take


// Asks for more folders than are read in seconds, one job under way and another
// waiting
@(private = "file")
ask_for_many :: proc(root: string) {
	for _ in 0 ..< 2 {
		job := List_Job{opened = g.workspace.opened, dirs = make([]string, 20_000)}
		for &dir in job.dirs do dir = strings.clone(root)
		_, _ = io_post_list(job, here = false)
	}
	time.sleep(20 * time.Millisecond)
}


// Types a name in the field and presses Enter
@(private = "file")
enter_name :: proc(name: string) {
	for i in 0 ..< len(name) {
		event := text_event(name[i:][:1])
		rename_handle_event(&event)
	}
	enter := sdl.Event{key = {type = .KEY_DOWN, key = sdl.K_RETURN}}
	rename_handle_event(&enter)
}
