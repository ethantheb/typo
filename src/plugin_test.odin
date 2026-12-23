package editor

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

import "gfx"
import "localpath"
import "plugins"

// Plugins in the app, with plugins that have no thread (what they hand over
// put in their outbox by the test): the API's gates, where panes.open may
// reach, trees going only to their own plugin's views, and the frame's budget


// A plugin without a thread, as plugins.destroy frees it
@(private)
fake_plugin :: proc(name: string, caps: plugins.Capabilities = {}) -> ^plugins.Plugin {
	context.allocator = runtime.heap_allocator()
	p := new(plugins.Plugin)
	p.name = strings.clone(name)
	p.manifest.caps = caps
	return p
}


// A tree of one column, on the heap as the plugin's thread makes them
@(private)
fake_tree :: proc() -> ^plugins.Tree {
	t := new(plugins.Tree, runtime.heap_allocator())
	t.nodes = make([]plugins.Node, 1, virtual.arena_allocator(&t.arena))
	return t
}


// Whether the plugin was sent back a tree to free
@(private = "file")
freed_tree :: proc(p: ^plugins.Plugin, tree: ^plugins.Tree) -> bool {
	sync.guard(&p.mutex)
	for m in p.inbox {
		x, is_free := m.(plugins.Msg_Free_Tree)
		if is_free && x.tree == tree {
			return true
		}
	}
	return false
}


@(test)
test_plugin_api_gates :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p := fake_plugin("gates")
	defer plugins.destroy(p)

	// A call needing a capability the manifest doesn't grant
	ok, result := api_run(p, "editor.current", "{}")
	testing.expect(t, !ok)
	testing.expectf(t, strings.contains(result, "fs capability"), "%s", result)

	// The clipboard's commands, and those for a person at the keys
	cases := [][2]string {
		{"paste", "clipboard capability"},
		{"copy", "clipboard capability"},
		{"find_file", "person at the keys"},
		{"restart_typo", "person at the keys"},
		{"quit", "person at the keys"},
		{"new_window", "person at the keys"},
		{"command_palette", "person at the keys"},
	}
	for c in cases {
		args := fmt.tprintf(`{{"command":%q}}`, c[0])
		ok, result = api_run(p, "commands.run", args)
		testing.expectf(t, !ok, "%s ran", c[0])
		testing.expectf(t, strings.contains(result, c[1]), "%s: %s", c[0], result)
	}

	// With the clipboard, still not those for a person
	p.manifest.caps.clipboard = true
	ok, result = api_run(p, "commands.run", `{"command":"find_file"}`)
	testing.expect(t, !ok)

	ok, result = api_run(p, "no.such", "{}")
	testing.expect(t, !ok)
}


// panes.open, prepared on the plugin's thread: in the project with no
// capability, where a path really leads deciding, outside with fs = "any"
@(test)
test_plugin_open_file_reach :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_root := g.workspace.root
	defer {
		g.workspace.root = saved_root
		api_destroy()
	}

	// A project with a file, and a file beside it
	tmp := os.temp_directory(context.temp_allocator) or_else "."
	folder := fmt.tprintf("typo-plugin-reach-%d", os.get_pid())
	base, _ := filepath.join({tmp, folder}, context.temp_allocator)
	project, _ := filepath.join({base, "project"}, context.temp_allocator)
	inside, _ := filepath.join({project, "a.txt"}, context.temp_allocator)
	outside, _ := filepath.join({base, "outside.txt"}, context.temp_allocator)
	os.make_directory_all(project)
	defer os.remove_all(base)
	_ = os.write_entire_file(inside, transmute([]u8)string("a"))
	_ = os.write_entire_file(outside, transmute([]u8)string("b"))

	g.workspace.root = project
	api_follow_project()
	p := fake_plugin("reach")
	defer plugins.destroy(p)

	// In the project, relative or not
	out, problem := api_prepare(p, "panes.open", `{"path":"a.txt"}`)
	testing.expect_value(t, problem, "")
	testing.expectf(t, strings.contains(out, "a.txt"), "%s", out)
	absolute := fmt.tprintf(`{{"path":%q}}`, inside)
	_, problem = api_prepare(p, "panes.open", absolute)
	testing.expect_value(t, problem, "")

	// Out of it, by ".." or by name; a folder isn't a file
	refused := []string {
		`{"path":"../outside.txt"}`,
		`{"path":"sub/../../outside.txt"}`,
		fmt.tprintf(`{{"path":%q}}`, outside),
	}
	for args in refused {
		_, problem = api_prepare(p, "panes.open", args)
		testing.expectf(t, strings.contains(problem, `fs = "any"`), "%s: %q", args, problem)
	}
	_, problem = api_prepare(p, "panes.open", fmt.tprintf(`{{"path":%q}}`, project))
	testing.expectf(t, strings.contains(problem, "folder"), "%q", problem)

	// With fs = "any", anywhere
	p.manifest.caps.fs = .Any
	out, problem = api_prepare(p, "panes.open", fmt.tprintf(`{{"path":%q}}`, outside))
	testing.expect_value(t, problem, "")
	testing.expectf(t, strings.contains(out, "outside.txt"), "%s", out)
}


