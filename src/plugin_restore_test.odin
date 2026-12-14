package editor

// Plugins across restarts and removals: plugin panes kept in the project's
// state and restored (waiting for their plugin, dropped cleanly when it is
// gone, off or broken), plugins found between runs, the [plugins] settings
// kept whatever is installed, palette recents of plugins' commands, and
// files and terminals for plugins through the API

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"
import "git"
import "plugins"
import "textedit"


// The plugin pane open, if any
@(private = "file")
plugin_pane :: proc() -> (^Pane, ^Plugin_View) {
	for pane in g.panes.open {
		if v, is_view := pane.content.(^Plugin_View); is_view {
			return pane, v
		}
	}
	return nil, nil
}


// Whether the plugin was told of a view, with `part` in what it was told
@(private = "file")
told_view_open :: proc(p: ^plugins.Plugin, part: string) -> bool {
	sync.guard(&p.mutex)
	for m in p.inbox {
		x, is_event := m.(plugins.Msg_Event)
		if is_event && x.name == "view_open" && strings.contains(x.json, part) {
			return true
		}
	}
	return false
}


@(private = "file")
Restore_Case :: enum {
	Present,
	Failed,
	Disabled,
	Removed,
}


// A plugin pane beside a file is kept with the project's state, with what
// its plugin set; opened again it waits for its plugin and is told with
// that. If the plugin is broken, turned off or gone, the pane is dropped:
// the file fills the window and has the focus
@(test)
test_plugin_panes_restored :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-restore")
	defer os.remove_all(root)
	file := in_dir(root, "a.txt")
	_ = os.write_entire_file(file, transmute([]u8)string("a\n"))

	saved_restore := g.settings.user.restore_session
	g.settings.user.restore_session = true
	g.project.restored = true
	settings_resolve(&g.settings)
	saved_host := plugin_host
	plugin_host = {started = true}
	defer {
		g.settings.user.restore_session = saved_restore
		plugin_settings_destroy(&g.settings.plugins)
		settings_resolve(&g.settings)
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		for p in plugin_host.list do plugins.destroy(p)
		delete(plugin_host.list)
		delete(plugin_host.outs)
		for name in plugin_host.disabled do delete(name)
		delete(plugin_host.disabled)
		plugin_host = saved_host
		api_destroy()
	}

	for c in Restore_Case {
		p := fake_plugin("rp")
		append(&plugin_host.list, p)

		// A file, and the plugin's pane beside it with its state and title
		open_project(root)
		panes_open_file(file)
		pane := plugin_pane_open(p, "agent", .Right)
		v := pane.content.(^Plugin_View)
		set_string(&v.title, "Agent · Talk")
		state := fmt.tprintf(`{{"view":%d,"state":{{"session_id":"s1"}}}}`, v.id)
		ok, result := api_run(p, "panes.set_state", state)
		testing.expectf(t, ok, "%s", result)

		// A state past 4 KB is refused
		filler := strings.repeat("x", 5000, context.temp_allocator)
		big := fmt.tprintf(`{{"view":%d,"state":{{"x":%q}}}}`, v.id, filler)
		ok, result = api_run(p, "panes.set_state", big)
		testing.expectf(t, !ok && strings.contains(result, "4 KB"), "%s", result)
		project_leave()

		data, _ := os.read_entire_file(project_file(root, PROJECT_SESSION), context.temp_allocator)
		testing.expectf(t, strings.contains(string(data), `"plugin": "rp"`), "%v: %s", c, data)

		// What became of the plugin
		switch c {
		case .Present:
		case .Failed:
			sync.lock(&p.mutex)
			p.failed = strings.clone("broke", runtime.heap_allocator())
			sync.unlock(&p.mutex)
		case .Disabled:
			plugin_set_disabled(&g.settings.plugins, "rp", true)
			plugins_settings_changed()
			testing.expect(t, plugin_named("rp") == nil, "a plugin turned off stops")
		case .Removed:
			plugins.destroy(p)
			clear(&plugin_host.list)
		}

		// Opened again: the pane waits under its title, then the plugin
		// takes it or it goes
		open_project(root)
		_, waiting := plugin_pane()
		testing.expectf(t, waiting != nil && waiting.plugin == nil, "%v: no pane waits", c)
		if waiting != nil do testing.expect_value(t, waiting.title, "Agent · Talk")
		plugins_frame()

		restored, rv := plugin_pane()
		if c == .Present {
			testing.expect(t, rv != nil && rv.plugin == p, "the plugin takes its pane")
			testing.expect(t, told_view_open(p, `"saved":{"session_id":"s1"}`))
			testing.expect(t, restored != nil && pane_shown(restored))
		} else {
			testing.expectf(t, restored == nil, "%v: the pane stays", c)
			files := pane_with_file(file)
			root_pane := g.panes.root != nil ? g.panes.root.pane : nil
			testing.expectf(t, root_pane == files, "%v: the file doesn't fill the window", c)
			testing.expectf(t, g.panes.focused == files, "%v: the focus isn't on the file", c)
		}
		project_leave()

		// Turned on again for the next case: found again next frame (not
		// here, where the plugin is made by hand)
		plugin_set_disabled(&g.settings.plugins, "rp", false)
		plugins_settings_changed()
		if c == .Disabled do testing.expect(t, plugin_host.refind, "turned on: not found again")
		plugin_host.refind = false
		for q in plugin_host.list do plugins.destroy(q)
		clear(&plugin_host.list)
	}
}


