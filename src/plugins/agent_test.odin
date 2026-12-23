package plugins

// The Agent pane (builtin/agent) over the Agent Client Protocol, with a fake
// agent in Lua standing in for the agent's program: typo.process.spawn gives
// a process whose writes go to the test as "acp" calls, and the test's
// "agent" events are its output lines. Messages are shaped as Claude Code's
// ACP adapter sends them

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:testing"


// The fake agent, run before the plugin's own code
@(private = "file")
FAKE_AGENT :: `
FAKE = { spawn_fails = false, spawned = 0, procs = {} }
local json = typo.json
typo.process.spawn = function(opts)
  if FAKE.spawn_fails then
    return nil, "program not found: claude-agent-acp"
  end
  FAKE.spawned = FAKE.spawned + 1
  local p = { opts = opts }
  function p:write(text)
    if FAKE.write_fails then
      return false
    end
    typo.send("acp", json.decode(text))
    return true
  end
  function p:kill() FAKE.killed = true end
  FAKE.proc = p
  FAKE.procs[FAKE.spawned] = p
  typo.send("spawned", {
    cwd = opts.cwd or json.null,
    line_max = opts.line_max,
    control = opts.control or json.null,
  })
  return p
end
typo.on("agent", function(msg) FAKE.proc.opts.on_stdout(json.encode(msg)) end)
typo.on("agent_from", function(b) FAKE.procs[b.proc].opts.on_stdout(json.encode(b.msg)) end)
typo.on("agent_cut", function(b) FAKE.proc.opts.on_stdout(b.line, "stdout", true) end)
typo.on("agent_stderr", function(b) FAKE.proc.opts.on_stderr(b.line) end)
typo.on("agent_exit", function(b) FAKE.proc.opts.on_exit(b.code) end)
typo.on("fake", function(b)
  FAKE.spawn_fails = b.spawn_fails
  FAKE.write_fails = b.write_fails
end)
typo.on("count", function() typo.send("count", { FAKE.spawned }) end)
typo.on("killed", function() typo.send("killed", { FAKE.killed == true }) end)
`

@(private = "file")
AGENT_SOURCE :: #load("builtin/agent/init.lua", string)

@(private = "file")
AGENT_MANIFEST :: #load("builtin/agent/plugin.toml", string)

// What the test's fake files hold, and what was written to them
@(private = "file")
fake_files: struct {
	written: string,
}


// The Agent plugin with its manifest (its capabilities and settings), the
// fake agent in place of the program
@(private = "file")
start_agent :: proc(t: ^testing.T) -> ^Plugin {
	env.file_text = fake_file_text
	env.file_write = fake_file_write

	context.allocator = runtime.heap_allocator()
	source := strings.concatenate({FAKE_AGENT, AGENT_SOURCE})
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)source}

	m, problem := manifest_parse(AGENT_MANIFEST)
	testing.expect_value(t, problem, "")

	p := new(Plugin)
	p.name = strings.clone("agent")
	p.manifest = m
	p.source = {files = files, owned = true}
	start(p)
	return p
}


@(private = "file")
fake_file_text :: proc(p: ^Plugin, token: u64) -> (text: string, problem: string) {
	if token != 5 do return "", "no such file token"
	return "one\ntwo\nthree", ""
}


@(private = "file")
fake_file_write :: proc(p: ^Plugin, token: u64, text: string) -> (problem: string) {
	if token != 6 do return "no such file token"
	fake_files.written = strings.clone(text, runtime.heap_allocator())
	return ""
}


// A message the plugin wrote to the agent
@(private = "file")
Acp :: struct {
	id:     Maybe(i64),
	method: string,
	params: json.Object,
	result: json.Object,
	error:  json.Object,
	text:   string,
}


// Waits for the plugin's next message to the agent, which should be `method`
// (or a response, method ""), past any other calls it makes (answered null)
@(private = "file")
next_acp :: proc(t: ^testing.T, p: ^Plugin, method: string, loc := #caller_location) -> Acp {
	for _ in 0 ..< 10 {
		call, ok := next_call(t, p)
		if !testing.expectf(t, ok, "no %q sent", method, loc = loc) do return {}
		defer call_free(call)

		if call.name != "acp" {
			if call.id != 0 do answer(p, call.id, true, "null")
			continue
		}

		a := Acp{text = strings.clone(call.json, context.temp_allocator)}
		value, err := json.parse_string(a.text, allocator = context.temp_allocator)
		testing.expect(t, err == nil, loc = loc)
		msg := value.(json.Object) or_else nil
		a.method = msg["method"].(json.String) or_else ""
		a.params = msg["params"].(json.Object) or_else nil
		a.result = msg["result"].(json.Object) or_else nil
		a.error = msg["error"].(json.Object) or_else nil
		if id, has_id := msg["id"].(json.Float); has_id {
			a.id = i64(id)
		}

		testing.expect_value(t, a.method, method, loc = loc)
		return a
	}
	return {}
}


// Waits for the plugin's next call, which should be `name`, and answers it
@(private = "file")
answer_call :: proc(
	t: ^testing.T,
	p: ^Plugin,
	name, result: string,
	loc := #caller_location,
) -> string {
	call, ok := next_call(t, p)
	if !testing.expectf(t, ok, "no call %q", name, loc = loc) do return ""
	defer call_free(call)

	testing.expect_value(t, call.name, name, loc = loc)
	answer(p, call.id, true, result)
	return strings.clone(call.json, context.temp_allocator)
}


// An agent's message (the JSON-RPC envelope added)
@(private = "file")
agent_says :: proc(p: ^Plugin, body: string) {
	post_event(p, "agent", fmt.tprintf(`{{"jsonrpc":"2.0",%s}}`, body))
}


@(private = "file")
agent_update :: proc(p: ^Plugin, session, update: string) {
	body := fmt.tprintf(
		`"method":"session/update","params":{{"sessionId":%q,"update":{{%s}}}}`,
		session,
		update,
	)
	agent_says(p, body)
}


// Waits for a tree showing `want` (each), returning its texts (temp) and
// whether it came; trees are freed
@(private = "file")
wait_texts :: proc(t: ^testing.T, p: ^Plugin, want: ..string) -> (texts: []string, ok: bool) {
	for _ in 0 ..< 40 {
		tree, got := next_tree(t, p)
		if !got do break

		texts = tree_texts(tree.tree)
		tree_destroy(tree.tree)
		if has_all(texts, want) do return texts, true
	}
	return texts, false
}


// Waits for a tree showing `want`, which the caller destroys
@(private = "file")
wait_tree :: proc(t: ^testing.T, p: ^Plugin, want: string) -> ^Tree {
	texts: []string
	for _ in 0 ..< 40 {
		tree, got := next_tree(t, p)
		if !got do break

		texts = tree_texts(tree.tree)
		if has_all(texts, {want}) do return tree.tree
		tree_destroy(tree.tree)
	}
	log.infof("%q not shown in %v", want, texts)
	return nil
}


@(private = "file")
has_all :: proc(texts, want: []string) -> bool {
	for w in want {
		found := false
		for text in texts {
			if strings.contains(text, w) do found = true
		}
		if !found do return false
	}
	return true
}


// Opens the pane through its command; `saved` is a restored pane's state
@(private = "file")
open_agent_pane :: proc(t: ^testing.T, p: ^Plugin, saved := "null") {
	post_event(p, "command", `{"id":"open"}`)
	answer_call(t, p, "panes.open_plugin", `{"pane":"p1","view":1}`)
	post_event(p, "view_open", fmt.tprintf(`{{"view":1,"kind":"agent","saved":%s}}`, saved))
	answer_call(t, p, "project.root", `{"root":"C:\\proj"}`)
}


