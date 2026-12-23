package plugins

// The Agent pane's conversations: subagents, the queue and steering, the recent
// chats, the account's limits and the agent's questions, over agent_test.odin's
// fake agent

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"


// Opens the pane and its session with that agent, by sending `text`; the id of
// the prompt's request
@(private = "file")
start_full :: proc(t: ^testing.T, p: ^Plugin, text: string) -> i64 {
	open_agent_pane(t, p)
	post_ui(p, 1, "input", .Submit, text)

	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.? or_else -1, FULL))
	created := next_acp(t, p, "session/new")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, created.id.? or_else -1, SESSION_RESULT))
	return next_acp(t, p, "session/prompt").id.? or_else -1
}


@(private = "file")
end_turn :: proc(p: ^Plugin, prompt: i64, reason := "end_turn") {
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":%q}}`, prompt, reason))
}


// An update of a subagent, on the conversation's stream
@(private = "file")
sub_update :: proc(p: ^Plugin, id, fields: string) {
	body := fmt.tprintf(`"sessionUpdate":"subagent_update","sessionId":%q,%s`, id, fields)
	agent_update(p, "s1", body)
}


// Waits for a tree `fits` says yes to, which the caller destroys
@(private)
wait_fit :: proc(t: ^testing.T, p: ^Plugin, fits: proc(tree: ^Tree) -> bool) -> ^Tree {
	started := time.tick_now()
	for time.tick_since(started) < TREE_WAIT {
		next, got := next_tree(t, p)
		if !got do break
		if fits(next.tree) do return next.tree
		tree_destroy(next.tree)
	}
	return nil
}


@(private = "file")
RUNNING_SUB :: `"title":"Check callers","description":"Explore",` +
	`"capabilities":{"cancel":{}},"state":{"state":"running"}`


// A subagent: a card where it was started with its role and what it does, its
// own transcript inside, counted over the box after the turn ended too, its
// prompt named for it, stopped on its own
@(test)
test_agent_subagents :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	prompt := start_full(t, p, "look")
	sub_update(p, "c1", RUNNING_SUB)
	agent_update(p, "c1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"grep callers","kind":"search","status":"in_progress"`)
	agent_update(p, "c1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"Two callers found."}`)
	agent_update(p, "c1", `"sessionUpdate":"tool_call","toolCallId":"t2",` +
		`"title":"Read b.py","kind":"read","status":"in_progress"`)
	texts, shown := wait_texts(t, p, "Check callers", "Explore · Read b.py", "1 subagent running")
	testing.expectf(t, shown, "%v", texts)
	testing.expectf(t, !has_all(texts, {"Two callers"}), "a closed card shows it all: %v", texts)

	// The turn ends, it goes on; its card opens to what it did
	end_turn(p, prompt)
	control(p, 1, "status")
	status := expect_reply(t, p)
	testing.expect(t, strings.contains(status, `\"state\":\"idle\"`), status)
	testing.expect(t, strings.contains(status, `\"title\":\"Check callers\"`), status)
	post_ui(p, 1, "show2", .Click, "")
	texts, shown = wait_texts(t, p, "grep callers", "Two callers found.", "1 subagent running")
	testing.expectf(t, shown, "%v", texts)

	// It asks: the prompt is a decision and says who asks
	agent_says(p, `"id":5,"method":"session/request_permission","params":{"sessionId":"c1",` +
		`"toolCall":{"toolCallId":"t3","title":"make","kind":"execute"},` +
		`"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"}]}`)
	tree := wait_tree(t, p, "A subagent asks to run a command")
	if testing.expect(t, tree != nil, "the prompt doesn't name the subagent") {
		testing.expect(t, tree.asks)
		tree_destroy(tree)
	}
	post_ui(p, 1, node_id_with_text(t, p, "Allow"), .Click, "")
	answered := next_acp(t, p, "")
	testing.expect_value(t, answered.id.? or_else -1, 5)

	// Stop is for it alone
	post_ui(p, 1, "stop_agent2", .Click, "")
	stopped := next_acp(t, p, "session/cancel")
	testing.expect_value(t, stopped.params["sessionId"].(json.String) or_else "", "c1")
	sub_update(p, "c1", `"state":{"state":"idle","stopReason":"cancelled"}`)
	tree = wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return node_with(tree, "stop_agent2") == nil && node_with(tree, "status") == nil
	})
	if testing.expect(t, tree != nil, "it still counts as running") {
		testing.expect(t, has_all(tree_texts(tree), {"stopped"}))
		tree_destroy(tree)
	}
}


