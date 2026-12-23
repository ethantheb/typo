package editor

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "ipc"
import "plugins"

// typo ctl's plugin command on the window's side, with a plugin that has no
// thread (its answers made by the test through control.reply): a request goes
// to the pane's plugin as an event, its answer comes back once, only from that
// plugin; a request whose plugin stops or whose time is up doesn't wait forever;
// an answer is only an answer, whatever it reads as


@(private = "file")
Control_Fixture :: struct {
	saved_host: type_of(plugin_host),
	saved_open: [dynamic]^Pane,
	plugin:     ^plugins.Plugin,
	other:      ^plugins.Plugin,
	pane:       ^Pane,
}


@(private = "file")
fixture_begin :: proc(f: ^Control_Fixture) {
	plugin_control_destroy() // ids from 1
	f.saved_host = plugin_host
	plugin_host = {}
	f.saved_open = g.panes.open
	g.panes.open = {}

	f.plugin = fake_plugin("talks")
	f.other = fake_plugin("other")
	append(&plugin_host.list, f.plugin, f.other)

	v := new(Plugin_View)
	v.plugin = f.plugin
	v.id = 7
	v.kind = strings.clone("chat")
	f.pane = panes_add_plugin(v)
}


@(private = "file")
fixture_end :: proc(f: ^Control_Fixture) {
	plugin_control_destroy()
	pane_close(f.pane, ask = false)
	delete(g.panes.open)
	g.panes.open = f.saved_open

	plugins.destroy(f.plugin)
	plugins.destroy(f.other)
	delete(plugin_host.list)
	delete(plugin_host.outs)
	plugin_host = f.saved_host
	api_destroy()
}


// A request as control_answer queues it; the test keeps the client's hold on
// its slot
@(private = "file")
request :: proc(pane: string, command: string, words: ..string) -> ^Control_Job {
	job := new(Control_Job)
	job.args.cmd = "plugin"
	job.args.pane = pane
	job.args.plugin = command
	job.args.words = words
	job.slot = ipc.slot_new()
	return job
}


// The reply given, if any ("" for none yet)
@(private = "file")
reply_of :: proc(slot: ^ipc.Slot) -> ipc.Control_Reply {
	return ipc.slot_reply(slot)
}


// The control event the plugin was sent last, if any
@(private = "file")
last_event :: proc(p: ^plugins.Plugin) -> (json: string, ok: bool) {
	sync.guard(&p.mutex)
	#reverse for m in p.inbox {
		e, is_event := m.(plugins.Msg_Event)
		if is_event && e.name == "control" {
			return strings.clone(e.json, context.temp_allocator), true
		}
	}
	return "", false
}


