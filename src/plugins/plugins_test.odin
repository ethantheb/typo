package plugins

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../process"


// How long a test waits for a plugin's thread
@(private)
WAIT :: 5 * time.Second

// For what takes a plugin's thread seconds of work: many times that where other
// programs want the processors too
@(private)
SLOW_WAIT :: 2 * time.Minute

// A callback's time in the tests that run past it
@(private = "file")
SHORT_LIMIT :: 300 * time.Millisecond


// A plugin made of one init.lua, started
@(private)
start_test_plugin :: proc(
	source: string,
	caps: Capabilities = {},
	limits: Limits = {},
) -> ^Plugin {
	// Its strings owned, on the heap, as destroy frees them (the thread may
	// outlive the test, so its files too)
	context.allocator = runtime.heap_allocator()
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)clone(source)}

	p := new(Plugin)
	p.name = clone("test")
	p.manifest = {entry = clone("init"), caps = caps}
	p.source = {files = files, owned = true}
	p.limits = limits
	start(p)
	return p
}


@(private)
clone :: proc(s: string) -> string {
	out := make([]u8, len(s))
	copy(out, s)
	return string(out)
}


// Waits for the next call the plugin makes, leaving trees for next_tree; the
// caller frees it
@(private)
next_call :: proc(
	t: ^testing.T,
	p: ^Plugin,
	wait: time.Duration = WAIT,
) -> (
	call: Out_Call,
	ok: bool,
) {
	deadline := time.tick_now()
	outs, trees: [dynamic]Output
	defer delete(outs)
	defer delete(trees)

	for time.tick_since(deadline) < wait {
		take(p, &outs)
		for o, i in outs {
			if x, is_call := o.(Out_Call); is_call {
				call = x
				ok = true
				requeue(p, outs[i + 1:])
				requeue(p, trees[:])
				return
			}
			append(&trees, o)
		}
		clear(&outs)
		time.sleep(time.Millisecond)
	}
	requeue(p, trees[:])
	print_log(p)
	return {}, false
}


// Puts outputs back at the front, for the next take. A tree with a newer one
// for its view behind it is dropped, as the outbox replaces it
@(private)
requeue :: proc(p: ^Plugin, outs: []Output) {
	sync.guard(&p.mutex)

	kept := make([dynamic]Output, context.temp_allocator)
	for o, i in outs {
		tree, is_tree := o.(Out_Tree)
		if is_tree && newer_tree(outs[i + 1:], p.outbox[:], tree.view) {
			tree_destroy(tree.tree)
			continue
		}
		append(&kept, o)
	}

	inject_at(&p.outbox, 0, ..kept[:])
	for o in kept do p.outbox_bytes += output_size(o)
}


// Whether `later` or the outbox holds a tree for `view`
@(private = "file")
newer_tree :: proc(later, outbox: []Output, view: u32) -> bool {
	for list in ([2][]Output{later, outbox}) {
		for o in list {
			tree, is_tree := o.(Out_Tree)
			if is_tree && tree.view == view {
				return true
			}
		}
	}
	return false
}


// Waits for the plugin's next trees, returning the latest
@(private)
next_tree :: proc(t: ^testing.T, p: ^Plugin) -> (tree: Out_Tree, ok: bool) {
	deadline := time.tick_now()
	outs: [dynamic]Output
	defer delete(outs)

	for time.tick_since(deadline) < WAIT {
		take(p, &outs)
		for &o in outs {
			if x, is_tree := o.(Out_Tree); is_tree {
				if ok do tree_destroy(tree.tree)
				tree = x
				ok = true
				continue
			}
			output_free(&o)
		}
		clear(&outs)
		if ok do return
		time.sleep(time.Millisecond)
	}
	print_log(p)
	return {}, false
}


// Waits for the next call, which should be `name`; its JSON (temp)
@(private)
expect_call :: proc(
	t: ^testing.T,
	p: ^Plugin,
	name: string,
	wait: time.Duration = WAIT,
	loc := #caller_location,
) -> string {
	call, ok := next_call(t, p, wait)
	if !testing.expectf(t, ok, "no call %q", name, loc = loc) do return ""
	defer call_free(call)

	testing.expect_value(t, call.name, name, loc = loc)
	return strings.clone(call.json, context.temp_allocator)
}


@(private)
call_free :: proc(call: Out_Call) {
	o := Output(call)
	output_free(&o)
}


// The plugin's log, for a test that failed
@(private)
print_log :: proc(p: ^Plugin) {
	for line in log_lines(p) do log.infof("log: %s", line.text)
}


// Whether the plugin's log has a line containing `part`
@(private)
logged :: proc(p: ^Plugin, part: string) -> bool {
	for line in log_lines(p) {
		if strings.contains(line.text, part) do return true
	}
	return false
}


// Waits for the plugin's log to have a line containing `part`
@(private)
wait_logged :: proc(p: ^Plugin, part: string, wait: time.Duration = WAIT) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < wait {
		if logged(p, part) do return true
		time.sleep(5 * time.Millisecond)
	}
	print_log(p)
	return false
}


// The texts of a tree's nodes (temp)
@(private)
tree_texts :: proc(tree: ^Tree) -> []string {
	out: [dynamic]string
	out.allocator = context.temp_allocator
	for n in tree.nodes {
		if n.text != "" do append(&out, strings.clone(n.text, context.temp_allocator))
	}
	return out[:]
}