// Subagents end with their agent; updates about them of the wrong types change
// nothing, and those of sessions nobody named show nowhere
@(test)
test_agent_subagents_bad :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "look")
	for update in ([]string{
		`"sessionUpdate":"subagent_update","sessionId":7,"title":"Number"`,
		`"sessionUpdate":"subagent_update","sessionId":"s1","title":"Itself"`,
		`"sessionUpdate":"subagent_update","title":"Nobody"`,
		`"sessionUpdate":"subagent_update","sessionId":"c2","title":{"a":1},` +
		`"description":[],"capabilities":5,"state":"running"`,
		`"sessionUpdate":"session_message","recipientSessionId":[1],"content":7`,
	}) {
		agent_update(p, "s1", update)
	}
	agent_update(p, "c9", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"from a stranger"}`)
	sub_update(p, "c1", RUNNING_SUB)
	texts, shown := wait_texts(t, p, "Check callers", "Subagent")
	testing.expectf(t, shown, "%v", texts)
	for name in ([]string{"Number", "Itself", "Nobody", "stranger"}) {
		testing.expectf(t, !has_all(texts, {name}), "%q shows: %v", name, texts)
	}

	post_event(p, "agent_exit", `{"code":1}`)
	texts, shown = wait_texts(t, p, "The agent ended", "ended with the agent")
	testing.expectf(t, shown && !has_all(texts, {"running"}), "%v", texts)
	testing.expect(t, !logged(p, "render:"), "a render failed")
}


// Open cards of busy subagents stay within a tree's nodes, the box always there
@(test)
test_agent_subagents_bounded :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "look")
	for i in 1 ..= 12 {
		id := fmt.tprintf("c%d", i)
		sub_update(p, id, RUNNING_SUB)
		for k in 1 ..= 120 {
			agent_update(p, id, fmt.tprintf(
				`"sessionUpdate":"agent_message_chunk","messageId":"m%d",` +
				`"content":{{"type":"text","text":"Reply %d\n\n- one\n- two"}}`,
				k,
				k,
			))
		}
	}
	tree := wait_tree(t, p, "12 subagents running")
	if !testing.expect(t, tree != nil) do return
	cards := make([dynamic]string, context.temp_allocator)
	for n in tree.nodes {
		if strings.has_prefix(n.id, "agent") {
			append(&cards, fmt.tprintf("show%s", n.id[len("agent"):]))
		}
	}
	tree_destroy(tree)
	testing.expect_value(t, len(cards), 12)
	for card in cards do post_ui(p, 1, card, .Click, "")

	// All that fit are shown open, the newest whole
	tree = wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return node_with(tree, "input") != nil && has_text(tree, "Reply 120")
	})
	if !testing.expect(t, tree != nil, "no card opened") do return
	defer tree_destroy(tree)
	testing.expectf(t, len(tree.nodes) < TREE_MAX_NODES, "%d nodes", len(tree.nodes))
	testing.expect(t, !logged(p, "cut"), "the tree was cut")
}


// Stop holds what is queued; each message can be put back in the box, removed
// or sent, and typo ctl does the same
@(test)
test_agent_queue_held :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	prompt := start_full(t, p, "one")
	for text in ([]string{"two", "three", "four"}) {
		post_ui(p, 1, "input", .Submit, text)
	}
	post_ui(p, 1, "stop", .Click, "")
	next_acp(t, p, "session/cancel")
	end_turn(p, prompt, "cancelled")
	texts, held := wait_texts(t, p, "Stopped", "3 messages not sent yet", "Send all")
	testing.expectf(t, held, "%v", texts)

	// Edited: back in the box
	post_ui(p, 1, "queue2.edit", .Click, "")
	tree := wait_tree(t, p, "2 messages not sent yet")
	if testing.expect(t, tree != nil) {
		box := node_with(tree, "input")
		testing.expect(t, box != nil && box.value == "two", "it isn't in the box")
		tree_destroy(tree)
	}

	// Removed through typo ctl, which lists them
	control(p, 1, "queue", "remove", "3")
	listed := expect_reply(t, p)
	testing.expect(t, strings.contains(listed, `\"text\":\"four\"`), listed)
	testing.expect(t, !strings.contains(listed, "three"), listed)
	testing.expect(t, strings.contains(listed, `\"held\":1`), listed)

	// Sent
	texts, held = wait_texts(t, p, "Not sent yet")
	testing.expectf(t, held, "%v", texts)
	post_ui(p, 1, "queue4.send", .Click, "")
	sent := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(sent.text, `"text":"four"`), sent.text)
}


