package plugins

// A plugin's plugin.toml: its name, entry module, capabilities, the commands
// it adds (listed in the palette before it answers them) and the settings it
// declares (the user sets them in settings.toml's [plugins.<name>] table)

import "core:fmt"
import "core:math"
import "core:strings"

import "../toml"


// The API version plugins are written for
API_VERSION :: 1

Manifest :: struct {
	name:        string, // owned, as are the other strings
	version:     string,
	description: string,
	entry:       string, // the module run first ("init": init.lua)
	api:         int,
	caps:        Capabilities,
	commands:    []Command_Spec,
	settings:    []Setting_Spec,
}

// What a plugin may reach beyond typo's API (docs/plugins.md, Trust)
Capabilities :: struct {
	process:   bool,     // start programs: full access to the computer
	network:   bool,     // any host
	hosts:     []string, // these hosts only, when not `network`
	fs:        Fs_Access,
	secrets:   bool,
	clipboard: bool,
	git_write: bool,     // commit and push, which the user confirms
	control:   bool,     // its processes control the window as `typo ctl` (needs process)
}

Fs_Access :: enum u8 {
	None,
	Project,
	Any, // full access to the computer
}

// A command the plugin adds: its id (the plugin answers it), its name in the
// palette and its key, if any
Command_Spec :: struct {
	id:   string,
	name: string,
	key:  string,
}


// A setting the plugin declares: [[settings]] key, type, default, description
// and, for a choice, its options
Setting_Spec :: struct {
	key:         string,
	type:        Setting_Type,
	default:     string, // JSON
	description: string,
	options:     []string, // a choice's
}

Setting_Type :: enum u8 {
	String,
	Bool,
	Number,
	List,   // of strings
	Choice, // one of `options`
}

SETTING_TYPE_NAMES := [Setting_Type]string {
	.String = "string",
	.Bool   = "bool",
	.Number = "number",
	.List   = "list",
	.Choice = "choice",
}


// Reads a plugin.toml; on a problem the manifest is empty
manifest_parse :: proc(text: string) -> (m: Manifest, problem: string) {
	doc, err := toml.parse(text, context.temp_allocator)
	if err.line != 0 {
		return {}, fmt.tprintf("plugin.toml line %d: %s", err.line, err.msg)
	}
	defer toml.destroy(doc, context.temp_allocator)
	root := doc.root

	// Who it is
	m.name = strings.clone(value_string(root, "name"))
	m.version = strings.clone(value_string(root, "version"))
	m.description = strings.clone(value_string(root, "description"))
	entry := strings.trim_suffix(value_string(root, "entry"), ".lua")
	m.entry = strings.clone(entry != "" ? entry : "init")
	api, _ := toml.get(root, "api")
	m.api = int(api.(i64) or_else API_VERSION)

	if m.name == "" {
		manifest_destroy(&m)
		return {}, "plugin.toml needs a name"
	}
	if m.api > API_VERSION {
		why := "%s needs a newer typo (it is written for API %d, typo has %d)"
		problem = fmt.tprintf(why, m.name, m.api, API_VERSION)
		manifest_destroy(&m)
		return {}, problem
	}

	// What it may reach
	c := &m.caps
	c.process = value_bool(root, "capabilities.process")
	c.secrets = value_bool(root, "capabilities.secrets")
	c.clipboard = value_bool(root, "capabilities.clipboard")
	c.git_write = value_bool(root, "capabilities.git_write")
	c.control = c.process && value_bool(root, "capabilities.control")
	network, _ := toml.get(root, "capabilities.network")
	switch v in network {
	case bool:
		c.network = v
	case []toml.Value:
		hosts := make([dynamic]string)
		for h in v {
			if s, ok := h.(string); ok {
				append(&hosts, strings.clone(s))
			}
		}
		c.hosts = hosts[:]
	case string, i64, f64, ^toml.Table:
	}
	switch value_string(root, "capabilities.fs") {
	case "project": c.fs = .Project
	case "any":     c.fs = .Any
	}

	// The commands it adds
	listed, _ := toml.get(root, "commands")
	tables, _ := listed.([]toml.Value)
	commands := make([dynamic]Command_Spec)
	for t in tables {
		table, is_table := t.(^toml.Table)
		if !is_table do continue

		spec := Command_Spec {
			id   = strings.clone(value_string(table, "id")),
			name = strings.clone(value_string(table, "name")),
			key  = strings.clone(value_string(table, "key")),
		}
		append(&commands, spec)
	}
	m.commands = commands[:]

	// The settings it declares
	if problem = parse_settings(&m, root); problem != "" {
		problem = fmt.tprintf("%s: %s", m.name, problem)
		manifest_destroy(&m)
		return {}, problem
	}
	return m, ""
}


