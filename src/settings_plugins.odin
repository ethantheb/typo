package editor

// Plugins in settings.toml and the settings window. settings.toml has
// `[plugins] disabled = [...]` (plugins not started, built-in ones included)
// and a `[plugins.<name>]` table per plugin with its settings (declared in its
// manifest's [[settings]], merged with their defaults on the plugin's thread,
// docs/plugins.md). typo keeps each table without knowing it (as JSON for the
// plugin, and each value as TOML text), so a plugin's table survives the
// plugin being removed or failing, and is written back as it was read. Both
// are the user's only: a project's settings travel with its repository, and a
// plugin's settings can name programs.
//
// The window's Plugins section lists every plugin found (plugin_host.catalog)
// with its version, description, capabilities and problems, an On/Off switch
// and its settings, shown as they are set (they are edited in settings.toml).
// A switch is applied next frame: stopping a plugin closes its panes, whose
// strings this frame's render commands may still use

import "core:fmt"
import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import "gfx"
import "plugins"
import "toml"


PLUGINS_SECTION      :: "plugins"
PLUGINS_DISABLED     :: "disabled"
PLUGINS_DISABLED_KEY :: PLUGINS_SECTION + "." + PLUGINS_DISABLED

// The user's plugin settings (strings owned)
Plugin_Settings :: struct {
	disabled: [dynamic]string,
	tables:   [dynamic]Plugin_Table, // in name order
}

// A plugin's [plugins.<name>] table
Plugin_Table :: struct {
	name:   string,
	json:   string,              // the table as a JSON object, for the plugin
	values: [dynamic]Plugin_Value, // in key order, as written back
}

// A key of a plugin's table and its value as TOML text
Plugin_Value :: struct {
	key:  string,
	toml: string,
}


// Reads [plugins] from a user's settings file
plugin_settings_parse :: proc(
	out: ^Plugin_Settings,
	doc: ^toml.Document,
	problems: ^[dynamic]string,
) {
	section, found := toml.get(doc.root, PLUGINS_SECTION)
	if !found do return

	tables, is_table := section.(^toml.Table)
	if !is_table {
		append(problems, PLUGINS_SECTION + " must be a table")
		return
	}

	// Their tables in name order, so the file keeps its order
	names := make([dynamic]string, context.temp_allocator)
	for name in tables do append(&names, name)
	slice.sort(names[:])

	for name in names {
		value := tables[name]
		if name == PLUGINS_DISABLED {
			parse_disabled(out, value, problems)
			continue
		}

		table, is_plugin := value.(^toml.Table)
		if !is_plugin {
			append(problems, fmt.tprintf("%s.%s must be a table", PLUGINS_SECTION, name))
			continue
		}
		append(&out.tables, plugin_table(name, table))
	}
}


// A plugin's table as kept: its JSON, and each value as TOML text
@(private = "file")
plugin_table :: proc(name: string, table: ^toml.Table) -> Plugin_Table {
	t := Plugin_Table{name = strings.clone(name), json = toml.to_json(table)}

	keys := make([dynamic]string, context.temp_allocator)
	for k in table do append(&keys, k)
	slice.sort(keys[:])

	for k in keys {
		text := toml.from_json(toml.to_json(table[k], context.temp_allocator))
		append(&t.values, Plugin_Value{strings.clone(k), strings.clone(text)})
	}
	return t
}


@(private = "file")
parse_disabled :: proc(out: ^Plugin_Settings, value: toml.Value, problems: ^[dynamic]string) {
	list, is_list := value.([]toml.Value)
	if !is_list {
		append(problems, PLUGINS_DISABLED_KEY + " must be a list of plugin names")
		return
	}

	for item in list {
		name, is_string := item.(string)
		if !is_string || name == "" {
			append(problems, PLUGINS_DISABLED_KEY + " must be a list of plugin names")
			continue
		}
		if !slice.contains(out.disabled[:], name) {
			append(&out.disabled, strings.clone(name))
		}
	}
}


