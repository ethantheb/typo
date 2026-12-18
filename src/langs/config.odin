package langs

// Language server settings: the [lsp.<name>] tables of settings.toml, which
// change a built-in server (lsp.SERVERS) or add one, and the server list that
// results from merging them

import "core:fmt"
import "core:slice"
import "core:strings"

import "../lsp"
import "../owned"
import "../toml"


// A [lsp.<name>] table. Unset fields keep the built-in server's values
Server_Override :: struct {
	name:         string,
	enabled:      Maybe(bool),
	path:         string, // the program, run with the command's arguments; "" = on PATH
	command:      []string,
	languages:    []string,
	extensions:   []string, // of a language typo doesn't know (the first of `languages`)
	root_markers: []string,
	install:      Maybe([]string), // replaces the built-in commands; set and empty: none
	settings:     string, // JSON; "" keeps the built-in
	init_options: string, // JSON; "" keeps the built-in
}

// A server as configured: built in, changed or added by settings.toml
Server :: struct {
	using spec: lsp.Server_Spec,
	builtin:    bool,
	path:       string, // the program as set in settings.toml; "" = command[0] on PATH
}

// The fields of a [lsp.<name>] table the settings window edits as text
Server_Field :: enum {
	Name,
	Path,
	Command,
	Languages,
	Extensions,
	Root_Markers,
	Install,
}


server_override_destroy :: proc(o: ^Server_Override) {
	delete(o.name)
	delete(o.path)
	owned.delete_all(o.command)
	owned.delete_all(o.languages)
	owned.delete_all(o.extensions)
	owned.delete_all(o.root_markers)
	if install, ok := o.install.?; ok {
		owned.delete_all(install)
	}
	delete(o.settings)
	delete(o.init_options)
	o^ = {}
}


// The override for a server, added if it has none
server_override :: proc(list: ^[dynamic]Server_Override, name: string) -> ^Server_Override {
	if o := find_server_override(list[:], name); o != nil {
		return o
	}
	append(list, Server_Override{name = strings.clone(name)})
	return &list[len(list) - 1]
}


// The override for a server, or nil if it has none
find_server_override :: proc(list: []Server_Override, name: string) -> ^Server_Override {
	for &o in list {
		if o.name == name do return &o
	}
	return nil
}


// Removes a server's override: a built-in server goes back to how it is built
// in, one the settings added is gone
remove_server_override :: proc(list: ^[dynamic]Server_Override, name: string) {
	for &o, i in list {
		if o.name != name do continue

		server_override_destroy(&o)
		ordered_remove(list, i)
		return
	}
}


// Frees a list of overrides and empties it
server_overrides_clear :: proc(list: ^[dynamic]Server_Override) {
	for &o in list do server_override_destroy(&o)
	clear(list)
}


// The built-in server named `name`
builtin_server :: proc(name: string) -> (spec: lsp.Server_Spec, found: bool) {
	for x in lsp.SERVERS {
		if x.name == name do return x, true
	}
	return {}, false
}


// --- Fields as text ----------------------------------------------------------------

// A field of an override as the settings window shows it; "" if the table
// doesn't set it (temp)
override_field_text :: proc(o: ^Server_Override, field: Server_Field) -> string {
	if o == nil do return ""

	switch field {
	case .Name:         return o.name
	case .Path:         return o.path
	case .Command:      return command_text(o.command)
	case .Languages:    return list_text(o.languages)
	case .Extensions:   return list_text(o.extensions)
	case .Root_Markers: return list_text(o.root_markers)
	case .Install:      return install_text(o.install.? or_else nil)
	}
	return ""
}


// A field of a built-in server, as override_field_text shows it (temp)
spec_field_text :: proc(spec: lsp.Server_Spec, field: Server_Field) -> string {
	switch field {
	case .Name:         return spec.name
	case .Path:         return ""
	case .Command:      return command_text(spec.command)
	case .Languages:    return list_text(spec.languages)
	case .Extensions:   return ""
	case .Root_Markers: return list_text(spec.root_markers)
	case .Install:      return install_text(spec.install)
	}
	return ""
}


// Sets a field from text typed in the settings window; empty text unsets it.
// The name isn't set here (see rename_server_override)
set_override_field_text :: proc(o: ^Server_Override, field: Server_Field, text: string) {
	text := strings.trim_space(text)

	switch field {
	case .Name:
	case .Path:
		owned.set(&o.path, text)
	case .Command:
		owned.delete_all(o.command)
		o.command = split_command(text)
	case .Languages:
		owned.delete_all(o.languages)
		o.languages = split_list(text, lower = true)
	case .Extensions:
		owned.delete_all(o.extensions)
		o.extensions = split_list(text, lower = true, strip = ".")
	case .Root_Markers:
		owned.delete_all(o.root_markers)
		o.root_markers = split_list(text)
	case .Install:
		if install, ok := o.install.?; ok {
			owned.delete_all(install)
		}
		o.install = nil

		commands := split_list(text, sep = ";")
		if commands != nil do o.install = commands
	}
}