@(test)
test_calls_and_answers :: proc(t: ^testing.T) {
	source := `
		typo.send("hello", { x = 1, name = "a\"b", [3] = "three" })
		typo.on("ping", function(info)
			local result = typo.call("echo", { v = info.v })
			typo.send("got", { r = result.r })
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// A call without an answer, its arguments as JSON (a number key as a string)
	call, ok := next_call(t, p)
	testing.expect(t, ok)
	testing.expect_value(t, call.name, "hello")
	testing.expect_value(t, call.id, u64(0))
	parsed, err := json.parse_string(
		call.json,
		parse_integers = true,
		allocator = context.temp_allocator,
	)
	testing.expect(t, err == nil)
	object := parsed.(json.Object)
	testing.expect_value(t, object["x"].(json.Integer), 1)
	testing.expect_value(t, object["name"].(json.String), `a"b`)
	testing.expect_value(t, object["3"].(json.String), "three")
	call_free(call)

	// An event whose handler waits for a call's answer, then goes on
	post_event(p, "ping", `{"v": 7}`)
	call, ok = next_call(t, p)
	testing.expect(t, ok)
	testing.expect_value(t, call.name, "echo")
	testing.expect(t, call.id != 0)
	testing.expect_value(t, call.json, `{"v":7}`)
	answer(p, call.id, true, `{"r": 5}`)
	call_free(call)

	testing.expect_value(t, expect_call(t, p, "got"), `{"r":5}`)
}


// A call where Lua can't yield fails at once, handing nothing over; one made
// in the plugin's own coroutine goes up to the host and its answer comes back
@(test)
test_calls_where_they_yield :: proc(t: ^testing.T) {
	source := `
		typo.on("sort", function()
			local ok, err = pcall(table.sort, { 3, 1, 2 }, function(a, b)
				typo.call("inside")
				return a < b
			end)
			typo.send("sorted", { ok = ok, err = tostring(err) })
		end)
		typo.on("wrap", function()
			local co = coroutine.wrap(function() return typo.call("echo").v end)
			typo.send("wrapped", { v = co() })
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// No "inside" call: the yield failed before it was handed over
	post_event(p, "sort", "{}")
	sorted := expect_call(t, p, "sorted")
	testing.expectf(t, strings.contains(sorted, `"ok":false`), "%s", sorted)
	testing.expectf(t, strings.contains(sorted, "yield"), "%s", sorted)

	// The coroutine's call answered, then its result
	post_event(p, "wrap", "{}")
	call, ok := next_call(t, p)
	testing.expect(t, ok)
	testing.expect_value(t, call.name, "echo")
	answer(p, call.id, true, `{"v": 4}`)
	call_free(call)
	testing.expect_value(t, expect_call(t, p, "wrapped"), `{"v":4}`)
}


@(test)
test_sandbox :: proc(t: ^testing.T) {
	source := `
		local closed = io == nil and debug == nil and package == nil and ffi == nil
			and os.execute == nil and os.getenv == nil and string.dump == nil
			and dofile == nil and loadfile == nil and typo._spawn == nil
			and newproxy == nil and typo._host_tag == nil
		local bytecode = load("\27LJ\2\0", "x") == nil
		local gc = collectgarbage("collect") == 0 and type(collectgarbage("count")) == "number"
		typo.send("sandbox", { closed, bytecode, type(os.clock()) == "number", gc })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "sandbox"), `[true,true,true,true]`)
}


// With fs, files are reached only through typo.files: its C functions aren't
// within the plugin's reach (edits staged for an open file are applied)
@(test)
test_files_through_typo_files :: proc(t: ^testing.T) {
	source := `
		typo.send("files", { typo.files ~= nil, typo._file_text == nil,
		  typo._file_edits == nil, typo._file_write == nil })
	`
	p := start_test_plugin(source, caps = {fs = .Project})
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "files"), `[true,true,true,true]`)
}


// A reader function given to load reads in pieces, under the callback's
// limits: its time or native stack running out ends the callback past load,
// and the plugin's callbacks after it are held to their limits as ever
@(test)
test_load_reader_within_limits :: proc(t: ^testing.T) {
	source := `
		typo.on("pieces", function()
		  local parts, i = { "return ", "1 + ", "2" }, 0
		  local f = load(function() i = i + 1 return parts[i] end)
		  local bad, why = load(function() error("no more") end)
		  typo.send("pieces", { f(), bad == nil, tostring(why):find("no more") ~= nil })
		end)
		typo.on("load", function()
		  local ok, err = load(function() while true do end end)
		  typo.send("loaded", { tostring(ok), tostring(err) })
		end)
		typo.on("deep_load", function()
		  load(function() local function f() coroutine.wrap(f)() end f() end)
		  typo.send("loaded")
		end)
		typo.on("spin", function() local n = 0 while true do n = n + 1 end end)
		typo.on("ping", function() typo.send("pong") end)
	`

	// Its time: the reader's endless loop ends the callback, then a spin is
	// stopped as any is
	p := start_test_plugin(source, limits = {callback = SHORT_LIMIT})
	post_event(p, "pieces", "{}")
	testing.expect_value(t, expect_call(t, p, "pieces"), `[3,true,true]`)
	for event in ([]string{"load", "spin"}) {
		post_event(p, event, "{}")
		post_event(p, "ping", "{}")
		expect_call(t, p, "pong", SHORT_LIMIT + 3 * time.Second)
	}
	destroy(p)

	// Its native stack: recursion in the reader ends the callback
	q := start_test_plugin(source, limits = {callback = 60 * time.Second})
	defer destroy(q)
	post_event(q, "deep_load", "{}")
	post_event(q, "ping", "{}")
	expect_call(t, q, "pong", 60 * time.Second)
	testing.expect(t, logged(q, "nested too deep"))
}


