package herdr

// Terminals named from outside (a saved session): attached to, typed into and
// ended only once the core's own facts show they are what was expected

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"


// A terminal named by address is attached only if it is on the core named
// (never an empty id) and carries the labels asked for: one without labels
// (the user's own), one labeled for another project, and any named with no
// core, another core's id or another machine's address are refused or gone.
// Nothing typed into those reaches a terminal, before or after, and a kill
// through them, or of an address with any of those, ends nothing. The right
// one attaches, its project compared without case, and its kill ends it.
// Skipped without herdr-core
@(test)
test_attach_and_kill_check_the_terminal :: proc(t: ^testing.T) {
	sb: Sandbox
	ok, why := sandbox_begin(&sb, "typo-herdr-expect")
	if !ok {
		log.infof("skipped: %s", why)
		return
	}
	defer sandbox_end(&sb)

	c: Client
	client_start(&c, {"typo=1"}, noop, nil)
	defer client_stop(&c)

	// The user's own terminal, another project's, and this project's
	victims := [?]Watched {
		{labels = {}},
		{labels = {"typo=1", `typo.project=C:\Other`}},
		{labels = {"typo=1", `typo.project=C:\Proj`}},
	}
	for &v in victims do watch_start(&c, &v)
	for &v in victims {
		testing.expect(t, watch_until(&c, &v, PROMPT), "a terminal's prompt never showed")
	}
	core := client_status(&c).core_id
	if !testing.expect(t, core != "", "the core has no id") do return

	own, other, mine := &victims[0], &victims[1], &victims[2]
	labels := []string{"typo=1", `typo.project=c:\proj`}
	expect := Expect{core = core, labels = labels, fold = true}

	// Named from outside, each typed into while it starts
	Forged :: struct {
		address: string,
		expect:  Expect,
		state:   Stream_State,
	}
	no_core := Expect{core = "", labels = labels, fold = true}
	another_core := Expect{core = "0123456789abcdef", labels = labels, fold = true}
	on_another_machine := strings.concatenate({"elsewhere/", mine.address}, context.temp_allocator)
	forged := []Forged {
		{own.address, expect, .Refused},
		{other.address, expect, .Refused},
		{mine.address, no_core, .Refused},
		{mine.address, another_core, .Gone},
		{on_another_machine, expect, .Refused},
	}
	streams := make([dynamic]^Stream, context.temp_allocator)
	for f in forged {
		s := stream_attach(&c, f.address, f.expect, {80, 24}, DISPLAY, 100)
		stream_write(s, &c, transmute([]u8)string("echo FORGED-early" + ENTER))
		append(&streams, s)
	}
	for f, i in forged {
		state := wait_settled(&c, streams[i])
		testing.expectf(t, state == f.state, "%v: %v, not %v", f.address, state, f.state)
		stream_write(streams[i], &c, transmute([]u8)string("echo FORGED-late" + ENTER))
	}

	// Ended through them, or by their address with what doesn't match
	for s in streams do stream_close(s, &c, kill = true)
	client_kill(&c, own.address, expect)
	client_kill(&c, other.address, expect)
	client_kill(&c, mine.address, no_core)
	elsewhere := []string{"typo=1", `typo.project=C:\Elsewhere`}
	client_kill(&c, mine.address, {core = core, labels = elsewhere, fold = true})
	client_kill(&c, mine.address, {core = core, labels = labels, fold = false})

	// This project's, as a session names it: attached, and typed into
	restored := stream_attach(&c, mine.address, expect, {80, 24}, DISPLAY, 100)
	attached := wait_settled(&c, restored) == .Attached
	testing.expect(t, attached, "the terminal the session names wasn't attached")
	stream_write(restored, &c, transmute([]u8)string("echo VIA-RESTORE" + ENTER))
	testing.expect(t, watch_until(&c, mine, "VIA-RESTORE"), "typing didn't reach it")

	// Its labels as the core has them, those of one started here, and not known
	// of one refused
	for s in ([]^Stream{restored, mine.stream}) {
		value, known := stream_label(s, &c, "typo.project")
		testing.expectf(t, known && value == `C:\Proj`, "project label: %q, %v", value, known)
		value, known = stream_label(s, &c, "typo.origin")
		testing.expectf(t, known && value == "", "no such label: %q, %v", value, known)
	}
	_, told := stream_label(streams[0], &c, "typo.origin")
	testing.expect(t, !told, "a refused terminal's labels are taken as known")

	// Every one is still there, answers, and got nothing of what was typed
	for &v, i in victims {
		command := strings.concatenate({"echo ALIVE-", NUMBERS[i], ENTER}, context.temp_allocator)
		stream_write(v.stream, &c, transmute([]u8)command)
		alive := strings.concatenate({"ALIVE-", NUMBERS[i]}, context.temp_allocator)
		testing.expectf(t, watch_until(&c, &v, alive), "terminal %d was ended", i)
		testing.expectf(t, !strings.contains(v.seen, "FORGED"), "terminal %d got: %s", i, v.seen)
	}

	// Its own kill, with what matches, ends it
	stream_close(restored, &c, kill = true)
	ended := false
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		info := stream_info(mine.stream, &c)
		if info.state == .Ended || info.state == .Gone {
			ended = true
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, ended, "the terminal the session names wasn't ended by its kill")

	for &v in victims do watch_stop(&c, &v)
}