// A path a plugin gives files.open or panes.open (an agent's request, a link
// in what it shows) that names another machine's share or a device is refused
// before anything looks at it, whatever the plugin's fs; a link to one in a
// plugin's text asks first. The hosts are this computer's own, so nothing
// would leave it even if one were looked at
@(test)
test_plugin_paths_stay_local :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	root := temp_project("plugin-local-paths")
	defer os.remove_all(root)
	defer {
		close_test_project()
		api_destroy()
	}
	open_project(root)
	api_follow_project()

	p := fake_plugin("local", {fs = .Project})
	defer plugins.destroy(p)
	defer plugin_files_forget(nil)

	refused := []string {
		`\\127.0.0.1\typo-no-share\a.txt`,
		`//localhost/typo-no-share/a.txt`,
		`/\127.0.0.1\typo-no-share\a.txt`,
		`\\?\UNC\127.0.0.1\typo-no-share\a.txt`,
		`\??\UNC\127.0.0.1\typo-no-share\a.txt`,
		`\\.\pipe\typo-no-pipe`,
		`CON`,
		`sub\nul.txt`,
		`C:a.txt`,
		`a.txt:stream`,
	}
	for fs in ([]plugins.Fs_Access{.Project, .Any}) {
		p.manifest.caps.fs = fs
		for path in refused {
			for call in ([]string{"files.open", "panes.open"}) {
				_, problem := api_prepare(p, call, fmt.tprintf(`{{"path":%q}}`, path))
				local := strings.contains(problem, "isn't a path to a file on this computer")
				testing.expectf(t, local, "%s %s (%v): %q", call, path, fs, problem)
			}
		}
	}

	// A process's folder too
	p.manifest.caps.process = true
	for path in refused[:5] {
		args := fmt.tprintf(`{{"command":"x","cwd":%q}}`, path)
		_, problem := api_prepare(p, "terminal.run", args)
		local := strings.contains(problem, "isn't a path to a file on this computer")
		testing.expectf(t, local, "terminal.run in %s: %q", path, problem)
	}

	// Through a link in the project to another machine (a junction, which
	// needs no privilege to make)
	remote := in_dir(root, "remote")
	_ = os.make_directory(remote)
	if !localpath.make_junction(remote, `\??\UNC\typo-test.invalid\s\`) {
		testing.fail_now(t, "no junction to a share could be made here")
	}
	through := []string{`remote\a.txt`, in_dir(remote, "a.txt"), `remote`}
	calls := []string{"files.open", "panes.open", "terminal.run"}
	for path in through {
		for call in calls {
			if call == "terminal.run" && path != `remote` do continue

			args := fmt.tprintf(`{{"command":"x","path":%q,"cwd":%q}}`, path, path)
			_, problem := api_prepare(p, call, args)
			linked := strings.contains(problem, "leads through a link to another computer")
			testing.expectf(t, linked, "%s %s: %q", call, path, problem)
		}
	}

	// From the root of a drive without a project: no project to take it from
	_, problem := plugin_full_path("", `\x.txt`)
	testing.expect_value(t, problem, "a relative path needs a project open")

	// A link in a plugin's text to another machine asks first, one that names
	// no file does nothing; a file in the project opens
	defer {
		dialog_close()
		action_destroy(g.pending)
		g.pending = nil
	}
	Link :: struct {
		url:   string,
		asked: bool,
	}
	links := []Link {
		{`\\host\s\a.md`, true},
		{`//host/s/a.md`, true},
		{`CON`, false},
		{`C:a.md`, false},
		{`%5C%3F%3F%5CUNC%5Chost%5Cs%5Ca.md`, false},
	}
	for link in links {
		dialog_close()
		open_plugin_link(link.url)
		_, asked := g.dialog.purpose.(Opening_Link)
		was_asked := g.dialog.open && asked
		testing.expectf(t, was_asked == link.asked, "%s: asked %v", link.url, was_asked)
		testing.expectf(t, g.pending == nil, "%s: %v", link.url, g.pending)
	}
	dialog_close()
	open_plugin_link("docs/a.md")
	opened, is_open := g.pending.(Open_File)
	testing.expectf(t, is_open && path_within(string(opened), root), "%v", g.pending)
}