// os.date takes C89's formats only: others end the process in the C library
@(test)
test_os_date :: proc(t: ^testing.T) {
	source := `
		local bad = pcall(os.date, "%Q")
		local trailing = pcall(os.date, "%Y%")
		local year = os.date("%Y") == os.date("*t").year .. ""
		local literal = os.date("%%Q") == "%Q"
		local utc = type(os.date("!%H:%M")) == "string"
		typo.send("date", { bad, trailing, year, literal, utc })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "date"), `[false,false,true,true,true]`)
}


// os.date's check doesn't go through the shared string table, which a plugin
// may change: a format the C library would end typo on stays refused
@(test)
test_os_date_check_kept :: proc(t: ^testing.T) {
	source := `
		string.find = function() return nil end
		string.gsub = function() return "", 0 end
		typo.send("date", { (pcall(os.date, "%Q")) })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "date"), `[false]`)
}


// Recursion through Lua's C functions ends in an error, not typo: within a
// coroutine Lua's own stack runs out; through coroutines the native stack's
// limit ends the callback, past the pcall, and the plugin goes on
@(test)
test_deep_recursion :: proc(t: ^testing.T) {
	source := `
		typo.on("gsub", function()
			local function f(s) return (s:gsub(".", f)) end
			local ok, err = pcall(f, "a")
			typo.send("gsub", { ok, tostring(err) })
		end)
		typo.on("wrap", function()
			local function f() coroutine.wrap(f)() end
			pcall(f)
			typo.send("wrapped")
		end)
		typo.on("ping", function() typo.send("pong") end)
	`
	p := start_test_plugin(source, limits = {callback = 60 * time.Second})
	defer destroy(p)

	post_event(p, "gsub", "{}")
	gsub := expect_call(t, p, "gsub")
	testing.expectf(t, strings.contains(gsub, "stack overflow"), "%s", gsub)

	post_event(p, "wrap", "{}")
	post_event(p, "ping", "{}")
	expect_call(t, p, "pong", 60 * time.Second)
	testing.expect(t, logged(p, "nested too deep"))
}


// JSON nested past the limits is refused, not followed down until the stack
// runs out; so is encoding a table that holds itself or one too big
@(test)
test_json_limits :: proc(t: ^testing.T) {
	source := `
		local deep = typo.json.decode(string.rep("[", 200000)) == nil
		local fine = typo.json.decode("[[1]]")[1][1] == 1
		local loop = {}
		loop.self = loop
		local cyclic = not pcall(typo.json.encode, loop)
		local big = {}
		local part = string.rep("x", 100000)
		for i = 1, 1000 do big[i] = part end
		local huge = not pcall(typo.json.encode, big)
		typo.send("json", { deep, fine, cyclic, huge })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "json"), `[true,true,true,true]`)
}


// A byte that isn't UTF-8 in JSON a plugin decodes is read as U+FFFD
@(test)
test_json_decode_not_utf8 :: proc(t: ^testing.T) {
	source := `typo.send("json", typo.json.decode('["caf\233", 1]'))`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "json"), "[\"caf\uFFFD\",1]")
}


// One string past a call's or json.encode's limit, as a value or a key, is
// refused whole, nothing handed over
@(test)
test_json_limits_strings :: proc(t: ^testing.T) {
	source := `
		local big = string.rep("a", 2 * 1024 * 1024)
		local value = pcall(typo.send, "x", { s = big })
		local key = pcall(typo.send, "x", { [big] = 1 })
		local encoded = pcall(typo.json.encode, string.rep("b", 33 * 1024 * 1024))
		typo.send("strings", { value, key, encoded })
	`
	p := start_test_plugin(source)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "strings"), `[false,false,false]`)
}


// Decoding takes host memory the state's cap doesn't count: text whose parse
// would take more than the state has left is refused, and smaller text decodes
@(test)
test_json_decode_memory :: proc(t: ^testing.T) {
	source := `
		local many = "[" .. string.rep("1,", 1000000) .. "1]"
		local value, why = typo.json.decode(many)
		local small = typo.json.decode("[1,2,3]")
		typo.send("decode", { value == nil, tostring(why), #small })
	`
	p := start_test_plugin(source, limits = {memory = 64 * 1024 * 1024})
	defer destroy(p)

	want := `[true,"not enough memory to decode the JSON",3]`
	testing.expect_value(t, expect_call(t, p, "decode"), want)
}


// Numbers encode as JSON has them: fractions unsigned when positive, whole
// numbers without a fraction; json.array marks an empty table as an array,
// and decoded empty arrays stay arrays when encoded again
@(test)
test_json_numbers_and_arrays :: proc(t: ^testing.T) {
	source := `
		local json = typo.json
		local again = json.decode('[[],{}]')
		typo.send("json", {
			json.encode({ 0.0123, -1.5, 3, 2.5e-7 }),
			json.encode({ json.array(), {} }),
			json.encode(again),
		})
	`
	p := start_test_plugin(source)
	defer destroy(p)

	want := `["[0.0123,-1.5,3,2.5e-07]","[[],{}]","[[],{}]"]`
	testing.expect_value(t, expect_call(t, p, "json"), want)
}


// JSON text is one value: white space may follow it, anything else is refused
@(test)
test_json_one_value :: proc(t: ^testing.T) {
	source := `
		local json = typo.json
		local read = {}
		for i, text in ipairs({
			'{"a":1} \r\n\t', '3', '{"a":1} {"a":2', '{"a":1}}', '[1] x', '1 2', '"a" #', '',
		}) do
			read[i] = json.decode(text) ~= nil
		end
		typo.send("read", read)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	want := `[true,true,false,false,false,false,false,false]`
	testing.expect_value(t, expect_call(t, p, "read"), want)
}


// A plugin that fills its memory and is then sent events and answers: the
// host's own work on the state fails (and says so), typo doesn't
@(test)
test_memory_cap :: proc(t: ^testing.T) {
	source := `
		local ARGS = {}
		hog = {}
		typo.on("fill", function()
			pcall(function()
				while true do hog[#hog + 1] = string.rep("x", 8192) .. #hog end
			end)
			typo.call("wait", ARGS)
		end)
	`
	p := start_test_plugin(source, limits = {memory = 16 * 1024 * 1024})
	defer destroy(p)

	post_event(p, "fill", "{}")
	call, ok := next_call(t, p)
	testing.expect(t, ok)
	testing.expect_value(t, call.name, "wait")

	// Answers and events with more than is left
	big := strings.repeat("y", 256 * 1024, context.temp_allocator)
	details := fmt.tprintf(`{{"s":"%s"}}`, big)
	answer(p, call.id, true, details)
	call_free(call)
	for _ in 0 ..< 3 do post_event(p, "ping", details)
	post_ui(p, 1, big, .Click, big)

	testing.expect(t, wait_logged(p, "not enough memory"))
}


@(test)
test_views_render_trees :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", {
			title = "Kind",
			open = function(view) view.state.n = 0 end,
			render = function(view)
				return ui.column({ gap = 4, padding = { x = 8, y = 2 } }, {
					ui.text("count " .. view.state.n, { style = "heading", color = "accent" }),
					ui.button({ id = "add", label = "Add", on_click = function(_, v)
						v.state.n = v.state.n + 1
						v:update()
					end }),
					ui.row({}, { ui.text("a\r\nb\tc\27[31md\7e\255"), ui.code("x\r\n\ty") }),
					ui.column({ gap = 0/0, padding = 0/0, width = 0/0, height = 1/0 }),
				})
			end,
		})
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// Opened, it renders
	post_event(p, "view_open", `{"view": 3, "kind": "k"}`)
	tree, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, tree.view, u32(3))
	testing.expect_value(t, tree.tree.title, "Kind")
	nodes := tree.tree.nodes
	testing.expect_value(t, len(nodes), 7)
	testing.expect_value(t, nodes[0].kind, Node_Kind.Column)
	testing.expect_value(t, nodes[0].padding, [4]u16{8, 8, 2, 2})
	testing.expect_value(t, nodes[0].count, i32(4))
	testing.expect_value(t, nodes[1].text, "count 0")
	testing.expect_value(t, nodes[1].style, Text_Style.Heading)
	testing.expect_value(t, nodes[1].color, Color.Accent)
	testing.expect_value(t, nodes[2].kind, Node_Kind.Button)
	testing.expect_value(t, nodes[2].id, "add")

	// Ids by place, "1.2.3"; text as fonts draw it
	testing.expect_value(t, nodes[1].id, "1")
	testing.expect_value(t, nodes[3].id, "3")
	testing.expect_value(t, nodes[5].id, "3.1")
	testing.expect_value(t, nodes[5].text, "a\nb   cde�")
	testing.expect_value(t, nodes[6].text, "x\n    y")

	// Sizes that aren't numbers (0/0) are none, an endless one the most
	testing.expect_value(t, nodes[4].gap, 0)
	testing.expect_value(t, nodes[4].padding, [4]u16{})
	testing.expect_value(t, nodes[4].width.value, 0)
	testing.expect_value(t, nodes[4].height.value, 100_000)
	tree_destroy(tree.tree)

	// A click runs its handler, which renders again
	post_ui(p, 3, "add", .Click, "")
	tree, ok = next_tree(t, p)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, tree.tree.nodes[1].text, "count 1")
	tree_destroy(tree.tree)
}


