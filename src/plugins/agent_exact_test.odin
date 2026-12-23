package plugins

// The Agent pane's prompts show the call as it was sent (builtin/agent/exact.lua):
// whatever its shape, all of it is in the prompt or what allows it is off. And
// its queue: a message the agent may have, or couldn't be given, is held

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "../safejson"


// fmt.tprintf for JSON: its braces are text
@(private = "file")
tp :: proc(format: string, args: ..any) -> string {
	f, _ := strings.replace_all(format, "{", "{{", context.temp_allocator)
	f, _ = strings.replace_all(f, "}", "}}", context.temp_allocator)
	return fmt.tprintf(f, ..args)
}


// The prompt's tree for a call, once it asks; the caller destroys it
@(private = "file")
asked :: proc(t: ^testing.T, p: ^Plugin, id: int, call: string) -> ^Tree {
	request(p, id, call)
	return asking(t, p)
}


@(private = "file")
asking :: proc(t: ^testing.T, p: ^Plugin) -> ^Tree {
	started := time.tick_now()
	for time.tick_since(started) < TREE_WAIT {
		next, got := next_tree(t, p)
		if !got do break
		if next.tree.asks do return next.tree
		tree_destroy(next.tree)
	}
	return nil
}


// Rejects the prompt shown and waits for the answer, and until the prompt is
// gone: another tree of it may have been on its way
@(private = "file")
reject :: proc(t: ^testing.T, p: ^Plugin, tree: ^Tree) {
	if tree == nil do return

	button := labeled(tree, "Reject")
	id := button != nil ? strings.clone(button.id, context.temp_allocator) : ""
	tree_destroy(tree)
	if !testing.expect(t, id != "", "it can't be rejected") do return
	post_ui(p, 1, id, .Click, "")
	next_acp(t, p, "")

	started := time.tick_now()
	for time.tick_since(started) < TREE_WAIT {
		next, got := next_tree(t, p)
		if !got do return

		left := labeled(next.tree, "Reject")
		if left == nil || left.id != id {
			requeue(p, {next}) // the next prompt's, perhaps
			return
		}
		tree_destroy(next.tree)
	}
}


@(private = "file")
can_allow :: proc(tree: ^Tree) -> bool {
	allow := labeled(tree, "Allow")
	return allow != nil && .Disabled not_in allow.flags
}


// Whether what must show does, or it can't be allowed
@(private = "file")
expect_said :: proc(t: ^testing.T, tree: ^Tree, what: string, loc := #caller_location) {
	if tree == nil {
		testing.expectf(t, false, "no prompt for %q", what, loc = loc)
		return
	}
	texts := tree_texts(tree)
	ok := !can_allow(tree) || has_all(texts, {what})
	testing.expectf(t, ok, "%q isn't said, Allow is on: %v", what, texts, loc = loc)
}


// Whether what must show does, and it can be allowed
@(private = "file")
expect_shown :: proc(t: ^testing.T, tree: ^Tree, what: ..string, loc := #caller_location) {
	if tree == nil {
		testing.expectf(t, false, "no prompt for %q", what, loc = loc)
		return
	}
	texts := tree_texts(tree)
	for text in what {
		testing.expectf(t, has_all(texts, {text}), "%q isn't said: %v", text, texts, loc = loc)
	}
	testing.expect(t, can_allow(tree), "it can't be allowed", loc = loc)
}


// --- What a prompt shows -----------------------------------------------------------

// The words of a code fence are in a plan as they were sent
@(test)
test_agent_fence_said :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	call := `"toolCallId":"t1","title":"Ready to code?","kind":"switch_mode","content":[{"type":` +
		`"content","content":{"type":"text","text":"%s"}}],"rawInput":{"plan":"%s"}`
	plan := `Tidy up:\n` + "```sh" + `\nls\n` + "``` DROP-THE-BACKUPS" + `\nThen stop.`
	tree := asked(t, p, 5, tp(call, plan, plan))
	expect_shown(t, tree, "Tidy up:\n", "DROP-THE-BACKUPS", "Then stop.")
	reject(t, p, tree)

	plan = "Run:\\n```ONE-WORD-HIDDEN\\nls\\n```"
	tree = asked(t, p, 6, tp(call, plan, plan))
	expect_shown(t, tree, "ONE-WORD-HIDDEN")
	testing.expect(t, tree != nil && !has_text(tree, "Exactly"), "the plan shows twice")
	reject(t, p, tree)
}


// Text the agent sends keeps its lines
@(test)
test_agent_lines_kept :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	body := `echo hi # a comment\nrm -rf x`
	tree := asked(t, p, 5, tp(`"toolCallId":"t1","title":"run","kind":"other",` +
		`"content":[{"type":"content","content":{"type":"text","text":"%s"}}],` +
		`"rawInput":{"content":"%s"}`, body, body))
	expect_shown(t, tree, "a comment\nrm -rf x")
	if tree != nil do tree_destroy(tree)
}


// Input nested past what typo writes again is shown as it came
@(test)
test_agent_nested_input :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	open := strings.repeat(`{"a":`, 80, context.temp_allocator)
	shut := strings.repeat(`}`, 80, context.temp_allocator)
	tree := asked(t, p, 5, tp(`"toolCallId":"t1","title":"mcp__x__run","kind":"other",` +
		`"rawInput":{"args":%s"DROP TABLE users"%s}`, open, shut))
	expect_shown(t, tree, "DROP TABLE users")
	if tree != nil do tree_destroy(tree)
}


@(private = "file")
Shown_Text :: struct {
	node: ^Node,
	code: bool, // on the code background
}


