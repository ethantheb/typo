package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "cli"
import "ipc"

// `typo file:line:column` puts the caret there once the file's text is in,
// opened at startup or sent from a terminal; `typo --wait` is answered once
// the file's pane closes


@(private = "file")
TEXT :: "one\ntwo\nçà va: ici\nfour\n"


// The caret lands on the line and column (characters, not bytes), for a file
// still loading and for one already open; a place past the end is clamped
@(test)
test_open_files_at_places :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer panes_destroy()

	file := temp_file("place", TEXT)
	other := temp_file("place-other", TEXT)
	defer os.remove(file)
	defer os.remove(other)

	// At startup: line 3, column 4 is after "çà "
	open_files_apply({paths = paths_of(file, other), places = places_of({3, 4}, {99, 99})})
	e := editor_of(file)
	testing.expect(t, e != nil, "not opened")
	if e == nil do return
	editor_wait_loaded(e)
	testing.expect_value(t, caret_of(e), strings.index(TEXT, "va:"))

	o := editor_of(other)
	editor_wait_loaded(o)
	testing.expect_value(t, caret_of(o), len(TEXT)) // the last line, its end

	// Again while open: the caret moves at once
	open_files_apply({paths = paths_of(file), places = places_of({2, 0})})
	testing.expect_value(t, caret_of(e), strings.index(TEXT, "two"))
}


// From a terminal: `typo --wait file:2:2` opens it there and returns once its
// pane has closed, not before
@(test)
test_forwarded_place_and_wait :: proc(t: ^testing.T) {
	when !ipc.HOLDS_CONNECTIONS {
		return
	}

	sync.guard(&app_state_lock)
	io_init()
	defer io_destroy()
	defer panes_destroy()

	file := temp_file("wait", TEXT)
	defer os.remove(file)

	// The window's listener, named in the environment as in its terminals
	permitted: Permissions_Fixture
	permissions_begin(&permitted)
	defer permissions_end(&permitted)
	ipc_init()
	env := ipc_shell_env()
	testing.expect_value(t, len(env), 1)
	_, _, endpoint := strings.partition(env[0] if len(env) == 1 else "", "=")
	os.set_env(ipc.ENV_NAME, endpoint)

	// typo --wait file:2:2, waiting on a thread of its own
	waiting := new(Waiting_Typo)
	defer free(waiting)
	waiting.argv = {"--wait", fmt.tprintf("%s:2:2", file)}
	th := thread.create_and_start_with_poly_data(waiting, run_waiting_typo)

	// The window opens it there
	e: ^Editor
	for _ in 0 ..< 500 {
		ipc_frame()
		if a, is_open := g.pending.(Open_Files); is_open {
			g.pending = nil
			open_files_apply(a)
		}
		e = editor_of(file)
		if e != nil do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, e != nil, "not opened")

	if e != nil {
		editor_wait_loaded(e)
		testing.expect_value(t, caret_of(e), strings.index(TEXT, "wo"))

		// Still waiting while it is open
		for _ in 0 ..< 20 {
			ipc_frame()
			time.sleep(5 * time.Millisecond)
		}
		testing.expect(t, !sync.atomic_load(&waiting.done), "returned while the file was open")

		// Its pane closes: answered
		pane_close(pane_with_file(file), ask = false)
		for _ in 0 ..< 400 {
			ipc_frame()
			if sync.atomic_load(&waiting.done) do break
			time.sleep(5 * time.Millisecond)
		}
		testing.expect(t, sync.atomic_load(&waiting.done), "didn't return once the file closed")
	}

	// The listener gone, whatever still waits returns
	os.unset_env(ipc.ENV_NAME)
	ipc_destroy()
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, waiting.code, 0)
}


@(private = "file")
Waiting_Typo :: struct {
	argv: []string,
	code: int,
	done: bool, // atomic
}


// What `typo <argv>` does before a window, in a typo terminal
@(private = "file")
run_waiting_typo :: proc(w: ^Waiting_Typo) {
	args, problem := cli.parse_args(w.argv)
	code, _ := cli.before_window(&args, problem)
	cli.args_destroy(&args)
	w.code = code
	free_all(context.temp_allocator)
	sync.atomic_store(&w.done, true)
}


@(private = "file")
editor_of :: proc(path: string) -> ^Editor {
	p := pane_with_file(path)
	if p == nil do return nil

	e, _ := p.content.(^Editor)
	return e
}


@(private = "file")
caret_of :: proc(e: ^Editor) -> int {
	return e.sels[e.primary].head
}


// Owned copies, as Open_Files takes them
@(private = "file")
paths_of :: proc(paths: ..string) -> []string {
	owned := make([]string, len(paths))
	for p, i in paths do owned[i] = strings.clone(p)
	return owned
}


@(private = "file")
places_of :: proc(places: ..ipc.Place) -> []ipc.Place {
	owned := make([]ipc.Place, len(places))
	copy(owned, places)
	return owned
}


// A temp file with the text, named by the test; removed by the caller
@(private = "file")
temp_file :: proc(name, text: string) -> string {
	dir := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s%ctypo-open-%s-%d.txt", dir, os.Path_Separator, name, os.get_pid())
	_ = os.write_entire_file(path, text)
	return path
}
