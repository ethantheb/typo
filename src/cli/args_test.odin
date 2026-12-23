package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../ipc"

// typo's command line: options, "--", unknown options, places (file:line:col)
// and the arguments read as Unicode


@(test)
test_options_parse :: proc(t: ^testing.T) {
	args, problem := parse_args({"-n", "--wait", "-t", "--empty", "notes.md"})
	defer args_destroy(&args)
	testing.expect_value(t, problem, "")
	testing.expect(t, args.new_window && args.wait && args.terminal && args.empty)
	testing.expect(t, !args.reuse_window && !args.help && !args.version && !args.perf)
	testing.expect_value(t, len(args.paths), 1)
	testing.expect_value(t, args.paths[0], "notes.md")

	// Every spelling of each
	Case :: struct {
		arg:  string,
		want: Args,
	}
	cases := [?]Case {
		{"--help", {help = true}},
		{"-h", {help = true}},
		{"--version", {version = true}},
		{"-v", {version = true}},
		{"--new-window", {new_window = true}},
		{"--new", {new_window = true}},
		{"-n", {new_window = true}},
		{"--reuse-window", {reuse_window = true}},
		{"-r", {reuse_window = true}},
		{"--wait", {wait = true}},
		{"-w", {wait = true}},
		{"--terminal", {terminal = true}},
		{"-t", {terminal = true}},
		{"--empty", {empty = true}},
		{"--perf", {perf = true}},
	}
	for c in cases {
		got, p := parse_args({c.arg})
		testing.expectf(t, p == "", "%s: %q", c.arg, p)
		testing.expect_value(t, flags_of(got), flags_of(c.want))
		args_destroy(&got)
	}

	// --after takes a process id
	after, after_problem := parse_args({"--after", "1234", `C:\work`})
	testing.expect_value(t, after_problem, "")
	testing.expect_value(t, after.after, 1234)
	testing.expect_value(t, len(after.paths), 1)
	args_destroy(&after)

	bad: Args
	bad, after_problem = parse_args({"--after"})
	testing.expect_value(t, after_problem, "--after takes a process id")
	args_destroy(&bad)
	bad, after_problem = parse_args({"--after", "x"})
	testing.expect_value(t, after_problem, "--after takes a process id")
	args_destroy(&bad)
	free_all(context.temp_allocator)
}


// An option typo doesn't have is a problem naming it, never a file to open;
// "--" makes what follows paths, dashes and all
@(test)
test_unknown_options_and_double_dash :: proc(t: ^testing.T) {
	Case :: struct {
		argv:    []string,
		problem: string,
	}
	cases := [?]Case {
		{{"--foo"}, "unknown option --foo"},
		{{"-x", "notes.md"}, "unknown option -x"},
		{{"-nw"}, "unknown option -nw"},
		{{"notes.md", "--goto"}, "unknown option --goto"},
		{{"--foo", "--bar"}, "unknown option --foo"},
		{{"-"}, "reading a file from stdin (-) isn't supported"},
		{{"-n", "-r"}, "--new-window and --reuse-window don't go together"},
	}
	for c in cases {
		args, problem := parse_args(c.argv)
		testing.expectf(t, problem == c.problem, "%v: %q, want %q", c.argv, problem, c.problem)
		args_destroy(&args)
	}

	// After "--", everything is a path
	args, problem := parse_args({"-n", "--", "--weird-name", "-", "-h", "--"})
	defer args_destroy(&args)
	testing.expect_value(t, problem, "")
	testing.expect(t, args.new_window && !args.help)
	want := []string{"--weird-name", "-", "-h", "--"}
	testing.expect_value(t, len(args.paths), len(want))
	for w, i in want {
		if i < len(args.paths) do testing.expect_value(t, args.paths[i], w)
	}
	free_all(context.temp_allocator)
}


// file:line and file:line:column, as compilers write them; a drive's colon,
// the long form's, and anything that isn't digits stay in the path
@(test)
test_split_place :: proc(t: ^testing.T) {
	Case :: struct {
		arg, path:    string,
		line, column: int,
	}
	BIG :: "99999999999999999999999999"
	cases := [?]Case {
		{"notes.md", "notes.md", 0, 0},
		{"notes.md:12", "notes.md", 12, 0},
		{"notes.md:12:5", "notes.md", 12, 5},
		{"src/a.odin:3:1:9", "src/a.odin:3", 1, 9}, // two places at most
		{"notes.md:", "notes.md:", 0, 0},
		{"notes.md:x", "notes.md:x", 0, 0},
		{"notes.md:12:", "notes.md:12:", 0, 0},
		{"notes.md:-3", "notes.md:-3", 0, 0},
		{"notes.md:+3", "notes.md:+3", 0, 0},
		{"notes.md:1_000", "notes.md:1_000", 0, 0},
		{"a:b:12", "a:b", 12, 0},
		{"notes.md:0", "notes.md", 0, 0},
		{"notes.md:0:4", "notes.md", 0, 4},
		{"notes.md:" + BIG, "notes.md", max(int), 0}, // saturates
		{"notes.md:7:" + BIG, "notes.md", 7, max(int)},
		{"", "", 0, 0},
		{":12", "", 12, 0},
	}
	for c in cases {
		path, line, column := split_place(c.arg)
		ok := path == c.path && line == c.line && column == c.column
		testing.expectf(
			t,
			ok,
			"%q: got %q %d %d, want %q %d %d",
			c.arg,
			path,
			line,
			column,
			c.path,
			c.line,
			c.column,
		)
	}
}