// A queued message sent now goes into the turn under way; an agent whose turn
// just ended asks for a prompt instead, and gets one
@(test)
test_agent_steering :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	prompt := start_full(t, p, "one")
	post_ui(p, 1, "input", .Submit, "two")
	post_ui(p, 1, "input", .Submit, "three")
	texts, queued := wait_texts(t, p, "Queued", "three")
	testing.expectf(t, queued, "%v", texts)
	post_ui(p, 1, "queue3.send", .Click, "")
	steered := next_acp(t, p, "_session/steering")
	testing.expect(t, strings.contains(steered.text, `"text":"three"`), steered.text)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"outcome":"injected"}}`, steered.id.?))
	tree := wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return node_with(tree, "queue2.send") != nil && node_with(tree, "queue3.send") == nil
	})
	testing.expect(t, tree != nil, "it is still queued")
	if tree != nil do tree_destroy(tree)

	// Too late: it is the next turn
	post_ui(p, 1, "queue2.send", .Click, "")
	steered = next_acp(t, p, "_session/steering")
	end_turn(p, prompt)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"outcome":"promptRequired"}}`, steered.id.?))
	next := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(next.text, `"text":"two"`), next.text)
}


// Stop marks the turn's calls as stopped, those from before a message steered
// into it too
@(test)
test_agent_stop_after_steering :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1",` +
		`"title":"make","kind":"execute","status":"in_progress"`)
	post_ui(p, 1, "input", .Submit, "two")
	texts, shown := wait_texts(t, p, "Queued", "make")
	testing.expectf(t, shown, "%v", texts)
	post_ui(p, 1, "queue2.send", .Click, "")
	steered := next_acp(t, p, "_session/steering")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"outcome":"injected"}}`, steered.id.?))

	post_ui(p, 1, "stop", .Click, "")
	next_acp(t, p, "session/cancel")
	texts, shown = wait_texts(t, p, "stopped")
	testing.expectf(t, shown, "%v", texts)
}


// A message copies as it was written: the agent's by the button beside it, the
// user's whole though only its start shows
@(test)
test_agent_messages_copied :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	long := strings.repeat("a line\n", 40, context.temp_allocator)
	start_full(t, p, long)
	agent_update(p, "s1", `"sessionUpdate":"agent_message_chunk",` +
		`"content":{"type":"text","text":"All **done**\n\n- one"}`)

	tree := wait_tree(t, p, "one")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)

	said, replied := false, false
	for n in tree.nodes {
		if strings.has_prefix(n.id, "said") && n.kind == .Column {
			said = n.copy == strings.trim_space(long)
		}
		if n.copies == "" do continue

		source := node_with(tree, n.copies)
		on := node_with(tree, n.shown_on)
		replied = source != nil && on != nil && source.copy == "All **done**\n\n- one"
	}
	testing.expect(t, said)
	testing.expect(t, replied)
}


// The conversation's lines are as tall as each other, their text one size,
// whatever they are for
@(test)
test_agent_lines_even :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	agent_update(p, "s1", `"sessionUpdate":"agent_thought_chunk",` +
		`"content":{"type":"text","text":"Hm"}`)
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"e","title":"Edit a.py",` +
		`"kind":"edit","status":"completed","locations":[{"path":"C:/work/a.py"}]`)
	agent_update(p, "s1", `"sessionUpdate":"notice","severity":"info","title":"Careful"`)
	tree := wait_tree(t, p, "Careful")
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)

	rows := 0
	for want in ([]string{"Hm", "Edit a.py", "Careful"}) {
		for n in tree.nodes {
			if n.kind != .Row || !holds_text(tree, n, want) {
				continue
			}

			rows += 1
			testing.expectf(t, n.height == Size{.Fixed, 28}, "%s: %v", want, n.height)
		}
	}
	testing.expect_value(t, rows, 3)
}