// A call the plugin may not make is refused before its arguments are looked
// at, and a path outside the project gets one answer whatever is there: a
// plugin without `fs` learns nothing of the disk outside the project, and
// nothing there is looked at for it
@(test)
test_plugin_calls_refused_before_the_disk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-refused")
	beside := temp_project("plugin-refused-beside")
	defer os.remove_all(root)
	defer os.remove_all(beside)
	defer {
		close_test_project()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	bare := fake_plugin("bare")
	defer plugins.destroy(bare)

	// Without the capability: that, not what the disk says of the path
	calls := [?][3]string {
		{"files.open", "fs", `{"path":"missing.txt"}`},
		{"files.apply", "fs", `{"edits":1}`},
		{"editor.current", "fs", `{}`},
		{"terminal.run", "process", `{"command":"x","cwd":"no-such-folder"}`},
	}
	for call in calls {
		out, problem := api_prepare(bare, call[0], call[2])
		needs := fmt.tprintf("%s needs the %s capability", call[0], call[1])
		testing.expectf(t, out == "" && problem == needs, "%s: %q, %q", call[0], out, problem)
	}

	// A command without `fs` doesn't have the project's folder looked at
	out, problem := api_prepare(bare, "commands.run", `{"command":"find_next"}`)
	testing.expect_value(t, problem, "")
	real_root := fmt.tprintf("%q", resolved_path(root))
	testing.expectf(t, !strings.contains(out, real_root), "%s", out)

	// Outside the project: a file, a missing one, a folder, a missing folder,
	// and through a link to another machine
	_ = write_in(beside, "there.txt", "x")
	outside := make([dynamic]string, context.temp_allocator)
	append(&outside, in_dir(beside, "there.txt"), in_dir(beside, "missing.txt"))
	append(&outside, beside, in_dir(beside, "no-folder", "a.txt"))
	when ODIN_OS == .Windows {
		remote := in_dir(beside, "remote")
		_ = os.make_directory(remote)
		made := localpath.make_junction(remote, `\??\UNC\typo-test.invalid\s\`)
		if !testing.expect(t, made, "no junction to a share could be made here") do return
		append(&outside, in_dir(remote, "a.txt"))
	}
	reader := fake_plugin("reader", {fs = .Project})
	defer plugins.destroy(reader)
	for path in outside {
		args := fmt.tprintf(`{{"path":%q}}`, path)
		want := fmt.tprintf(`%s is outside the project, which needs fs = "any"`, path)
		_, problem = api_prepare(bare, "panes.open", args)
		testing.expect_value(t, problem, want)
		_, problem = api_prepare(reader, "files.open", args)
		testing.expect_value(t, problem, want)
	}

	// In it all the same: in another case on Windows, and named as it leads
	_ = write_in(root, "a.txt", "x")
	inside := make([dynamic]string, context.temp_allocator)
	append(&inside, in_dir(root, "a.txt"), in_dir(resolved_path(root), "a.txt"))
	when ODIN_OS == .Windows {
		append(&inside, strings.to_upper(in_dir(root, "a.txt"), context.temp_allocator))
	}
	for path in inside {
		_, problem = api_prepare(bare, "panes.open", fmt.tprintf(`{{"path":%q}}`, path))
		testing.expectf(t, problem == "", "%s: %q", path, problem)
	}
}


// A tree goes to its view only from the plugin that owns it; one for another
// plugin's view goes back to be freed
@(test)
test_plugin_trees_reach_own_views :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_host := plugin_host
	plugin_host = {}
	defer {
		delete(plugin_host.list)
		delete(plugin_host.outs)
		plugin_host = saved_host
		api_destroy()
	}

	owner := fake_plugin("owner")
	other := fake_plugin("other")
	defer plugins.destroy(owner)
	defer plugins.destroy(other)
	append(&plugin_host.list, owner, other)

	// A view of the owner's, not shown, the only pane
	saved_open := g.panes.open
	g.panes.open = {}
	defer {
		delete(g.panes.open)
		g.panes.open = saved_open
	}
	v := new(Plugin_View)
	v.plugin = owner
	v.id = 41
	v.kind = strings.clone("k")
	pane := panes_add_plugin(v)
	defer pane_close(pane, ask = false)

	// Both hand a tree to it
	mine, theirs := fake_tree(), fake_tree()
	plugins.outbox_push(owner, plugins.Out_Tree{view = 41, tree = mine})
	plugins.outbox_push(other, plugins.Out_Tree{view = 41, tree = theirs})
	plugins_frame()

	testing.expect(t, v.tree == mine)
	testing.expect(t, freed_tree(other, theirs))
	testing.expect(t, !freed_tree(owner, mine))
}


// More than a frame's share of outputs waits for the next frame, which is
// asked for at once
@(test)
test_plugin_frame_budget :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_host := plugin_host
	plugin_host = {}
	defer {
		delete(plugin_host.list)
		delete(plugin_host.outs)
		plugin_host = saved_host
		api_destroy()
	}

	p := fake_plugin("busy")
	defer plugins.destroy(p)
	append(&plugin_host.list, p)

	// Calls typo doesn't have, answered with a problem
	for i in 0 ..< 100 {
		call := plugins.Out_Call {
			id   = u64(i + 1),
			name = strings.clone("no.such", runtime.heap_allocator()),
			json = strings.clone("{}", runtime.heap_allocator()),
		}
		plugins.outbox_push(p, call)
	}

	plugins_frame()
	testing.expect(t, plugins_busy())
	testing.expect(t, len(p.outbox) > 0 && len(p.outbox) < 100)

	for _ in 0 ..< 10 {
		if !plugins_busy() do break
		plugins_frame()
	}
	testing.expect(t, !plugins_busy())
	testing.expect_value(t, len(p.outbox), 0)
	testing.expect_value(t, len(p.inbox), 100)
}


// JSON from plugins and the session is checked without parsing text nested
// deeper than the parser's recursion may go
@(test)
test_plugin_json_depth :: proc(t: ^testing.T) {
	testing.expect(t, json_valid(`{"a":[1,{"b":"]]]"}]}`))
	testing.expect(t, json_valid(" [1] "))
	testing.expect(t, !json_valid(`{oops`))
	testing.expect(t, !json_valid(""))

	// One value of plain JSON: nothing after it, nothing of JSON5's
	testing.expect(t, !json_valid(`null,"view":999`))
	testing.expect(t, !json_valid(`{a:1}`))

	deep := strings.concatenate(
		{
			strings.repeat("[", JSON_DEPTH_MAX + 1, context.temp_allocator),
			strings.repeat("]", JSON_DEPTH_MAX + 1, context.temp_allocator),
		},
		context.temp_allocator,
	)
	testing.expect(t, !json_valid(deep))

	// Brackets in strings don't nest
	quoted := fmt.tprintf(`"%s"`, strings.repeat("[", 10_000, context.temp_allocator))
	testing.expect(t, json_valid(quoted))
}


// A notice from a plugin waits while the user is asked something: shown, it
// would take the place of the question
@(test)
test_plugin_notify_waits :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p := fake_plugin("notes")
	defer plugins.destroy(p)
	defer {
		dialog_close()
		api_destroy()
	}

	show_notice("A question", "Answer it first")
	ok, result := api_run(p, "notify", `{"title":"Plugin","text":"Done"}`)
	testing.expectf(t, ok, "%s", result)
	testing.expect_value(t, g.dialog.title, "A question")

	// Commands wait for the answer too
	ok, result = api_run(p, "commands.run", `{"command":"toggle_sidebar"}`)
	testing.expectf(t, !ok && strings.contains(result, "being asked"), "%s", result)

	// Answered: the notice shows
	dialog_close()
	api_notices_frame()
	testing.expect_value(t, g.dialog.title, "Plugin")
	testing.expect_value(t, g.dialog.message, "Done")
}


// A view's open event is JSON whatever its kind and the state the session
// kept: state that isn't JSON goes as null
@(test)
test_plugin_view_open_json :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p := fake_plugin("json")
	defer plugins.destroy(p)

	v := plugin_view_new("json", "a \"kind\"\a")
	defer {
		plugin_view_destroy(v)
		free(v)
	}
	v.state = strings.clone(`null,"view":999`)
	plugin_view_attach(v, p)

	event := ""
	for m in p.inbox {
		x, is_event := m.(plugins.Msg_Event)
		if is_event && x.name == "view_open" {
			event = x.json
		}
	}
	testing.expectf(t, json_valid(event), "%s", event)
	testing.expectf(t, strings.contains(event, `"saved":null}`), "%s", event)
	testing.expectf(t, !strings.contains(event, "999"), "%s", event)
}


// A primary button's label is on_accent over the accent, accent_hover under
// the pointer
@(test)
test_plugin_button_colors :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := gfx.theme
	defer gfx.theme = saved

	for key in ([]string{"typo-dark", "typo-light"}) {
		gfx.theme = gfx.theme_by_name(key)
		bg, fg := button_colors(primary = true, enabled = true, hovered = false)
		testing.expect_value(t, bg, gfx.theme.accent)
		testing.expect_value(t, fg, gfx.theme.on_accent)

		bg, fg = button_colors(primary = true, enabled = true, hovered = true)
		testing.expect_value(t, bg, gfx.theme.accent_hover)
		testing.expect_value(t, fg, gfx.theme.on_accent)
	}
}


// A plugin's select lists every option it may have, the chosen one checked
@(test)
test_plugin_select_menu_lists_all :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	options := make([]plugins.Option, plugins.SELECT_MAX_OPTIONS, context.temp_allocator)
	for &o, i in options {
		o.value = fmt.tprintf("v%d", i)
		o.label = fmt.tprintf("Option %d", i)
	}
	n := plugins.Node {
		id      = "pick",
		kind    = .Select,
		options = options,
		value   = "v40",
	}
	v := Plugin_View {
		id = 1,
	}

	open_plugin_menu(&v, &n, {10, 10})
	defer menu_close()

	testing.expect_value(t, g.menu.count, plugins.SELECT_MAX_OPTIONS)
	testing.expect(t, g.menu.items[40].checked)
	testing.expect_value(t, g.menu.choice.values[63], "v63")
}


// Every call's arguments are decoded on the plugin's thread: what the UI
// thread gets is the call's own fields, a few bytes, however much the plugin
// sent; a call typo doesn't have goes nowhere
@(test)
test_plugin_args_decoded_on_plugins_thread :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	p := fake_plugin("junk")
	defer plugins.destroy(p)
	defer api_destroy()

	junk := strings.repeat(`{"a":[1,2,{"b":"c"}]},`, 20_000, context.temp_allocator)
	args := fmt.tprintf(`{{"view":0,"id":1,"junk":[%s0]}}`, junk)

	out, problem := api_prepare(p, "panes.close_view", args)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, out, `{"view":0}`)

	for call in API {
		testing.expectf(t, call.prepare != nil, "%s has no prepare", call.name)

		out, problem = api_prepare(p, call.name, args)
		handed := problem == "" && out != ""
		small := len(out) < 1024 && !strings.contains(out, "junk")
		testing.expectf(t, problem != "" || handed && small, "%s: %d bytes", call.name, len(out))
	}

	_, problem = api_prepare(p, "no.such", args)
	testing.expectf(t, strings.contains(problem, "no call"), "%q", problem)
}


// The frame's budget is checked after every output: past it, the rest waits
@(test)
test_plugin_budget_after_each_output :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_host := plugin_host
	saved_budget := plugin_frame_budget
	plugin_host = {}
	defer {
		delete(plugin_host.list)
		delete(plugin_host.outs)
		plugin_host = saved_host
		plugin_frame_budget = saved_budget
		api_destroy()
	}

	p := fake_plugin("slow")
	defer plugins.destroy(p)
	append(&plugin_host.list, p)
	for i in 0 ..< 20 {
		call := plugins.Out_Call {
			id   = u64(i + 1),
			name = strings.clone("no.such", runtime.heap_allocator()),
			json = strings.clone("{}", runtime.heap_allocator()),
		}
		append(&p.outbox, plugins.Output(call))
	}

	// No time at all: the first output only
	plugin_frame_budget = 0
	plugins_frame()
	testing.expect_value(t, len(p.inbox), 1)
	testing.expect(t, plugins_busy())

	plugin_frame_budget = saved_budget
	for _ in 0 ..< 10 {
		if !plugins_busy() do break
		plugins_frame()
	}
	testing.expect_value(t, len(p.inbox), 20)
}


// Tooltips, a pane's title and a select's options in its menu, which the
// tree's words don't count, are cut
@(test)
test_plugin_uncounted_text_cut :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	huge := strings.repeat("word ", 200_000, context.temp_allocator)
	testing.expect(t, len(plugin_tip(huge)) <= PLUGIN_TIP_MAX + len("…"))
	testing.expect(t, len(plugin_label(huge)) <= PLUGIN_LABEL_MAX + len("…"))
	testing.expect_value(t, plugin_tip("short"), "short")

	// The select's options as its menu lists them
	options := make([]plugins.Option, plugins.SELECT_MAX_OPTIONS, context.temp_allocator)
	for &o, i in options {
		o.value = fmt.tprintf("v%d", i)
		o.label = huge
		o.tip = huge
	}
	n := plugins.Node {
		id      = "pick",
		kind    = .Select,
		options = options,
	}
	v := Plugin_View {
		id = 1,
	}
	listed := menu_select(&n)
	open_plugin_menu(&v, &listed, {10, 10})
	defer menu_close()
	for i in 0 ..< g.menu.count {
		testing.expect(t, len(g.menu.items[i].label) <= PLUGIN_LABEL_MAX + len("…"))
		testing.expect(t, len(g.menu.choice.tips[i]) <= PLUGIN_TIP_MAX + len("…"))
	}

	// A pane's title
	p := fake_plugin("titles")
	defer plugins.destroy(p)
	tv := plugin_view_new("titles", "k")
	defer {
		plugin_view_destroy(tv)
		free(tv)
	}
	tv.plugin = p
	tree := fake_tree()
	tree.title = huge
	plugin_view_set_tree(tv, tree)
	testing.expect(t, len(plugin_view_title(tv)) <= PLUGIN_LABEL_MAX + len("…"))
}


// Selecting in plain code costs the frame's budget what its selected lines
// take (a row each) and a text per chunk of lines, not two elements a line
@(test)
test_plugin_code_select_cost :: proc(t: ^testing.T) {
	text := strings.repeat("let x = 1\n", 2_000, context.temp_allocator)
	nodes := []plugins.Node{{kind = .Code, id = "code", text = text}}
	tree := plugins.Tree {
		nodes = nodes,
	}
	v := Plugin_View {
		tree = &tree,
	}
	v.select.node = "code"
	v.select.anchor = {5, 4}
	v.select.caret = {5, 5}

	cost := code_select_cost(nil, &v)
	testing.expectf(t, cost > 0 && cost < 100, "costs %d", cost)
}


// The palette lists a running plugin's commands, not those of one whose code
// failed (its thread has ended), as it doesn't list a disabled one's
@(test)
test_plugin_failed_commands_hidden :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved_host := plugin_host
	plugin_host = {}
	working := fake_plugin("working")
	broken := fake_plugin("broken")
	commands := []plugins.Command_Spec{{id = "go", name = "Go"}}
	working.manifest.commands = commands
	broken.manifest.commands = commands
	defer {
		working.manifest.commands = nil
		broken.manifest.commands = nil
		plugins.destroy(working)
		plugins.destroy(broken)
		delete(plugin_host.list)
		plugin_host = saved_host
	}
	append(&plugin_host.list, working, broken)

	sync.lock(&broken.mutex)
	broken.failed = strings.clone("broke", runtime.heap_allocator())
	sync.unlock(&broken.mutex)

	listed := make([dynamic]Plugin_Command, context.temp_allocator)
	plugin_commands_list(&listed)
	testing.expect_value(t, len(listed), 1)
	if len(listed) == 1 do testing.expect(t, listed[0].plugin == working)
}


// A plugin's thread left running at the end finds nothing to call back into
@(test)
test_plugin_gate_closes :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := plugin_host.control
	plugin_host.control = "TYPO_IPC=x"
	plugin_gate.closed = false // open, as plugins_init leaves it
	defer {
		plugin_host.control = saved
		plugin_gate.closed = false
	}

	vars := plugin_control_env()
	testing.expect(t, len(vars) == 1 && vars[0] == "TYPO_IPC=x")

	plugin_gate_close()
	testing.expect(t, plugin_control_env() == nil)
}