// The handshake for a new session: initialize, then session/new with its
// modes and the model option
@(private = "file")
start_session :: proc(t: ^testing.T, p: ^Plugin) {
	init := next_acp(t, p, "initialize")
	caps := init.params["clientCapabilities"].(json.Object) or_else nil
	testing.expect_value(t, caps["terminal"].(json.Boolean) or_else true, false)
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.? or_else -1, INIT_RESULT))

	// A real empty array for its MCP servers, in the project's folder
	created := next_acp(t, p, "session/new")
	testing.expect(t, strings.contains(created.text, `"mcpServers":[]`), created.text)
	testing.expect_value(t, created.params["cwd"].(json.String) or_else "", `C:\proj`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, created.id.? or_else -1, SESSION_RESULT))
}


@(private = "file")
INIT_RESULT :: `{"protocolVersion":1,"agentCapabilities":{"loadSession":true},` +
	`"agentInfo":{"name":"claude-agent-acp","title":"Claude Agent"}}`

@(private = "file")
SESSION_RESULT :: `{"sessionId":"s1","modes":{"currentModeId":"default",` +
	`"availableModes":[{"id":"default","name":"Default"},{"id":"plan","name":"Plan"}]},` +
	`"configOptions":[{"id":"model","name":"Model","type":"select",` +
	`"currentValue":"default","options":[{"value":"default","name":"Default"},` +
	`{"value":"haiku","name":"Haiku"}]}]}`


// A turn: the message sent once the session is ready, the reply streamed as
// Markdown with highlighted code, a thought, a tool call asking permission
// with its diff, the answer, usage and the title
@(test)
test_agent_turn :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	_, empty := wait_texts(t, p, "Ask the agent about proj")
	testing.expect(t, empty)

	// The message starts the agent; it waits, queued, for the session
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(prompt.text, `"text":"hi"`), prompt.text)
	turn := prompt.id.? or_else -1

	// The reply, streamed
	agent_update(p, "s1", `"sessionUpdate":"agent_thought_chunk",` +
		`"content":{"type":"text","text":"The user greets me.\nMore thinking"}`)
	agent_update(p, "s1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"Here is **code**:\n` + "```" + `python\n"}`)
	agent_update(p, "s1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"def f():\n    return 1\n` + "```" + `\n"}`)

	// A tool call that asks first (the request's id 0, as the adapter's are)
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"Edit a.py","kind":"edit","status":"pending",` +
		`"locations":[{"path":"C:\\proj\\a.py","line":2}],` +
		`"content":[{"type":"diff","path":"a.py","oldText":"x = 1\ny = 2\n",` +
		`"newText":"x = 1\ny = 3\n"}]`)
	agent_says(p, `"id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[` +
		`{"optionId":"allow","name":"Allow","kind":"allow_once"},` +
		`{"optionId":"always","name":"Always allow","kind":"allow_always"},` +
		`{"optionId":"reject","name":"Reject","kind":"reject_once"}]}`)

	tree := wait_tree(t, p, "Always allow")
	if !testing.expect(t, tree != nil) do return
	texts := tree_texts(tree)
	for want in ([]string{"hi", "Here is code:", "Edit a.py", "Allow", "Reject", "Open"}) {
		testing.expectf(t, has_all(texts, {want}), "%q not shown in %v", want, texts)
	}
	testing.expectf(t, !has_all(texts, {"More thinking"}), "the thought shows whole")

	// The code highlighted, the diff with a line removed and one added
	code, diff: ^Node
	for &n in tree.nodes {
		if n.kind == .Code && strings.contains(n.text, "def f") {
			code = &n
		}
		if n.kind == .Diff do diff = &n
	}
	testing.expect(t, code != nil && len(code.runs) > 1, "the code isn't highlighted")
	if testing.expect(t, diff != nil) {
		marks: bit_set[Line_Mark]
		for line in diff.lines do marks += {line.mark}
		testing.expect_value(t, marks, bit_set[Line_Mark]{.None, .Added, .Removed})
	}
	tree_destroy(tree)

	// Allow answers the prompt with its option
	post_ui(p, 1, "perm4.1", .Click, "")
	answered := next_acp(t, p, "")
	testing.expect_value(t, answered.id.? or_else -1, 0)
	outcome := answered.result["outcome"].(json.Object) or_else nil
	testing.expect_value(t, outcome["optionId"].(json.String) or_else "", "allow")

	// Usage, the title, and the turn's end
	agent_update(p, "s1", `"sessionUpdate":"usage_update","used":50000,"size":200000,` +
		`"cost":{"amount":0.0123,"currency":"USD"}`)
	agent_update(p, "s1", `"sessionUpdate":"session_info_update","title":"Greeting"`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, turn))

	kept := expect_call(t, p, "panes.set_state")
	testing.expect(t, strings.contains(kept, `"title":"Greeting"`), kept)
	shown, ok := wait_texts(t, p, "Claude Agent · 25% context · $0.01")
	testing.expectf(t, ok, "%v", shown)
	if !ok do print_log(p)
}


// The agent controls the window as the pane, is told so in its system prompt
// when it takes one, and streams its commands' output as display terminals:
// added to as it runs, replaced by the result, with a failed exit code shown
@(test)
test_agent_terminals_and_control :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "build it")

	// Started to control the window as view 1
	spawned := expect_call(t, p, "spawned")
	testing.expect(t, strings.contains(spawned, `"control":1`), spawned)

	// Display terminals asked for; the system prompt goes to an agent that takes one
	init := next_acp(t, p, "initialize")
	caps := init.params["clientCapabilities"].(json.Object) or_else nil
	meta := caps["_meta"].(json.Object) or_else nil
	testing.expect_value(t, meta["terminal_output_delta"].(json.Boolean) or_else false, true)
	init_result := `{"protocolVersion":1,"agentCapabilities":{"loadSession":true,` +
		`"sessionCapabilities":{"systemPrompt":{"mode":{"override":{}}}}}}`
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.? or_else -1, init_result))

	created := next_acp(t, p, "session/new")
	prompt := created.params["systemPrompt"].(json.Object) or_else nil
	testing.expect_value(t, prompt["mode"].(json.String) or_else "", "append")
	testing.expect(t, strings.contains(created.text, "typo ctl --skill"), created.text)
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, created.id.? or_else -1, SESSION_RESULT))
	next_acp(t, p, "session/prompt")

	// A command whose output streams as it runs, shown at once
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"b1",` +
		`"title":"make","kind":"execute","status":"in_progress",` +
		`"_meta":{"terminal_info":{"terminal_id":"b1"}}`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call_update","toolCallId":"b1",` +
		`"_meta":{"terminal_output_delta":{"terminal_id":"b1","data":"compiling a\n"}}}`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call_update","toolCallId":"b1",` +
		`"_meta":{"terminal_output_delta":{"terminal_id":"b1","data":"compiling b\n"}}}`)
	texts, streamed := wait_texts(t, p, "compiling a\ncompiling b")
	testing.expectf(t, streamed, "%v", texts)

	// The status line says what kind of work runs, not the whole command
	testing.expectf(t, has_all(texts, {"Running a command…"}), "%v", texts)
	testing.expectf(t, !has_all(texts, {"make…"}), "the command in the status: %v", texts)

	// The result replaces it; the exit code shows as it failed
	agent_update(p, "s1", `"sessionUpdate":"tool_call_update","toolCallId":"b1",` +
		`"_meta":{"terminal_output":{"terminal_id":"b1","data":"error: b failed\n"}}}`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call_update","toolCallId":"b1",` +
		`"status":"completed","content":[{"type":"terminal","terminalId":"b1"}],` +
		`"_meta":{"terminal_exit":{"terminal_id":"b1","exit_code":2,"signal":null}}`)
	ended: bool
	texts, ended = wait_texts(t, p, "error: b failed", "exit 2")
	testing.expectf(t, ended, "%v", texts)
	testing.expectf(t, !has_all(texts, {"compiling a"}), "the output wasn't replaced: %v", texts)

	// Shown once, though the content names the terminal too
	shown := 0
	for text in texts {
		if strings.contains(text, "error: b failed") do shown += 1
	}
	testing.expect_value(t, shown, 1)
}