// Plugins found as typo starts: a pane of a plugin added since the session
// was saved is taken once its plugin starts and draws it; a pane of a plugin
// whose manifest became invalid is dropped, and the settings window's list
// says why
@(test)
test_plugins_found_between_runs :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugins-found")
	defer os.remove_all(root)

	// A user's plugins folder beside settings.toml: one good, one broken
	late := in_dir(root, "plugins", "late")
	broken := in_dir(root, "plugins", "broken")
	write_in(late, "plugin.toml", "name = \"late\"\nentry = \"init\"\n")
	write_in(late, "init.lua", `typo.ui.register_pane("k", {
		render = function() return ui.text("late pane") end,
	})`)
	write_in(broken, "plugin.toml", "name = \"broken\"\napi = 99\n")

	saved_path := g.settings.path
	g.settings.path = in_dir(root, "settings.toml")
	saved_host := plugin_host
	plugin_host = {}
	defer {
		panes_destroy()
		plugins_destroy()
		plugin_host = saved_host
		g.settings.path = saved_path
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
	}

	// Their panes, as restored
	open_project(root)
	for name in ([]string{"late", "broken"}) {
		v := plugin_view_new(name, "k")
		v.restored = true
		pane_show(panes_add_plugin(v))
	}

	// Found, started, and drawn or dropped
	plugins_init()
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		plugins_frame()
		_, v := plugin_pane()
		dropped := len(g.panes.open) == 1
		if dropped && v != nil && v.tree != nil {
			break
		}
		time.sleep(2 * time.Millisecond)
	}

	_, v := plugin_pane()
	testing.expect_value(t, len(g.panes.open), 1)
	if testing.expect(t, v != nil && v.tree != nil, "the new plugin's pane isn't drawn") {
		testing.expect_value(t, v.name, "late")
		testing.expect_value(t, v.tree.nodes[0].text, "late pane")
	}

	// The settings window's list: both, the broken one with its problem
	problem := ""
	names := make([dynamic]string, context.temp_allocator)
	for f in plugin_host.catalog {
		append(&names, f.name)
		if f.name == "broken" do problem = f.problem
	}
	testing.expectf(t, slice.contains(names[:], "late"), "%v", names)
	testing.expectf(t, strings.contains(problem, "newer typo"), "%q", problem)
}


// Writes a file in a folder, making the folder
@(private = "file")
write_in :: proc(dir, name, text: string) {
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(in_dir(dir, name), transmute([]u8)text)
}