// A tree that holds itself, or is too big, is cut: the log says why and the
// plugin gets "tree_cut". Ids used twice are told apart, each with its handler
@(test)
test_trees_within_limits :: proc(t: ^testing.T) {
	source := `
		local big = string.rep("t", 600 * 1024)
		typo.ui.register_pane("k", {
			render = function(view)
				local mode = view.state.mode
				if mode == "loop" then
					local n = ui.column()
					n[1] = n
					return n
				elseif mode == "wide" then
					local rows = {}
					for i = 1, 3000 do rows[i] = ui.text("r" .. i) end
					return ui.column({}, rows)
				elseif mode == "text" then
					return ui.column({}, { ui.text(big), ui.text(big), ui.text("after") })
				end
				return ui.row({}, {
					ui.button({ id = "a", label = "first", on_click = function()
						typo.send("clicked", { "first" })
					end }),
					ui.button({ id = "a", label = "second", on_click = function()
						typo.send("clicked", { "second" })
					end }),
				})
			end,
		})
		typo.on("mode", function(info)
			local view = typo.ui.views("k")[1]
			view.state.mode = info.mode
			view:update()
		end)
		typo.on("tree_cut", function(info) typo.send("cut", info) end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// Ids used twice: the second renamed, both clickable
	post_event(p, "view_open", `{"view": 5, "kind": "k"}`)
	tree, ok := next_tree(t, p)
	if !testing.expect(t, ok) do return
	first, second := tree.tree.nodes[1].id, tree.tree.nodes[2].id
	testing.expect_value(t, first, "a")
	testing.expect(t, second != "a" && strings.has_prefix(second, "a"))
	post_ui(p, 5, second, .Click, "")
	testing.expect_value(t, expect_call(t, p, "clicked"), `["second"]`)
	testing.expect(t, logged(p, `the id "a" is used more than once`))
	tree_destroy(tree.tree)

	// A table holding itself stops TREE_MAX_DEPTH deep
	post_event(p, "mode", `{"mode": "loop"}`)
	cut := expect_call(t, p, "cut")
	testing.expectf(t, strings.contains(cut, "deep"), "%s", cut)
	tree, ok = next_tree(t, p)
	if testing.expect(t, ok) {
		testing.expect_value(t, len(tree.tree.nodes), TREE_MAX_DEPTH + 1)
		tree_destroy(tree.tree)
	}

	// Too many nodes
	post_event(p, "mode", `{"mode": "wide"}`)
	cut = expect_call(t, p, "cut")
	testing.expectf(t, strings.contains(cut, "nodes"), "%s", cut)
	tree, ok = next_tree(t, p)
	if testing.expect(t, ok) {
		testing.expect_value(t, len(tree.tree.nodes), TREE_MAX_NODES)
		tree_destroy(tree.tree)
	}

	// Too much text: what doesn't fit is empty
	post_event(p, "mode", `{"mode": "text"}`)
	cut = expect_call(t, p, "cut")
	testing.expectf(t, strings.contains(cut, "text"), "%s", cut)
	tree, ok = next_tree(t, p)
	if testing.expect(t, ok) {
		texts := tree.tree.nodes
		testing.expect_value(t, len(texts[1].text), 600 * 1024)
		testing.expect_value(t, texts[2].text, "")
		testing.expect_value(t, texts[3].text, "after")
		tree_destroy(tree.tree)
	}
}


// A view's newer tree replaces one the UI thread hasn't taken, and the
// outbox holds at most OUTBOX_MAX: the plugin waits, losing nothing
@(test)
test_outbox_bounded :: proc(t: ^testing.T) {
	source := `
		typo.on("trees", function()
			for i = 1, 100 do typo._tree(9, ui.column({}, { ui.text("n" .. i) }), "") end
			typo.send("rendered")
		end)
		typo.on("flood", function()
			for i = 1, 2000 do typo.send("x", { i }) end
			typo.send("done")
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	// One tree waits, the last
	post_event(p, "trees", "{}")
	expect_call(t, p, "rendered")
	outs: [dynamic]Output
	defer delete(outs)
	take(p, &outs)
	trees := 0
	for &o in outs {
		if x, is_tree := o.(Out_Tree); is_tree {
			trees += 1
			testing.expect_value(t, x.tree.nodes[1].text, "n100")
		}
		output_free(&o)
	}
	clear(&outs)
	testing.expect_value(t, trees, 1)

	// A flood fills the outbox, then waits
	post_event(p, "flood", "{}")
	time.sleep(200 * time.Millisecond)
	sync.lock(&p.mutex)
	waiting := len(p.outbox)
	sync.unlock(&p.mutex)
	testing.expect_value(t, waiting, OUTBOX_MAX)

	// Taken, all of it comes
	calls := 0
	start := time.tick_now()
	done := false
	for !done && time.tick_since(start) < WAIT {
		take(p, &outs, 16)
		for &o in outs {
			if x, is_call := o.(Out_Call); is_call {
				calls += 1
				done = x.name == "done"
			}
			output_free(&o)
		}
		clear(&outs)
	}
	testing.expect(t, done)
	testing.expect_value(t, calls, 2001)
}


// The outbox holds at most OUTBOX_BYTES too: big calls wait for the UI
// thread, losing nothing, and taken they leave it empty
@(test)
test_outbox_bytes :: proc(t: ^testing.T) {
	source := `
		typo.on("flood", function()
			local part = string.rep("x", 900 * 1024)
			for i = 1, 60 do typo.send("x", { part }) end
			typo.send("done")
		end)
	`
	p := start_test_plugin(source, limits = {callback = SLOW_WAIT})
	defer destroy(p)

	// Until the next call doesn't fit, and a moment for one that comes anyway
	post_event(p, "flood", "{}")
	bytes, waiting := 0, 0
	full := false
	start := time.tick_now()
	for !full && time.tick_since(start) < SLOW_WAIT {
		time.sleep(10 * time.Millisecond)
		sync.guard(&p.mutex)
		full = p.outbox_bytes + 900 * 1024 > OUTBOX_BYTES
	}
	testing.expect(t, full, "the outbox never filled")
	time.sleep(200 * time.Millisecond)
	sync.lock(&p.mutex)
	bytes, waiting = p.outbox_bytes, len(p.outbox)
	sync.unlock(&p.mutex)
	testing.expectf(t, bytes <= OUTBOX_BYTES, "%d bytes waiting", bytes)
	testing.expectf(t, waiting < 60, "%d calls waiting", waiting)

	// Taken, all of it comes
	outs: [dynamic]Output
	defer delete(outs)
	calls := 0
	start = time.tick_now()
	done := false
	for !done && time.tick_since(start) < SLOW_WAIT {
		take(p, &outs, 4)
		for &o in outs {
			if x, is_call := o.(Out_Call); is_call {
				calls += 1
				done = x.name == "done"
			}
			output_free(&o)
		}
		clear(&outs)
	}
	testing.expect(t, done)
	testing.expect_value(t, calls, 61)

	sync.lock(&p.mutex)
	bytes = p.outbox_bytes
	sync.unlock(&p.mutex)
	testing.expect_value(t, bytes, 0)
}


@(test)
test_errors_are_logged_and_the_plugin_goes_on :: proc(t: ^testing.T) {
	source := `
		typo.on("bad", function() error("broken") end)
		typo.on("good", function() typo.send("fine") end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "bad", "{}")
	post_event(p, "good", "{}")
	expect_call(t, p, "fine")
	testing.expect(t, logged(p, "broken"))
}


// Timers run as tasks in the order they are due, whatever order they were
// set in; a cancelled one doesn't run, one can set another (and call typo
// from its task), and past TIMERS_MAX waiting a new one is refused
@(test)
test_timers :: proc(t: ^testing.T) {
	source := `
		local tick
		typo.on("go", function()
		  typo.after(300, function() typo.send("third") end)
		  typo.after(0, function() typo.send("first") end)
		  local gone = typo.after(30, function() typo.send("cancelled") end)
		  typo.after(40, function()
		    typo.send("second")
		    typo.after(10, function()
		      typo.call("project.root")
		      typo.send("again")
		    end)
		  end)
		  gone:cancel()
		end)
		typo.on("many", function()
		  local ok, err = pcall(function()
		    for i = 1, 100 do typo.after(60000, function() end) end
		  end)
		  typo.send("many", { ok = ok, err = tostring(err) })
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "go", "{}")
	expect_call(t, p, "first")
	expect_call(t, p, "second")
	call, ok := next_call(t, p)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, call.name, "project.root")
	answer(p, call.id, true, `"/x"`)
	call_free(call)
	expect_call(t, p, "again")
	expect_call(t, p, "third")

	post_event(p, "many", "{}")
	refused := expect_call(t, p, "many")
	testing.expectf(t, strings.contains(refused, "at most 64 timers"), "%s", refused)
}