// Renames a server the settings added. Refused (false) for an empty name or one
// another server has
rename_server_override :: proc(
	list: []Server_Override,
	o: ^Server_Override,
	name: string,
) -> bool {
	name := strings.trim_space(name)
	if name == "" do return false
	if name == o.name do return true

	_, builtin := builtin_server(name)
	if builtin || find_server_override(list, name) != nil {
		return false
	}

	owned.set(&o.name, name)
	return true
}


// Words separated by spaces, a word in double quotes keeping its spaces
@(private = "file")
command_text :: proc(words: []string) -> string {
	quoted := make([]string, len(words), context.temp_allocator)
	for word, i in words {
		has_space := strings.contains_any(word, " \t")
		quoted[i] = has_space ? fmt.tprintf(`"%s"`, word) : word
	}
	return strings.join(quoted, " ", context.temp_allocator)
}


@(private = "file")
list_text :: proc(list: []string) -> string {
	return strings.join(list, ", ", context.temp_allocator)
}


// Install commands, separated by semicolons
@(private = "file")
install_text :: proc(commands: []string) -> string {
	return strings.join(commands, "; ", context.temp_allocator)
}


// A command line's words (see command_text), owned; nil for none
split_command :: proc(text: string) -> []string {
	words := make([dynamic]string)
	word := strings.builder_make(context.temp_allocator)
	quoted := false
	started := false

	for c in text {
		switch {
		case c == '"':
			quoted = !quoted
			started = true
		case (c == ' ' || c == '\t') && !quoted:
			if started do append(&words, strings.clone(strings.to_string(word)))
			strings.builder_reset(&word)
			started = false
		case:
			strings.write_rune(&word, c)
			started = true
		}
	}
	if started do append(&words, strings.clone(strings.to_string(word)))

	if len(words) == 0 {
		delete(words)
		return nil
	}
	return words[:]
}


// Items separated by commas (or `sep`), trimmed, the empty ones left out; owned,
// nil for none. `strip` is taken off the front of each item
split_list :: proc(text: string, lower := false, strip := "", sep := ",") -> []string {
	list := make([dynamic]string)
	for part in strings.split(text, sep, context.temp_allocator) {
		item := strings.trim_space(part)
		if strip != "" do item = strings.trim_left(item, strip)
		if item == "" do continue

		if lower {
			append(&list, strings.to_lower(item))
		} else {
			append(&list, strings.clone(item))
		}
	}

	if len(list) == 0 {
		delete(list)
		return nil
	}
	return list[:]
}


// --- Loading -----------------------------------------------------------------------

// Reads the [lsp.<name>] tables, appending what is wrong with them to
// `problems`. A key typo doesn't know is left alone (a newer typo's: the
// installed typo and a dev build share settings.toml)
load_server_overrides :: proc(
	list: ^[dynamic]Server_Override,
	doc: ^toml.Document,
	problems: ^[dynamic]string,
) {
	section, found := toml.get(doc.root, "lsp")
	if !found do return
	tables, is_table := section.(^toml.Table)
	if !is_table do return

	// In name order, so the file and the settings window list them the same way
	names := make([dynamic]string, context.temp_allocator)
	for name, value in tables {
		_, is_server := value.(^toml.Table)
		if is_server do append(&names, name)
	}
	slice.sort(names[:])

	for name in names {
		o := Server_Override{name = strings.clone(name)}
		for key, value in tables[name].(^toml.Table) {
			known := slice.contains(OVERRIDE_KEYS, key)
			if known && !set_override_field(&o, key, value) {
				append(problems, fmt.tprintf("lsp.%s.%s is not valid", name, key))
			}
		}

		// A program by a relative path isn't looked for (program_path): kept
		// as written, so saving the settings doesn't lose it
		if lsp.program_is_relative(o.path) {
			append(problems, fmt.tprintf("lsp.%s.path must be an absolute path", name))
		}
		by_command := o.path == "" && len(o.command) > 0
		if by_command && lsp.program_is_relative(o.command[0]) {
			problem := "lsp.%s.command must name its program on PATH or by an absolute path"
			append(problems, fmt.tprintf(problem, name))
		}
		append(list, o)
	}
}


// The keys of a server's table typo reads
@(private = "file")
OVERRIDE_KEYS := []string {
	"enabled",
	"path",
	"command",
	"languages",
	"extensions",
	"root_markers",
	"install",
	"settings",
	"init_options",
}


@(private = "file")
set_override_field :: proc(o: ^Server_Override, key: string, value: toml.Value) -> bool {
	switch key {
	case "enabled":
		b := value.(bool) or_return
		o.enabled = b
	case "path":
		str := value.(string) or_return
		o.path = strings.clone(strings.trim_space(str))
	case "command":
		o.command = toml_strings(value) or_return
	case "languages":
		o.languages = toml_strings(value) or_return
	case "extensions":
		o.extensions = toml_strings(value) or_return
	case "root_markers":
		o.root_markers = toml_strings(value) or_return
	case "install":
		// One command line, or a list of them
		o.install = toml_strings(value) or_return
	case "settings":
		o.settings = toml.to_json(value)
	case "init_options":
		o.init_options = toml.to_json(value)
	case:
		return false
	}
	return true
}