// The node of a tree with id `id`, if there is one
@(private = "file")
node_with :: proc(tree: ^Tree, id: string) -> ^Node {
	for &n in tree.nodes {
		if n.id == id do return &n
	}
	return nil
}


// Tool cards: a command's title on one line with the whole command inside,
// "Running…" until output comes, its output's block and an edit's diff under
// ids of their own (a selection stays on them), an edit's diff shown without
// Show, more of a long output behind Show more; a long message typed shows
// its start until Show all
@(test)
test_agent_tool_cards :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	long_message := strings.repeat("a line typed\n", 20, context.temp_allocator)
	post_ui(p, 1, "input", .Submit, long_message)
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// A long message typed: its start, the rest behind Show all
	texts, collapsed := wait_texts(t, p, "Show all 20 lines")
	testing.expectf(t, collapsed, "%v", texts)
	post_ui(p, 1, "whole1", .Click, "")
	texts, collapsed = wait_texts(t, p, "Show less")
	testing.expectf(t, collapsed, "%v", texts)

	// A command of two lines, before its output
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"c1",` +
		`"title":"make all\n  && echo done","kind":"execute","status":"in_progress",` +
		`"rawInput":{"command":"make all\n  && echo done"},` +
		`"_meta":{"terminal_info":{"terminal_id":"c1"}}`)
	texts, collapsed = wait_texts(t, p, "make all…", "Running…", "&& echo done")
	testing.expectf(t, collapsed, "%v", texts)

	// Its title on one line however narrow the pane (typo cuts it with "…")
	titled := wait_tree(t, p, "make all…")
	if testing.expect(t, titled != nil) {
		one_line := false
		for n in titled.nodes {
			if n.text == "make all…" do one_line = n.max_lines == 1
		}
		testing.expect(t, one_line, "a tool's title may wrap")
		tree_destroy(titled)
	}

	// Its output, a long one: its end, more of it behind Show more
	lines := make([dynamic]string, context.temp_allocator)
	for i in 1 ..= 300 do append(&lines, fmt.tprintf("line %d", i))
	output := strings.join(lines[:], "\\n", context.temp_allocator)
	agent_update(p, "s1", fmt.tprintf(
		`"sessionUpdate":"tool_call_update","toolCallId":"c1",` +
		`"_meta":{{"terminal_output_delta":{{"terminal_id":"c1","data":"%s"}}}}`,
		output,
	))
	tree := wait_tree(t, p, "… 180 earlier lines")
	if testing.expect(t, tree != nil) {
		block := node_with(tree, "termc1")
		testing.expect(t, block != nil && strings.has_prefix(block.text, "line 181\n"))
		tree_destroy(tree)
	}
	post_ui(p, 1, "morec1", .Click, "")
	texts, collapsed = wait_texts(t, p, "… 60 earlier lines")
	testing.expectf(t, collapsed, "%v", texts)

	// An edit: its diff shown at once, under its own id
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"e1",` +
		`"title":"Edit a.py","kind":"edit","status":"completed",` +
		`"content":[{"type":"diff","path":"a.py","oldText":"x = 1\n","newText":"x = 2\n"}]`)
	tree = wait_tree(t, p, "Edit a.py")
	if testing.expect(t, tree != nil) {
		diff := node_with(tree, "diff3.1")
		testing.expect(t, diff != nil && diff.kind == .Diff, "the edit's diff isn't shown")
		tree_destroy(tree)
	}

	// A search's hits, behind Show: line for line, not one paragraph; an
	// image in a result as a note
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"s1",` +
		`"title":"grep x","kind":"search","status":"completed","content":[` +
		`{"type":"content","content":{"type":"text","text":"a.odin:1: x\nb.odin:2: x"}},` +
		`{"type":"content","content":{"type":"image","mimeType":"image/png","data":""}}]`)
	_, carded := wait_texts(t, p, "grep x")
	testing.expect(t, carded)
	post_ui(p, 1, "show4", .Click, "")
	tree = wait_tree(t, p, "Image (image/png)")
	if testing.expect(t, tree != nil) {
		hits := node_with(tree, "out4.1")
		ok := hits != nil && hits.kind == .Code && hits.text == "a.odin:1: x\nb.odin:2: x"
		testing.expect(t, ok, "the search's hits aren't kept line for line")
		tree_destroy(tree)
	}
}


// The box: Up recalls what was typed (its history), a "/" lists the agent's
// commands that start with what follows it and a click puts one in the box;
// while the turn runs the status counts its seconds. A permission prompt
// comes into view, Enter allowing once and Esc rejecting; its buttons and the
// mode select are decisions, and the user's press answers it
@(test)
test_agent_box_and_prompt :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "first")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// What was typed is the box's history; the turn's seconds count
	tree := wait_tree(t, p, "Working… ")
	if testing.expect(t, tree != nil) {
		box := node_with(tree, "input")
		recalled := box != nil && len(box.history) == 1 && box.history[0] == "first"
		testing.expect(t, recalled, "the box doesn't recall what was typed")
		tree_destroy(tree)
	}

	// "/co" lists the commands starting so, a click puts one in the box
	agent_update(p, "s1", `"sessionUpdate":"available_commands_update","availableCommands":[` +
		`{"name":"compact","description":"Compact the conversation. It keeps a summary."},` +
		`{"name":"context","description":"Show the context"},{"name":"review"}]`)
	post_ui(p, 1, "input", .Change, "/co")
	texts, listed := wait_texts(t, p, "/compact", "/context", "Compact the conversation.")
	testing.expectf(t, listed && !has_all(texts, {"/review"}), "%v", texts)
	testing.expectf(t, !has_all(texts, {"It keeps a summary"}), "a description shows whole")
	post_ui(p, 1, "cmd:compact", .Click, "")
	tree = wait_tree(t, p, "Queue a message")
	for tree != nil {
		box := node_with(tree, "input")
		if box != nil && box.value == "/compact " && node_with(tree, "cmd:compact") == nil {
			break
		}
		tree_destroy(tree)
		next, got := next_tree(t, p)
		tree = got ? next.tree : nil
	}
	if testing.expect(t, tree != nil, "the command didn't go in the box") {
		testing.expect(t, .Has_Value in node_with(tree, "input").flags)
		tree_destroy(tree)
	}

	// A permission prompt: in view, Enter allows once, Esc rejects. Its
	// buttons are decisions (only the user's own input presses them), so the
	// pane asks the user something; so is the mode select, how the agent asks
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"Edit a.py","kind":"edit","status":"pending"`)
	agent_says(p, `"id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[` +
		`{"optionId":"allow","name":"Allow","kind":"allow_once"},` +
		`{"optionId":"always","name":"Always allow","kind":"allow_always"},` +
		`{"optionId":"reject","name":"Reject","kind":"reject_once"}]}`)
	tree = wait_tree(t, p, "Always allow")
	if testing.expect(t, tree != nil) {
		log := node_with(tree, "log")
		testing.expect(t, log != nil && log.value == "tool2", "the prompt isn't revealed")
		allow := node_with(tree, "perm2.1")
		always := node_with(tree, "perm2.2")
		reject := node_with(tree, "perm2.3")
		testing.expect(t, allow != nil && allow.key == .Enter)
		testing.expect(t, always != nil && always.key == .None)
		testing.expect(t, reject != nil && reject.key == .Escape)
		for button in ([]^Node{allow, always, reject}) {
			testing.expect(t, button != nil && .Decision in button.flags)
		}
		testing.expect(t, tree.asks, "the prompt doesn't ask the user")

		mode := node_with(tree, "mode")
		testing.expect(t, mode != nil && .Decision in mode.flags)
		tree_destroy(tree)
	}

	// Answered by the user's press: nothing is asked
	post_ui(p, 1, "perm2.1", .Click, "")
	answered := next_acp(t, p, "")
	outcome := answered.result["outcome"].(json.Object) or_else nil
	testing.expect_value(t, outcome["optionId"].(json.String) or_else "", "allow")
	settled := false
	for _ in 0 ..< 40 {
		out, got := next_tree(t, p)
		if !got do break

		prompted := node_with(out.tree, "perm2.1") != nil
		asks := out.tree.asks
		tree_destroy(out.tree)
		if !prompted {
			testing.expect(t, !asks, "the pane still asks the user")
			settled = true
			break
		}
	}
	testing.expect(t, settled, "the prompt stays")
}