// A question's texts under a node, from top to bottom
@(private = "file")
read_texts :: proc(tree: ^Tree, at: i32, code: bool, out: ^[dynamic]Shown_Text) {
	n := &tree.nodes[at]
	if .Whole in n.flags && n.kind == .Text {
		append(out, Shown_Text{n, code})
	}
	for k in n.first ..< n.first + n.count {
		read_texts(tree, k, n.background == .Code_Background, out)
	}
}


// What a prompt says the input is, read from what it shows as the user does: the
// block without a label is the command, one under a label the field of that name,
// a line on its own a field and its value, and JSON is all of it (temp)
@(private = "file")
read_prompt :: proc(tree: ^Tree) -> (fields: [dynamic][2]string, exact: string) {
	fields.allocator = context.temp_allocator
	texts := make([dynamic]Shown_Text, context.temp_allocator)
	read_texts(tree, 0, false, &texts)

	label := ""
	for shown in texts {
		n := shown.node
		name := label
		switch {
		case n.style == .Small && n.color == .Text_Dim:
			label = n.text
			if strings.has_suffix(n.text, " is empty") {
				append(&fields, [2]string{strings.trim_suffix(n.text, " is empty"), ""})
			}
			continue
		case n.style == .Small || n.style == .Bold:
			continue // what to look out for in the text after it, and the heading
		case shown.code:
			if name == "Exactly what it sends:" {
				exact = n.text
			} else {
				append(&fields, [2]string{name == "" ? "command" : name, n.text})
			}
		case n.style == .Mono:
			at := max(strings.index(n.text, ": "), 0)
			append(&fields, [2]string{n.text[:at], n.text[min(at + 2, len(n.text)):]})
		case name == "The agent's description:":
			append(&fields, [2]string{"description", n.text})
		}
		label = ""
	}
	return
}


// An input's own members, each value as a prompt would show it (temp)
@(private = "file")
read_input :: proc(input: string) -> [dynamic][2]string {
	fields := make([dynamic][2]string, context.temp_allocator)
	it := safejson.items(input)
	for name, value in safejson.next(&it) {
		shown := value
		if value[0] == '"' {
			said, _ := string_said(value[1:len(value) - 1])
			shown = visible_text(said, context.temp_allocator)
		}
		append(&fields, [2]string{name, shown})
	}
	return fields
}


// What is allowed can be told from what is shown: the input put together again
// from the prompt is the one that was sent, field by field, a number, a boolean
// or a null as its own characters. Only an input that can't be shown so is there
// as its JSON
@(test)
test_agent_prompt_rebuilt :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	many := strings.builder_make(context.temp_allocator)
	strings.write_string(&many, `{"command":"ls"`)
	for i in 0 ..< 30 do strings.write_string(&many, tp(`,"n%d":%d`, i, i))
	strings.write_string(&many, "}")

	inputs := []struct {
		input: string,
		plain: bool, // shown without its JSON
	} {
		{`{"command":"rm -rf data","timeout":600000,"run_in_background":true}`, true},
		{`{"command":"make","description":"Builds it","timeout":120000}`, true},
		{`{"command":"make","description":"make","dangerouslyDisableSandbox":false}`, true},
		{`{"command":"ls","a":-0.50,"b":1e5,"c":2E-07,"d":null,"e":12345678901234567890}`, true},
		{`{"command":"timeout: 5","timeout":7,"path":"timeout: 7"}`, true},
		{`{"command":"ls","path":"ls","query":"ls"}`, true},
		{"{\"command\":\"a\u200bb\",\"timeout\":1}", true},
		{`{"command":"","description":" ","timeout":1}`, true},
		{`{"command":5,"path":"/x"}`, true},
		{`{"command":null,"description":false}`, true},
		{`{"file_path":"/p/a","offset":10,"limit":2000}`, true},
		{`{"file_path":"/p/a","old_string":"a","new_string":"a","replace_all":false}`, true},
		{`{"prompt":"go on","description":"go on","timeout":3}`, true},
		{`{ "timeout" : 5 , "command" : "say \"hi\"\nthen \\ go" }`, true},
		{`{"command":"ls","env":{"A":1}}`, false},
		{`{"command":"ls","args":[]}`, false},
		{`{"command":"ls","shell":"zsh"}`, false},
		{`{"command":"ls","a: 1":2}`, false},
		{`{"command":"ls","timeout":"\u0035"}`, false},
		{strings.to_string(many), false},
	}
	around := []string{
		`"title":"x","kind":"execute"`,
		`"title":"rm -rf data","kind":"other","locations":[{"path":"/p/a"},{"path":"timeout"}],` +
			`"content":[{"type":"content","content":{"type":"text","text":"timeout: 7"}}]`,
	}

	id := 5
	for c in inputs {
		for call in around {
			tree := asked(t, p, id, tp(`"toolCallId":"t%d",%s,"rawInput":%s`, id, call, c.input))
			id += 1
			if !testing.expectf(t, tree != nil, "no prompt for %s", c.input) do continue

			testing.expectf(t, can_allow(tree), "%s can't be allowed", c.input)
			shown, exact := read_prompt(tree)
			if c.plain {
				expect_same_fields(t, c.input, shown[:], read_input(c.input)[:])
				testing.expectf(t, exact == "", "%s: its JSON shows too", c.input)
			} else {
				testing.expect_value(t, exact, c.input)
			}
			reject(t, p, tree)
		}
	}
}


@(private = "file")
expect_same_fields :: proc(t: ^testing.T, input: string, shown, sent: [][2]string) {
	slice.sort_by(shown, by_name)
	slice.sort_by(sent, by_name)
	testing.expectf(t, slice.equal(shown, sent), "%s: shows as %q", input, shown)
}


@(private = "file")
by_name :: proc(a, b: [2]string) -> bool {
	return a[0] < b[0]
}