// [plugins] in settings.toml: the disabled list and each plugin's table read
// and written back as they were, tables of plugins that aren't installed
// included; bad entries are problems; a project can't set them
@(test)
test_plugin_settings_round_trip :: proc(t: ^testing.T) {
	text := `[plugins]
disabled = ["agent", "gone"]

[plugins.agent]
model = "haiku"

[plugins.gone]
command = ["x", "y z"]
nested = { a = 1, "b c" = true }
`
	s: Settings
	settings_reset_all(&s)
	defer settings_destroy(&s)

	loaded := settings_parse(text, .User)
	testing.expect_value(t, loaded.problems, "")
	settings_take_user(&s, &loaded)
	testing.expect(t, slice.equal(s.plugins.disabled[:], []string{"agent", "gone"}))
	gone := plugin_table_of(&s.plugins, "gone")
	if testing.expect(t, gone != nil) {
		testing.expect_value(t, gone.json, `{"command":["x","y z"],"nested":{"a":1,"b c":true}}`)
	}

	// Written and read again: the same
	dir := temp_project("plugin-settings")
	defer os.remove_all(dir)
	s.path = strings.clone(in_dir(dir, "settings.toml"))
	settings_save(&s)
	data, _ := os.read_entire_file(s.path, context.temp_allocator)
	written := string(data)
	testing.expectf(t, strings.contains(written, "[plugins.gone]"), "%s", written)
	testing.expectf(t, strings.contains(written, `command = ["x", "y z"]`), "%s", written)

	again := settings_parse(written, .User)
	defer loaded_settings_destroy(&again)
	testing.expect_value(t, again.problems, "")
	testing.expect(t, slice.equal(again.plugins.disabled[:], []string{"agent", "gone"}))
	testing.expect_value(t, len(again.plugins.tables), 2)
	for table, i in again.plugins.tables {
		testing.expect_value(t, table.json, s.plugins.tables[i].json)
	}

	// Problems, and a project's file
	bad := settings_parse("[plugins]\ndisabled = \"agent\"\nagent = 3\n", .User)
	defer loaded_settings_destroy(&bad)
	testing.expect(t, strings.contains(bad.problems, "plugins.disabled must be a list"))
	testing.expect(t, strings.contains(bad.problems, "plugins.agent must be a table"))
	project := settings_parse("[plugins.agent]\nmodel = \"x\"\n", .Project)
	defer loaded_settings_destroy(&project)
	testing.expect(t, strings.contains(project.problems, "plugins are set in your own"))
}


// The palette's recent plugin commands are kept in state.json as they were,
// whether or not their plugin is there when typo starts
@(test)
test_plugin_command_recents_kept :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("plugin-recents")
	defer os.remove_all(dir)

	saved_path := g.settings.path
	g.settings.path = in_dir(dir, "settings.toml")
	defer {
		state_destroy()
		config_destroy()
		g.settings.path = saved_path
	}

	state_init()
	state_plugin_command_run("gone/open")
	state_plugin_command_run("agent/new_session")
	state_plugin_command_run("gone/open")
	state_destroy()

	state_init()
	want := []string{"gone/open", "agent/new_session"}
	testing.expectf(t, slice.equal(state_recent_plugin_commands(), want), "%v",
		state_recent_plugin_commands())
}