// NaN isn't a time to wait
@(test)
test_timer_nan :: proc(t: ^testing.T) {
	p := start_test_plugin(`typo.send("nan", { (pcall(typo.after, 0 / 0, function() end)) })`)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "nan"), `[false]`)
}


// A view whose render fails, or returns no node, is logged and doesn't keep
// the other views from rendering
@(test)
test_render_failure_isolated :: proc(t: ^testing.T) {
	source := `
		typo.ui.register_pane("k", { render = function(view)
			if view.id % 2 == 1 then return nil end
			return ui.text("view " .. view.id)
		end })
		typo.on("all", function()
			for _, view in ipairs(typo.ui.views("k")) do view:update() end
			typo.send("updated")
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	for view in 1 ..= 6 {
		post_event(p, "view_open", fmt.tprintf(`{{"view": %d, "kind": "k"}}`, view))
	}
	post_event(p, "all", "{}")
	expect_call(t, p, "updated")

	// Every even view's tree, after the last open's
	rendered: bit_set[0 ..< 8]
	outs: [dynamic]Output
	defer delete(outs)
	start := time.tick_now()
	for rendered != {2, 4, 6} && time.tick_since(start) < WAIT {
		take(p, &outs)
		for &o in outs {
			if x, is_tree := o.(Out_Tree); is_tree {
				rendered += {int(x.view)}
			}
			output_free(&o)
		}
		clear(&outs)
	}
	testing.expectf(t, rendered == {2, 4, 6}, "%v", rendered)
	testing.expect(t, logged(p, "render: "))
}


// A task the plugin resumed itself (coroutine.running), ended before its
// call's answer came, is left alone when the answer comes
@(test)
test_answer_for_ended_task :: proc(t: ^testing.T) {
	source := `
		local saved
		typo.on("a", function()
			saved = coroutine.running()
			typo.call("wait")
		end)
		typo.on("b", function() coroutine.resume(saved, true, {}) end)
		typo.on("ping", function() typo.send("pong") end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "a", "{}")
	call, ok := next_call(t, p)
	if !testing.expect(t, ok) do return
	post_event(p, "b", "{}")
	answer(p, call.id, true, "{}")
	call_free(call)

	post_event(p, "ping", "{}")
	expect_call(t, p, "pong")
	testing.expect(t, !logged(p, "attempt to call"))
}