// Whether one of a node's children is this text, of the size of a tool's title
@(private = "file")
holds_text :: proc(tree: ^Tree, n: Node, want: string) -> bool {
	for c in tree.nodes[n.first:][:n.count] {
		if c.kind == .Text && c.text == want && c.style == .Body {
			return true
		}
	}
	return false
}


// A plan all done shows until its turn ends; a subagent done at once says so
// without a time
@(test)
test_agent_done_quietly :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	prompt := start_full(t, p, "one")
	agent_update(p, "s1", `"sessionUpdate":"plan","entries":[` +
		`{"content":"A","status":"completed"},{"content":"B","status":"completed"}]`)
	texts, shown := wait_texts(t, p, "Plan 2/2")
	testing.expectf(t, shown, "%v", texts)

	// Asked for again if a second began between the two
	quick := false
	for i in 0 ..< 3 {
		id := fmt.tprintf("quick%d", i)
		sub_update(p, id, RUNNING_SUB)
		sub_update(p, id, `"state":{"state":"idle","stopReason":"end_turn"}`)
	}
	end_turn(p, prompt)
	tree := wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return node_with(tree, "plan") == nil && node_with(tree, "status") == nil
	})
	if !testing.expect(t, tree != nil, "the plan is still there") do return
	defer tree_destroy(tree)

	for n in tree.nodes {
		quick |= n.text == "done"

		// A card's top is as tall without its Stop button
		is_card := n.kind == .Row && strings.has_prefix(n.id, "show")
		if is_card do testing.expect_value(t, n.height, Size{.Fixed, 36})

		testing.expectf(t, n.text != "done · 0s", "%s", n.text)
	}
	testing.expect(t, quick)
}