@(test)
test_split_place_windows_paths :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		return
	}

	Case :: struct {
		arg, path:    string,
		line, column: int,
	}
	cases := [?]Case {
		{`C:\x.txt:12`, `C:\x.txt`, 12, 0},
		{`C:\x.txt:12:3`, `C:\x.txt`, 12, 3},
		{`C:\x.txt`, `C:\x.txt`, 0, 0},
		{`c:/x.txt:4`, `c:/x.txt`, 4, 0},
		{`C:12`, `C:12`, 0, 0},       // drive-relative, not line 12 of "C"
		{`C:12:5`, `C:12`, 5, 0},
		{`C:`, `C:`, 0, 0},
		{`\\server\share\x.txt:12:3`, `\\server\share\x.txt`, 12, 3},
		{`\\server\share\x.txt`, `\\server\share\x.txt`, 0, 0},
		{`\\?\C:\x.txt:7`, `\\?\C:\x.txt`, 7, 0},
		{`\\?\C:7`, `\\?\C:7`, 0, 0},
		{`\\.\C:\x.txt:7:2`, `\\.\C:\x.txt`, 7, 2},
		{`x\C:5`, `x\C`, 5, 0}, // a colon after a folder isn't a drive's
	}
	for c in cases {
		path, line, column := split_place(c.arg)
		ok := path == c.path && line == c.line && column == c.column
		testing.expectf(t, ok, "%q: got %q %d %d", c.arg, path, line, column)
	}
}


// The arguments carry each path's place; a path whose name really ends in
// digits after a colon is put back as typed once it turns out to be there
@(test)
test_places_resolve :: proc(t: ^testing.T) {
	dir := temp_folder("places")
	defer os.remove_all(dir)

	plain := fmt.tprintf("%s%cnotes.md", dir, os.Path_Separator)
	_ = os.write_entire_file(plain, transmute([]u8)string("one\ntwo\n"))

	args, problem := parse_args({fmt.tprintf("%s:2:3", plain), plain, "missing.md:9"})
	defer args_destroy(&args)
	testing.expect_value(t, problem, "")
	resolve_places(&args)
	testing.expect_value(t, args.paths[0], plain)
	testing.expect_value(t, args.places[0], ipc.Place{2, 3})
	testing.expect_value(t, args.places[1], ipc.Place{})
	testing.expect_value(t, args.paths[2], "missing.md") // opens as a new file at line 9
	testing.expect_value(t, args.places[2], ipc.Place{9, 0})

	// A name with a colon (not possible on Windows, where it names a stream)
	when ODIN_OS != .Windows {
		odd := fmt.tprintf("%s/build:12", dir)
		_ = os.write_entire_file(odd, transmute([]u8)string("x"))
		colon, _ := parse_args({odd})
		defer args_destroy(&colon)
		resolve_places(&colon)
		testing.expect_value(t, colon.paths[0], odd)
		testing.expect_value(t, colon.places[0], ipc.Place{})
	}
	free_all(context.temp_allocator)
}


// The window a waiting typo starts gets the same files, at their places, and
// doesn't send them on
@(test)
test_window_command :: proc(t: ^testing.T) {
	args, _ := parse_args({"-w", "-t", "folder", "a.md:3", "b.md:4:2", "-n"})
	defer args_destroy(&args)

	got := strings.join(window_command(args, "typo.exe"), " ", context.temp_allocator)
	testing.expect_value(t, got, "typo.exe --new-window --terminal -- folder a.md:3 b.md:4:2")
	free_all(context.temp_allocator)
}


// The arguments arrive as Unicode: a real child process given characters
// outside the ANSI code page ("ж"), and one inside it that isn't ASCII ("§"),
// reads them back as typed
@(test)
test_command_line_is_unicode :: proc(t: ^testing.T) {
	dir := temp_folder("argv")
	defer os.remove_all(dir)
	out := fmt.tprintf("%s%cargv.txt", dir, os.Path_Separator)

	exe, err := os.get_executable_path(context.temp_allocator)
	testing.expect(t, err == nil)
	typed := []string{"ж§é.txt", "notes.md:3", "日本"}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, exe)
	append(&command, ..typed)

	// The child writes what it read and exits (echo_command_line)
	sync.lock(&child_env)
	os.set_env(ECHO_ENV, out)
	p, start_err := os.process_start({command = command[:]})
	os.unset_env(ECHO_ENV)
	sync.unlock(&child_env)
	testing.expect(t, start_err == nil)
	if start_err != nil do return
	_, _ = os.process_wait(p)

	data, read_err := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, read_err == nil)
	testing.expect_value(t, string(data), strings.join(typed, "\n", context.temp_allocator))
	free_all(context.temp_allocator)
}