// An entry that fails stops the plugin, saying why: its thread ends, and
// nothing it set up runs (its handlers, its timers)
@(test)
test_entry_failure :: proc(t: ^testing.T) {
	source := `
		typo.on("ping", function() typo.send("pong") end)
		typo.after(0, function() typo.send("timer") end)
		error("no good")
	`
	p := start_test_plugin(source)
	defer destroy(p)

	start := time.tick_now()
	for failure(p) == "" && time.tick_since(start) < WAIT {
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, strings.contains(failure(p), "no good"), "%q", failure(p))

	post_event(p, "ping", "{}")
	call, called := next_call(t, p, 300 * time.Millisecond)
	if called {
		testing.expectf(t, false, "the failed plugin made the call %q", call.name)
		call_free(call)
	}

	done := false
	for !done && time.tick_since(start) < WAIT {
		sync.lock(&p.mutex)
		done = p.done
		sync.unlock(&p.mutex)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, done, "the failed plugin's thread runs on")
}


// The problems kept to log a view's tree only when it changes are per view
// the plugin names: at most PROBLEM_VIEWS_MAX of them
@(test)
test_tree_problems_bounded :: proc(t: ^testing.T) {
	source := `
		typo.on("go", function()
		  for view = 1, 200 do
		    local twice = ui.row({}, { ui.text("a", { id = "x" }), ui.text("b", { id = "x" }) })
		    typo._tree(view, twice, "")
		  end
		  typo.send("done")
		end)
	`
	p := start_test_plugin(source)
	defer destroy(p)

	post_event(p, "go", "{}")
	expect_call(t, p, "done")

	// The plugin's thread waits for its inbox once it has sent "done"
	kept := len(p.host.problems)
	testing.expectf(t, kept <= PROBLEM_VIEWS_MAX, "%d views' problems kept", kept)
}


// The log keeps the latest LOG_KEEP lines, oldest first
@(test)
test_log_ring :: proc(t: ^testing.T) {
	p := start_test_plugin(`for i = 1, 300 do print("line " .. i) end typo.send("done")`)
	defer destroy(p)

	expect_call(t, p, "done")
	lines := log_lines(p)
	testing.expect_value(t, len(lines), LOG_KEEP)
	if len(lines) == LOG_KEEP {
		testing.expect_value(t, lines[0].text, "test: line 101")
		testing.expect_value(t, lines[LOG_KEEP - 1].text, "test: line 300")
	}
}


