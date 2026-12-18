package editor

// Plugins in the app (docs/plugins.md, src/plugins). The plugins package finds
// and starts them on threads of their own; each frame this takes the plugins
// found and applies what each handed over, within a budget: calls go through
// the API table (plugin_api.odin) and are answered, UI trees replace their
// views' (plugin pane, plugin_view.odin). The UI thread runs no Lua and writes
// no log: plugins' threads write their own lines. The user's [plugins]
// settings (settings_plugins.odin) are followed here: a plugin turned off
// stops, one turned on is found again, and a running one hears of its
// table's changes. Panes restored from the session wait here for their
// plugin, and close if it is gone, off or broken

import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import sdl "../vendor/sdl3"
import "plugins"
import "uitime"


// A plugin's outputs applied per frame at most, and the time all plugins' may
// take a frame, checked after each; what is left waits for the next frame
// (which comes at once: plugins_busy)
@(private = "file")
PLUGIN_OUTPUTS_PER_FRAME :: 64
@(private = "file")
PLUGIN_FRAME_BUDGET :: 2 * time.Millisecond

// The budget in effect (tests make it smaller)
@(private)
plugin_frame_budget := PLUGIN_FRAME_BUDGET

// What plugins' threads call back into (plugins.env) takes this lock, and
// does nothing once typo is closing: a thread stuck in Lua's C code outlives
// plugins_destroy
@(private)
plugin_gate: struct {
	mutex:  sync.Mutex,
	closed: bool,
}

// How long a restored pane waits for its plugin to draw it, once told
@(private = "file")
PLUGIN_RESTORE_WAIT :: 10 * time.Second

plugin_host: struct {
	started:  bool,
	list:     [dynamic]^plugins.Plugin, // started, in the order found
	outs:     [dynamic]plugins.Output,  // a run one plugin handed over
	first:    int,                      // the plugin served first this frame (they take turns)
	more:     bool,                     // outputs were left for the next frame
	catalog:  [dynamic]plugins.Found,   // every plugin the last finding saw
	seen:     u64,                      // the catalog's generation
	tables:   map[string]string,        // owned; each plugin's table as last handed over
	disabled: [dynamic]string,          // owned; as last applied
	refind:   bool,                     // a plugin was turned on: find them again
	control:  string,                   // owned; the variable that reaches the window, or ""
}


// Starts finding plugins: the user's in the plugins folder beside
// settings.toml, then those shipped with typo
plugins_init :: proc() {
	plugins.env = {
		wake         = plugin_wake,
		log          = plugin_log,
		prepare      = api_prepare,
		file_text    = plugin_file_text,
		file_edits   = plugin_file_edits,
		file_write   = plugin_file_write,
		control_env  = plugin_control_env,
		folder_path  = plugin_process_folder,
		project_root = plugin_api_root,
	}
	plugin_host.started = true

	// What processes started with `control` get, copied: plugins' threads read
	// it under the gate's lock
	sync.lock(&plugin_gate.mutex)
	plugin_gate.closed = false
	if shell_env := ipc_shell_env(); len(shell_env) > 0 {
		plugin_host.control = strings.clone(shell_env[0])
	}
	sync.unlock(&plugin_gate.mutex)
	follow_tables()
	for name in g.settings.plugins.disabled {
		append(&plugin_host.disabled, strings.clone(name))
	}

	dir := ""
	if g.settings.path != "" {
		dir, _ = filepath.join({filepath.dir(g.settings.path), "plugins"})
	}
	plugins.init(dir, plugin_host.disabled[:])
	delete(dir)
}


// From a plugin's thread (plugins.env): what a process started with `control`
// adds to its environment (temp)
@(private)
plugin_control_env :: proc() -> []string {
	sync.guard(&plugin_gate.mutex)
	if plugin_gate.closed || plugin_host.control == "" {
		return nil
	}

	vars := make([]string, 1, context.temp_allocator)
	vars[0] = strings.clone(plugin_host.control, context.temp_allocator)
	return vars
}


// Closes the gate: plugins' threads still running call back into nothing
@(private)
plugin_gate_close :: proc() {
	sync.guard(&plugin_gate.mutex)
	plugin_gate.closed = true
}