// typo.files through the API: an open file is read as its editor has it and
// written through it (one undo step, then saved), refused while the user has
// unsaved edits in it or a change on disk waits for them, or if it changed
// since; a file no editor shows is written on disk; paths outside the
// project and other plugins' tokens are refused
@(test)
test_plugin_files :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-files")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	b := in_dir(root, "b.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\ntwo\n"))
	_ = os.write_entire_file(b, transmute([]u8)string("disk\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	p := fake_plugin("files", {fs = .Project})
	other := fake_plugin("other", {fs = .Project})
	defer plugins.destroy(p)
	defer plugins.destroy(other)
	defer plugin_files_forget(nil)

	// An unsaved change in a's editor
	e := open_loaded(a).content.(^Editor)
	textedit.apply_edits(e, .Other, []textedit.Text_Edit{{lo = 0, hi = 0, text = "zero\n"}})

	// Read: the editor's text; another plugin's token is refused
	token := open_token(t, p, `{"path":"a.txt"}`, true)
	_, why := plugin_file_text(other, token)
	testing.expect(t, why != "", "another plugin read the file")
	text, problem := plugin_file_text(p, token)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, text, "zero\none\ntwo\n")

	// Not written while the user's edits are unsaved: they would be saved too
	prepared, _ := api_prepare(p, "files.open", `{"path":"a.txt","write":true}`)
	ok, result := api_run(p, "files.open", prepared)
	testing.expectf(t, !ok && strings.contains(result, "unsaved changes"), "%s", result)

	// Saved, a write: the edits applied as one undo step and saved
	editor_save(e)
	wait_for_saves()
	token = open_token(t, p, `{"path":"a.txt","write":true}`, true)
	edits, edits_problem := plugin_file_edits(p, token, "zero\nONE\ntwo\n")
	testing.expect_value(t, edits_problem, "")
	ok, result = api_run(p, "files.apply", fmt.tprintf(`{{"edits":%d}}`, edits))
	testing.expectf(t, ok, "%s", result)
	testing.expect_value(t, editor_text(e), "zero\nONE\ntwo\n")
	wait_for_saves()
	on_disk, _ := os.read_entire_file(a, context.temp_allocator)
	testing.expect_value(t, string(on_disk), "zero\nONE\ntwo\n")
	textedit.undo(e)
	testing.expect_value(t, editor_text(e), "zero\none\ntwo\n")
	editor_save(e)
	wait_for_saves()

	// A change on disk the user hasn't answered for: not saved over
	token = open_token(t, p, `{"path":"a.txt","write":true}`, true)
	edits, _ = plugin_file_edits(p, token, "mine\n")
	e.disk.reload = 1
	ok, result = api_run(p, "files.apply", fmt.tprintf(`{{"edits":%d}}`, edits))
	testing.expectf(t, !ok && strings.contains(result, "changed on disk"), "%s", result)
	e.disk.reload = 0

	// Changed since its snapshot: refused
	token = open_token(t, p, `{"path":"a.txt","write":true}`, true)
	edits, _ = plugin_file_edits(p, token, "other\n")
	textedit.apply_edits(e, .Other, []textedit.Text_Edit{{lo = 0, hi = 0, text = "x"}})
	ok, result = api_run(p, "files.apply", fmt.tprintf(`{{"edits":%d}}`, edits))
	testing.expectf(t, !ok && strings.contains(result, "changed"), "%s", result)

	// A file no editor shows: written on disk
	token = open_token(t, p, `{"path":"b.txt","write":true}`, false)
	testing.expect_value(t, plugin_file_write(p, token, "new disk\n"), "")
	on_disk, _ = os.read_entire_file(b, context.temp_allocator)
	testing.expect_value(t, string(on_disk), "new disk\n")

	// Outside the project, or without the capability
	_, problem = api_prepare(p, "files.open", `{"path":"../outside.txt","write":true}`)
	testing.expectf(t, strings.contains(problem, "outside the project"), "%q", problem)
	bare := fake_plugin("bare")
	defer plugins.destroy(bare)
	ok, result = api_run(bare, "files.open", fmt.tprintf(`{{"path":%q}}`, a))
	testing.expectf(t, !ok && strings.contains(result, "fs capability"), "%s", result)
}