@(test)
test_plugin_control_round_trip :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Control_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	ref := fmt.tprintf("p%d", f.pane.id)

	// The request reaches the pane's plugin, with its view and arguments
	job := request(ref, "send", "hello", "there")
	slot := job.slot
	defer ipc.slot_release(slot)
	plugin_control_begin(job)

	event, sent := last_event(f.plugin)
	testing.expect(t, sent)
	testing.expectf(t, strings.contains(event, `"view":7`), "%s", event)
	testing.expectf(t, strings.contains(event, `"command":"send"`), "%s", event)
	testing.expectf(t, strings.contains(event, `"args":["hello","there"]`), "%s", event)
	testing.expect_value(t, reply_of(slot).json, "")

	// Another plugin can't answer it, nor an id that waits for nothing
	ok, _ := api_run(f.other, "control.reply", `{"id":1,"ok":true,"json":"1"}`)
	testing.expect(t, !ok)
	ok, _ = api_run(f.plugin, "control.reply", `{"id":99,"ok":true,"json":"1"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, reply_of(slot).json, "")

	// Nor with JSON typo ctl couldn't print
	ok, _ = api_run(f.plugin, "control.reply", `{"id":1,"ok":true,"json":"{oops"}`)
	testing.expect(t, !ok)

	// Its own plugin answers it, once
	ok, _ = api_run(f.plugin, "control.reply", `{"id":1,"ok":true,"json":"{\"sent\":true}"}`)
	testing.expect(t, ok)
	reply := reply_of(slot)
	testing.expect_value(t, reply.status, ipc.Control_Status.Ok)
	testing.expect_value(t, reply.json, `{"sent":true}`)
	ok, _ = api_run(f.plugin, "control.reply", `{"id":1,"ok":true,"json":"2"}`)
	testing.expect(t, !ok)
	testing.expect(t, !plugin_control_waiting())
}


@(test)
test_plugin_control_failures :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Control_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)
	ref := fmt.tprintf("p%d", f.pane.id)

	// No such pane, or not a plugin's: answered at once
	job := request("p999", "send")
	slot := job.slot
	plugin_control_begin(job)
	testing.expect_value(t, reply_of(slot).status, ipc.Control_Status.Error)
	ipc.slot_release(slot)

	// The plugin fails it: its message comes back
	job = request(ref, "send")
	slot = job.slot
	plugin_control_begin(job)
	ok, _ := api_run(f.plugin, "control.reply", `{"id":1,"ok":false,"message":"send needs it"}`)
	testing.expect(t, ok)
	reply := reply_of(slot)
	testing.expect_value(t, reply.status, ipc.Control_Status.Error)
	testing.expectf(t, strings.contains(reply.json, "send needs it"), "%s", reply.json)
	ipc.slot_release(slot)

	// Its time is up
	job = request(ref, "wait")
	job.args.timeout = 0.01
	slot = job.slot
	plugin_control_begin(job)
	time.sleep(20 * time.Millisecond)
	plugin_control_frame()
	reply = reply_of(slot)
	testing.expectf(t, strings.contains(reply.json, "didn't answer"), "%s", reply.json)
	ipc.slot_release(slot)

	// Its plugin stops
	job = request(ref, "wait")
	slot = job.slot
	plugin_control_begin(job)
	ordered_remove(&plugin_host.list, 0)
	plugin_control_frame()
	reply = reply_of(slot)
	testing.expectf(t, strings.contains(reply.json, "stopped"), "%s", reply.json)
	ipc.slot_release(slot)
	append(&plugin_host.list, f.plugin)
	testing.expect(t, !plugin_control_waiting())

	// A message too long for typo ctl's frame is cut to fit it
	job = request(ref, "send")
	slot = job.slot
	plugin_control_begin(job)
	long := strings.repeat("why ", 30_000, context.temp_allocator)
	answer := fmt.tprintf(`{{"id":%d,"ok":false,"message":%q}}`, last_id(f.plugin), long)
	ok, _ = api_run(f.plugin, "control.reply", answer)
	testing.expect(t, ok)
	reply = reply_of(slot)
	testing.expect_value(t, reply.status, ipc.Control_Status.Error)
	testing.expectf(t, len(reply.json) < ipc.MAX_MESSAGE - 256, "%d bytes", len(reply.json))
	ipc.slot_release(slot)

	// Its plugin failed: a request waiting is answered, a new one refused
	job = request(ref, "wait")
	slot = job.slot
	plugin_control_begin(job)
	fail_plugin(f.plugin)
	plugin_control_frame()
	reply = reply_of(slot)
	testing.expectf(t, strings.contains(reply.json, "stopped"), "%s", reply.json)
	ipc.slot_release(slot)

	job = request(ref, "send")
	slot = job.slot
	plugin_control_begin(job)
	reply = reply_of(slot)
	testing.expectf(t, strings.contains(reply.json, "isn't running"), "%s", reply.json)
	ipc.slot_release(slot)
	testing.expect(t, !plugin_control_waiting())
}


// JSON nested too deep for the parser's recursion is refused, not parsed: the
// request still waits
@(test)
test_plugin_control_deep_reply :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Control_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)

	job := request(fmt.tprintf("p%d", f.pane.id), "send")
	slot := job.slot
	defer ipc.slot_release(slot)
	plugin_control_begin(job)

	deep := strings.repeat("[", 500_000, context.temp_allocator)
	args := fmt.tprintf(`{{"id":1,"ok":true,"json":%q}}`, deep)
	ok, result := api_run(f.plugin, "control.reply", args)
	testing.expectf(t, !ok && strings.contains(result, "too deep"), "%s", result)
	testing.expect(t, plugin_control_waiting())

	ok, _ = api_run(f.plugin, "control.reply", `{"id":1,"ok":true,"json":"[[1]]"}`)
	testing.expect(t, ok)
	testing.expect_value(t, reply_of(slot).json, "[[1]]")
}


// A plugin's answer shaped as a restart's plan reaches typo ctl as the plugin
// wrote it: what a request does is decided by the request, so the answer
// starts no program and the window stays. Through the window's endpoint and
// its connection's thread, as typo ctl sends it
@(test)
test_plugin_answer_is_not_a_restart :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Control_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)

	// What a failure leaves stays in this test
	defer {
		if g.dialog.open do dialog_close()
		g.quit = false
	}

	e: Endpoint
	if !endpoint_begin(t, &e, f.pane.id) do return
	defer endpoint_end(&e)

	// typo ctl plugin p<id> reload, waiting for its answer
	request := fmt.tprintf(`{{"cmd":"plugin","pane":"p%d","plugin":"reload"}}`, f.pane.id)
	send_begin(&e, request)
	defer delete(e.sent.reply.json)
	queued := request_queued()
	testing.expect(t, queued, "the request never reached the UI thread's queue")
	control_frame()

	// The plugin answers with a restart's plan, naming a program that isn't
	// there (were it started, typo couldn't and would say so)
	plan := fmt.tprintf(`{{"restart":%q,"project":""}}`, no_such_program())
	answer := fmt.tprintf(`{{"id":%d,"ok":true,"json":%q}}`, last_id(f.plugin), plan)
	answered, _ := api_run(f.plugin, "control.reply", answer)
	testing.expect(t, answered)
	if !answered do ipc.server_stop(&e.server) // the client's wait ends
	send_end(&e)

	testing.expect_value(t, e.sent.err, ipc.Control_Error.None)
	testing.expect_value(t, e.sent.reply.status, ipc.Control_Status.Ok)
	testing.expect_value(t, e.sent.reply.json, plan)

	// Nothing to quit for, nor a launch that failed to tell
	control_frame()
	testing.expect(t, !g.quit, "typo would quit")
	testing.expect(t, !g.dialog.open, "typo says it couldn't restart")
}


// A restart the window agreed to (the unsaved-changes flow's end, restart_go)
// hands its plan to the connection's thread with the reply, which starts the
// program it names and tells the window how that went
@(test)
test_restart_plan_handed_over :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	f: Control_Fixture
	fixture_begin(&f)
	defer fixture_end(&f)

	e: Endpoint
	if !endpoint_begin(t, &e, f.pane.id) do return
	defer endpoint_end(&e)

	// No project, so saving the session writes nothing
	saved_root := g.project.root
	g.project.root = ""
	defer g.project.root = saved_root

	// typo ctl restart, taken off the queue as control_frame would; the flow
	// agrees, its program one that isn't there in place of typo's own
	send_begin(&e, `{"cmd":"restart"}`)
	defer delete(e.sent.reply.json)
	if !request_queued() {
		testing.expect(t, false, "the request never reached the UI thread's queue")
		ipc.server_stop(&e.server)
		send_end(&e)
		return
	}
	sync.lock(&jobs.mutex)
	job := pop_front(&jobs.queue)
	sync.unlock(&jobs.mutex)
	program := no_such_program()
	job.exe = program
	restart_go(job)
	send_end(&e)

	testing.expect_value(t, e.sent.reply.status, ipc.Control_Status.Error)
	want := fmt.tprintf("couldn't start %s", program)
	reply := e.sent.reply.json
	testing.expectf(t, strings.contains(reply, json_escaped(want)), "%s", reply)

	// The window says so, and stays
	control_frame()
	testing.expect(t, !g.quit, "typo would quit")
	testing.expect(t, g.dialog.open && g.dialog.title == "Couldn't restart")
	dialog_close()
}


// The window's endpoint, answering this process as the pane `pane`'s (as the
// Agent pane's agent is), with the requests' sender
@(private = "file")
Endpoint :: struct {
	server:      ipc.Server,
	permitted:   Permissions_Fixture,
	saved_roots: [dynamic]Control_Root,
	sent:        Sent,
	sender:      ^thread.Thread,
}

@(private = "file")
Sent :: struct {
	endpoint:  string,
	json:      string,
	reply:     ipc.Control_Reply, // its JSON cloned with `allocator`
	err:       ipc.Control_Error,
	allocator: runtime.Allocator, // the test's
}


@(private = "file")
endpoint_begin :: proc(t: ^testing.T, e: ^Endpoint, pane: u32) -> bool {
	permissions_begin(&e.permitted)
	sync.lock(&roots.mutex)
	e.saved_roots = roots.list
	roots.list = make([dynamic]Control_Root)
	append(&roots.list, Control_Root{{pane, .Terminal}, os.get_pid()})
	sync.unlock(&roots.mutex)

	started := ipc.server_start(&e.server, nil, nil, control_answer)
	testing.expect(t, started, "the window's endpoint didn't start")
	if !started do endpoint_end(e)
	return started
}


@(private = "file")
endpoint_end :: proc(e: ^Endpoint) {
	ipc.server_stop(&e.server)

	sync.lock(&roots.mutex)
	delete(roots.list)
	roots.list = e.saved_roots
	sync.unlock(&roots.mutex)

	// With the queue requests went through, grown on the connections' threads
	permissions_end(&e.permitted)
}


// Sends a request as typo ctl does, on a thread, as it waits for the answer
@(private = "file")
send_begin :: proc(e: ^Endpoint, request: string) {
	e.sent = {endpoint = e.server.endpoint, json = request, allocator = context.allocator}
	e.sender = thread.create_and_start_with_poly_data(&e.sent, send_on_thread)
}


// Waits for the answer to the request sent
@(private = "file")
send_end :: proc(e: ^Endpoint) {
	thread.join(e.sender)
	thread.destroy(e.sender)
}


@(private = "file")
send_on_thread :: proc(sent: ^Sent) {
	reply, err := ipc.send_control(sent.endpoint, sent.json)
	sent.reply = {reply.status, strings.clone(reply.json, sent.allocator)}
	sent.err = err
	free_all(context.temp_allocator)
}


// Waits until a request is queued for the UI thread (at most 2 s)
@(private = "file")
request_queued :: proc() -> bool {
	for _ in 0 ..< 200 {
		sync.lock(&jobs.mutex)
		queued := len(jobs.queue) > 0
		sync.unlock(&jobs.mutex)
		if queued do return true

		time.sleep(10 * time.Millisecond)
	}
	return false
}


// A program's path that isn't there (temp)
@(private = "file")
no_such_program :: proc() -> string {
	dir := os.temp_directory(context.temp_allocator) or_else "."
	path, _ := filepath.join({dir, "typo_no_such_program.exe"}, context.temp_allocator)
	return path
}


// Text as it reads inside a JSON string, without its quotes (temp)
@(private = "file")
json_escaped :: proc(text: string) -> string {
	quoted := ipc.json_string(text)
	return quoted[1:len(quoted) - 1]
}


// The id of the control event the plugin was sent last
@(private = "file")
last_id :: proc(p: ^plugins.Plugin) -> u64 {
	event, _ := last_event(p)
	e: struct {
		id: u64,
	}
	_ = json.unmarshal_string(event, &e, allocator = context.temp_allocator)
	return e.id
}


// Marks a plugin failed, as its thread does when its code breaks
@(private = "file")
fail_plugin :: proc(p: ^plugins.Plugin) {
	sync.guard(&p.mutex)
	p.failed = strings.clone("broke", runtime.heap_allocator())
}
