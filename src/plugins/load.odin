package plugins

// Finding plugins: those shipped with typo (embedded) and the user's, each a
// folder with a plugin.toml in the plugins folder beside settings.toml. A
// thread reads them (nothing waits on the disk on the UI thread), starts each
// and hands it over (`take_found`); a user's plugin of a shipped one's name
// replaces it

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"


// Plugins shipped with typo, each a folder of src/plugins/builtin
@(private = "file")
Builtin :: struct {
	name:  string,
	files: []runtime.Load_Directory_File,
}

@(private = "file")
BUILTIN := [?]Builtin{{"agent", #load_directory("builtin/agent")}}

@(private = "file")
found: struct {
	mutex:      sync.Mutex,
	list:       [dynamic]^Plugin, // started, not taken yet
	thread:     ^thread.Thread,
	dir:        string,           // owned; the user's plugins folder
	disabled:   []string,         // owned; not started
	skip:       []string,         // owned; running already, not started again
	catalog:    [dynamic]Found,   // every plugin the last finding saw
	finding:    bool,             // a finding is under way
	generation: u64,              // findings finished
}

// A plugin a finding saw, started or not (the settings window lists them)
Found :: struct {
	name:     string,   // owned; its folder's name when its manifest has none
	manifest: Manifest, // owned; empty when it has a problem
	builtin:  bool,
	disabled: bool,
	problem:  string,   // owned; why its manifest can't be used
}

// The user's [plugins.<name>] tables as JSON objects, read by plugins'
// threads when they start (typo.settings)
@(private = "file")
user_settings: struct {
	mutex:  sync.Mutex,
	tables: map[string]string, // keys and values owned
}


// Starts finding plugins: the user's in `dir` (if not ""), then the shipped
// ones, leaving out those named in `disabled`
init :: proc(dir: string, disabled: []string) {
	found.dir = strings.clone(dir, runtime.heap_allocator())
	find(disabled, nil)
}


// Finds the plugins again (once one is enabled): every one is listed in the
// catalog, those not disabled nor in `skip` (the running ones) are started.
// Waits for a finding under way first
find :: proc(disabled, skip: []string) {
	// The thread outlives the caller's allocator (a test's)
	context.allocator = runtime.heap_allocator()
	if found.thread != nil {
		thread.join(found.thread)
		thread.destroy(found.thread)
	}

	delete_strings(found.disabled)
	delete_strings(found.skip)
	found.disabled = clone_strings(disabled)
	found.skip = clone_strings(skip)

	sync.guard(&found.mutex)
	found.finding = true
	found.thread = thread.create_and_start(find_thread)
}


// Whether a finding is under way
finding :: proc() -> bool {
	sync.guard(&found.mutex)
	return found.finding
}


// How many findings finished: the catalog changes with it
catalog_generation :: proc() -> u64 {
	sync.guard(&found.mutex)
	return found.generation
}


// The plugins the last finding saw (copies, which the caller frees with
// found_free)
catalog :: proc(out: ^[dynamic]Found) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&found.mutex)
	for f in found.catalog {
		c := Found {
			name     = strings.clone(f.name),
			builtin  = f.builtin,
			disabled = f.disabled,
			problem  = strings.clone(f.problem),
		}
		c.manifest = manifest_clone(f.manifest)
		append(out, c)
	}
}


found_free :: proc(f: ^Found) {
	context.allocator = runtime.heap_allocator()
	delete(f.name)
	delete(f.problem)
	manifest_destroy(&f.manifest)
	f^ = {}
}


// Sets a plugin's user settings (the JSON of its [plugins.<name>] table; ""
// for none), which it reads when it starts; a running one hears of a change
// through the "settings" event
set_user_settings :: proc(name, json: string) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&user_settings.mutex)

	if name in user_settings.tables {
		key, old := delete_key(&user_settings.tables, name)
		delete(key)
		delete(old)
	}
	if json != "" {
		user_settings.tables[strings.clone(name)] = strings.clone(json)
	}
}


// A plugin's user settings as JSON (temp), "{}" without any
@(private)
user_settings_json :: proc(name: string) -> string {
	sync.guard(&user_settings.mutex)
	json, had := user_settings.tables[name]
	if !had do return "{}"
	return strings.clone(json, context.temp_allocator)
}


// Moves the plugins found and started since last time into `out`; the caller
// destroys them
take_found :: proc(out: ^[dynamic]^Plugin) {
	sync.guard(&found.mutex)
	append(out, ..found.list[:])
	clear(&found.list)
}