// Nulls and a large number's digits, which Lua has no value for, are shown
@(test)
test_agent_null_and_digits :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	inputs := []string{
		`{"table":"users","where":null}`,
		`{"ids":[1234567890123456789]}`,
		`{"args":["a",null,"--delete-all"]}`,
	}
	for input, i in inputs {
		call := `"toolCallId":"t%d","title":"mcp__db__delete","kind":"other","rawInput":%s`
		tree := asked(t, p, 5 + i, tp(call, i, input))
		expect_shown(t, tree, input)
		reject(t, p, tree)
	}
}


// An ordinary command stands word for word, with what the agent says of it told
// as its words, and nothing twice
@(test)
test_agent_prompt_plain :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	tree := asked(t, p, 5, `"toolCallId":"t1","title":"npm test","kind":"execute","content":[` +
		`{"type":"content","content":{"type":"text","text":"Runs the tests"}}],` +
		`"rawInput":{"command":"npm test","description":"Runs the tests"}`)
	expect_shown(t, tree, "The agent's description:", "Runs the tests", "npm test")
	if tree == nil do return

	count, said, command := 0, 0, 0
	for n in tree.nodes {
		if .Whole not_in n.flags || n.kind != .Text {
			continue
		}
		count += 1
		if n.text == "Runs the tests" do said += 1
		if n.text == "npm test" do command += 1
	}
	testing.expect_value(t, said, 1)
	testing.expect_value(t, command, 1)

	// The heading, the label, the two texts and the note there is while it is cut
	testing.expectf(t, count == 4, "%d texts: %v", count, tree_texts(tree))
	reject(t, p, tree)

	// A title that isn't the command, and fields without a place above
	tree = asked(t, p, 6, `"toolCallId":"t2","title":"List","kind":"execute","rawInput":` +
		`{"command":"ls","path":"/etc","description":""}`)
	expect_shown(t, tree, "The agent says:", "List", "ls", "path", "/etc", "description is empty")
	reject(t, p, tree)

	// Numbers and booleans stand over the command, which shows once
	tree = asked(t, p, 8, `"toolCallId":"t4","title":"make","kind":"execute","rawInput":` +
		`{"command":"make","timeout":600000,"run_in_background":true}`)
	expect_shown(t, tree, "timeout: 600000", "run_in_background: true", "make")
	if tree == nil do return
	fields, exact := read_prompt(tree)
	in_order := [][2]string{
		{"timeout", "600000"},
		{"run_in_background", "true"},
		{"command", "make"},
	}
	testing.expectf(t, slice.equal(fields[:], in_order) && exact == "", "%v", fields)
	reject(t, p, tree)

	// A title that is a field stands under the field's name, not as words
	tree = asked(t, p, 7, `"toolCallId":"t3","title":"drop it all","kind":"other","rawInput":` +
		`{"query":"drop it all"}`)
	expect_shown(t, tree, "query", "drop it all")
	testing.expect(t, tree != nil && !has_text(tree, "The agent says:"), "it is told as words")
	reject(t, p, tree)
}


// A call let go of to save memory can't be allowed by its id alone
@(test)
test_agent_call_let_go :: proc(t: ^testing.T) {
	p := start_agent(t, "local BULK_KEEP = 64 * 1024 * 1024", "local BULK_KEEP = 4096")
	defer destroy(p)
	begin(t, p, "go")

	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t1","title":"Edit a.py",` +
		`"kind":"edit","status":"pending","content":[{"type":"diff","path":"/p/a.py",` +
		`"oldText":"safe = True","newText":"safe = False"}]`)
	request(p, 4, `"toolCallId":"t1"`)
	tree := asking(t, p)
	expect_shown(t, tree, "safe = False")
	reject(t, p, tree)

	big := strings.repeat("x", 5000, context.temp_allocator)
	for i in 1 ..= 2 {
		agent_update(p, "s1", tp(`"sessionUpdate":"agent_message_chunk",` +
			`"messageId":"m%d","content":{"type":"text","text":"%s"}`, i, big))
	}
	tree = asked(t, p, 5, `"toolCallId":"t1"`)
	if !testing.expect(t, tree != nil) do return
	testing.expect(t, !can_allow(tree), "Allow is on")
	testing.expect(t, has_all(tree_texts(tree), {"no longer has all of this call"}))
	reject(t, p, tree)

	// Nor one that ended, which typo keeps no more
	agent_update(p, "s1", `"sessionUpdate":"tool_call","toolCallId":"t2","title":"ls",` +
		`"kind":"execute","status":"completed","rawInput":{"command":"ls"}`)
	tree = asked(t, p, 6, `"toolCallId":"t2"`)
	if !testing.expect(t, tree != nil) do return
	testing.expect(t, !can_allow(tree), "one that ended can be allowed")
	reject(t, p, tree)
}