// An editor is found by where its path leads (a folder reached through a
// junction), for files.open and panes.open; text that isn't UTF-8 or is too
// large isn't read (a large file not at all); a token used the wrong way is
// gone; a stopping plugin gets no tokens
@(test)
test_plugin_file_identity_and_limits :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&app_state_lock)
	root := temp_project("plugin-file-identity")
	defer os.remove_all(root)
	real := in_dir(root, "real")
	link := in_dir(root, "link")
	_ = os.make_directory(real)
	c := in_dir(real, "c.txt")
	_ = os.write_entire_file(c, transmute([]u8)string("c\n"))
	code, output := git.run({"cmd", "/c", "mklink", "/J", link, real}, root, nil)
	defer delete(output)
	if !testing.expectf(t, code == 0, "mklink: %s", output) do return

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	p := fake_plugin("files", {fs = .Project})
	defer plugins.destroy(p)
	defer plugin_files_forget(nil)

	// The editor shows it by the junction's path
	shown := open_loaded(in_dir(link, "c.txt"))
	panes := len(g.panes.open)
	open_token(t, p, `{"path":"real/c.txt"}`, true)
	prepared, problem := api_prepare(p, "panes.open", `{"path":"real/c.txt"}`)
	testing.expect_value(t, problem, "")
	ok, result := api_run(p, "panes.open", prepared)
	testing.expectf(t, ok, "%s", result)
	testing.expect_value(t, len(g.panes.open), panes)
	testing.expect(t, pane_with_real_file(c) == shown)

	// Not UTF-8
	_ = os.write_entire_file(in_dir(root, "d.txt"), []u8{'o', 'k', 0xff, '\n'})
	token := open_token(t, p, `{"path":"d.txt"}`, false)
	_, why := plugin_file_text(p, token)
	testing.expectf(t, strings.contains(why, "UTF-8"), "%q", why)

	// Too large: refused from its size, nothing read
	big := in_dir(root, "big.txt")
	f, err := os.open(big, os.O_WRONLY | os.O_CREATE)
	if testing.expect(t, err == nil) {
		_, _ = os.seek(f, FILE_READ_MAX, .Start)
		_, _ = os.write(f, []u8{'x'})
		os.close(f)
	}
	token = open_token(t, p, `{"path":"big.txt"}`, false)
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	{
		context.temp_allocator = mem.tracking_allocator(&tracking)
		_, why = plugin_file_text(p, token)
	}
	testing.expectf(t, strings.contains(why, "larger than"), "%q", why)
	testing.expectf(t, tracking.peak_memory_allocated < 1024 * 1024, "read %d bytes",
		tracking.peak_memory_allocated)

	// Used the wrong way: refused, and the token is gone
	held := plugin_file_tokens(p)
	token = open_token(t, p, `{"path":"d.txt","write":true}`, false)
	_, why = plugin_file_text(p, token)
	testing.expect(t, why != "", "a token for writing was read")
	token = open_token(t, p, `{"path":"real/c.txt","write":true}`, true)
	testing.expect(t, plugin_file_write(p, token, "x") != "", "a snapshot written on disk")
	testing.expect_value(t, plugin_file_tokens(p), held)

	// Stopping
	sync.atomic_store(&p.stopping, true)
	prepared, _ = api_prepare(p, "files.open", `{"path":"d.txt"}`)
	ok, result = api_run(p, "files.open", prepared)
	sync.atomic_store(&p.stopping, false)
	testing.expectf(t, !ok && strings.contains(result, "stopping"), "%s", result)
}


// files.apply knows the editor by its buffer, not only the version: edits
// worked out for a file whose editor was closed are refused by the editor it
// was opened in again, though that one is at the same version
@(test)
test_plugin_files_reopened :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-files-reopened")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\ntwo\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	p := fake_plugin("files", {fs = .Project})
	defer plugins.destroy(p)
	defer plugin_files_forget(nil)

	// Edits worked out against the first editor's text
	first := open_loaded(a).content.(^Editor)
	version := first.buf.version
	token := open_token(t, p, `{"path":"a.txt","write":true}`, true)
	edits, problem := plugin_file_edits(p, token, "one\nTWO\n")
	testing.expect_value(t, problem, "")

	// Closed, changed on disk, opened again
	pane_close(pane_with_file(a), ask = false)
	_ = os.write_entire_file(a, transmute([]u8)string("a different file\n"))
	again := open_loaded(a).content.(^Editor)
	testing.expect_value(t, again.buf.version, version)

	ok, result := api_run(p, "files.apply", fmt.tprintf(`{{"edits":%d}}`, edits))
	testing.expectf(t, !ok && strings.contains(result, "changed"), "%s", result)
	testing.expect_value(t, editor_text(again), "a different file\n")
}


// commands.run: commands that move the view need nothing; one that changes,
// saves or copies the file in use needs fs and a file the plugin may reach
// (where its path really leads); one that starts a shell needs process
@(test)
test_plugin_commands_reach :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-commands")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\ntwo\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()

	// A plugin without a capability opens the file and focuses it
	bare := fake_plugin("bare")
	defer plugins.destroy(bare)
	ok, result := prepared_call(bare, "panes.open", `{"path":"a.txt","focus":true}`)
	testing.expectf(t, ok, "%s", result)
	pane := pane_with_file(a)
	if !testing.expect(t, pane != nil) do return
	e := pane.content.(^Editor)
	editor_wait_loaded(e)
	pane_focus(pane)

	// It moves the view, but changes and saves nothing, and starts no shell
	ok, result = prepared_call(bare, "commands.run", `{"command":"select_all"}`)
	testing.expectf(t, ok, "%s", result)
	refused := [][2]string {
		{"delete_line", "fs capability"},
		{"save", "fs capability"},
		{"new_terminal", "process capability"},
	}
	for c in refused {
		ok, result = prepared_call(bare, "commands.run", fmt.tprintf(`{{"command":%q}}`, c[0]))
		testing.expectf(t, !ok && strings.contains(result, c[1]), "%s: %s", c[0], result)
	}
	testing.expect_value(t, editor_text(e), "one\ntwo\n")

	// With fs = "project", the project's file changes
	writer := fake_plugin("writer", {fs = .Project})
	defer plugins.destroy(writer)
	ok, result = prepared_call(writer, "commands.run", `{"command":"delete_line"}`)
	testing.expectf(t, ok, "%s", result)
	testing.expect(t, editor_text(e) != "one\ntwo\n", "the file didn't change")

	// Not a file whose path leads out of the project
	saved_real := e.real
	e.real = in_dir(filepath.dir(root), "elsewhere", "a.txt")
	ok, result = prepared_call(writer, "commands.run", `{"command":"undo"}`)
	e.real = saved_real
	testing.expectf(t, !ok && strings.contains(result, "may change"), "%s", result)
}