// Prompts and the status: of two prompts waiting only the newest takes Enter
// and Esc; a prompt brings an older page of the conversation back to the
// latest; one without options can be dismissed. The status names the newest
// tool call under way, whatever update came last
@(test)
test_agent_prompts_and_status :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "go")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// A command under way, then a late update of an older edit
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"e1",` +
		`"title":"Edit a.py","kind":"edit","status":"pending"`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"c1",` +
		`"title":"make","kind":"execute","status":"in_progress"`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call_update","toolCallId":"e1",` +
		`"title":"Edit b.py","status":"in_progress"`)
	texts, named := wait_texts(t, p, "Edit b.py", "Running a command… ")
	testing.expectf(t, named && !has_all(texts, {"Editing…"}), "%v", texts)

	// Paged back, then two prompts: the latest entries again, the keys on the newest
	for i in 1 ..= 200 {
		agent_update(p, "s1", fmt.tprintf(
			`"sessionUpdate":"agent_message_chunk","messageId":"m%d",` +
			`"content":{{"type":"text","text":"Reply %d\n\n- one\n- two"}}`,
			i,
			i,
		))
	}
	_, paged := wait_texts(t, p, "Show earlier")
	testing.expect(t, paged)
	post_ui(p, 1, "earlier", .Click, "")
	_, paged = wait_texts(t, p, "Show latest")
	testing.expect(t, paged)

	for id in ([]string{"p1", "p2"}) {
		agent_update(p, "s1", fmt.tprintf(
			`"sessionUpdate":"tool_call","toolCallId":"%s","title":"Run %s",` +
			`"kind":"execute","status":"pending"`,
			id,
			id,
		))
		agent_says(p, fmt.tprintf(
			`"id":%d,"method":"session/request_permission","params":{{` +
			`"sessionId":"s1","toolCall":{{"toolCallId":"%s"}},"options":[` +
			`{{"optionId":"allow","name":"Allow %s","kind":"allow_once"}},` +
			`{{"optionId":"reject","name":"Reject","kind":"reject_once"}}]}}`,
			id == "p1" ? 10 : 11,
			id,
			id,
		))
	}

	// The second prompt's own button: its tool call shows before it asks
	tree := wait_tree(t, p, "Allow p2")
	if testing.expect(t, tree != nil, "the prompts aren't shown") {
		testing.expect(t, node_with(tree, "latest") == nil, "still an older page")
		older := 0
		newer := 0
		for n in tree.nodes {
			if n.kind != .Button do continue

			switch n.text {
			case "Allow p1":
				testing.expect(t, n.key == .None, "the older prompt has a key")
				older += 1
			case "Allow p2":
				testing.expect(t, n.key == .Enter, "Enter isn't on the newest")
				newer += 1
			}
		}
		testing.expect_value(t, newer, 1)
		testing.expect_value(t, older, 1)
		tree_destroy(tree)
	}

	// A prompt without options: Dismiss answers it cancelled
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"p3",` +
		`"title":"Run p3","kind":"execute","status":"pending"`)
	agent_says(p, `"id":12,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"p3"},"options":[]}`)
	_, offered := wait_texts(t, p, "Dismiss")
	testing.expect(t, offered)
}


// A long conversation shows its newest entries within the node budget, the
// box and its controls always there; Show earlier goes back a page, Show
// latest returns; a tree cut all the same shows fewer from then on
@(test)
test_agent_window :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "go")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// Three hundred replies of a few blocks each
	for i in 1 ..= 300 {
		agent_update(p, "s1", fmt.tprintf(
			`"sessionUpdate":"agent_message_chunk","messageId":"m%d",` +
			`"content":{{"type":"text","text":"Reply %d\n\n- one\n- two\n\nend"}}`,
			i,
			i,
		))
	}
	tree := wait_tree(t, p, "Reply 300")
	if !testing.expect(t, tree != nil) do return
	newest := count_replies(tree)
	testing.expect(t, node_with(tree, "input") != nil, "the box is gone")
	testing.expect(t, node_with(tree, "new") != nil, "the controls are gone")
	testing.expect(t, node_with(tree, "earlier") != nil, "no Show earlier")
	testing.expect(t, !has_text(tree, "Reply 1"), "the oldest reply is shown")
	testing.expect(t, len(tree.nodes) < TREE_MAX_NODES)
	testing.expectf(t, newest > 20 && newest < 300, "showed %d replies", newest)
	tree_destroy(tree)

	// A page back, then the latest again
	post_ui(p, 1, "earlier", .Click, "")
	tree = wait_tree(t, p, "Show latest")
	if testing.expect(t, tree != nil) {
		testing.expect(t, !has_text(tree, "Reply 300"), "still the latest")
		tree_destroy(tree)
	}
	post_ui(p, 1, "latest", .Click, "")
	texts, back := wait_texts(t, p, "Reply 300")
	testing.expectf(t, back && !has_all(texts, {"Show latest"}), "%v", texts)

	// Cut all the same: fewer from then on
	post_event(p, "tree_cut", `{"view":1,"problem":"nodes cut"}`)
	for _ in 0 ..< 40 {
		next, got := next_tree(t, p)
		if !got do break
		fewer := count_replies(next.tree)
		tree_destroy(next.tree)
		if fewer < newest do return
	}
	testing.expect(t, false, "a tree cut didn't lower the budget")
}


// Whether a node of the tree has exactly `text`
@(private = "file")
has_text :: proc(tree: ^Tree, text: string) -> bool {
	for n in tree.nodes {
		if n.text == text do return true
	}
	return false
}


@(private = "file")
count_replies :: proc(tree: ^Tree) -> int {
	count := 0
	for n in tree.nodes {
		if strings.has_prefix(n.text, "Reply ") do count += 1
	}
	return count
}


// A plugin without the control capability can't start a process that
// controls the window
@(test)
test_spawn_control_needs_capability :: proc(t: ^testing.T) {
	source := `
		local ok, err = pcall(typo.process.spawn, { cmd = { "cmd" }, control = 1 })
		typo.send("result", { ok = ok, err = tostring(err) })
	`
	context.allocator = runtime.heap_allocator()
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)strings.clone(source)}
	m, problem := manifest_parse("name = \"x\"\n[capabilities]\nprocess = true\n")
	testing.expect_value(t, problem, "")

	p := new(Plugin)
	p.name = strings.clone("x")
	p.manifest = m
	p.source = {files = files, owned = true}
	start(p)
	defer destroy(p)

	result := expect_call(t, p, "result")
	testing.expect(t, strings.contains(result, `"ok":false`), result)
	testing.expect(t, strings.contains(result, "control capability"), result)

	// Nor does a manifest grant it without process
	alone, _ := manifest_parse("name = \"y\"\n[capabilities]\ncontrol = true\n")
	defer manifest_destroy(&alone)
	testing.expect(t, !alone.caps.control, "control granted without process")
}


// A process's folder is the app's to check (env.folder_path): in one it
// refuses nothing starts, and spawn says why
@(test)
test_spawn_folder_checked :: proc(t: ^testing.T) {
	env.folder_path = fake_folder_path
	source := `
		local p, err = typo.process.spawn({ cmd = { "cmd" }, cwd = "typo-refused" })
		typo.send("result", { started = p ~= nil, err = tostring(err) })
	`
	context.allocator = runtime.heap_allocator()
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)strings.clone(source)}
	m, problem := manifest_parse("name = \"x\"\n[capabilities]\nprocess = true\n")
	testing.expect_value(t, problem, "")

	p := new(Plugin)
	p.name = strings.clone("x")
	p.manifest = m
	p.source = {files = files, owned = true}
	start(p)
	defer destroy(p)

	result := expect_call(t, p, "result")
	testing.expect(t, strings.contains(result, `"started":false`), result)
	testing.expect(t, strings.contains(result, "typo-refused can't be used"), result)
}


// Refuses one folder (the app refuses another machine's); takes the rest as
// given
@(private = "file")
fake_folder_path :: proc(path: string) -> (full: string, problem: string) {
	if path == "typo-refused" do return "", "typo-refused can't be used"
	return path, ""
}


// Messages sent during a turn wait, marked as queued; Stop cancels the turn
// and drops them; New starts a session on the same agent; the agent ending
// says why, with its last lines
@(test)
test_agent_queue_stop_new :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "one")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")

	// A second message waits for the turn, which runs a tool
	post_ui(p, 1, "input", .Submit, "two")
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"Read a.py","kind":"read","status":"in_progress"`)
	texts, queued := wait_texts(t, p, "two", "Queued: goes when the agent is free", "Read a.py")
	testing.expectf(t, queued, "%v", texts)

	// Stop: session/cancel, the turn's tool call marked cancelled, the queued
	// message not sent
	post_ui(p, 1, "stop", .Click, "")
	cancel := next_acp(t, p, "session/cancel")
	testing.expect(t, cancel.id == nil, "session/cancel is a notification")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"cancelled"}}`, prompt.id.?))
	stopped := []string{"Stopped", "Not sent", "✕"}
	texts, _ = wait_texts(t, p, ..stopped)
	testing.expectf(t, has_all(texts, stopped), "%v", texts)

	// New: another session from the same process
	post_ui(p, 1, "new", .Click, "")
	created := next_acp(t, p, "session/new")
	testing.expect(t, created.id != nil)

	// The agent ends badly
	post_event(p, "agent_stderr", `{"line":"Error: not logged in"}`)
	post_event(p, "agent_exit", `{"code":1}`)
	ended := []string{"The agent ended (exit code 1)", "Error: not logged in"}
	texts, _ = wait_texts(t, p, ..ended)
	testing.expectf(t, has_all(texts, ended), "%v", texts)
}


// Without the adapter, the pane offers to install it in a terminal and to
// try again; the message that was waiting for it isn't sent
@(test)
test_agent_install_card :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "fake", `{"spawn_fails":true}`)
	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	texts, shown := wait_texts(t, p, "Install in a terminal", "Try again", "Not sent")
	testing.expectf(t, shown, "%v", texts)
	testing.expectf(t, !has_all(texts, {"Queued"}), "still queued: %v", texts)

	// Install runs npm in a terminal (the card is the second entry made, after
	// the message)
	post_ui(p, 1, "install2", .Click, "")
	run := answer_call(t, p, "terminal.run", `{"pane":"p2"}`)
	want := `"command":"npm install -g @agentclientprotocol/claude-agent-acp"`
	testing.expect(t, strings.contains(run, want), run)

	// Try again starts the agent
	post_event(p, "fake", `{"spawn_fails":false}`)
	post_ui(p, 1, "retry2", .Click, "")
	next_acp(t, p, "initialize")
}


// Try again on an install card while an agent runs (a later message started
// it) starts no other
@(test)
test_agent_retry_with_agent_running :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "fake", `{"spawn_fails":true}`)
	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	texts, shown := wait_texts(t, p, "Try again")
	testing.expectf(t, shown, "%v", texts)

	post_event(p, "fake", `{"spawn_fails":false}`)
	post_ui(p, 1, "input", .Submit, "again")
	next_acp(t, p, "initialize")
	post_ui(p, 1, "retry2", .Click, "")
	post_event(p, "count", "{}")
	testing.expect_value(t, call_named(t, p, "count"), `[1]`)
}


// A new agent, after the last one ended, loads the conversation the pane
// shows without showing it again, and the message that started it goes
@(test)
test_agent_restart_keeps_conversation :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "one")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	reply := `"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"reply one"}`
	agent_update(p, "s1", reply)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, prompt.id.?))
	_, replied := wait_texts(t, p, "reply one")
	testing.expect(t, replied)

	// It ends; the next message starts another, which loads the session
	post_event(p, "agent_exit", `{"code":1}`)
	post_ui(p, 1, "input", .Submit, "two")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, INIT_RESULT))
	loading := next_acp(t, p, "session/load")
	testing.expect_value(t, loading.params["sessionId"].(json.String) or_else "", "s1")

	// Its replay isn't shown again
	agent_update(p, "s1", `"sessionUpdate":"user_message_chunk",` +
		`"content":{"type":"text","text":"one"}`)
	agent_update(p, "s1", reply)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{}}`, loading.id.?))
	prompt = next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(prompt.text, `"text":"two"`), prompt.text)

	tree := wait_tree(t, p, "Conversation loaded")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)
	replies := 0
	for text in tree_texts(tree) {
		if text == "reply one" do replies += 1
	}
	testing.expect_value(t, replies, 1)
}


// Waits for the plugin's next call named `name`, answering any other with null;
// its JSON (temp)
@(private = "file")
call_named :: proc(t: ^testing.T, p: ^Plugin, name: string, loc := #caller_location) -> string {
	for _ in 0 ..< 20 {
		call, ok := next_call(t, p)
		if !testing.expectf(t, ok, "no call %q", name, loc = loc) do return ""
		defer call_free(call)

		if call.name == name do return strings.clone(call.json, context.temp_allocator)
		if call.id != 0 do answer(p, call.id, true, "null")
	}
	return ""
}


// A restored pane starts no agent by itself (its session may come from a
// repository): it offers to continue, and Continue conversation loads it,
// session/load with its id, the agent replaying it, under its saved title
@(test)
test_agent_restore :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p, `{"session_id":"s9","title":"Old talk"}`)
	shown, offered := wait_texts(t, p, "Continue conversation", "Old talk")
	testing.expectf(t, offered, "%v", shown)
	post_event(p, "count", "{}")
	testing.expect_value(t, call_named(t, p, "count"), `[0]`)

	post_ui(p, 1, "continue", .Click, "")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, INIT_RESULT))

	loading := next_acp(t, p, "session/load")
	testing.expect_value(t, loading.params["sessionId"].(json.String) or_else "", "s9")
	agent_update(p, "s9", `"sessionUpdate":"user_message_chunk",` +
		`"content":{"type":"text","text":"what is x?"}`)
	agent_update(p, "s9", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"x is one."}`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{}}`, loading.id.?))

	tree := wait_tree(t, p, "Conversation loaded")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)
	texts := tree_texts(tree)
	testing.expectf(t, has_all(texts, {"what is x?", "x is one."}), "%v", texts)
	testing.expect_value(t, tree.title, "Agent · Old talk")
}


// The agent's file requests go through typo.files (lines from `line`, at
// most `limit`); terminals are refused
@(test)
test_agent_files :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// A read: lines 2 to 2
	agent_says(p, `"id":7,"method":"fs/read_text_file","params":{"sessionId":"s1",` +
		`"path":"C:\\proj\\a.txt","line":2,"limit":1}`)
	opened := answer_call(t, p, "files.open", `{"token":5,"open":false}`)
	testing.expect(t, strings.contains(opened, `a.txt`), opened)
	read := next_acp(t, p, "")
	testing.expect_value(t, read.result["content"].(json.String) or_else "", "two")

	// A write to a file no editor shows
	agent_says(p, `"id":8,"method":"fs/write_text_file","params":{"sessionId":"s1",` +
		`"path":"C:\\proj\\b.txt","content":"new text"}`)
	answer_call(t, p, "files.open", `{"token":6,"open":false}`)
	wrote := next_acp(t, p, "")
	testing.expect_value(t, wrote.id.? or_else -1, 8)
	testing.expect(t, wrote.error == nil, wrote.text)
	testing.expect_value(t, fake_files.written, "new text")
	delete(fake_files.written, runtime.heap_allocator())

	// A terminal isn't offered
	agent_says(p, `"id":9,"method":"terminal/create","params":{"sessionId":"s1",` +
		`"command":"ls"}`)
	refused := next_acp(t, p, "")
	testing.expect_value(t, refused.error["code"].(json.Float) or_else 0, -32601)
}


// Ask about the selection before the pane is open: it opens the pane, and
// the message goes once the pane knows its project and the session is ready
@(test)
test_agent_ask_about_selection :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "command", `{"id":"ask_about_selection"}`)
	current := `{"path":"C:\\proj\\src\\a.py","line":3,"selection":"x = 1","readable":true}`
	answer_call(t, p, "editor.current", current)
	answer_call(t, p, "project.root", `{"root":"C:\\proj"}`)
	answer_call(t, p, "panes.open_plugin", `{"pane":"p1","view":1}`)
	post_event(p, "view_open", `{"view":1,"kind":"agent","saved":null}`)
	answer_call(t, p, "project.root", `{"root":"C:\\proj"}`)

	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	want := `Explain this code from src\\a.py, line 3`
	testing.expect(t, strings.contains(prompt.text, want), prompt.text)
}


// A conversation left while its agent starts: the old agent's late answers
// change nothing (no session on it), its requests are answered with nothing
// done, and the new agent carries the next message
@(test)
test_agent_stale_connection :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "one")
	old_init := next_acp(t, p, "initialize")

	// New before it answers ends it; the next message starts another
	post_ui(p, 1, "new", .Click, "")
	post_ui(p, 1, "input", .Submit, "two")
	init := next_acp(t, p, "initialize")

	// The old agent answers late and asks something
	stale_init := fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"result":%s}}`, old_init.id.?, INIT_RESULT)
	post_event(p, "agent_from", fmt.tprintf(`{{"proc":1,"msg":%s}}`, stale_init))
	asked := `{"jsonrpc":"2.0","id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[` +
		`{"optionId":"allow","name":"Allow","kind":"allow_once"}]}}`
	post_event(p, "agent_from", fmt.tprintf(`{{"proc":1,"msg":%s}}`, asked))

	// Only the request was answered, cancelled
	answered := next_acp(t, p, "")
	testing.expect_value(t, answered.id.? or_else -1, 0)
	outcome := answered.result["outcome"].(json.Object) or_else nil
	testing.expect_value(t, outcome["outcome"].(json.String) or_else "", "cancelled")

	// The new agent's session carries the message
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, INIT_RESULT))
	created := next_acp(t, p, "session/new")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, created.id.?, SESSION_RESULT))
	prompt := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(prompt.text, `"text":"two"`), prompt.text)
}