// The [plugins] section and each plugin's table, as settings.toml has them
plugin_settings_write :: proc(sb: ^strings.Builder, s: ^Plugin_Settings) {
	names := make([dynamic]string, context.temp_allocator)
	for name in s.disabled do append(&names, toml.quote(name))
	joined := strings.join(names[:], ", ", context.temp_allocator)
	fmt.sbprintf(sb, "\n[%s]\n%s = [%s]\n", PLUGINS_SECTION, PLUGINS_DISABLED, joined)

	for t in s.tables {
		fmt.sbprintf(sb, "\n[%s.%s]\n", PLUGINS_SECTION, toml.key(t.name))

		// One key to a line, the values lined up
		width := 0
		for v in t.values do width = max(width, len(toml.key(v.key)))
		for v in t.values {
			fmt.sbprintf(sb, "%-*s = %s\n", width, toml.key(v.key), v.toml)
		}
	}
}


// A plugin's table, if the user has one
plugin_table_of :: proc(s: ^Plugin_Settings, name: string) -> ^Plugin_Table {
	for &t in s.tables {
		if t.name == name do return &t
	}
	return nil
}


// Whether the user turned a plugin off
plugin_disabled :: proc(s: ^Plugin_Settings, name: string) -> bool {
	return slice.contains(s.disabled[:], name)
}


// Turns a plugin on or off in `s`
plugin_set_disabled :: proc(s: ^Plugin_Settings, name: string, disabled: bool) {
	at, found := slice.linear_search(s.disabled[:], name)
	switch {
	case disabled && !found:
		append(&s.disabled, strings.clone(name))
	case !disabled && found:
		delete(s.disabled[at])
		ordered_remove(&s.disabled, at)
	}
}


plugin_settings_destroy :: proc(s: ^Plugin_Settings) {
	for name in s.disabled do delete(name)
	delete(s.disabled)
	for &t in s.tables {
		delete(t.name)
		delete(t.json)
		for v in t.values {
			delete(v.key)
			delete(v.toml)
		}
		delete(t.values)
	}
	delete(s.tables)
	s^ = {}
}


// --- The settings window -----------------------------------------------------------

// A plugin's row: its place in plugin_host.catalog
Plugin_Item :: distinct int

// segmented's ids for the plugins' switches: past the servers'
@(private = "file")
PLUGIN_SWITCH_IDS :: 8192

// A switch flipped, applied next frame
@(private = "file")
plugin_switches: [dynamic]Plugin_Switch

@(private = "file")
Plugin_Switch :: struct {
	name: string, // owned
	on:   bool,
}


// Whether a plugin's row is listed for a lower-case query
@(private)
plugin_matches :: proc(f: plugins.Found, query: string) -> bool {
	section := SECTION_TITLES[.Plugins]
	return matches(query, PLUGINS_SECTION, section, f.name, f.manifest.description)
}


// A plugin's name, version and description, what it may reach (or why it
// can't run), its switch, then its settings
@(private)
plugin_row :: proc(f: plugins.Found, item: Plugin_Item, list: clay.ElementId) {
	on := !plugin_disabled(&g.settings.plugins, f.name)
	problem := plugin_problem(f, on)
	mark := problem != "" ? gfx.theme.error : clay.Color{}
	detail := problem != "" ? problem : plugin_caps_text(f.manifest.caps)
	detail_color := problem != "" ? gfx.theme.error : clay.Color{}

	name := f.name
	if f.manifest.version != "" {
		name = fmt.tprintf("%s %s", f.name, f.manifest.version)
	}
	if f.builtin do name = fmt.tprintf("%s · built in", name)

	description := f.manifest.description
	look := Row_Look{detail = detail, detail_color = detail_color, mark = mark}
	if setting_row(item, name, description, list, look) {
		ids := PLUGIN_SWITCH_IDS + u32(item)
		choice, changed := segmented(ids, {"Off", "On"}, int(on), list)
		if changed do plugin_switch(f.name, choice == 1)
	}

	if len(f.manifest.settings) > 0 do plugin_settings_rows(f)
}


// Why a plugin can't run, or "": its manifest, its failure, its settings
@(private = "file")
plugin_problem :: proc(f: plugins.Found, on: bool) -> string {
	if f.problem != "" do return f.problem
	if !on do return ""

	p := plugin_named(f.name)
	if p == nil do return ""
	if failed := plugins.failure(p); failed != "" {
		return failed
	}
	return plugins.settings_problems(p)
}