// --- Helpers ---------------------------------------------------------------------

@(private = "file")
WAIT :: 20 * time.Second

// A project's folder comes back from the core's labels as it went: spaces,
// letters outside ASCII, '=' and quotes, a long path. Another spelling of it
// matches too, when it leads where the folder does, and only then. Skipped
// without herdr-core
@(test)
test_labels_round_trip_and_folder_spellings :: proc(t: ^testing.T) {
	sb: Sandbox
	ok, why := sandbox_begin(&sb, "typo-herdr-labels")
	if !ok {
		log.infof("skipped: %s", why)
		return
	}
	defer sandbox_end(&sb)

	c: Client
	client_start(&c, {"typo=1"}, noop, nil)
	defer client_stop(&c)

	// Folders as they were labeled, then asked for in capitals
	long := strings.repeat(`Sub Folder Ünïcödé 日本\`, 20, context.temp_allocator)
	roots := []string {
		`G:\Other computers\Main PC\Projects\typo`,
		strings.concatenate({`C:\`, long, `end`}, context.temp_allocator),
		`C:\a=b\"quoted"\x`,
	}
	for root in roots {
		w := Watched{labels = {"typo=1", project_label(root)}}
		watch_start(&c, &w)
		testing.expect(t, watch_until(&c, &w, PROMPT), "no prompt")

		upper := strings.to_upper(root, context.temp_allocator)
		expect := Expect {
			core   = client_status(&c).core_id,
			labels = {"typo=1", project_label(upper)},
			fold   = true,
		}
		s := stream_attach(&c, w.address, expect, {80, 24}, DISPLAY, 100)
		state := wait_settled(&c, s)
		testing.expectf(t, state == .Attached, "%d bytes: %v", len(root), state)
		stream_close(s, &c, kill = false)
		stream_close(w.stream, &c, kill = true)
	}

	// A folder labeled by its long name, asked for by its short one
	w := Watched{labels = {"typo=1", project_label(LONG_NAME)}}
	watch_start(&c, &w)
	defer watch_stop(&c, &w)
	testing.expect(t, watch_until(&c, &w, PROMPT), "no prompt")

	short := Expect {
		core   = client_status(&c).core_id,
		labels = {"typo=1", project_label(SHORT_NAME)},
		fold   = true,
		folder = {key = "typo.project", real = LONG_NAME, resolve = short_names},
	}
	elsewhere := short
	elsewhere.folder.real = `C:\Elsewhere`
	no_folder := short
	no_folder.folder = {}
	cases := [?]struct {
		expect: Expect,
		want:   Stream_State,
	}{{short, .Attached}, {elsewhere, .Refused}, {no_folder, .Refused}}
	for x, i in cases {
		s := stream_attach(&c, w.address, x.expect, {80, 24}, DISPLAY, 100)
		state := wait_settled(&c, s)
		testing.expectf(t, state == x.want, "case %d: %v", i, state)
		stream_close(s, &c, kill = false)
	}
}


// A pane closed just before typo quits still ends its terminal: a stream
// started on the connection is ended at once, and the client waits, for a
// moment, for the kills under way, a terminal named by a session and never
// shown (checked first) included, even while it is still connecting.
// Skipped without herdr-core
@(test)
test_kills_go_out_before_stopping :: proc(t: ^testing.T) {
	sb: Sandbox
	ok, why := sandbox_begin(&sb, "typo-herdr-stopping")
	if !ok {
		log.infof("skipped: %s", why)
		return
	}
	defer sandbox_end(&sb)

	// What the kills end, watched from another client
	watcher: Client
	client_start(&watcher, {"typo=1"}, noop, nil)
	defer client_stop(&watcher)
	labels := []string{"typo=1", project_label(`C:\Proj`)}
	named := Watched{labels = labels}
	watch_start(&watcher, &named)
	defer watch_stop(&watcher, &named)
	testing.expect(t, watch_until(&watcher, &named, PROMPT), "no prompt")
	core := client_status(&watcher).core_id
	expect := Expect{core = core, labels = labels, fold = true}

	// Started, closed and stopped at once
	c: Client
	client_start(&c, {"typo=1"}, noop, nil)
	started := Watched{labels = labels}
	watch_start(&c, &started)
	testing.expect(t, watch_until(&c, &started, PROMPT), "no prompt")
	seen := stream_attach(&watcher, started.address, expect, {80, 24}, DISPLAY, 100)
	defer stream_close(seen, &watcher, kill = false)
	testing.expect_value(t, wait_settled(&watcher, seen), Stream_State.Attached)

	stream_close(started.stream, &c, kill = true)
	client_stop(&c)
	testing.expect(t, ends(&watcher, seen), "the terminal closed as typo stopped goes on")

	// Named, never shown, killed and stopped at once, before connecting
	fresh: Client
	client_start(&fresh, {"typo=1"}, noop, nil)
	client_kill(&fresh, named.address, expect)
	client_stop(&fresh)
	testing.expect(t, ends(&watcher, named.stream), "the terminal named goes on")
}


// Labeled long name and short name of one folder, and a resolver taking the
// short one to the long one, as the system would
@(private = "file")
LONG_NAME :: `C:\Long Folder Name\Project`
@(private = "file")
SHORT_NAME :: `C:\LONGFO~1\PROJEC~1`


@(private = "file")
short_names :: proc(path: string) -> string {
	return strings.equal_fold(path, SHORT_NAME) ? LONG_NAME : path
}


// "typo.project=<root>" (temp)
@(private = "file")
project_label :: proc(root: string) -> string {
	return strings.concatenate({"typo.project=", root}, context.temp_allocator)
}


// Waits until a stream's terminal ended; false after WAIT
@(private = "file")
ends :: proc(c: ^Client, s: ^Stream) -> bool {
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		state := stream_info(s, c).state
		if state == .Ended || state == .Gone {
			return true
		}
		time.sleep(20 * time.Millisecond)
	}
	return false
}


@(private = "file")
DISPLAY :: Display{fg = "#ffffff", bg = "#000000", cursor = "#ffffff"}

@(private = "file")
NUMBERS := [?]string{"0", "1", "2"}

when ODIN_OS == .Windows {
	@(private = "file")
	SHELL := []string{"cmd.exe", "/q", "/k", "prompt $G"}
	@(private = "file")
	ENTER :: "\r"
} else {
	@(private = "file")
	SHELL := []string{"/bin/sh"}
	@(private = "file")
	ENTER :: "\n"
}

@(private = "file")
PROMPT :: ">"


// A terminal the test started, and all it has shown
@(private = "file")
Watched :: struct {
	labels:  []string,
	stream:  ^Stream,
	address: string, // temp
	seen:    string, // temp
}


@(private = "file")
noop :: proc "contextless" (userdata: rawptr) {}


@(private = "file")
watch_start :: proc(c: ^Client, w: ^Watched) {
	spec := Spec{argv = SHELL, labels = w.labels}
	w.stream = stream_start(c, spec, {80, 24}, DISPLAY, 100)
}


// Takes its output until it shows `text`; false after WAIT
@(private = "file")
watch_until :: proc(c: ^Client, w: ^Watched, text: string) -> bool {
	out: [dynamic]u8
	defer delete(out)

	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		clear(&out)
		_, _ = stream_take(w.stream, c, &out)
		if len(out) > 0 {
			w.seen = strings.concatenate({w.seen, string(out[:])}, context.temp_allocator)
		}
		if w.address == "" {
			w.address = strings.clone(stream_info(w.stream, c).address, context.temp_allocator)
		}
		if strings.contains(w.seen, text) do return true

		time.sleep(20 * time.Millisecond)
	}
	return false
}


@(private = "file")
watch_stop :: proc(c: ^Client, w: ^Watched) {
	if w.stream != nil do stream_close(w.stream, c, kill = false)
}


// Waits until a stream is no longer starting; its state then
@(private = "file")
wait_settled :: proc(c: ^Client, s: ^Stream) -> Stream_State {
	for start := time.tick_now(); time.tick_since(start) < WAIT; {
		state := stream_info(s, c).state
		if state != .Starting do return state
		time.sleep(20 * time.Millisecond)
	}
	return .Starting
}