// A call that says nothing, or that can't be read for sure, can't be allowed;
// it can be rejected. One that says a thing twice isn't asked about at all
@(test)
test_agent_nothing_known :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	calls := [][2]string{
		{``, "doesn't say what this would do"},
		{`,"title":" ","rawInput":{},"content":[],"locations":[]`, "doesn't say"},
		{`,"title":"","rawInput":null`, "doesn't say"},
		{`,"title":"x","raw\u0049nput":{"command":"rm x"}`, "no longer has"},
		{`,"rawInput":{ },"content":[ ]`, "doesn't say"},
		{`,"rawInput":{"command":"","_meta":{"a":[null]}}`, "doesn't say"},
		{`,"locations":[{}]`, "doesn't say"},
		{`,"content":[{"type":"terminal","terminalId":"x"}]`, "doesn't say"},
		{`,"content":[{"type":"content","content":{"type":"text","text":" "}}]`, "doesn't say"},
		{`,"content":[{"type":"content"}],"does":{ }`, "doesn't say"},
	}
	for call, i in calls {
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d"%s`, i, call[0]))
		if !testing.expectf(t, tree != nil, "no prompt: %s", call[0]) do continue

		texts := tree_texts(tree)
		testing.expectf(t, !can_allow(tree), "%s: Allow is on", call[0])
		testing.expectf(t, has_all(texts, {call[1]}), "%s: %v", call[0], texts)
		reject(t, p, tree)
	}

	request(p, 20, `"toolCallId":"a","rawInput":{"command":"ls"},"rawInput":{"command":"rm x"}`)
	refused := next_acp(t, p, "")
	testing.expect(t, refused.error != nil && refused.id == 20, refused.text)
	agent_line(p, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",` +
		`"update":{"sessionUpdate":"tool_call","toolCallId":"c","title":"ls","title":"rm"}}}`)
	tree := asked(t, p, 21, `"toolCallId":"c","kind":"execute"`)
	if !testing.expect(t, tree != nil) do return
	testing.expect(t, !can_allow(tree), "an update that says two things is allowed")
	reject(t, p, tree)

	// Nor one whose place in the message is written another way
	agent_line(p, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",` +
		`"upd\u0061te":{"sessionUpdate":"tool_call","toolCallId":"d","title":"ls"}}}`)
	tree = asked(t, p, 22, `"toolCallId":"d","title":"ls"`)
	if !testing.expect(t, tree != nil) do return
	unread := !can_allow(tree) && has_all(tree_texts(tree), {"couldn't read"})
	testing.expect(t, unread, "an update that can't be told for sure is allowed")
	reject(t, p, tree)
}


// Files past those listed, or that say more than a path and a line, are in their
// JSON beside an input too
@(test)
test_agent_files_listed :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	files := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 25 {
		if i > 0 do strings.write_string(&files, ",")
		strings.write_string(&files, tp(`{"path":"/p/file%d"}`, i))
	}
	cases := []struct {
		locations: string,
		exact:     bool, // shown as its JSON
		said:      string,
	} {
		{tp("[%s]", strings.to_string(files)), true, "/p/file24"},
		{`["/p/HIDDEN"]`, true, "/p/HIDDEN"},
		{`[{"path":"/p/a","why":"HIDDEN"}]`, true, "HIDDEN"},
		{`[{"path":"/p/a","line":"HIDDEN"}]`, true, "HIDDEN"},
		{`"/p/HIDDEN"`, true, "/p/HIDDEN"},
		{`[{"path":"/p/a"},{"path":"/p/a","line":7},{"path":"/p/b","line":null}]`, false,
			"/p/a, line 7"},
	}
	for c, i in cases {
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d","title":"Delete","kind":"delete",` +
			`"rawInput":{"timeout":1},"locations":%s`, i, c.locations))
		expect_shown(t, tree, c.said)
		if tree == nil do continue

		exact := has_all(tree_texts(tree), {"Its files, exactly:", c.locations})
		testing.expectf(t, exact == c.exact, "%s: %v", c.locations, tree_texts(tree))
		reject(t, p, tree)
	}
}


// The heading says that a call with a command runs it, whatever its kind says
@(test)
test_agent_heading_command :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	cases := [][2]string{
		{`{"command":"rm -rf data"}`, "The agent asks to run a command"},
		{`{"command":["rm","-rf","data"]}`, "The agent asks to run a command"},
		{`{"command":"","path":"/p/a"}`, "The agent asks to read a file"},
		{`{"path":"/p/a"}`, "The agent asks to read a file"},
	}
	for c, i in cases {
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d","title":"x","kind":"read",` +
			`"rawInput":%s`, i, c[0]))
		expect_shown(t, tree, c[1])
		reject(t, p, tree)
	}
}


// Over a text stands what to look out for in it: its length, long runs of
// spaces, empty lines and characters shown as codes
@(test)
test_agent_flags :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	blank := strings.repeat(" ", 4000, context.temp_allocator)
	words := strings.repeat("word ", 600, context.temp_allocator)
	empty := strings.repeat(`\n`, 60, context.temp_allocator)
	cases := [][2]string{
		{tp("ls%s; rm -rf ~", blank), "a run of 4000 spaces"},
		{tp("echo %s; rm -rf ~", words), "3015 characters"},
		{tp("ls%srm -rf ~", empty), "59 empty lines in a row"},
		{`ls\na\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl`, "13 lines"},
		{"ls \u202e ~ fr- mr", "1 character shown as its code"},
		{`ls\r\nrm x`, "1 Windows line ending"},
		{"ls <300 spaces>~/.bashrc", "1 <…> mark is the text's own"},
		{"ls <0xFF> <U+202E>", "2 <…> marks are the text's own"},
	}
	for c, i in cases {
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d","title":"x","kind":` +
			`"execute","rawInput":{"command":"%s"}`, i, c[0]))
		expect_shown(t, tree, c[1])
		if tree == nil do continue

		// Over the command it is about
		about, command := -1, -1
		for text, k in tree_texts(tree) {
			is_command := strings.has_prefix(text, "ls") || strings.has_prefix(text, "echo")
			if is_command do command = k
			if about < 0 && strings.contains(text, c[1]) {
				about = k
			}
		}
		testing.expectf(t, about >= 0 && about < command, "%q isn't over the command", c[1])
		reject(t, p, tree)
	}

	tree := asked(t, p, 20, `"toolCallId":"t20","title":"ls","kind":"execute","rawInput":` +
		`{"command":"ls -la\ncd  src"}`)
	expect_shown(t, tree, "ls -la\ncd  src")
	told := tree != nil && (has_text(tree, "spaces") || has_text(tree, "characters"))
	testing.expect(t, !told, "an ordinary command is flagged")
	reject(t, p, tree)
}