// A list of strings, or one string as a list of one
@(private = "file")
toml_strings :: proc(value: toml.Value) -> (out: []string, ok: bool) {
	#partial switch v in value {
	case string:
		out = make([]string, 1)
		out[0] = strings.clone(v)
		return out, true

	case []toml.Value:
		list := make([dynamic]string, 0, len(v))
		for item in v {
			str, is_string := item.(string)
			if !is_string {
				owned.delete_all(list[:])
				return nil, false
			}
			append(&list, strings.clone(str))
		}
		return list[:], true
	}
	return nil, false
}


// --- Saving ------------------------------------------------------------------------

// A key of a server's [lsp.<name>] table and its value as TOML text
Override_Line :: struct {
	key, value: string,
}


// The keys a server's table sets, as written to settings.toml (temp)
override_lines :: proc(o: Server_Override) -> []Override_Line {
	lines := make([dynamic]Override_Line, context.temp_allocator)

	if enabled, ok := o.enabled.?; ok {
		append(&lines, Override_Line{"enabled", fmt.tprintf("%v", enabled)})
	}
	if o.path != "" do append(&lines, Override_Line{"path", toml.quote(o.path)})
	if o.command != nil do append(&lines, Override_Line{"command", toml_list(o.command)})
	if o.languages != nil do append(&lines, Override_Line{"languages", toml_list(o.languages)})
	if o.extensions != nil {
		append(&lines, Override_Line{"extensions", toml_list(o.extensions)})
	}
	if o.root_markers != nil {
		append(&lines, Override_Line{"root_markers", toml_list(o.root_markers)})
	}
	if install, ok := o.install.?; ok {
		// One command stays a string, as older settings files have it
		value := len(install) == 1 ? toml.quote(install[0]) : toml_list(install)
		append(&lines, Override_Line{"install", value})
	}
	if o.settings != "" {
		append(&lines, Override_Line{"settings", toml.from_json(o.settings)})
	}
	if o.init_options != "" {
		append(&lines, Override_Line{"init_options", toml.from_json(o.init_options)})
	}
	return lines[:]
}


// The [lsp.<name>] tables, as written to settings.toml
write_server_overrides :: proc(sb: ^strings.Builder, list: []Server_Override) {
	for o in list {
		lines := override_lines(o)
		if len(lines) == 0 do continue

		width := 0
		for line in lines do width = max(width, len(line.key))

		fmt.sbprintf(sb, "\n[lsp.%s]\n", toml.key(o.name))
		for line in lines do fmt.sbprintf(sb, "%-*s = %s\n", width, line.key, line.value)
	}
}


@(private = "file")
toml_list :: proc(list: []string) -> string {
	quoted := make([]string, len(list), context.temp_allocator)
	for s, i in list do quoted[i] = toml.quote(s)
	return fmt.tprintf("[%s]", strings.join(quoted, ", ", context.temp_allocator))
}


// --- The server list ---------------------------------------------------------------

// The built-in servers with the overrides applied, then the servers the
// settings add. Strings point into lsp.SERVERS and the settings: rebuild after
// the settings are reloaded
build_server_list :: proc(
	overrides: []Server_Override,
	servers: ^[dynamic]Server,
	languages: ^[dynamic]lsp.Language,
) {
	clear(servers)
	clear(languages)

	// The built-in ones, changed by their tables
	for spec in lsp.SERVERS {
		server := Server{spec = spec, builtin = true}
		for &o in overrides {
			if o.name == spec.name do apply_override(&server, &o)
		}
		append(servers, server)
	}

	// The ones the settings add; a table without a command or path only changes a
	// server
	for &o in overrides {
		is_builtin := false
		for spec in lsp.SERVERS {
			if spec.name == o.name do is_builtin = true
		}
		runnable := len(o.command) > 0 || o.path != ""
		if is_builtin || !runnable {
			continue
		}

		server := Server{spec = {name = o.name, enabled = true}}
		apply_override(&server, &o)
		append(servers, server)
	}

	// Languages typo doesn't know, from the extensions given with them
	for o in overrides {
		if len(o.extensions) > 0 && len(o.languages) > 0 {
			append(languages, lsp.Language{id = o.languages[0], extensions = o.extensions})
		}
	}
}


@(private = "file")
apply_override :: proc(server: ^Server, o: ^Server_Override) {
	spec := &server.spec
	if o.path != "" do server.path = o.path
	spec.enabled = o.enabled.? or_else spec.enabled
	if install, ok := o.install.?; ok {
		spec.install = install
	}
	if o.command != nil do spec.command = o.command
	if o.languages != nil do spec.languages = o.languages
	if o.root_markers != nil do spec.root_markers = o.root_markers
	if o.settings != "" do spec.settings = o.settings
	if o.init_options != "" do spec.init_options = o.init_options
}


// What the server list depends on, to tell whether a reload changed it
servers_fingerprint :: proc(enabled: bool, overrides: []Server_Override) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "%v;", enabled)
	write_server_overrides(&sb, overrides)
	return strings.to_string(sb)
}