// The agent ending mid-turn: the message queued behind the turn is marked
// not sent (none goes to the dead agent), its permission prompt goes, and
// the next message starts a new agent
@(test)
test_agent_exit_mid_turn :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "one")
	start_session(t, p)
	next_acp(t, p, "session/prompt")
	post_ui(p, 1, "input", .Submit, "two")

	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"Edit a.py","kind":"edit","status":"pending"`)
	agent_says(p, `"id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[` +
		`{"optionId":"allow","name":"Always allow","kind":"allow_always"}]}`)
	_, asking := wait_texts(t, p, "Always allow")
	testing.expect(t, asking)

	post_event(p, "agent_exit", `{"code":1}`)
	texts, ended := wait_texts(t, p, "The agent ended (exit code 1)", "Not sent")
	testing.expectf(t, ended, "%v", texts)
	testing.expectf(t, !has_all(texts, {"Always allow"}), "the prompt stays: %v", texts)

	// Nothing went to the dead agent: the next message starts another
	post_ui(p, 1, "input", .Submit, "three")
	next_acp(t, p, "initialize")
}


// A message typed in a restored pane starts its agent, which loads the
// conversation; the conversation replayed stays apart from, and before, the
// message, which goes once it has loaded
@(test)
test_agent_typed_while_loading :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p, `{"session_id":"s9"}`)
	post_ui(p, 1, "input", .Submit, "typed")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, INIT_RESULT))
	loading := next_acp(t, p, "session/load")

	agent_update(p, "s9", `"sessionUpdate":"user_message_chunk",` +
		`"content":{"type":"text","text":"what is x?"}`)
	agent_update(p, "s9", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"x is one."}`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{}}`, loading.id.?))

	prompt := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(prompt.text, `"text":"typed"`), prompt.text)

	tree := wait_tree(t, p, "x is one.")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)

	order: [dynamic]string
	defer delete(order)
	for text in tree_texts(tree) {
		if text == "what is x?" || text == "x is one." || text == "typed" {
			append(&order, text)
		}
	}
	want := []string{"what is x?", "x is one.", "typed"}
	testing.expectf(t, slice.equal(order[:], want), "%v", order)
}