// editor.current: the primary selection, of a file the plugin may read by
// where its path really leads
@(test)
test_plugin_editor_current :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-current")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("alpha beta gamma\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	reader := fake_plugin("reader", {fs = .Project})
	defer plugins.destroy(reader)

	// Two selections, the second the primary one
	pane := open_loaded(a)
	pane_focus(pane)
	e := pane.content.(^Editor)
	clear(&e.sels)
	append(&e.sels, textedit.Selection{anchor = 0, head = 5, col = -1})
	append(&e.sels, textedit.Selection{anchor = 11, head = 16, col = -1})
	e.primary = 1

	Current :: struct {
		selection: string,
		readable:  bool,
	}
	current: Current
	ok, result := prepared_call(reader, "editor.current", "{}")
	testing.expectf(t, ok, "%s", result)
	_ = json.unmarshal_string(result, &current, allocator = context.temp_allocator)
	testing.expect(t, current.readable)
	testing.expect_value(t, current.selection, "gamma")

	// Its path in the project, leading out of it
	saved_real := e.real
	e.real = in_dir(filepath.dir(root), "elsewhere", "a.txt")
	current = {}
	ok, result = prepared_call(reader, "editor.current", "{}")
	e.real = saved_real
	testing.expectf(t, ok, "%s", result)
	_ = json.unmarshal_string(result, &current, allocator = context.temp_allocator)
	testing.expect(t, !current.readable, "a file out of the project read")
	testing.expect_value(t, current.selection, "")
}


// A plugin has at most PLUGIN_VIEWS_MAX panes of its own open
@(test)
test_plugin_views_capped :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-views")
	defer os.remove_all(root)

	// Its panes close (telling it) before it goes
	p := fake_plugin("many")
	defer plugins.destroy(p)
	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)

	for i in 0 ..< PLUGIN_VIEWS_MAX {
		ok, result := api_run(p, "panes.open_plugin", `{"kind":"k"}`)
		testing.expectf(t, ok, "%d: %s", i, result)
	}
	ok, result := api_run(p, "panes.open_plugin", `{"kind":"k"}`)
	testing.expectf(t, !ok && strings.contains(result, "at most"), "%s", result)
}


// A plugin turned off while the plugins are being found doesn't run once
// found (it started with the settings the finding began with)
@(test)
test_plugin_turned_off_while_found :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugins-off-while-found")
	defer os.remove_all(root)
	quiet := in_dir(root, "plugins", "quiet")
	write_in(quiet, "plugin.toml", "name = \"quiet\"\nentry = \"init\"\n")
	write_in(quiet, "init.lua", "")

	saved_path := g.settings.path
	g.settings.path = in_dir(root, "settings.toml")
	saved_host := plugin_host
	plugin_host = {}
	defer {
		plugin_settings_destroy(&g.settings.plugins)
		plugins_destroy()
		plugin_host = saved_host
		g.settings.path = saved_path
	}

	// Turned off before the frame that takes what the finding found
	plugins_init()
	plugin_set_disabled(&g.settings.plugins, "quiet", true)
	plugins_settings_changed()

	start := time.tick_now()
	for plugins.finding() && time.tick_since(start) < 5 * time.Second {
		time.sleep(2 * time.Millisecond)
	}
	plugins_frame()

	found := false
	for f in plugin_host.catalog {
		if f.name == "quiet" do found = true
	}
	testing.expect(t, found, "the plugin wasn't found")
	testing.expect(t, plugin_named("quiet") == nil, "a plugin turned off runs")
}