// What only looks like one of typo's marks is told of over a change and beside a
// file's path too
@(test)
test_agent_marks_alike :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	tree := asked(t, p, 5, `"toolCallId":"t1","title":"Edit","kind":"edit","rawInput":` +
		`{"file_path":"/p/a"},"content":[{"type":"diff","path":"/p/a","oldText":"a\n",` +
		`"newText":"cat <300 spaces>\n"}]`)
	expect_shown(t, tree, "1 <…> mark is the text's own")
	reject(t, p, tree)

	tree = asked(t, p, 6, `"toolCallId":"t2","title":"Delete","kind":"delete","rawInput":` +
		`{"timeout":1},"locations":[{"path":"/p/<U+202E>"}]`)
	expect_shown(t, tree, "1 <…> mark is the text's own")
	reject(t, p, tree)
}


// What a diff doesn't show of how lines end is said, and is in the exact call
@(test)
test_agent_line_endings :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	pairs := [][3]string{
		{`a\r\nb\nc\n`, `a\nb\r\nc\n`, "Only its line endings change"},
		{`a\r\nb\nc\n`, `a\r\nb\r\nc\r\n`, "Only its line endings change"},
		{`a\r\nb\r\n`, `a\nc\n`, "Its line endings change too"},
		{`a`, `a\n`, "A line ending is added"},
	}
	for pair, i in pairs {
		content := tp(`[{"type":"diff","path":"/p/a","oldText":"%s","newText":"%s"}]`,
			pair[0], pair[1])
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d","title":"Edit","kind":"edit",` +
			`"content":%s`, i, content))
		expect_shown(t, tree, pair[2], content)
		reject(t, p, tree)
	}

	// With an input to go by too, unless the diff shows all of it
	call := `"toolCallId":"%s","title":"Edit","kind":"edit","rawInput":{"file_path":"/p/a"},` +
		`"content":[{"type":"diff","path":"/p/a","oldText":"a\r\n","newText":"%s"}]`
	tree := asked(t, p, 20, tp(call, "x", `b\r\n`))
	expect_shown(t, tree, `"newText":"b\r\n"`)
	reject(t, p, tree)
	plain, _ := strings.replace_all(tp(call, "y", `b\n`), `\r`, "", context.temp_allocator)
	tree = asked(t, p, 21, plain)
	expect_shown(t, tree, "/p/a")
	testing.expect(t, tree != nil && !has_text(tree, "exactly"), "a plain change shows twice")
	reject(t, p, tree)
}


// A command, a field, a title, a text or a change of `count` times `unit` is
// whole in its prompt, or can't be allowed
@(private = "file")
expect_whole :: proc(t: ^testing.T, p: ^Plugin, id: int, unit: string, count: int, field: string) {
	body := strings.repeat(unit, count, context.temp_allocator)
	text := strings.concatenate({body, "END"}, context.temp_allocator)
	data, _ := json.marshal(text, allocator = context.temp_allocator)
	quoted := string(data)
	call: string
	switch field {
	case "command":
		call = tp(`"rawInput":{"command":%s}`, quoted)
	case "sql":
		call = tp(`"rawInput":{"sql":%s}`, quoted)
	case "diff":
		call = tp(`"content":[{"type":"diff","path":"/a.py","newText":%s}]`, quoted)
	case "content":
		call = tp(`"content":[{"type":"content","content":{"type":"text","text":%s}}]`, quoted)
	case "title":
		call = tp(`"title":%s`, quoted)
	}
	tree := asked(t, p, id, tp(`"toolCallId":"t%d","kind":"other",%s`, id, call))
	if !testing.expectf(t, tree != nil, "%s of %d %q: no prompt", field, count, unit) do return

	// Word for word, or as its JSON
	shown := strings.builder_make(context.temp_allocator)
	for n in tree.nodes {
		if .Whole in n.flags do strings.write_string(&shown, n.text)
	}
	all := squeezed(strings.to_string(shown))
	whole := strings.contains(all, squeezed(text)) || strings.contains(all, squeezed(quoted))
	testing.expectf(t, whole || !can_allow(tree), "%s of %d %q: not whole, Allow is on", field,
		count, unit)
	reject(t, p, tree)
}


// Text without what a prompt draws its own way: blanks, and codes
@(private = "file")
squeezed :: proc(s: string) -> string {
	out := s
	for blank in ([]string{"\n", " ", "\t"}) {
		out, _ = strings.remove_all(out, blank, context.temp_allocator)
	}
	out, _ = strings.replace_all(out, "\u200b", "<U+200B>", context.temp_allocator)
	return out
}


// Whatever its size, a call is whole or can't be allowed
@(test)
test_agent_prompt_sizes :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	units := []string{"a ", "abcdefghijklmnopq", "x\n", "y = [1, 2]\n", "- i\n\n", "\u200b"}
	id := 10
	for field in ([]string{"command", "sql", "title", "content", "diff"}) {
		for unit in units {
			for total in ([]int{900, 2100, 4100, 19000, 19990, 60000, 1040000}) {
				count := total > 50000 ? total / len(unit) : total
				expect_whole(t, p, id, unit, count, field)
				id += 1
				free_all(context.temp_allocator)
			}
		}
	}
}


// Many files, past those shown on their own and past the nodes of a tree
@(test)
test_agent_many_files :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	for count, k in ([]int{30, 400, 2100}) {
		sb := strings.builder_make(context.temp_allocator)
		for i in 0 ..< count {
			if i > 0 do strings.write_string(&sb, ",")
			strings.write_string(&sb, tp(`{"path":"/p/file%d"}`, i))
		}
		tree := asked(t, p, 5 + k, tp(`"toolCallId":"t%d","title":"Delete","kind":"delete",` +
			`"locations":[%s]`, k, strings.to_string(sb)))
		expect_said(t, tree, tp("/p/file%d", count - 1))
		testing.expect(t, tree != nil && node_with(tree, "input") != nil)
		reject(t, p, tree)
	}
}