// Every request gets an answer: malformed ones an error (no file opened for
// them), one that fails while answered an error, one too long for typo an
// error from what its start says (whichever key comes first); an answer cut
// short fails its request
@(test)
test_agent_requests_answered :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")

	// Content that isn't a string
	agent_says(p, `"id":21,"method":"fs/write_text_file","params":{"sessionId":"s1",` +
		`"path":"C:\\proj\\b.txt","content":{"text":"x"}}`)
	bad := next_acp(t, p, "")
	testing.expect_value(t, bad.id.? or_else -1, 21)
	testing.expect_value(t, bad.error["code"].(json.Float) or_else 0, -32602)

	// A permission request its handler can't read
	agent_says(p, `"id":22,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":5,"options":[]}`)
	broken := next_acp(t, p, "")
	testing.expect_value(t, broken.id.? or_else -1, 22)
	testing.expect_value(t, broken.error["code"].(json.Float) or_else 0, -32603)

	// A request too long to take
	post_event(p, "agent_cut", `{"line":"{\"jsonrpc\":\"2.0\",\"id\":23,` +
		`\"method\":\"fs/write_text_file\",\"params\":{\"path\":\"a\",\"content\":\"xxx"}`)
	cut := next_acp(t, p, "")
	testing.expect_value(t, cut.id.? or_else -1, 23)
	testing.expect_value(t, cut.error["code"].(json.Float) or_else 0, -32600)

	// One with its params before its method, numbered as typo's prompt
	// waiting: the agent's request gets the error, the prompt still waits
	params_first := fmt.tprintf(
		`{{\"jsonrpc\":\"2.0\",\"id\":%d,\"params\":{{\"path\":\"a\",\"content\":\"xxx`,
		prompt.id.?,
	)
	post_event(p, "agent_cut", fmt.tprintf(`{{"line":"%s"}}`, params_first))
	cut = next_acp(t, p, "")
	testing.expect_value(t, cut.id.? or_else -1, prompt.id.?)
	testing.expect_value(t, cut.error["code"].(json.Float) or_else 0, -32600)
	control(p, 30, "status")
	status := expect_reply(t, p)
	testing.expectf(t, strings.contains(status, `\"state\":\"working\"`), "%s", status)

	// An answer too long: the mode asked for isn't taken
	post_ui(p, 1, "mode", .Change, "plan")
	asked := next_acp(t, p, "session/set_mode")
	line := fmt.tprintf(`{{\"jsonrpc\":\"2.0\",\"id\":%d,\"result\":{{\"x\":\"yyy`, asked.id.?)
	post_event(p, "agent_cut", fmt.tprintf(`{{"line":"%s"}}`, line))
	texts, failed := wait_texts(t, p, "The agent didn't change its mode")
	testing.expectf(t, failed, "%v", texts)
}