// The edits a plugin has waiting for files.apply hold at most
// FILE_STAGED_MAX of text, and one file's new text at most FILE_READ_MAX
@(test)
test_plugin_staged_edits_capped :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-staged")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	p := fake_plugin("big", {fs = .Project})
	defer plugins.destroy(p)
	defer plugin_files_forget(nil)
	open_loaded(a)

	// Larger than a file read
	token := open_token(t, p, `{"path":"a.txt","write":true}`, true)
	huge := strings.repeat("x", FILE_READ_MAX + 1, context.temp_allocator)
	_, problem := plugin_file_edits(p, token, huge)
	testing.expectf(t, strings.contains(problem, "larger than"), "%q", problem)

	// Two that would hold more than FILE_STAGED_MAX together
	part := strings.repeat("y", FILE_STAGED_MAX / 2 + 1, context.temp_allocator)
	token = open_token(t, p, `{"path":"a.txt","write":true}`, true)
	_, problem = plugin_file_edits(p, token, part)
	testing.expect_value(t, problem, "")
	token = open_token(t, p, `{"path":"a.txt","write":true}`, true)
	_, problem = plugin_file_edits(p, token, part)
	testing.expectf(t, strings.contains(problem, "at most"), "%q", problem)
}


// files.apply writes what the plugin wrote as it is: the save's trimming and
// final line break, which the settings ask for, leave it alone
@(test)
test_plugin_files_apply_exact :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-exact")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\n"))

	saved_trim := g.settings.user.trim_whitespace
	saved_newline := g.settings.user.final_newline
	defer {
		g.settings.user.trim_whitespace = saved_trim
		g.settings.user.final_newline = saved_newline
		settings_resolve(&g.settings)
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	p := fake_plugin("exact", {fs = .Project})
	defer plugins.destroy(p)
	defer plugin_files_forget(nil)
	open_loaded(a)

	// Saving trims and ends files with a line break
	g.settings.user.trim_whitespace = true
	g.settings.user.final_newline = true
	settings_resolve(&g.settings)
	testing.expect(t, g.settings.trim_whitespace && g.settings.final_newline)

	written := "one  \ntwo"
	token := open_token(t, p, `{"path":"a.txt","write":true}`, true)
	edits, problem := plugin_file_edits(p, token, written)
	testing.expect_value(t, problem, "")
	ok, result := prepared_call(p, "files.apply", fmt.tprintf(`{{"edits":%d}}`, edits))
	testing.expectf(t, ok, "%s", result)
	wait_for_saves()

	on_disk, _ := os.read_entire_file(a, context.temp_allocator)
	testing.expect_value(t, string(on_disk), written)
}


// Close pane closes the plugin's own pane; another (another plugin's, a
// file's) only with the control capability
@(test)
test_plugin_close_pane_gate :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-close")
	defer os.remove_all(root)

	mine := fake_plugin("mine")
	theirs := fake_plugin("theirs")
	driver := fake_plugin("driver", {process = true, control = true})
	defer plugins.destroy(mine)
	defer plugins.destroy(theirs)
	defer plugins.destroy(driver)
	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)

	own := plugin_pane_open(mine, "k", .Right)
	other := plugin_pane_open(theirs, "k", .Right)

	// Another plugin's pane: not without control
	pane_focus(other)
	ok, result := prepared_call(mine, "commands.run", `{"command":"close_pane"}`)
	testing.expectf(t, !ok && strings.contains(result, "control"), "%s", result)
	testing.expect(t, slice.contains(g.panes.open[:], other))

	// Its own: closed
	pane_focus(own)
	ok, result = prepared_call(mine, "commands.run", `{"command":"close_pane"}`)
	testing.expectf(t, ok, "%s", result)
	testing.expect(t, !slice.contains(g.panes.open[:], own), "its own pane stayed")

	// With control, any
	pane_focus(other)
	ok, result = prepared_call(driver, "commands.run", `{"command":"close_pane"}`)
	testing.expectf(t, ok, "%s", result)
	testing.expect(t, !slice.contains(g.panes.open[:], other), "the pane stayed")
}