// The agent ending mid-turn holds what is queued, and a restored pane has it
// back, held: neither is sent, nor an agent started, by itself
@(test)
test_agent_queue_survives :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	saved := `{"session_id":"s9","title":"Old","queue":["later",7,""]}`
	open_agent_pane(t, p, saved)
	texts, held := wait_texts(t, p, "later", "Not sent yet", "Continue")
	testing.expectf(t, held, "%v", texts)
	post_event(p, "count", "{}")
	testing.expect_value(t, call_named(t, p, "count"), `[0]`)

	// Sent: the agent starts, loads the conversation and takes it
	post_ui(p, 1, "queue1.send", .Click, "")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, FULL))
	loading := next_acp(t, p, "session/load")
	post_ui(p, 1, "input", .Submit, "typed while it loads")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{}}`, loading.id.?))
	sent := next_acp(t, p, "session/prompt")
	testing.expect(t, strings.contains(sent.text, `"text":"later"`), sent.text)

	post_event(p, "agent_exit", `{"code":1}`)
	texts, held = wait_texts(t, p, "The agent ended", "Not sent yet", "typed while it loads")
	testing.expectf(t, held, "%v", texts)
}


@(private = "file")
CHATS :: `"sessions":[{"sessionId":"s1","cwd":"c:/proj/","title":"This one",` +
	`"updatedAt":"2020-01-03T10:00:00Z"},{"sessionId":"c2","cwd":"C:\\proj",` +
	`"title":"Older chat","updatedAt":"2020-01-02T10:00:00Z"},` +
	`{"sessionId":"c3","cwd":"C:\\other","title":"Elsewhere"},{"sessionId":9},4]`


// The recent chats: the agent's, this project's only, the one shown checked,
// as many as the setting says; choosing one asks first while the agent works
// and keeps what is queued. Nothing is ever deleted
@(test)
test_agent_history :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	post_ui(p, 1, "input", .Submit, "queued")
	post_ui(p, 1, "history", .Click, "")
	listing := next_acp(t, p, "session/list")
	testing.expect_value(t, listing.params["cwd"].(json.String) or_else "", `C:\proj`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{%s,"nextCursor":"n"}}`, listing.id.?, CHATS))
	listing = next_acp(t, p, "session/list")
	testing.expect_value(t, listing.params["cursor"].(json.String) or_else "", "n")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"sessions":[{{"sessionId":"c4"}}]}}`,
		listing.id.?))

	tree := wait_fit(t, p, has_chats)
	if !testing.expect(t, tree != nil, "no chats are listed") do return
	chats := node_with(tree, "chat_filter").options
	testing.expect_value(t, len(chats), 3)
	testing.expect_value(t, chats[0].label, "This one")
	testing.expect(t, chats[0].checked && !chats[1].checked)
	testing.expect_value(t, chats[1].value, "c2")
	testing.expect_value(t, chats[2].label, "Untitled chat")
	tree_destroy(tree)

	// Only what the settings let in, and the one shown
	post_event(p, "settings", `{"history_count":1}`)
	post_ui(p, 1, "history", .Click, "")
	post_ui(p, 1, "history", .Click, "")
	listing = next_acp(t, p, "session/list")
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{%s}}`, listing.id.?, CHATS))
	tree = wait_fit(t, p, has_chats)
	if testing.expect(t, tree != nil) {
		testing.expect_value(t, len(node_with(tree, "chat_filter").options), 1)
		tree_destroy(tree)
	}

	// The agent works: it asks, and Stay changes nothing
	post_ui(p, 1, "chat_filter", .Submit, "c2")
	texts, asked := wait_texts(t, p, "Stop and open “Older chat”?")
	testing.expectf(t, asked, "%v", texts)
	post_ui(p, 1, "stay", .Click, "")
	post_ui(p, 1, "history", .Click, "")
	next_acp(t, p, "session/list")
	tree = wait_fit(t, p, has_chats)
	if tree != nil do tree_destroy(tree)
	post_ui(p, 1, "chat_filter", .Submit, "c2")
	texts, asked = wait_texts(t, p, "Stop and open “Older chat”?")
	testing.expectf(t, asked, "%v", texts)
	post_ui(p, 1, "leave", .Click, "")
	next_acp(t, p, "session/cancel")
	next_acp(t, p, "session/close")
	loading := next_acp(t, p, "session/load")
	testing.expect_value(t, loading.params["sessionId"].(json.String) or_else "", "c2")

	// Its replay shows, and the queued message waits for the user
	agent_update(p, "c2", `"sessionUpdate":"user_message_chunk",` +
		`"content":{"type":"text","text":"an old question"}`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{}}`, loading.id.?))
	texts, asked = wait_texts(t, p, "an old question", "Conversation loaded", "queued",
		"Not sent yet")
	testing.expectf(t, asked, "%v", texts)
}


@(private = "file")
has_chats :: proc(tree: ^Tree) -> bool {
	filter := node_with(tree, "chat_filter")
	return filter != nil && len(filter.options) > 0
}


// Listing the chats starts the agent when it doesn't run, without a session
@(test)
test_agent_history_starts_agent :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	open_agent_pane(t, p, `{"session_id":"s9","title":"Old"}`)
	post_ui(p, 1, "history", .Click, "")
	init := next_acp(t, p, "initialize")
	agent_says(p, fmt.tprintf(`"id":%d,"result":%s`, init.id.?, FULL))
	next_acp(t, p, "session/list")
	control(p, 1, "status")
	status := expect_reply(t, p)
	testing.expect(t, strings.contains(status, `\"state\":\"idle\"`), status)

	// The restored conversation still goes on when asked to
	post_ui(p, 1, "continue", .Click, "")
	loading := next_acp(t, p, "session/load")
	testing.expect_value(t, loading.params["sessionId"].(json.String) or_else "", "s9")
}


