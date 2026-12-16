package editor

// typo ctl's `plugin` command: a plugin pane's own commands (docs/plugins.md,
// Control). The request goes to the pane's plugin as a "control" event with an
// id; the plugin answers it with the control.reply call, at once or later (the
// Agent pane's `wait` answers once its turn ends). Meanwhile it waits here, not
// in typo ctl's queue, so other requests go on; it is dropped when its client
// goes away, answered with an error when its plugin stops or fails or its time
// is up

import "core:encoding/json"
import "core:fmt"
import "core:time"

import sdl "../vendor/sdl3"

import "ipc"
import "plugins"

// How long a plugin has to answer, unless the request says (--timeout), and
// the most a request may ask for
PLUGIN_CONTROL_TIMEOUT     :: 30 * time.Second
PLUGIN_CONTROL_TIMEOUT_MAX :: 60 * time.Minute

// The most of an answer typo ctl can take (its frame's limit, less its framing)
@(private)
REPLY_MAX :: ipc.MAX_MESSAGE - 256

// The most of a plugin's message why a request failed: escaped as JSON (at
// most six bytes a byte) it stays within REPLY_MAX
@(private)
MESSAGE_MAX :: 4 * 1024

@(private = "file")
Plugin_Request :: struct {
	id:      u64,
	plugin:  ^plugins.Plugin, // compared only: it may be gone
	job:     ^Control_Job,
	start:   time.Tick,
	timeout: time.Duration,
}

@(private = "file")
requests: struct {
	list: [dynamic]Plugin_Request,
	last: u64, // the last id given
}

// The event a plugin gets
@(private = "file")
Control_Event :: struct {
	id:      u64,
	view:    u32,
	command: string,   // "" asks which commands the pane has
	args:    []string,
	caller:  string,   // the caller's pane, "p<id>"
}


// From control_frame: hands a request to its pane's plugin
plugin_control_begin :: proc(job: ^Control_Job) {
	// The pane, a plugin's, its plugin running
	pane := control_pane(job.args.pane, job.self)
	if pane == nil {
		job_reply(job, .Error, ipc.error_json(fmt.tprintf("no pane %q", job.args.pane)))
		return
	}
	v, is_view := pane.content.(^Plugin_View)
	if !is_view {
		job_reply(job, .Error, ipc.error_json("that pane isn't a plugin's"))
		return
	}
	if v.plugin == nil || !plugin_running(v.plugin) {
		job_reply(job, .Error, ipc.error_json("the pane's plugin isn't running"))
		return
	}

	// Its time
	timeout := PLUGIN_CONTROL_TIMEOUT
	if job.args.timeout > 0 {
		asked := time.Duration(job.args.timeout * f64(time.Second))
		timeout = min(asked, PLUGIN_CONTROL_TIMEOUT_MAX)
	}

	// To the plugin
	requests.last += 1
	event := Control_Event {
		id      = requests.last,
		view    = v.id,
		command = job.args.plugin,
		args    = job.args.words,
		caller  = fmt.tprintf("p%d", job.self),
	}
	data, err := json.marshal(event, allocator = context.temp_allocator)
	if err != nil {
		job_reply(job, .Error, ipc.error_json("typo could not hand the request over"))
		return
	}
	plugins.post_event(v.plugin, "control", string(data))

	append(&requests.list, Plugin_Request {
		id      = requests.last,
		plugin  = v.plugin,
		job     = job,
		start   = time.tick_now(),
		timeout = timeout,
	})

	// A frame when its time is up, even if the loop is idle by then
	ms := u32(time.duration_milliseconds(timeout)) + 20
	_ = sdl.AddTimer(ms, wake_for_timeout, nil)
}


// From control.reply: the plugin's answer to request `id`, an encoded JSON
// value, or why it failed. False if the plugin had no such request (answered,
// dropped or another plugin's)
plugin_control_reply :: proc(p: ^plugins.Plugin, id: u64, ok: bool, value: string) -> bool {
	for r, i in requests.list {
		if r.id != id || r.plugin != p {
			continue
		}

		unordered_remove(&requests.list, i)
		switch {
		case !ok:
			job_reply(r.job, .Error, ipc.error_json(plugins.utf8_cut(value, MESSAGE_MAX)))
		case len(value) > REPLY_MAX:
			too_long := fmt.tprintf("the answer is too long (%d KB at most)", REPLY_MAX / 1024)
			job_reply(r.job, .Error, ipc.error_json(too_long))
		case:
			job_reply(r.job, .Ok, value)
		}
		return true
	}
	return false
}


// Per frame, from control_frame: lets go of requests whose client went away,
// and answers those whose plugin stopped or whose time is up
plugin_control_frame :: proc() {
	for i := len(requests.list) - 1; i >= 0; i -= 1 {
		r := requests.list[i]

		problem := ""
		switch {
		case ipc.slot_abandoned(r.job.slot):
			unordered_remove(&requests.list, i)
			job_done(r.job)
			continue
		case !plugin_running(r.plugin):
			problem = "the pane's plugin stopped"
		case time.tick_since(r.start) >= r.timeout:
			problem = fmt.tprintf("the plugin didn't answer within %v", r.timeout)
		}

		if problem != "" {
			unordered_remove(&requests.list, i)
			job_reply(r.job, .Error, ipc.error_json(problem))
		}
	}
}


// Whether requests wait for plugins' answers
plugin_control_waiting :: proc() -> bool {
	return len(requests.list) > 0
}


// Answers every waiting request: typo is closing
plugin_control_destroy :: proc() {
	for r in requests.list {
		job_reply(r.job, .Error, ipc.error_json("typo is closing"))
	}
	delete(requests.list)
	requests = {}
}


// Whether the plugin is in the running list (compared first: it may be gone),
// neither stopping nor failed
@(private = "file")
plugin_running :: proc(p: ^plugins.Plugin) -> bool {
	for q in plugin_host.list {
		if q != p do continue

		failed := plugins.failure(p) != ""
		return !plugins.stopping(p) && !failed
	}
	return false
}


@(private = "file")
wake_for_timeout :: proc "c" (userdata: rawptr, id: sdl.TimerID, interval: u32) -> u32 {
	wake_main_loop(nil)
	return 0 // once
}