// A mode is shown once the agent takes it, not when asked for
@(test)
test_agent_mode_refused :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, prompt.id.?))

	post_ui(p, 1, "mode", .Change, "plan")
	asked := next_acp(t, p, "session/set_mode")
	agent_says(p, fmt.tprintf(`"id":%d,"error":{{"code":-32602,"message":"no plan"}}`, asked.id.?))

	tree := wait_tree(t, p, "The agent didn't change its mode")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)
	mode := node_with(tree, "mode")
	if testing.expect(t, mode != nil && mode.kind == .Select, "no mode select") {
		testing.expect_value(t, mode.value, "default")
	}
}


// An answer whose result is null (or missing) went: the mode asked for is
// taken
@(test)
test_agent_null_result :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, prompt.id.?))

	post_ui(p, 1, "mode", .Change, "plan")
	asked := next_acp(t, p, "session/set_mode")
	agent_says(p, fmt.tprintf(`"id":%d,"result":null`, asked.id.?))
	control(p, 1, "status")
	status := expect_reply(t, p)
	testing.expectf(t, strings.contains(status, `\"mode\":\"plan\"`), "%s", status)
}


// Without a project the agent doesn't start (ACP needs a folder), and the
// pane says why; its lines may be long
@(test)
test_agent_needs_a_project :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "command", `{"id":"open"}`)
	answer_call(t, p, "panes.open_plugin", `{"pane":"p1","view":1}`)
	post_event(p, "view_open", `{"view":1,"kind":"agent","saved":null}`)
	answer_call(t, p, "project.root", `{"root":""}`)

	post_ui(p, 1, "input", .Submit, "hi")
	texts, refused := wait_texts(t, p, "Open a folder first")
	testing.expectf(t, refused, "%v", texts)

	// Counted by the fake, as the trees waited for took the calls before them
	post_event(p, "count", "{}")
	testing.expect_value(t, call_named(t, p, "count"), `[0]`)
}


// A typo ctl request for the pane (typo ctl plugin p1 <command> <args>), from
// another terminal's program
@(private = "file")
control :: proc(p: ^Plugin, id: int, command: string, args: ..string) {
	control_as(p, "p2", id, command, ..args)
}


// One from the pane `caller` ("p1": the pane's own agent)
@(private = "file")
control_as :: proc(p: ^Plugin, caller: string, id: int, command: string, args: ..string) {
	words, _ := json.marshal(args, allocator = context.temp_allocator)
	if len(args) == 0 do words = transmute([]u8)string("[]")
	body := fmt.tprintf(
		`{{"id":%d,"view":1,"command":%q,"args":%s,"caller":%q}}`,
		id,
		command,
		string(words),
		caller,
	)
	post_event(p, "control", body)
}


// Waits for the plugin's answer to a typo ctl request, past its other calls
// (answered null), and returns it (temp)
@(private = "file")
expect_reply :: proc(t: ^testing.T, p: ^Plugin, loc := #caller_location) -> string {
	for _ in 0 ..< 20 {
		call, ok := next_call(t, p)
		if !testing.expect(t, ok, "no control.reply", loc = loc) do return ""
		defer call_free(call)

		if call.name == "control.reply" {
			return strings.clone(call.json, context.temp_allocator)
		}
		if call.id != 0 do answer(p, call.id, true, "null")
	}
	return ""
}


// Another program talks to the pane's agent through typo ctl: the pane lists
// its commands, ask answers once the turn ends with what the agent said, wait
// stops at a permission prompt, which no request answers (the pane's own
// agent's included) but the user's press does, read pages the conversation,
// and a command the pane hasn't is refused
@(test)
test_agent_control :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	open_agent_pane(t, p)

	// The commands it has, none answering a prompt
	control(p, 1, "")
	listed := expect_reply(t, p)
	for name in ([]string{"ask", "read", "send", "status", "wait"}) {
		testing.expectf(t, strings.contains(listed, fmt.tprintf(`\"%s\"`, name)), "%s", listed)
	}
	testing.expectf(t, !strings.contains(listed, `\"permit\"`), "%s", listed)

	// ask: sent as typed, answered when the turn ends
	control(p, 2, "ask", "hello", "there")
	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(prompt.text, `"text":"hello there"`), prompt.text)

	// While it works, status says so
	control(p, 3, "status")
	status := expect_reply(t, p)
	testing.expectf(t, strings.contains(status, `"id":3`), "%s", status)
	testing.expectf(t, strings.contains(status, `\"state\":\"working\"`), "%s", status)

	agent_update(p, "s1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"Hi back"}`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, prompt.id.?))
	asked := expect_reply(t, p)
	testing.expectf(t, strings.contains(asked, `"id":2`), "%s", asked)
	testing.expectf(t, strings.contains(asked, `"ok":true`), "%s", asked)
	testing.expectf(t, strings.contains(asked, "hello there"), "%s", asked)
	testing.expectf(t, strings.contains(asked, "Hi back"), "%s", asked)
	testing.expectf(t, strings.contains(asked, `\"state\":\"idle\"`), "%s", asked)

	// wait: answered at a permission prompt
	control(p, 4, "send", "edit it")
	prompt = next_acp(t, p, "session/prompt") // before the answer, which says it went
	sent := expect_reply(t, p)
	testing.expectf(t, strings.contains(sent, `\"state\":\"working\"`), "%s", sent)
	control(p, 5, "wait")
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"Edit a.py","kind":"edit","status":"pending"`)
	agent_says(p, `"id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[` +
		`{"optionId":"yes","name":"Allow","kind":"allow_once"},` +
		`{"optionId":"no","name":"Reject","kind":"reject_once"}]}`)
	waited := expect_reply(t, p)
	testing.expectf(t, strings.contains(waited, `"id":5`), "%s", waited)
	testing.expectf(t, strings.contains(waited, `\"state\":\"permission\"`), "%s", waited)
	testing.expectf(t, strings.contains(waited, "Edit a.py"), "%s", waited)

	// No request answers it, the pane's own agent's (as p1) or another's: it
	// waits for the user's press
	control_as(p, "p1", 6, "permit", "allow")
	refused := expect_reply(t, p)
	testing.expectf(t, strings.contains(refused, `"ok":false`), "%s", refused)
	control(p, 61, "permit", "allow")
	refused = expect_reply(t, p)
	testing.expectf(t, strings.contains(refused, `"ok":false`), "%s", refused)
	expect_state(t, p, 62, "permission")

	tree := wait_tree(t, p, "Allow")
	allow := ""
	if tree != nil {
		for n in tree.nodes {
			if n.kind == .Button && n.text == "Allow" {
				allow = strings.clone(n.id, context.temp_allocator)
			}
		}
		tree_destroy(tree)
	}
	post_ui(p, 1, allow, .Click, "")
	answered := next_acp(t, p, "")
	outcome := answered.result["outcome"].(json.Object) or_else nil
	testing.expect_value(t, outcome["optionId"].(json.String) or_else "", "yes")

	// read: the whole conversation from its first entry
	control(p, 7, "read", "1")
	read := expect_reply(t, p)
	for want in ([]string{"hello there", "Hi back", "edit it", "Edit a.py"}) {
		testing.expectf(t, strings.contains(read, want), "%q not in %s", want, read)
	}

	// A command the pane hasn't, and a message that's empty
	control(p, 8, "dance")
	refused = expect_reply(t, p)
	testing.expectf(t, strings.contains(refused, `"ok":false`), "%s", refused)
	control(p, 9, "send", "  ")
	refused = expect_reply(t, p)
	testing.expectf(t, strings.contains(refused, "needs the message"), "%s", refused)
}


