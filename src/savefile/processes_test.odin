package savefile

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// Two typos starting at once after a crash: this test program, started again,
// stands for each


// Names the folder a child works in
@(private = "file")
CHILD_ENV :: "TYPO_TEST_SAVES_CHILD"

// Saves cut short that they race for
@(private = "file")
RACED :: 60

@(private = "file")
WAIT :: 20 * time.Second


// In the child, before any test runs: ends the saves cut short once the folder has
// a file named "go", and leaves a file named by how many it told of
@(init, private = "file")
child :: proc "contextless" () {
	context = runtime.default_context()
	dir := os.get_env(CHILD_ENV, context.temp_allocator)
	if dir == "" do return

	journal_set(in_dir(dir, "saves"))
	_ = os.write_entire_file(in_dir(dir, fmt.tprintf("%d.ready", os.get_pid())), "")
	start := time.tick_now()
	for !os.exists(in_dir(dir, "go")) {
		if time.tick_since(start) > WAIT do os.exit(1)
	}
	told := recover()
	done := fmt.tprintf("%d-%d.done", os.get_pid(), len(told))
	_ = os.write_entire_file(in_dir(dir, done), "")
	time.sleep(WAIT) // what it told of stays a running typo's
	os.exit(0)
}


@(private = "file")
in_dir :: proc(dir, name: string) -> string {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	return path
}


// The names in a folder that end so, waiting until there are `count` (temp)
@(private = "file")
wait_for :: proc(dir, ending: string, count: int) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		clear(&names)
		infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
		for info in infos {
			if strings.has_suffix(info.name, ending) do append(&names, info.name)
		}
		if len(names) >= count do break
		time.sleep(time.Millisecond)
	}
	return names[:]
}


// Each save cut short is ended, and told of, by one of them
@(test)
test_two_processes_recover :: proc(t: ^testing.T) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-saves", context.temp_allocator)
	defer {
		test_journal = ""
		_ = os.remove_all(dir)
		free_all(context.temp_allocator)
	}

	test_journal = in_dir(dir, "saves")
	for i in 0 ..< RACED {
		path := in_dir(dir, fmt.tprintf("%d.txt", i))
		_ = os.write_entire_file(path, "the original")
		text := "the new text"
		test_stop = .Written
		problem := save(path, {transmute([]u8)text})
		test_stop = .None
		testing.expect_value(t, problem, STOPPED)
	}
	testing.expect_value(t, len(wait_for(test_journal, ".save", RACED)), RACED)

	exe, _ := os.get_executable_path(context.temp_allocator)
	env := make([dynamic]string, context.temp_allocator)
	inherited, _ := os.environ(context.temp_allocator)
	append(&env, ..inherited)
	append(&env, fmt.tprintf("%s=%s", CHILD_ENV, dir))
	children: [2]os.Process
	for &p in children {
		err: os.Error
		p, err = os.process_start({command = {exe}, env = env[:]})
		testing.expect(t, err == nil, "a child didn't start")
	}
	testing.expect_value(t, len(wait_for(dir, ".ready", 2)), 2)
	_ = os.write_entire_file(in_dir(dir, "go"), "")

	told := 0
	done := wait_for(dir, ".done", 2)
	testing.expect_value(t, len(done), 2)
	for name in done {
		_, _, count := strings.partition(strings.trim_suffix(name, ".done"), "-")
		told += strconv.parse_int(count, 10) or_else 0
	}
	testing.expect_value(t, told, RACED)
	testing.expect_value(t, len(wait_for(test_journal, ".save", RACED)), RACED)

	for p in children {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
	}
}