// A plugin made of one init.lua (`source`, which must outlive it), started:
// the perf suite's
start_source :: proc(name, source: string, caps: Capabilities = {}) -> ^Plugin {
	context.allocator = runtime.heap_allocator()
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)source}

	p := new(Plugin)
	p.name = strings.clone(name)
	p.manifest = {name = strings.clone(name), entry = strings.clone("init"), caps = caps}
	p.source = {files = files, owned = true}
	start(p)
	return p
}


// Waits for the finding to end; plugins not taken are destroyed
shutdown :: proc() {
	context.allocator = runtime.heap_allocator()
	if found.thread != nil {
		thread.join(found.thread)
		thread.destroy(found.thread)
	}

	for p in found.list do destroy(p)
	delete(found.list)
	delete(found.dir)
	delete_strings(found.disabled)
	delete_strings(found.skip)
	for &f in found.catalog do found_free(&f)
	delete(found.catalog)
	found = {}

	for key, json in user_settings.tables {
		delete(key)
		delete(json)
	}
	delete(user_settings.tables)
	user_settings = {}
	reaper_shutdown()
}


// The finding thread: the user's plugins first, so theirs replace shipped
// ones. Every plugin goes in the catalog; those enabled and not running are
// started and handed over
@(private = "file")
find_thread :: proc() {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	names := make(map[string]bool, context.temp_allocator)
	seen := make([dynamic]Found)

	// The user's, a folder each
	entries, err := os.read_all_directory_by_path(found.dir, context.temp_allocator)
	if found.dir != "" && err == nil {
		for e in entries {
			if e.type != .Directory do continue

			manifest_path, _ := filepath.join({e.fullpath, "plugin.toml"}, context.temp_allocator)
			text, read_err := os.read_entire_file(manifest_path, context.temp_allocator)
			if read_err != nil do continue

			f := plugin_found(string(text), e.name, false)
			names[f.name] = true
			append(&seen, f)
			if startable(f) {
				hand_found(plugin_from(string(text), {dir = strings.clone(e.fullpath)}))
			}
		}
	}

	// The shipped ones not replaced
	for b in BUILTIN {
		if names[b.name] do continue

		text := ""
		for file in b.files {
			if file.name == "plugin.toml" do text = string(file.data)
		}
		f := plugin_found(text, b.name, true)
		append(&seen, f)
		if startable(f) do hand_found(plugin_from(text, {files = b.files}))
	}

	// The catalog, in place of the last one
	sync.lock(&found.mutex)
	old := found.catalog
	found.catalog = seen
	found.finding = false
	found.generation += 1
	sync.unlock(&found.mutex)

	for &f in old do found_free(&f)
	delete(old)
	if env.wake != nil do env.wake()
}


// What the catalog says of a plugin
@(private = "file")
plugin_found :: proc(manifest, folder: string, builtin: bool) -> Found {
	m, problem := manifest_parse(manifest)
	f := Found{builtin = builtin, problem = strings.clone(problem), manifest = m}
	f.name = strings.clone(m.name != "" ? m.name : folder)
	f.disabled = contains_name(found.disabled, f.name)
	return f
}


// Whether a plugin seen is started: its manifest is good, it isn't disabled
// and isn't running already
@(private = "file")
startable :: proc(f: Found) -> bool {
	return f.problem == "" && !f.disabled && !contains_name(found.skip, f.name)
}


// A plugin from its manifest, or nil (a problem)
@(private = "file")
plugin_from :: proc(manifest: string, source: Source) -> ^Plugin {
	m, problem := manifest_parse(manifest)
	if problem != "" {
		manifest_destroy(&m)
		delete(source.dir)
		return nil
	}

	p := new(Plugin)
	p.name = strings.clone(m.name)
	p.manifest = m
	p.source = source
	return p
}


// Starts a plugin found and hands it to the UI thread
@(private = "file")
hand_found :: proc(p: ^Plugin) {
	if p == nil do return

	start(p)
	sync.lock(&found.mutex)
	append(&found.list, p)
	sync.unlock(&found.mutex)
	if env.wake != nil do env.wake()
}


@(private = "file")
contains_name :: proc(list: []string, name: string) -> bool {
	for x in list {
		if x == name do return true
	}
	return false
}


@(private = "file")
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list), runtime.heap_allocator())
	for s, i in list do out[i] = strings.clone(s, runtime.heap_allocator())
	return out
}


@(private = "file")
delete_strings :: proc(list: []string) {
	for s in list do delete(s, runtime.heap_allocator())
	delete(list, runtime.heap_allocator())
}