// The ring's tooltip: the windows a usage update names, then all of them from
// /usage, asked in a session of its own that nothing keeps, at most once in
// a while; the conversation shows none of it
@(test)
test_agent_limits :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	agent_update(p, "s1", `"sessionUpdate":"available_commands_update",` +
		`"availableCommands":[{"name":"usage","description":"Show usage"}]`)
	agent_update(p, "s1", `"sessionUpdate":"usage_update","used":1000,"size":200000,` +
		`"_meta":{"_claude/rateLimit":{"rateLimitType":"five_hour","unifiedWindows":{` +
		`"five_hour":{"utilization":0.42,"resetsAt":4102444800},` +
		`"seven_day":{"utilization":"lots"},"new_window":{"utilization":0.9}}}}`)
	texts, shown := wait_texts(t, p, "5-hour limit", "42% used", "Resets Jan 1")
	if !shown {
		// 2100-01-01 00:00 UTC is December 31 west of it
		texts, shown = wait_texts(t, p, "5-hour limit", "42% used", "Resets Dec 31")
	}
	testing.expectf(t, shown && !has_all(texts, {"Weekly"}), "%v", texts)

	post_ui(p, 1, "ring", .Show, "")
	hidden := next_acp(t, p, "session/new")
	testing.expect(t, strings.contains(hidden.text, `"persistSession":false`), hidden.text)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"sessionId":"h1"}}`, hidden.id.?))
	asked := next_acp(t, p, "session/prompt")
	testing.expect_value(t, asked.params["sessionId"].(json.String) or_else "", "h1")
	testing.expect(t, strings.contains(asked.text, `"text":"/usage"`), asked.text)
	agent_update(p, "h1", `"sessionUpdate":"agent_message_chunk","content":{"type":"text",` +
		`"text":"**5-hour limit** — **43%** · Resets soon\n\n` +
		`**Weekly · all models** — **11%** · Resets later\n` +
		`**Weekly · Fable** — **7%**\n**Tip** — **99%**"}`)
	agent_says(p, fmt.tprintf(`"id":%d,"result":{{"stopReason":"end_turn"}}`, asked.id.?))
	closed := next_acp(t, p, "session/close")
	testing.expect_value(t, closed.params["sessionId"].(json.String) or_else "", "h1")

	texts, shown = wait_texts(t, p, "43% used", "Weekly limit", "11% used", "Weekly · Fable")
	testing.expectf(t, shown, "%v", texts)
	testing.expectf(t, !has_all(texts, {"all models"}), "/usage's answer shows: %v", texts)
	testing.expectf(t, !has_all(texts, {"99%"}), "a line that is no limit shows: %v", texts)

	// Not asked again so soon: the next message is the next request
	post_ui(p, 1, "ring", .Show, "")
	post_ui(p, 1, "stop", .Click, "")
	next_acp(t, p, "session/cancel")
}


