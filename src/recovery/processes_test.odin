package recovery

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Copies between typos that are processes of their own: this test program, started
// again, stands for the other one


// Names the folder a child works in, and what it does there
@(private = "file")
CHILD_ENV :: "TYPO_TEST_COPIES_CHILD"

// Copies two typos race for
@(private = "file")
RACED :: 40

@(private = "file")
WAIT :: 20 * time.Second


// In the child, before any test runs: "hold" keeps a copy until it is killed,
// "race" takes over every copy it can once the folder has a file named "go"
@(init, private = "file")
child :: proc "contextless" () {
	context = runtime.default_context()
	asked := os.get_env(CHILD_ENV, context.temp_allocator)
	if asked == "" do return

	what, _, folder := strings.partition(asked, "|")
	f: Folder
	folder_init(&f, folder)
	switch what {
	case "hold":
		text := "typed and never saved"
		_ = put(&f, new_document(&f), FACTS_OF_CHILD, {transmute([]u8)text})
		time.sleep(WAIT)
	case "race":
		file_with(folder, "ready", "")
		for !os.exists(in_folder(folder, "go")) {}
		for found in orphans(&f) do claim(&f, found[0], 1)
		file_with(folder, "done", "")
		time.sleep(WAIT) // its copies stay a running typo's
	}
	os.exit(0)
}

@(private = "file")
FACTS_OF_CHILD :: Facts {
	path = "C:/project/a.txt",
}


@(private = "file")
file_with :: proc(dir, name, text: string) {
	_ = os.write_entire_file(in_folder(dir, name), transmute([]u8)text)
}


@(private = "file")
start_child :: proc(t: ^testing.T, what, folder: string) -> (p: os.Process, ok: bool) {
	exe, _ := os.get_executable_path(context.temp_allocator)
	env, _ := os.environ(context.temp_allocator)
	asked := fmt.tprintf("%s=%s|%s", CHILD_ENV, what, folder)
	with := make([dynamic]string, context.temp_allocator)
	append(&with, ..env)
	append(&with, asked)

	err: os.Error
	p, err = os.process_start({command = {exe}, env = with[:]})
	testing.expect(t, err == nil, "the child didn't start")
	return p, err == nil
}


@(private = "file")
folder_begin :: proc(f: ^Folder) -> (dir: string) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ = os.make_directory_temp(base, "typo-unsaved", context.temp_allocator)
	folder_init(f, dir)
	return
}


@(private = "file")
wait_for :: proc(folder, name: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		for found in list(folder) {
			if strings.has_suffix(found, name) do return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}


@(private = "file")
list :: proc(folder: string) -> []string {
	infos, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	names := make([]string, len(infos), context.temp_allocator)
	for info, i in infos do names[i] = info.name
	return names
}


// A typo's copy is its own while it runs, and left behind once it is killed
@(test)
test_copy_of_a_killed_process :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(&f)
	defer {
		folder_destroy(&f)
		_ = os.remove_all(dir)
		free_all(context.temp_allocator)
	}

	p, ok := start_child(t, "hold", dir)
	if !ok do return
	testing.expect(t, wait_for(dir, EXT), "the child made no copy")
	testing.expect_value(t, len(orphans(&f)), 0)

	_ = os.process_kill(p)
	_, _ = os.process_wait(p)
	left := orphans(&f)
	testing.expect_value(t, len(left), 1)
	if len(left) != 1 do return

	taken, claimed := claim(&f, left[0][0], 1)
	testing.expect(t, claimed)
	_, text, state := read(taken_path(&f, taken), context.temp_allocator)
	testing.expect_value(t, state, State.Whole)
	testing.expect_value(t, string(text), "typed and never saved")
}


// Two typos start at once after a crash: each copy goes to one of them, and none
// is lost
@(test)
test_two_processes_race :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(&f)
	defer {
		folder_destroy(&f)
		_ = os.remove_all(dir)
		free_all(context.temp_allocator)
	}
	for i in 0 ..< RACED {
		name := Name{owner = {2147483646, 1}, document = u64(i), generation = 1}
		testing.expect_value(t, write(path_of(dir, name), FACTS_OF_CHILD, nil), "")
	}

	p, ok := start_child(t, "race", dir)
	if !ok do return
	testing.expect(t, wait_for(dir, "ready"))
	file_with(dir, "go", "")
	mine := 0
	for found in orphans(&f) {
		_, claimed := claim(&f, found[0], 1)
		if claimed do mine += 1
	}
	testing.expect(t, wait_for(dir, "done"))

	theirs := 0
	own_id := os.get_pid()
	for file in list(dir) {
		name, is_copy := name_parse(file)
		if !is_copy do continue
		testing.expect(t, name.owner.pid == p.pid || name.owner.pid == own_id, file)
		if name.owner.pid == p.pid do theirs += 1
	}
	testing.expect_value(t, mine + theirs, RACED)
	testing.expect_value(t, len(orphans(&f)), 0)

	_ = os.process_kill(p)
	_, _ = os.process_wait(p)
	testing.expect_value(t, len(orphans(&f)), theirs)
}