// typo ctl's status for the pane, which should be in `state`
@(private = "file")
expect_state :: proc(t: ^testing.T, p: ^Plugin, id: int, state: string, loc := #caller_location) {
	control(p, id, "status")
	status := expect_reply(t, p, loc)
	want := fmt.tprintf(`\"state\":\"%s\"`, state)
	testing.expectf(t, strings.contains(status, want), "%s", status, loc = loc)
}


// An agent that can't start, or can't start a session (not logged in), is
// ended and the pane says why: the messages queued for it go unsent, nothing
// waits, and the next message starts another. An empty command is said too
@(test)
test_agent_start_failures :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	open_agent_pane(t, p)

	// initialize refused
	post_ui(p, 1, "input", .Submit, "one")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"error":{{"code":-32603,"message":"broken"}}`, init.id.?))
	texts, shown := wait_texts(t, p, "The agent didn't start: broken", "Not sent")
	testing.expectf(t, shown, "%v", texts)
	post_event(p, "killed", "{}")
	testing.expect_value(t, call_named(t, p, "killed"), `[true]`)
	expect_state(t, p, 1, "idle")

	// session/new refused
	post_ui(p, 1, "input", .Submit, "two")
	init = next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, INIT_RESULT))
	created := next_acp(t, p, "session/new")
	refusal := `"error":{"code":-32000,"message":"Authentication required"}`
	agent_says(p, fmt.tprintf(`"id":%d,%s`, created.id.?, refusal))
	texts, shown = wait_texts(t, p, "Authentication required")
	testing.expectf(t, shown, "%v", texts)
	expect_state(t, p, 2, "idle")

	// An empty command starts nothing
	post_settings(p, `{"command":[]}`)
	post_ui(p, 1, "input", .Submit, "three")
	texts, shown = wait_texts(t, p, "(plugins.agent.command) is empty")
	testing.expectf(t, shown, "%v", texts)
	expect_state(t, p, 3, "idle")
	post_event(p, "count", "{}")
	testing.expect_value(t, call_named(t, p, "count"), `[2]`)
}


// A request about a conversation left (New, on the same agent) is answered
// as one from a replaced agent: no prompt shows in the new conversation
@(test)
test_agent_old_session_request :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "one")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	// New: the turn cancelled, another session on the same agent
	post_ui(p, 1, "new", .Click, "")
	next_acp(t, p, "session/cancel")
	created := next_acp(t, p, "session/new")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"sessionId":"s2"}}`, created.id.?))

	// The old session's permission request, in flight meanwhile
	agent_says(p, `"id":0,"method":"session/request_permission","params":{` +
		`"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Run rm -rf build"},` +
		`"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"}]}`)
	answered := next_acp(t, p, "")
	testing.expect_value(t, answered.id.? or_else -1, 0)
	outcome := answered.result["outcome"].(json.Object) or_else nil
	testing.expect_value(t, outcome["outcome"].(json.String) or_else "", "cancelled")
	expect_state(t, p, 1, "idle")
}


// What the agent sends is checked before it is drawn: tool calls whose
// content and places aren't lists of objects, an exit code with a fraction,
// a plan and options that aren't lists, a chunk whose text isn't a string.
// The pane goes on drawing what comes after them
@(test)
test_agent_bad_updates :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	next_acp(t, p, "session/prompt")

	bad := []string {
		`"sessionUpdate":"tool_call","toolCallId":"t1","title":"Odd","content":[7],` +
		`"locations":[5]`,
		`"sessionUpdate":"tool_call","toolCallId":"t2","title":"Odder","content":"x",` +
		`"_meta":{"terminal_info":{"terminal_id":"t2"},` +
		`"terminal_exit":{"terminal_id":"t2","exit_code":1.5}}`,
		`"sessionUpdate":"plan","entries":"x"`,
		`"sessionUpdate":"config_option_update","configOptions":5`,
		`"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":{"a":1}}`,
	}
	for update in bad do agent_update(p, "s1", update)
	agent_update(p, "s1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"after it"}`)

	texts, shown := wait_texts(t, p, "after it", "Odd", "exit 1.5")
	testing.expectf(t, shown, "%v", texts)
	testing.expect(t, !logged(p, "render:"), "a render failed")
}


// typo ctl's read takes an entry larger than one answer holds cut to fit it
@(test)
test_agent_read_large_entry :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	start_session(t, p)
	next_acp(t, p, "session/prompt")
	long := strings.repeat("word ", 16 * 1024, context.temp_allocator)
	chunk := `"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"%s"}}`
	agent_update(p, "s1", fmt.tprintf(chunk, long))

	control(p, 1, "read", "2")
	read := expect_reply(t, p)
	testing.expectf(t, len(read) < 60 * 1024, "an answer of %d bytes", len(read))
	testing.expect(t, strings.contains(read, `\"cut\":true`), "not marked cut")
	testing.expect(t, strings.contains(read, "word word"), "its start isn't in it")
}


// A message the agent can't be sent (it doesn't read its input) ends it, so
// nothing waits for an answer that can't come: the pane says why, and the
// next message starts another
@(test)
test_agent_write_fails :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "fake", `{"spawn_fails":false,"write_fails":true}`)
	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, "hi")
	texts, shown := wait_texts(t, p, "typo couldn't write to the agent", "Not sent")
	testing.expectf(t, shown, "%v", texts)
	post_event(p, "killed", "{}")
	testing.expect_value(t, call_named(t, p, "killed"), `[true]`)

	post_event(p, "fake", `{"spawn_fails":false,"write_fails":false}`)
	post_ui(p, 1, "input", .Submit, "again")
	next_acp(t, p, "initialize")
}


// A path is relative to the project only inside its folder, not one whose
// name starts the same
@(test)
test_agent_relative_paths :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	post_event(p, "command", `{"id":"ask_about_selection"}`)
	current := `{"path":"C:\\project\\a.py","line":3,"selection":"x = 1","readable":true}`
	answer_call(t, p, "editor.current", current)
	answer_call(t, p, "project.root", `{"root":"C:\\proj"}`)
	answer_call(t, p, "panes.open_plugin", `{"pane":"p1","view":1}`)
	post_event(p, "view_open", `{"view":1,"kind":"agent","saved":null}`)
	answer_call(t, p, "project.root", `{"root":"C:\\proj"}`)

	start_session(t, p)
	prompt := next_acp(t, p, "session/prompt")
	want := `Explain this code from C:\\project\\a.py, line 3`
	testing.expect(t, strings.contains(prompt.text, want), prompt.text)
}


// The box's history keeps the newest messages that fit HISTORY_BYTES, as it
// goes into every tree: a long paste isn't kept
@(test)
test_agent_history_bounded :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p)
	long := strings.repeat("x", 40 * 1024, context.temp_allocator)
	for name in ([]string{"one", "two", "three"}) {
		post_ui(p, 1, "input", .Submit, fmt.tprintf("%s %s", name, long))
	}
	post_ui(p, 1, "input", .Submit, "last")

	tree := wait_tree(t, p, "last")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)
	input := node_with(tree, "input")
	if !testing.expect(t, input != nil) do return

	total := 0
	for entry in input.history do total += len(entry)
	testing.expectf(t, total <= 64 * 1024, "a history of %d bytes", total)
	testing.expect_value(t, len(input.history), 2)
	if len(input.history) == 2 {
		testing.expect(t, strings.has_prefix(input.history[0], "three "))
		testing.expect_value(t, input.history[1], "last")
	}
}
