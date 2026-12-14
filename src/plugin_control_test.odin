package editor

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "ipc"
import "plugins"

// typo ctl's plugin command on the window's side, with a plugin that has no
// thread (its answers made by the test through control.reply): a request goes
// to the pane's plugin as an event, its answer comes back once, only from that
// plugin; a request whose plugin stops or whose time is up doesn't wait forever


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