// The [[settings]] tables, or what is wrong with one (temp)
@(private = "file")
parse_settings :: proc(m: ^Manifest, root: ^toml.Table) -> string {
	listed, _ := toml.get(root, "settings")
	tables, _ := listed.([]toml.Value)
	specs := make([dynamic]Setting_Spec)
	defer m.settings = specs[:]

	for t in tables {
		table, is_table := t.(^toml.Table)
		if !is_table do return "a [[settings]] entry isn't a table"

		spec := Setting_Spec {
			key         = strings.clone(value_string(table, "key")),
			description = strings.clone(value_string(table, "description")),
		}
		append(&specs, spec)
		s := &specs[len(specs) - 1]
		if s.key == "" do return "a setting needs a key"

		// Its type, and a choice's options
		type_name := value_string(table, "type")
		found := false
		for name, type in SETTING_TYPE_NAMES {
			if name == type_name {
				s.type = type
				found = true
			}
		}
		if !found do return fmt.tprintf("setting %s: unknown type %q", s.key, type_name)

		options, _ := toml.get(table, "options")
		list, _ := options.([]toml.Value)
		names := make([dynamic]string)
		for o in list {
			name, is_string := o.(string)
			if is_string do append(&names, strings.clone(name))
		}
		s.options = names[:]
		if s.type == .Choice && len(s.options) == 0 {
			return fmt.tprintf("setting %s: a choice needs options", s.key)
		}

		// Its default, of its type
		value, has_default := toml.get(table, "default")
		if !has_default do value = zero_value(s)
		if !setting_fits(s, value) {
			return fmt.tprintf("setting %s: its default isn't a %s", s.key, type_name)
		}
		s.default = toml.to_json(value)
	}
	return ""
}


// What a setting is without a default (temp)
@(private = "file")
zero_value :: proc(s: ^Setting_Spec) -> toml.Value {
	switch s.type {
	case .String: return ""
	case .Bool:   return false
	case .Number: return i64(0)
	case .List:   return []toml.Value{}
	case .Choice: return s.options[0]
	}
	return nil
}


// Whether a TOML value is one a setting may have
@(private = "file")
setting_fits :: proc(s: ^Setting_Spec, value: toml.Value) -> bool {
	#partial switch v in value {
	case string:
		if s.type == .String do return true
		if s.type != .Choice do return false
		for o in s.options {
			if o == v do return true
		}
	case bool:
		return s.type == .Bool
	case i64:
		return s.type == .Number
	case f64:
		// JSON, which hands it to the plugin, has no nan or inf
		finite := !math.is_nan(v) && !math.is_inf(v)
		return s.type == .Number && finite
	case []toml.Value:
		if s.type != .List do return false
		for item in v {
			_, is_string := item.(string)
			if !is_string do return false
		}
		return true
	}
	return false
}


// A copy of a manifest, its strings owned (with the context's allocator)
manifest_clone :: proc(m: Manifest) -> Manifest {
	out := m
	out.name = strings.clone(m.name)
	out.version = strings.clone(m.version)
	out.description = strings.clone(m.description)
	out.entry = strings.clone(m.entry)

	hosts := make([]string, len(m.caps.hosts))
	for h, i in m.caps.hosts do hosts[i] = strings.clone(h)
	out.caps.hosts = hosts

	commands := make([]Command_Spec, len(m.commands))
	for c, i in m.commands {
		commands[i] = {strings.clone(c.id), strings.clone(c.name), strings.clone(c.key)}
	}
	out.commands = commands

	settings := make([]Setting_Spec, len(m.settings))
	for spec, i in m.settings {
		options := make([]string, len(spec.options))
		for o, j in spec.options do options[j] = strings.clone(o)
		settings[i] = {
			key         = strings.clone(spec.key),
			type        = spec.type,
			default     = strings.clone(spec.default),
			description = strings.clone(spec.description),
			options     = options,
		}
	}
	out.settings = settings
	return out
}


manifest_destroy :: proc(m: ^Manifest) {
	delete(m.name)
	delete(m.version)
	delete(m.description)
	delete(m.entry)
	for h in m.caps.hosts do delete(h)
	delete(m.caps.hosts)
	for spec in m.commands {
		delete(spec.id)
		delete(spec.name)
		delete(spec.key)
	}
	delete(m.commands)
	for spec in m.settings {
		delete(spec.key)
		delete(spec.default)
		delete(spec.description)
		for o in spec.options do delete(o)
		delete(spec.options)
	}
	delete(m.settings)
	m^ = {}
}


@(private = "file")
value_string :: proc(t: ^toml.Table, path: string) -> string {
	v, _ := toml.get(t, path)
	return v.(string) or_else ""
}


@(private = "file")
value_bool :: proc(t: ^toml.Table, path: string) -> bool {
	v, _ := toml.get(t, path)
	return v.(bool) or_else false
}