// What a plugin may reach, as its manifest says (temp)
@(private = "file")
plugin_caps_text :: proc(caps: plugins.Capabilities) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if caps.process do append(&parts, "runs programs")
	switch caps.fs {
	case .None:
	case .Project:
		append(&parts, "files in the project")
	case .Any:
		append(&parts, "any file")
	}
	if caps.network {
		append(&parts, "network")
	} else if len(caps.hosts) > 0 {
		hosts := strings.join(caps.hosts, ", ", context.temp_allocator)
		append(&parts, fmt.tprintf("network: %s", hosts))
	}
	if caps.clipboard do append(&parts, "clipboard")
	if caps.secrets do append(&parts, "secrets")
	if caps.git_write do append(&parts, "commits and pushes")
	if caps.control do append(&parts, "its programs control the window")

	if len(parts) == 0 do return "typo's API only"
	return strings.join(parts[:], " · ", context.temp_allocator)
}


// A plugin's settings under its row, read-only: each key with its value (the
// user's, else the default) and description
@(private = "file")
plugin_settings_rows :: proc(f: plugins.Found) {
	table := plugin_table_of(&g.settings.plugins, f.name)

	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			padding = {left = 2 * ROW_PAD_X, right = ROW_PAD_X, bottom = ROW_PAD_Y},
			layoutDirection = .TopToBottom,
			childGap = HEADER_GAP,
		},
	}) {
		for spec in f.manifest.settings {
			plugin_setting_row(f, spec, table)
		}
		note := fmt.tprintf("Set in settings.toml under [plugins.%s]", toml.key(f.name))
		paragraph(note, gfx.theme.text_faint)
	}
}


// A plugin setting's key and description, and its value in the controls'
// column, so descriptions wrap where the other rows' do (under them in a
// narrow window, as a row's control)
@(private = "file")
plugin_setting_row :: proc(f: plugins.Found, spec: plugins.Setting_Spec, table: ^Plugin_Table) {
	value, set := plugin_value(table, spec)
	stacked := g.settings_window.stacked

	if clay.UI()({
		layout = {
			sizing = {width = clay.SizingGrow()},
			layoutDirection = stacked ? .TopToBottom : .LeftToRight,
			childGap = stacked ? TEXT_GAP : CONTROL_GAP,
		},
	}) {
		// The key and its description
		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingGrow()},
				layoutDirection = .TopToBottom,
				childGap = TEXT_GAP,
			},
		}) {
			label(fmt.tprintf("%s.%s", f.name, spec.key), gfx.theme.text_dim)
			if spec.description != "" {
				paragraph(spec.description, gfx.theme.text_faint)
			}
		}

		// The value at the column's right, its start shown if it is too wide
		width := stacked ? clay.SizingGrow() : clay.SizingFixed(CONTROL_WIDTH)
		value_width := gfx.text_width(&gfx.text_system, .Editor, FONT_SIZE_SMALL, value)
		right := !stacked && value_width <= CONTROL_WIDTH
		if clay.UI()({
			layout = {
				sizing = {width = width},
				childAlignment = {x = right ? .Right : .Left},
			},
			clip = row_clip(),
		}) {
			color := set ? gfx.theme.text : gfx.theme.text_faint
			label(value, color, FONT_SIZE_SMALL, .Editor)
		}
	}
}


// A setting's value as TOML text (temp): the user's, else its default
@(private = "file")
plugin_value :: proc(
	table: ^Plugin_Table,
	spec: plugins.Setting_Spec,
) -> (
	value: string,
	set: bool,
) {
	if table != nil {
		for v in table.values {
			if v.key == spec.key do return v.toml, true
		}
	}
	return toml.from_json(spec.default), false
}


// Enter or ←→ on a plugin's row
plugin_item_toggle :: proc(item: Plugin_Item, on: Maybe(bool) = nil) {
	if int(item) >= len(plugin_host.catalog) do return

	name := plugin_host.catalog[item].name
	was := !plugin_disabled(&g.settings.plugins, name)
	want := on.? or_else !was
	if want != was do plugin_switch(name, want)
}


@(private = "file")
plugin_switch :: proc(name: string, on: bool) {
	append(&plugin_switches, Plugin_Switch{strings.clone(name), on})
}


// At the start of a frame: the switches flipped last frame, saved to
// settings.toml (the plugin stops, or is found again)
settings_plugins_frame :: proc() {
	if len(plugin_switches) == 0 do return

	for s in plugin_switches {
		plugin_set_disabled(&g.settings.plugins, s.name, !s.on)
		delete(s.name)
	}
	clear(&plugin_switches)
	settings_changed()
}


settings_plugins_destroy :: proc() {
	for s in plugin_switches do delete(s.name)
	delete(plugin_switches)
	plugin_switches = nil
}