// A callback that never ends is stopped after its time, and the plugin goes
// on, even when it catches the error (pcall, xpcall, a coroutine). One under
// way when the plugin is stopped doesn't hold typo up, not even in Lua's C
// code, where the hook can't reach
@(test)
test_runaway_callbacks :: proc(t: ^testing.T) {
	source := `
		local function spin() local n = 0 while true do n = n + 1 end end
		typo.on("spin", spin)
		typo.on("pcall", function() while true do pcall(spin) end end)
		typo.on("xpcall", function()
			while true do xpcall(spin, function(e) return e end) end
		end)
		typo.on("coroutine", function()
			while true do coroutine.resume(coroutine.create(spin)) end
		end)
		typo.on("find", function()
			string.find(string.rep("a", 3000), ".-.-.-b")
		end)
		typo.on("ping", function() typo.send("pong") end)
	`
	p := start_test_plugin(source, limits = {callback = SHORT_LIMIT})

	for event in ([]string{"spin", "pcall", "xpcall", "coroutine"}) {
		post_event(p, event, "{}")
		post_event(p, "ping", "{}")
		call, ok := next_call(t, p, SHORT_LIMIT + 3 * time.Second)
		testing.expectf(t, ok, "%s isn't stopped", event)
		if ok do call_free(call)
	}

	// Stopped mid-callback, caught in a pcall
	post_event(p, "pcall", "{}")
	time.sleep(50 * time.Millisecond)
	before := time.tick_now()
	destroy(p)
	testing.expect(t, time.tick_since(before) < time.Second)

	// Stopped in a pattern search: left to finish on its own
	q := start_test_plugin(source)
	post_event(q, "find", "{}")
	time.sleep(100 * time.Millisecond)
	before = time.tick_now()
	destroy(q)
	testing.expect(t, time.tick_since(before) < time.Second)
}


// destroy_later doesn't wait for a plugin stuck in Lua's C code: the
// reaper does, until the plugin is left to free itself
@(test)
test_destroy_later :: proc(t: ^testing.T) {
	source := `
		typo.on("find", function()
			string.find(string.rep("a", 1500), ".-.-.-b")
		end)
	`
	p := start_test_plugin(source)
	post_event(p, "find", "{}")
	time.sleep(100 * time.Millisecond)

	before := time.tick_now()
	destroy_later(p)
	testing.expect(t, time.tick_since(before) < 100 * time.Millisecond)

	reaper_shutdown()
}


@(test)
test_processes :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	source := `
		local lines = {}
		typo.process.spawn({
			cmd = { "cmd", "/c", "echo one& echo two" },
			on_stdout = function(line) lines[#lines + 1] = line end,
			on_exit = function(code) typo.send("done", { lines, code }) end,
		})
	`
	p := start_test_plugin(source, {process = true})
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "done"), `[["one","two"],0]`)
}


// A process without a `cwd` starts in the project's folder, else the user's
// home folder: never typo's own (the system folder, where `cd` would print)
@(test)
test_process_folder :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	source := `
		typo.on("go", function()
			typo.process.spawn({
				cmd = { "cmd", "/d", "/c", "cd" },
				on_stdout = function(line) typo.send("cwd", { line }) end,
			})
		end)
	`
	p := start_test_plugin(source, {process = true})
	defer destroy(p)

	// The project's
	tmp, _ := os.temp_directory(context.temp_allocator)
	project := fmt.tprintf(`%s\typo-plugin-folder-%d`, tmp, os.get_pid())
	_ = os.make_directory_all(project)
	defer os.remove_all(project)
	test_root = project
	env.project_root = proc() -> string {return test_root}
	defer env.project_root = nil
	post_event(p, "go", "{}")
	testing.expect_value(t, expect_call(t, p, "cwd"), json_list(project))

	// None: the user's home folder
	test_root = ""
	home, _ := os.user_home_dir(context.temp_allocator)
	post_event(p, "go", "{}")
	testing.expect_value(t, expect_call(t, p, "cwd"), json_list(home))
}


// The project's folder test_process_folder gives, read on the plugin's thread
// after the event it posts
@(private = "file")
test_root: string


// `[text]` as JSON (temp)
@(private = "file")
json_list :: proc(text: string) -> string {
	quoted, _ := json.marshal(text, allocator = context.temp_allocator)
	return fmt.tprintf("[%s]", string(quoted))
}


// A process spawned with `control` is a root (its plugin, view and pid) until
// it ends; without the capability the spawn is refused
@(test)
test_control_roots :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	source := `
		typo.on("go", function()
		  typo.process.spawn({
		    cmd = { "cmd", "/c", "ping -n 3 127.0.0.1 >nul" },
		    control = 7,
		    on_exit = function() typo.send("done") end,
		  })
		  typo.send("started")
		end)
	`
	p := start_test_plugin(source, {process = true, control = true})
	defer destroy(p)

	post_event(p, "go", "{}")
	expect_call(t, p, "started")
	mine := 0
	for r in control_roots() {
		if r.plugin != p do continue

		mine += 1
		testing.expect_value(t, r.view, 7)
		testing.expect(t, r.pid > 0)
	}
	testing.expect_value(t, mine, 1)

	expect_call(t, p, "done", 10 * time.Second)
	for r in control_roots() {
		testing.expect(t, r.plugin != p, "an ended process is no root")
	}

	// Without the capability
	refused := start_test_plugin(`
		local ok, err = pcall(typo.process.spawn, { cmd = { "cmd" }, control = 1 })
		typo.send("refused", { ok = ok, err = tostring(err) })
	`, {process = true})
	defer destroy(refused)
	answer := expect_call(t, refused, "refused")
	testing.expectf(t, strings.contains(answer, "control capability"), "%s", answer)
}