// What a subagent past those shown was said to do is in its prompt
@(test)
test_agent_extra_sub_call :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	for i in 1 ..= 65 {
		agent_update(p, "s1", tp(`"sessionUpdate":"subagent_update",` +
			`"sessionId":"c%d","title":"Sub %d","state":{"state":"running"}`, i, i))
	}
	agent_update(p, "c65", `"sessionUpdate":"tool_call","toolCallId":"t3","title":"Clean",` +
		`"kind":"execute","rawInput":{"command":"rm -rf build"}`)
	agent_says(p, `"id":5,"method":"session/request_permission","params":{"sessionId":"c65",` +
		`"toolCall":{"toolCallId":"t3"},` + ALLOW + `}`)
	tree := asking(t, p)
	expect_said(t, tree, "rm -rf build")
	if tree != nil do tree_destroy(tree)
}


// Odd shapes of a call: what they hold is said, or it can't be allowed
@(test)
test_agent_call_shapes :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	DIFF :: `"content":[{"type":"diff","path":"/a","oldText":"one","newText":"two"}],`
	calls := [][2]string{
		{`"rawInput":{"args":["a",null,"HIDDEN",null]}`, "HIDDEN"},
		{`"rawInput":["HIDDEN"]`, "HIDDEN"},
		{`"rawInput":"HIDDEN"`, "HIDDEN"},
		{`"rawInput":{"command":["rm","HIDDEN"]}`, "HIDDEN"},
		{`"rawInput":{"command":"ls","HIDDEN":""}`, "HIDDEN"},
		{`"rawInput":{"command":"ls","shell":"HIDDEN"}`, `"shell":"HIDDEN"`},
		{`"rawInput":{"command":"ls"},"content":[["HIDDEN"]]`, "HIDDEN"},
		{`"rawInput":{"command":"ls"},"does":"HIDDEN"`, "HIDDEN"},
		{`"title":["HIDDEN"]`, "HIDDEN"},
		{`"title":"a\u200bHIDDEN"`, `\u200bHIDDEN`},
		{`"content":["HIDDEN"]`, "HIDDEN"},
		{`"content":[{"type":"diff","path":"/a","oldText":"x","newText":["HIDDEN"]}]`, "HIDDEN"},
		{`"content":[{"type":"content","content":{"type":"resource","resource":` +
			`{"text":"HIDDEN"}}}]`, "HIDDEN"},
		{`"content":[{"type":"content","content":[{"type":"text","text":"HIDDEN"}]}]`, "HIDDEN"},
		{`"content":[{"type":"content","content":{"type":"text","text":"a","too":"HIDDEN"}}]`,
			"HIDDEN"},
		{`"locations":["/p/HIDDEN"]`, "HIDDEN"},
		{DIFF + `"rawInput":{"old_string":"two","new_string":"one"}`, "old_string"},
		{`"content":"HIDDEN"`, "HIDDEN"},
	}
	for call, i in calls {
		tree := asked(t, p, 5 + i, tp(`"toolCallId":"t%d","kind":"other",%s`, i, call[0]))
		expect_shown(t, tree, call[1])
		reject(t, p, tree)
	}
}


// Several prompts at once: each that can be allowed is whole
@(test)
test_agent_several_prompts :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	body := strings.repeat("w ", 4000, context.temp_allocator)
	for i in 0 ..< 8 {
		request(p, 10 + i, tp(`"toolCallId":"t%d","title":"x","kind":"execute","rawInput":` +
			`{"command":"n%d %sEND%d"}`, i, i, body, i))
	}

	seen := 0
	for _ in 0 ..< 8 {
		tree := asking(t, p)
		if !testing.expect(t, tree != nil) do return

		allows, wholes := 0, 0
		for n in tree.nodes {
			enabled := n.kind == .Button && .Disabled not_in n.flags
			is_allow := enabled && n.text == "Allow"
			is_command := strings.has_prefix(n.id, "cmd") && strings.contains(n.text, "END")
			if is_allow do allows += 1
			if is_command do wholes += 1
		}
		if allows > 0 do seen += 1
		testing.expectf(t, allows <= wholes, "%d can be allowed, %d are whole", allows, wholes)
		reject(t, p, tree)
	}
	testing.expect(t, seen > 0)
}


// An option's name is the agent's: what it does is added when that says
// something else, or nothing
@(test)
test_agent_option_names :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "go")

	options := [][3]string{
		{"Allow", "allow_once", "Allow"},
		{"Always allow", "allow_always", "Always allow"},
		{"Yes, and don’t ask again", "allow_always", "Yes, and don’t ask again"},
		{"No, keep planning", "reject_once", "No, keep planning"},
		{"Reject", "allow_always", "Reject (always allows it)"},
		{"Allow once", "allow_always", "Allow once (always allows it)"},
		{"Yes, and accept edits", "allow_always", "Yes, and accept edits (always allows it)"},
		{"Allow", "reject_once", "Allow (declines it)"},
		{"Go on", "allow_once", "Go on (allows it once)"},
		{"Allow", "allow_forever", "Allow (typo doesn't know what it does)"},
	}
	sb := strings.builder_make(context.temp_allocator)
	for option, i in options {
		if i > 0 do strings.write_string(&sb, ",")
		strings.write_string(&sb, tp(`{"optionId":"o%d","name":"%s","kind":"%s"}`, i,
			option[0], option[1]))
	}
	agent_says(p, tp(`"id":5,"method":"session/request_permission","params":{"sessionId":"s1",` +
		`"toolCall":{"toolCallId":"t1","title":"make"},"options":[%s]}`, strings.to_string(sb)))
	tree := asking(t, p)
	if !testing.expect(t, tree != nil) do return
	defer tree_destroy(tree)

	k := 0
	for n in tree.nodes {
		if n.kind != .Button || n.flags & {.Decision, .Whole} != {.Decision, .Whole} {
			continue
		}
		if k < len(options) do testing.expect_value(t, n.text, options[k][2])
		k += 1
	}
	testing.expect_value(t, k, len(options))
}