// The agent's questions: a form whose answers are the user's to send or skip
// (decisions); one typo can't show whole is refused
@(test)
test_agent_forms :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	refused := []string {
		`"mode":"url","url":"https://example.com"`,
		`"mode":"form","requestedSchema":{"properties":{"a":5}}`,
		`"mode":"form","requestedSchema":{"properties":{"a":{"type":"object"}}}`,
	}
	for params, i in refused {
		agent_says(p, fmt.tprintf(
			`"id":%d,"method":"elicitation/create","params":{{"sessionId":"s1",%s}}`,
			50 + i,
			params,
		))
		no := next_acp(t, p, "")
		testing.expect_value(t, no.id.? or_else -1, i64(50 + i))
		testing.expect_value(t, no.error["code"].(json.Float) or_else 0, -32602)
	}

	agent_says(p, `"id":60,"method":"elicitation/create","params":{"sessionId":"s1",` +
		`"mode":"form","message":"How?","requestedSchema":{"type":"object","properties":{` +
		`"question_0":{"type":"string","title":"Quoting","oneOf":[{"const":"sh","title":"Shell"},` +
		`{"const":"csv","title":"CSV"}]},"question_0_custom":{"type":"string"},` +
		`"question_1":{"type":"array","title":"Also","items":{"enum":["docs","help"]}},` +
		`"question_2":{"type":"integer","title":"Count"}},"required":["question_2"]}}`)
	tree := wait_tree(t, p, "The agent has a question")
	if !testing.expect(t, tree != nil) do return
	testing.expect(t, has_all(tree_texts(tree), {"How?", "Quoting", "Shell", "CSV", "docs"}))
	testing.expect(t, tree.asks, "a question doesn't ask the user")
	form := ""
	for n in tree.nodes {
		if n.kind == .Button && n.text == "Submit" {
			testing.expect(t, .Decision in n.flags)
			form = strings.clone(strings.trim_suffix(n.id, ".submit"), context.temp_allocator)
		}
	}
	tree_destroy(tree)
	control(p, 1, "status")
	status := expect_reply(t, p)
	testing.expect(t, strings.contains(status, `\"state\":\"question\"`), status)

	// Its required number first: missing, then not whole
	part :: proc(form, what: string) -> string {
		return fmt.tprintf("%s%s", form, what)
	}
	post_ui(p, 1, part(form, ".1.2"), .Click, "")
	post_ui(p, 1, part(form, ".3.1"), .Click, "")
	post_ui(p, 1, part(form, ".submit"), .Click, "")
	texts, asked := wait_texts(t, p, "Count needs an answer")
	testing.expectf(t, asked, "%v", texts)
	post_ui(p, 1, part(form, ".4"), .Change, "1.5")
	post_ui(p, 1, part(form, ".submit"), .Click, "")
	texts, asked = wait_texts(t, p, "Count takes a number")
	testing.expectf(t, asked, "%v", texts)

	post_ui(p, 1, part(form, ".4"), .Change, "3")
	post_ui(p, 1, part(form, ".submit"), .Click, "")
	sent := next_acp(t, p, "")
	testing.expect_value(t, sent.result["action"].(json.String) or_else "", "accept")
	content := sent.result["content"].(json.Object) or_else nil
	testing.expect_value(t, content["question_0"].(json.String) or_else "", "csv")
	testing.expect_value(t, content["question_2"].(json.Float) or_else 0, 3)
	testing.expect(t, strings.contains(sent.text, `"question_1":["docs"]`), sent.text)
	testing.expect(t, "question_0_custom" not_in content)
}


// Finished reads and searches in a row show as one line, which opens to them;
// notices and the agent making room show as lines, wrong ones left harmless
@(test)
test_agent_runs_and_notices :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	start_full(t, p, "one")
	for i in 1 ..= 4 {
		agent_update(p, "s1", fmt.tprintf(
			`"sessionUpdate":"tool_call","toolCallId":"r%d","title":"Look %d",` +
			`"kind":%q,"status":"completed"`,
			i,
			i,
			i < 4 ? "read" : "search",
		))
	}
	agent_update(p, "s1", `"sessionUpdate":"notice","severity":"warning","title":"Low on room"`)
	agent_update(p, "s1", `"sessionUpdate":"notice","severity":{},"title":[],"description":4`)
	agent_update(p, "s1", `"sessionUpdate":"compaction_update","compactionId":"k",` +
		`"status":"in_progress"`)
	agent_update(p, "s1", `"sessionUpdate":"compaction_update","compactionId":"k",` +
		`"status":"completed"`)
	summed := "Earlier conversation summed up"
	texts, shown := wait_texts(t, p, "Read 3 files, searched once", "Low on room", summed)
	testing.expectf(t, shown, "%v", texts)
	testing.expectf(t, !has_all(texts, {"Look 2"}), "the calls show too: %v", texts)
	testing.expectf(t, !has_all(texts, {"Making room"}), "%v", texts)

	post_ui(p, 1, "run2", .Click, "")
	texts, shown = wait_texts(t, p, "Look 1", "Look 4")
	testing.expectf(t, shown, "%v", texts)
	testing.expect(t, !logged(p, "render:"), "a render failed")
}