// JSON is UTF-8: bytes of a Lua string that aren't become U+FFFD, and
// characters pass whole
@(test)
test_json_invalid_utf8 :: proc(t: ^testing.T) {
	p := start_test_plugin(`typo.send("done", { "a\255b\192", "é→" })`)
	defer destroy(p)

	want := `["a` + "\uFFFD" + `b` + "\uFFFD" + `","é→"]`
	testing.expect_value(t, expect_call(t, p, "done"), want)
}


// A line longer than the process's line_max comes as its start, marked cut,
// the rest dropped; the lines after it come whole
@(test)
test_process_long_lines :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	source := `
		local lines = {}
		typo.process.spawn({
			cmd = { "cmd", "/c", "echo 0123456789abcdef& echo short" },
			line_max = 8,
			on_stdout = function(line, _, cut) lines[#lines + 1] = { line, cut } end,
			on_exit = function() typo.send("done", lines) end,
		})
	`
	p := start_test_plugin(source, {process = true})
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "done"), `[["01234567",true],["short",false]]`)
}


// A process writing faster than its plugin reads waits for it: its lines in
// the inbox stay few, and none is lost
@(test)
test_process_lines_bounded :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	// The lines from a file, a few big writes: cmd's echo makes one for each,
	// which takes it minutes where other programs want the processors too
	dir, _ := os.make_directory_temp("", "typo_plugin_lines_*", context.temp_allocator)
	defer os.remove_all(dir)
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 20000 do fmt.sbprintf(&sb, "%d\r\n", i)
	path := fmt.tprintf("%s/lines.txt", dir)
	testing.expect(t, os.write_entire_file(path, sb.buf[:]) == nil)

	source := `
		local count = 0
		typo.process.spawn({
			cwd = [[DIR]],
			cmd = { "cmd", "/c", "type lines.txt" },
			on_stdout = function(line)
				count = count + 1
				if line == "1" then
					local start = os.clock()
					while os.clock() - start < 1 do end
				end
			end,
			on_exit = function() typo.send("done", { count }) end,
		})
	`
	source, _ = strings.replace(source, "DIR", dir, 1, context.temp_allocator)
	p := start_test_plugin(source, {process = true})
	defer destroy(p)

	// While the plugin is busy with its first line
	time.sleep(700 * time.Millisecond)
	lines := 0
	sync.lock(&p.mutex)
	for m in p.inbox {
		_, is_line := m.(Msg_Line)
		if is_line do lines += 1
	}
	sync.unlock(&p.mutex)
	testing.expectf(t, lines <= 256, "%d lines waiting", lines)

	testing.expect_value(t, expect_call(t, p, "done", SLOW_WAIT), `[20000]`)
}


// A process that doesn't read its stdin doesn't hold its plugin up: writes go
// to its writer. Stopped while its thread is stuck in Lua's C code, the
// plugin's processes end at once
@(test)
test_process_writes_and_stuck_stop :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	source := `
		typo.on("go", function()
			local proc = typo.process.spawn({ cmd = { "ping", "-n", "30", "127.0.0.1" } })
			typo.send("written", { proc:write(string.rep("x", 4 * 1024 * 1024)) })
		end)
		typo.on("find", function()
			string.find(string.rep("a", 3000), ".-.-.-b")
		end)
	`
	p := start_test_plugin(source, {process = true})

	post_event(p, "go", "{}")
	testing.expect_value(t, expect_call(t, p, "written"), `[true]`)
	sync.lock(&p.mutex)
	pid := len(p.processes) > 0 ? process.process_pid(&p.processes[0].handle) : 0
	sync.unlock(&p.mutex)
	testing.expect(t, pid > 0)

	post_event(p, "find", "{}")
	time.sleep(100 * time.Millisecond)
	destroy(p)
	testing.expect(t, process.wait_for_exit(pid, 3000), "the process outlived its plugin")
}


@(test)
test_manifest :: proc(t: ^testing.T) {
	m, problem := manifest_parse(#load("builtin/agent/plugin.toml", string))
	defer manifest_destroy(&m)

	testing.expect_value(t, problem, "")
	testing.expect_value(t, m.name, "agent")
	testing.expect_value(t, m.entry, "init")
	testing.expect(t, m.caps.process)
	testing.expect_value(t, m.caps.fs, Fs_Access.Project)
	testing.expect_value(t, len(m.commands), 4)
	if len(m.commands) > 0 {
		testing.expect_value(t, m.commands[0].id, "open")
		testing.expect_value(t, m.commands[0].name, "Agent: Open pane")
	}

	// Its settings, with their defaults as JSON
	testing.expect_value(t, len(m.settings), 5)
	if len(m.settings) == 5 {
		testing.expect_value(t, m.settings[0].key, "command")
		testing.expect_value(t, m.settings[0].type, Setting_Type.List)
		testing.expect_value(t, m.settings[0].default, `["claude-agent-acp"]`)
		testing.expect_value(t, m.settings[1].key, "model")
		testing.expect_value(t, m.settings[1].default, `""`)
		testing.expect_value(t, m.settings[3].key, "history_count")
		testing.expect_value(t, m.settings[3].default, "30")
	}

	// One written for a newer typo is refused
	newer, why := manifest_parse("name = \"x\"\napi = 2\n")
	defer manifest_destroy(&newer)
	testing.expectf(t, strings.contains(why, "newer typo"), "%q", why)
}