// The user's plugin settings changed (apply_settings): tables go to the
// plugins, a plugin turned off stops, one turned on is found again
plugins_settings_changed :: proc() {
	if !plugin_host.started do return
	follow_tables()

	// Turned off: it stops; turned on: found again next frame
	wanted := g.settings.plugins.disabled[:]
	for name in wanted {
		if slice.contains(plugin_host.disabled[:], name) do continue
		if p := plugin_named(name); p != nil {
			plugin_stop(p)
		}
	}
	for name in plugin_host.disabled {
		if !slice.contains(wanted, name) do plugin_host.refind = true
	}

	for name in plugin_host.disabled do delete(name)
	clear(&plugin_host.disabled)
	for name in wanted do append(&plugin_host.disabled, strings.clone(name))
}


// Hands each plugin's table to the plugins package (read when one starts),
// and tells a running plugin whose table changed
@(private = "file")
follow_tables :: proc() {
	t := &plugin_host.tables

	// Changed or new ones
	for table in g.settings.plugins.tables {
		old, had := t[table.name]
		if had && old == table.json {
			continue
		}

		plugins.set_user_settings(table.name, table.json)
		if had {
			delete(old)
			t[table.name] = strings.clone(table.json)
		} else {
			t[strings.clone(table.name)] = strings.clone(table.json)
		}
		if p := plugin_named(table.name); p != nil {
			plugins.post_settings(p, table.json)
		}
	}

	// Ones taken out
	gone := make([dynamic]string, context.temp_allocator)
	for name in t {
		listed := false
		for table in g.settings.plugins.tables {
			if table.name == name do listed = true
		}
		if !listed do append(&gone, name)
	}
	for name in gone {
		plugins.set_user_settings(name, "")
		if p := plugin_named(name); p != nil {
			plugins.post_settings(p, "{}")
		}
		key, json := delete_key(t, name)
		delete(key)
		delete(json)
	}
}


// From a plugin's thread
@(private = "file")
plugin_wake :: proc() {
	sync.guard(&plugin_gate.mutex)
	if !plugin_gate.closed do wake_main_loop(nil)
}


// From a plugin's thread
@(private = "file")
plugin_log :: proc(line: string, error: bool) {
	sync.guard(&plugin_gate.mutex)
	if plugin_gate.closed do return

	sdl.Log("plugin %.*s", i32(len(line)), raw_data(line))
}


// Per frame: the plugins found since last frame, then what each handed over,
// within PLUGIN_FRAME_BUDGET
plugins_frame :: proc() {
	uitime.timed(&plugins.ui_share)

	// Whether every plugin found is in the list: a finding hands each over
	// before it ends
	was_finding := plugins.finding()
	taken := len(plugin_host.list)
	plugins.take_found(&plugin_host.list)
	stop_turned_off(taken)
	follow_catalog()
	if plugin_host.refind && !was_finding {
		plugin_host.refind = false
		running := make([dynamic]string, context.temp_allocator)
		for p in plugin_host.list do append(&running, p.name)
		plugins.find(plugin_host.disabled[:], running[:])
		was_finding = true
	}
	plugin_views_frame(!was_finding)
	api_follow_project()
	api_notices_frame()

	// The plugin served first gets at least one output in, then the budget
	// is checked after each
	start := time.tick_now()
	plugin_host.more = false
	n := len(plugin_host.list)
	for k in 0 ..< n {
		p := plugin_host.list[(plugin_host.first + k) % n]
		if plugin_outputs(p, start) do plugin_host.more = true
		if time.tick_since(start) > plugin_frame_budget {
			plugin_host.more = true
			break
		}
	}
	if n > 0 do plugin_host.first = (plugin_host.first + 1) % n
}


// Plugins handed over from `first` on that the user turned off while the
// finding was under way stop (they started with the settings it began with)
@(private = "file")
stop_turned_off :: proc(first: int) {
	for i := len(plugin_host.list) - 1; i >= first; i -= 1 {
		p := plugin_host.list[i]
		if slice.contains(plugin_host.disabled[:], p.name) {
			plugin_stop(p)
		}
	}
}


// The catalog again once a finding has ended (the settings window lists it)
@(private = "file")
follow_catalog :: proc() {
	generation := plugins.catalog_generation()
	if generation == plugin_host.seen do return

	plugin_host.seen = generation
	for &f in plugin_host.catalog do plugins.found_free(&f)
	clear(&plugin_host.catalog)
	plugins.catalog(&plugin_host.catalog)
}