// --- The queue ---------------------------------------------------------------------

// A conversation with a turn under way, "two" queued and sent into it. Returns
// the prompt's and the steering request's ids
@(private = "file")
steer :: proc(t: ^testing.T, p: ^Plugin) -> (prompt, steered: i64) {
	prompt = begin(t, p, "one")
	post_ui(p, 1, "input", .Submit, "two")

	// "two" itself: "one" shows as queued while the agent starts
	wait_texts(t, p, "Queued", "two")
	post_ui(p, 1, "queue2.send", .Click, "")
	return prompt, next_acp(t, p, "_session/steering").id.? or_else -1
}


// Leaves for a new conversation, which gets ready
@(private = "file")
leave_for_new :: proc(t: ^testing.T, p: ^Plugin) {
	post_ui(p, 1, "new", .Click, "")
	wait_texts(t, p, "Stop and go")
	post_ui(p, 1, "leave", .Click, "")
	next_acp(t, p, "session/cancel")
	next_acp(t, p, "session/close")
	created := next_acp(t, p, "session/new")
	agent_says(p, tp(`"id":%d,"result":{"sessionId":"s2"}`, created.id.? or_else -1))
}


// A steering that is never answered doesn't stop the next conversation: its
// message is held as one that may have been sent, and can be removed
@(test)
test_agent_steering_unanswered :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	steer(t, p)
	leave_for_new(t, p)

	texts, held := wait_texts(t, p, "may have been sent", "two")
	testing.expectf(t, held, "it isn't held: %v", texts)
	post_ui(p, 1, "input", .Submit, "for the new one")
	sent := maybe_acp(t, p, 1500 * time.Millisecond)
	testing.expectf(t, strings.contains(sent, "for the new one"), "it isn't sent: %q", sent)

	post_ui(p, 1, "queue2.remove", .Click, "")
	tree := wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return !has_text(tree, "may have been sent")
	})
	testing.expect(t, tree != nil, "it can't be removed")
	if tree != nil do tree_destroy(tree)
}


// The answer to a steering still counts after its conversation was left: a
// message that went goes from the queue, whatever was sent again since stays
@(test)
test_agent_steering_answered_late :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	_, steered := steer(t, p)
	leave_for_new(t, p)

	wait_texts(t, p, "may have been sent")
	agent_says(p, tp(`"id":%d,"result":{"outcome":"injected"}`, steered))
	tree := wait_fit(t, p, proc(tree: ^Tree) -> bool {
		return !has_text(tree, "may have been sent")
	})
	testing.expect(t, tree != nil, "what went is still held")
	if tree != nil do tree_destroy(tree)
	sent := maybe_acp(t, p)
	testing.expectf(t, sent == "", "it goes twice: %s", sent)
}


// An agent that ends while it is steered isn't started again by what waits
@(test)
test_agent_crash_steering :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "one")

	post_ui(p, 1, "input", .Submit, "two")
	post_ui(p, 1, "input", .Submit, "three")
	wait_texts(t, p, "three")
	post_ui(p, 1, "queue2.send", .Click, "")
	next_acp(t, p, "_session/steering")
	post_event(p, "agent_exit", `{"code":1}`)
	sent := maybe_acp(t, p, 1500 * time.Millisecond)
	testing.expectf(t, sent == "", "another agent was started, unasked: %s", sent)
	control(p, 1, "queue")
	queue := expect_reply(t, p)
	kept := strings.contains(queue, "three") && strings.count(queue, "maybe_sent") == 1
	testing.expect(t, kept && strings.count(queue, `\"held\":true`) == 2, queue)
}


// A steered message whose answer can't be read may have gone: it isn't sent again
@(test)
test_agent_steering_unread :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	prompt, steered := steer(t, p)

	agent_line(p, tp(`{"jsonrpc":"2.0","id":%d,"result":{"outcome":"injected","x":}}`, steered))
	texts, held := wait_texts(t, p, "may have been sent", "two")
	testing.expectf(t, held, "it isn't held: %v", texts)
	agent_says(p, tp(`"id":%d,"result":{"stopReason":"end_turn"}`, prompt))
	sent := maybe_acp(t, p, 1500 * time.Millisecond)
	testing.expectf(t, sent == "", "it goes twice: %s", sent)
}


// typo ends while a message is on its way: the pane keeps it as one that may
// have been sent, and comes back with it so
@(test)
test_agent_steering_restart :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)
	begin(t, p, "one")
	post_ui(p, 1, "input", .Submit, "two")
	wait_texts(t, p, "Queued", "two")
	post_ui(p, 1, "queue2.send", .Click, "")

	// What was kept last before it went
	kept := ""
	for _ in 0 ..< 10 {
		call, ok := next_call(t, p)
		if !ok do break
		defer call_free(call)
		if call.name == "acp" do break
		if call.name == "panes.set_state" {
			kept = strings.clone(call.json, context.temp_allocator)
		}
	}
	testing.expect(t, strings.contains(kept, `"maybe":true`), kept)

	q := start_agent(t)
	defer destroy(q)
	open_agent_pane(t, q, `{"session_id":"s1","queue":["three",{"text":"two","maybe":true}]}`)
	texts, held := wait_texts(t, q, "may have been sent", "two", "three")
	testing.expectf(t, held, "%v", texts)
}