// Held while a test's environment tells the children it starts what to be:
// the environment is the process's, and tests run at once
@(private = "file")
child_env: sync.Mutex


// Names the file a test's child writes its command line to
@(private = "file")
ECHO_ENV :: "TYPO_TEST_ECHO_ARGS"


// In the child of test_command_line_is_unicode (this test program, started
// again): writes the arguments it reads, one per line, and exits before any
// test runs
@(init, private = "file")
echo_command_line :: proc "contextless" () {
	context = runtime.default_context()
	out := os.get_env(ECHO_ENV, context.temp_allocator)
	if out == "" do return

	argv := command_line()
	text := strings.join(argv[1:], "\n", context.temp_allocator)
	_ = os.write_entire_file(out, transmute([]u8)text)
	os.exit(0)
}


// `typo --wait` outside typo's terminals starts a window of its own, finds its
// endpoint once it lists it (here after a few polls) and waits for its files:
// a real child process (this test program, as a window) answers the request
@(test)
test_wait_starts_its_own_window :: proc(t: ^testing.T) {
	if !ipc.HOLDS_CONNECTIONS do return

	dir := temp_folder("wait")
	defer os.remove_all(dir)
	out := fmt.tprintf("%s%cwaited.txt", dir, os.Path_Separator)
	file := fmt.tprintf("%s%cnotes.md", dir, os.Path_Separator)
	_ = os.write_entire_file(file, transmute([]u8)string("one\n"))

	exe, err := os.get_executable_path(context.temp_allocator)
	testing.expect(t, err == nil)

	// The child answers as a window would (fake_window)
	args := Args{paths = {file}, places = {{line = 1}}, wait = true}
	sync.lock(&child_env)
	os.set_env(WINDOW_ENV, out)
	code := start_window(args, exe, wait = true)
	os.unset_env(WINDOW_ENV)
	sync.unlock(&child_env)
	testing.expect_value(t, code, 0)

	data, read_err := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, read_err == nil)
	testing.expect_value(t, string(data), file)
	free_all(context.temp_allocator)
}


// Names the file test_wait_starts_its_own_window's child writes the paths
// it was asked to wait for to
@(private = "file")
WINDOW_ENV :: "TYPO_TEST_FAKE_WINDOW"


// The file fake_window writes to
@(private = "file")
fake_out: string


// In the child of test_wait_starts_its_own_window: lists an endpoint for its
// pid only after a while, as a window starting up does, answers the first
// request, writing its paths, and exits before any test runs
@(init, private = "file")
fake_window :: proc "contextless" () {
	context = runtime.default_context()
	out := os.get_env(WINDOW_ENV, context.temp_allocator)
	if out == "" do return
	fake_out = out

	// Up after the parent has polled a few times
	time.sleep(400 * time.Millisecond)
	server: ipc.Server
	if !ipc.server_start(&server, answer_wait, nil) do os.exit(1)
	name := ipc.project_name(out)
	ipc.project_register(name, server.endpoint)

	// Until the request is answered (or the parent gave up)
	for _ in 0 ..< 200 {
		if os.exists(out) do break
		time.sleep(50 * time.Millisecond)
	}
	time.sleep(200 * time.Millisecond)

	ipc.project_unregister(name)
	ipc.server_stop(&server)
	os.exit(0)
}


// fake_window's answer: writes the paths, and the files are closed at once
@(private = "file")
answer_wait :: proc(req: ipc.Request, userdata: rawptr) -> ipc.Reply {
	text := strings.join(req.paths, "\n", context.temp_allocator)
	_ = os.write_entire_file(fake_out, transmute([]u8)text)

	closed := ipc.slot_new()
	ipc.slot_fill(closed, .Ok, "")
	ipc.slot_release(closed)
	return {ok = true, wait = closed}
}


@(private = "file")
temp_folder :: proc(name: string) -> string {
	tmp := os.temp_directory(context.temp_allocator) or_else "."
	dir := fmt.tprintf("%s%ctypo-cli-%s-%d", tmp, os.Path_Separator, name, os.get_pid())
	_ = os.make_directory_all(dir)
	return dir
}


@(private = "file")
Flags :: struct {
	terminal, new_window, reuse_window, wait, empty, help, version, perf: bool,
	after: int,
}


// The flags of parsed arguments, paths left out, for comparing
@(private = "file")
flags_of :: proc(a: Args) -> Flags {
	return {
		terminal = a.terminal,
		new_window = a.new_window,
		reuse_window = a.reuse_window,
		wait = a.wait,
		empty = a.empty,
		help = a.help,
		version = a.version,
		perf = a.perf,
		after = a.after,
	}
}