// Restored panes waiting for their plugin: told once it runs; closed when it
// isn't coming (`settled`: every plugin found is running), has failed or
// doesn't draw them in time
@(private = "file")
plugin_views_frame :: proc(settled: bool) {
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		if i >= len(g.panes.open) do continue

		pane := g.panes.open[i]
		v, is_view := pane.content.(^Plugin_View)
		if !is_view do continue

		if v.plugin == nil {
			p := plugin_named(v.name)
			switch {
			case p != nil && plugins.failure(p) == "":
				plugin_view_attach(v, p)
			case p != nil || settled:
				pane_close(pane, ask = false)
			}
			continue
		}

		// Told, but not drawn: its plugin broke, or has no such kind now
		if v.tree == nil {
			failed := plugins.failure(v.plugin) != ""
			late := v.restored && time.tick_since(v.opened) > PLUGIN_RESTORE_WAIT
			if failed && v.restored || late {
				pane_close(pane, ask = false)
			}
		}
	}
}


// A restored pane's plugin was told of it but hasn't drawn it: frames keep
// coming until it does, or PLUGIN_RESTORE_WAIT closes it
plugins_restoring :: proc() -> bool {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.restored && v.plugin != nil && v.tree == nil {
			return true
		}
	}
	return false
}


// Applies what one plugin handed over, one output at a time, while the
// frame's budget lasts (the first always). Returns whether some was left
@(private = "file")
plugin_outputs :: proc(p: ^plugins.Plugin, start: time.Tick) -> (left: bool) {
	for _ in 0 ..< PLUGIN_OUTPUTS_PER_FRAME {
		more := plugins.take(p, &plugin_host.outs, 1)
		for &o in plugin_host.outs {
			plugin_apply(p, &o)
		}
		clear(&plugin_host.outs)

		if !more do return false
		if time.tick_since(start) > plugin_frame_budget do return true
	}
	return true
}


// Outputs wait for the next frame, or a notice held can show
plugins_busy :: proc() -> bool {
	return plugin_host.more || api_notice_ready()
}


// Applies one thing a plugin handed over, and frees it (a tree goes to its
// view, if the view is the plugin's; any other goes back to be freed)
@(private = "file")
plugin_apply :: proc(p: ^plugins.Plugin, o: ^plugins.Output) {
	switch &x in o {
	case plugins.Out_Call:
		ok, result := api_run(p, x.name, x.json)
		plugins.answer(p, x.id, ok, result)
		plugins.output_free(o)

	case plugins.Out_Tree:
		if v := plugin_view_by_id(p, x.view); v != nil {
			plugin_view_set_tree(v, x.tree)
		} else {
			plugins.release_tree(p, x.tree)
		}
	}
}


// The plugin of that name, if one is running
plugin_named :: proc(name: string) -> ^plugins.Plugin {
	for p in plugin_host.list {
		if p.name == name do return p
	}
	return nil
}


// Stops one plugin: its panes close, the palette if it lists the plugin's
// commands, its menu, its file tokens, then its thread ends
plugin_stop :: proc(p: ^plugins.Plugin) {
	if g.menu.open && g.menu.choice.plugin == p {
		menu_close()
	}

	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		if i >= len(g.panes.open) do continue

		v, is_view := g.panes.open[i].content.(^Plugin_View)
		if is_view && v.plugin == p {
			pane_close(g.panes.open[i])
		}
	}

	// The palette's rows point at the plugin
	for pc in g.finder.plugin_commands {
		if pc.plugin == p {
			finder_close()
			break
		}
	}

	for q, i in plugin_host.list {
		if q == p {
			ordered_remove(&plugin_host.list, i)
			break
		}
	}

	// Told to stop, so it takes no more file tokens, then those it has go.
	// It is freed off the UI thread: one stuck in Lua's C code takes
	// plugins.STOP_WAIT
	plugins.destroy_later(p)
	plugin_files_forget(p)
}


// Stops every plugin; their panes were closed before (panes_destroy). A
// thread left running finds the gate closed
plugins_destroy :: proc() {
	plugin_gate_close()
	for p in plugin_host.list do plugins.destroy(p)
	delete(plugin_host.list)
	delete(plugin_host.outs)
	for &f in plugin_host.catalog do plugins.found_free(&f)
	delete(plugin_host.catalog)
	for key, json in plugin_host.tables {
		delete(key)
		delete(json)
	}
	delete(plugin_host.tables)
	for name in plugin_host.disabled do delete(name)
	delete(plugin_host.disabled)
	delete(plugin_host.control)
	plugin_host = {}
	plugins.shutdown()
	plugin_files_forget(nil)
	api_destroy()
}