// A file renamed in this session keeps where it really leads (renamed too):
// a plugin may still read it
@(test)
test_plugin_renamed_file_reach :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-renamed")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("alpha\n"))

	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()
	reader := fake_plugin("reader", {fs = .Project})
	defer plugins.destroy(reader)

	pane := open_loaded(a)
	pane_focus(pane)
	e := pane.content.(^Editor)
	testing.expect_value(t, rename_path(a, "b.txt"), "")
	testing.expectf(t, strings.has_suffix(e.real, "b.txt"), "real %q", e.real)

	current: struct {
		readable: bool,
	}
	ok, result := prepared_call(reader, "editor.current", "{}")
	testing.expectf(t, ok, "%s", result)
	_ = json.unmarshal_string(result, &current, allocator = context.temp_allocator)
	testing.expect(t, current.readable, "a renamed file in the project isn't readable")
}


// A call as the plugin's thread makes it: prepared there, then run
@(private = "file")
prepared_call :: proc(p: ^plugins.Plugin, name, args: string) -> (ok: bool, result: string) {
	prepared, problem := api_prepare(p, name, args)
	if problem != "" do return false, problem
	if prepared == "" do prepared = args
	return api_run(p, name, prepared)
}


// A token from files.open, prepared on the plugin's thread then run, whose
// file is (or isn't) open in an editor
@(private = "file")
open_token :: proc(
	t: ^testing.T,
	p: ^plugins.Plugin,
	args: string,
	open: bool,
	loc := #caller_location,
) -> u64 {
	prepared, problem := api_prepare(p, "files.open", args)
	testing.expect_value(t, problem, "", loc = loc)

	ok, result := api_run(p, "files.open", prepared)
	testing.expectf(t, ok, "%s", result, loc = loc)
	r: struct {
		token: u64,
		open:  bool,
	}
	_ = json.unmarshal_string(result, &r, allocator = context.temp_allocator)
	testing.expect_value(t, r.open, open, loc = loc)
	return r.token
}


@(private = "file")
editor_text :: proc(e: ^Editor) -> string {
	data := buffer.read_alloc(&e.buf, 0, buffer.length(&e.buf), context.temp_allocator)
	return string(data)
}


// terminal.run needs the process capability and a folder that is there;
// panes.open goes to a line and column
@(test)
test_plugin_terminal_and_open_at :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("plugin-open-at")
	defer os.remove_all(root)
	a := in_dir(root, "a.txt")
	_ = os.write_entire_file(a, transmute([]u8)string("one\ntwo three\n"))
	defer {
		panes_destroy()
		project_destroy()
		recent_destroy(&g.recent)
		workspace_destroy(&g.workspace)
		state_destroy()
		config_destroy()
		lsp_destroy()
		api_destroy()
	}
	open_project(root)
	api_follow_project()

	bare := fake_plugin("bare")
	defer plugins.destroy(bare)
	ok, result := api_run(bare, "terminal.run", `{"command":"echo hi"}`)
	testing.expectf(t, !ok && strings.contains(result, "process capability"), "%s", result)

	runner := fake_plugin("runner", {process = true})
	defer plugins.destroy(runner)
	_, problem := api_prepare(runner, "terminal.run", `{"command":"echo","cwd":"no-such"}`)
	testing.expectf(t, strings.contains(problem, "isn't a folder"), "%q", problem)
	_, problem = api_prepare(runner, "terminal.run", `{"command":"  "}`)
	testing.expectf(t, strings.contains(problem, "takes {command}"), "%q", problem)

	// panes.open at line 2, column 5
	at := `{"path":"a.txt","line":2,"column":5}`
	prepared, open_problem := api_prepare(bare, "panes.open", at)
	testing.expect_value(t, open_problem, "")
	ok, result = api_run(bare, "panes.open", prepared)
	testing.expectf(t, ok, "%s", result)
	pane := pane_with_file(a)
	if testing.expect(t, pane != nil) {
		e := pane.content.(^Editor)
		editor_wait_loaded(e)
		line, col := caret_line_col(e)
		testing.expect_value(t, line, 1)
		testing.expect_value(t, col, 4)
	}
}