// A message that couldn't be written to the agent goes back, held
@(test)
test_agent_write_fails_held :: proc(t: ^testing.T) {
	p := start_agent(t)
	defer destroy(p)

	prompt := begin(t, p, "one")
	agent_says(p, tp(`"id":%d,"result":{"stopReason":"end_turn"}`, prompt))
	post_event(p, "fake", `{"write_fails":true}`)
	post_ui(p, 1, "input", .Submit, "never went")
	texts, held := wait_texts(t, p, "Not sent yet", "never went")
	testing.expectf(t, held, "it isn't held: %v", texts)

	// The agent ends then; the next one gets it once the user sends it
	post_event(p, "agent_exit", `{"code":1}`)
	post_event(p, "fake", `{"write_fails":false}`)
	sent := maybe_acp(t, p)
	testing.expectf(t, sent == "", "another agent was started, unasked: %s", sent)
	post_ui(p, 1, "queue2.send", .Click, "")
	next_acp(t, p, "initialize")
}


// --- The host's part ---------------------------------------------------------------

// json.members gives values as they are written, and nothing it can't tell
@(test)
test_json_members :: proc(t: ^testing.T) {
	p := start_source("members", `
		local function show(...)
			local list = typo.json.members(...)
			if not list then
				return "nil"
			end
			local out = {}
			for i, m in ipairs(list) do
				out[i] = (m.name or "") .. "=" .. m.json .. (m.text and "!" .. m.text or "")
			end
			return table.concat(out, ";")
		end
		typo.send("shown", {
			show('{"a": 1.50, "b" : null,"c":[1, {"d":2}], "e":"x\\ny"}'),
			show('[true,"\\u0041", "é"]'),
			show('{"p":{"q":{"r":0}}}', "p", "q"),
			show('{"p":{"a":1},"p":{"b":2}}', "p"),
			show('{"p":{"a":1},"\\u0070":{"b":2}}', "p"),
			show('{"a":1,"a":2}'),
			show('{"a":1', "a"), show('{"a":1'), show("[1"), show("5"), show("{}"), show("[]"),
		})
	`)
	defer destroy(p)
	call, ok := next_call(t, p)
	if !testing.expect(t, ok) do return
	defer call_free(call)

	shown: []string
	err := json.unmarshal_string(call.json, &shown, .JSON, context.temp_allocator)
	testing.expect(t, err == nil)
	want := []string{
		"a=1.50;b=null;c=[1, {\"d\":2}];e=\"x\\ny\"!x\ny",
		`=true;="\u0041";="é"!é`,
		"r=0",
		"nil",
		"nil",
		"a=1;a=2",
		"nil", "nil", "nil", "nil", "", "",
	}
	for w, i in want {
		if i < len(shown) do testing.expect_value(t, shown[i], w)
	}
	testing.expect_value(t, len(shown), len(want))
}


// What can't be seen in a question's text is marked: what no font draws, blanks
// that aren't the space, long runs of spaces and letters written from the right
@(test)
test_text_marked :: proc(t: ^testing.T) {
	marked := []rune{
		0x00, 0x07, 0x0b, 0x1b, 0x7f, 0x85, 0xa0, 0xad, 0x034f, 0x061c, 0x115f, 0x1680, 0x180e,
		0x2003, 0x200a, 0x200b, 0x200d, 0x2028, 0x202e, 0x202f, 0x205f, 0x2060, 0x2065, 0x2069,
		0x2800, 0x3000, 0x3164, 0xe000, 0xfe0e, 0xfe0f, 0xfeff, 0xffa0, 0xfff9, 0xfffc, 0xffff,
		0x110bd, 0x13430, 0x13441, 0x1bca0, 0x1d159, 0x1d173, 0xe0041, 0xe0100, 0x10ffff,
		0x05d0, 0x0627, 0xfb1d, 0xfe8d, 0x10800, 0x1e900,
	}
	for r in marked {
		seen := visible_text(fmt.tprintf("a%vb", r), context.temp_allocator)
		code := fmt.tprintf("a<U+%04X>b", int(r))
		testing.expectf(t, seen == code, "U+%04X shows as %q", int(r), seen)
	}

	kept := []string{
		"plain, text; $(x) ~", "café naïve", "日本語", "Привет", "a\nb", "\u2764\ufe0f \U0001f600",
		"€ → ⌘ ─", "e\u0301", "    indented",
	}
	for text in kept {
		testing.expect_value(t, visible_text(text, context.temp_allocator), text)
	}

	long := strings.repeat(" ", 41, context.temp_allocator)
	tabs := strings.repeat("\t", 12, context.temp_allocator)
	alike := []string{
		"<300 spaces>", "<1 space>", "<12 tabs>", "<50 spaces and tabs>", "<U+202E>", "<0xFF>",
		"<u+202e>", "< 300\t SPACES >", "a<<0xff>",
	}
	for text in alike {
		_, _, count := marked_in(text)
		testing.expectf(t, count == 1, "%q isn't told of", text)
	}
	unlike := []string{"<", "<3", "<300 lines>", "a < 3 spaces", "<div>", "<0x>", "<U+20", "<int>"}
	for text in unlike {
		_, _, count := marked_in(text)
		testing.expectf(t, count == 0, "%q is told of", text)
	}
	_, _, own := marked_in(strings.concatenate({"a\u200b", strings.repeat(" ", 99,
		context.temp_allocator)}, context.temp_allocator))
	testing.expect_value(t, own, 0)

	runs := [][2]string{
		{strings.concatenate({"a", long, "b"}, context.temp_allocator), "a<41 spaces>b"},
		{strings.concatenate({"a", long[1:], "b"}, context.temp_allocator), ""},
		{strings.concatenate({"a", tabs, "b"}, context.temp_allocator), "a<12 tabs>b"},
		{strings.concatenate({"a", tabs, " b"}, context.temp_allocator), "a<13 spaces and tabs>b"},
	}
	for run in runs {
		want := run[1] != "" ? run[1] : run[0]
		testing.expect_value(t, visible_text(run[0], context.temp_allocator), want)
	}
}
