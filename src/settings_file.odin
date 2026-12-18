package editor

// Settings files are edited in place, as Zed and VS Code edit theirs: a change
// made in typo writes only the keys it changed, into the file's text as it is
// on disk when the edit is made (on the config thread, toml/edit.odin). What
// typo doesn't change stays as written: comments, formatting, other keys, and
// keys typo doesn't know (a newer typo's: the installed typo and a dev build
// share settings.toml), and a change another window wrote meanwhile, which is
// then read in. Only values that aren't their defaults are written, and a
// value put back to its default is taken out, so a changed default reaches
// everyone who didn't choose one.
//
// What changed is worked out by comparing what typo writes for a layer
// (`settings_entries`) with what it wrote for it when its file was last read
// or written (`Settings_File.written`).
//
// A change that isn't saved is said in a notice (once for changes coming
// close together) and in the settings window:
// - A file that doesn't parse, or that couldn't be read since its layer
//   started, isn't written until it reads: what is in memory then isn't what
//   it says, and a list (pinned files, plugins turned off) written from it
//   would replace the file's. Its problem stays shown with NOT_SAVED. One
//   that doesn't parse when the edit is made drops the edit.
// - An edit that couldn't read or write the file (another program holds it)
//   is kept and tried again until it can (config_io.odin), and later changes
//   join it.
// - An edit that can't be made where the file has something else (a table
//   that is a value there) is left out, the others made, and the file read
//   again.
// typo writes no comments of its own (the planned settings language server
// explains the keys)

import "core:fmt"
import "core:strings"
import "core:time"

import "langs"
import "toml"


// A settings file as typo last read or wrote it
Settings_File :: struct {
	unreadable: bool,      // it doesn't parse, or wasn't read yet: changes aren't written
	known:      bool,      // read, or found missing, since its layer started
	pending:    bool,      // an edit of it couldn't read or write it: tried again
	noticed:    time.Tick, // when a change last wasn't saved
	written:    [dynamic]File_Entry, // owned: what typo writes for its layer, as then
}

// A key typo writes in a settings file, and its value as TOML text. A table
// typo keeps whole ([lsp.<name>], [plugins.<name>]) is an entry of its own,
// with no key or value. As an edit, no value removes the key, or the table
File_Entry :: struct {
	section: string, // the file's table: "appearance", "lsp"
	table:   string, // a table in it: a server's or a plugin's name; "" for none
	key:     string, // "" for the table itself
	value:   string, // TOML text
}

// Said after the problem of a file that isn't written
NOT_SAVED :: "Changes aren't saved until typo can read it."

// Changes not saved within this of each other get one notice
SAVE_NOTICE_GAP :: 2 * time.Second

// A value no entry has: a key typo knows, whatever the file says for it
@(private = "file")
ANY_VALUE :: "\x00"


// --- Saving ------------------------------------------------------------------------

// Writes what changed in the user's settings since settings.toml was last
// read or written (on the config thread; at once without it)
settings_save :: proc(s: ^Settings) {
	settings_file_save(s, .User, s.path)
}


// Writes what changed in a layer since its file was last read or written: the
// edits go to the config thread, which makes them in the file as it is then.
// Nothing is written while the file can't be read (said in a notice).
// `pinned` are the project's pinned files as written; `open` opens the file
// once written (made if there is none)
settings_file_save :: proc(
	s: ^Settings,
	scope: Settings_Scope,
	path: string,
	pinned: []string = nil,
	open := false,
) {
	f := &s.files[scope]
	if path == "" do return
	if f.unreadable {
		settings_not_saved(f, scope, scope == .User ? s.error : s.project_error)
		return
	}

	// The edits copied before what was written goes: removals name its keys
	entries := settings_entries(s, scope, pinned)
	edits := file_entries_clone(settings_edits(f.written[:], entries))
	file_entries_set(&f.written, entries)
	if len(edits) == 0 && !open {
		file_entries_delete(edits)
		return
	}

	config_post(Config_Edit{path = strings.clone(path), edits = edits, scope = scope, open = open})
}


// A layer's file was read (or there is none): what it says is what typo writes
// for the layer now, so only later changes are written
settings_file_taken :: proc(s: ^Settings, scope: Settings_Scope, pinned: []string = nil) {
	f := &s.files[scope]
	f.unreadable = false
	f.known = true
	file_entries_set(&f.written, settings_entries(s, scope, pinned))
}


// A layer's file couldn't be read (another program holds it, or typo may not
// read it): a file read before keeps what typo has of it, and changes go on
// being written in place; until a first read none are. Its problem is shown
// (temp)
settings_file_unread :: proc(f: ^Settings_File, problem: string) -> string {
	if !f.known do f.unreadable = true
	return f.unreadable ? not_saved(problem) : problem
}


// Says a change to a settings file wasn't saved, and why: one notice for
// changes coming close together (a slider dragged), none over another dialog
settings_not_saved :: proc(f: ^Settings_File, scope: Settings_Scope, why: string) {
	burst := f.noticed != {} && time.tick_since(f.noticed) < SAVE_NOTICE_GAP
	f.noticed = time.tick_now()
	if burst || g.dialog.open {
		return
	}

	title := scope == .User ? "Settings not saved" : "Project settings not saved"
	show_notice(title, why)
}


// Before resetting the user's settings: every key typo knows counts as
// written, so the reset takes each one out of settings.toml, not only those
// changed in typo since it was read. The servers' and plugins' tables go
// whole, unknown keys too, as settings_reset_all drops them: a table left
// with only keys typo doesn't know would still be read as that server's or
// plugin's configuration. Other keys typo doesn't know stay
settings_file_reset_all :: proc(s: ^Settings) {
	f := &s.files[.User]
	known := make([dynamic]File_Entry, context.temp_allocator)
	append(&known, ..f.written[:])

	for info in SETTINGS {
		known_entry(&known, {SECTION_KEYS[info.section], "", info.key, ANY_VALUE})
	}
	for info in COMMANDS {
		known_entry(&known, {SECTION_KEYS[.Keybindings], "", info.key, ANY_VALUE})
	}
	known_entry(&known, {TERMINAL_COMMANDS_SECTION, "", TERMINAL_COMMANDS_NAME, ANY_VALUE})
	known_entry(&known, {PLUGINS_SECTION, "", PLUGINS_DISABLED, ANY_VALUE})
	file_entries_set(&f.written, known[:])
}


@(private = "file")
known_entry :: proc(list: ^[dynamic]File_Entry, e: File_Entry) {
	if _, found := find_entry(list[:], e); !found {
		append(list, e)
	}
}


// A file's problem, and that changes aren't written to it (temp)
not_saved :: proc(problem: string) -> string {
	return fmt.tprintf("%s. %s", problem, NOT_SAVED)
}


settings_file_destroy :: proc(f: ^Settings_File) {
	file_entries_set(&f.written, nil)
	delete(f.written)
	f^ = {}
}


// --- What typo writes --------------------------------------------------------------

// What typo writes in a layer's file (temp): the user's values that aren't
// their defaults, keybindings, the commands that work in terminals, and the
// servers' and plugins' tables; or the values a project sets, and its pinned
// files
settings_entries :: proc(
	s: ^Settings,
	scope: Settings_Scope,
	pinned: []string = nil,
) -> []File_Entry {
	entries := make([dynamic]File_Entry, context.temp_allocator)

	switch scope {
	case .User:
		for info, x in SETTINGS {
			value := toml_value(&s.user, x)
			if value != default_toml(x) {
				append(&entries, File_Entry{SECTION_KEYS[info.section], "", info.key, value})
			}
		}
		user_tables(&entries, s)

	case .Project:
		for info, x in SETTINGS {
			if x not_in s.project.set do continue

			value := toml_value(&s.project.values, x)
			append(&entries, File_Entry{SECTION_KEYS[info.section], "", info.key, value})
		}
		if len(pinned) > 0 {
			append(&entries, File_Entry{PINNED_SECTION, "", PINNED_NAME, pinned_toml(pinned)})
		}
	}
	return entries[:]
}


// The user's keybindings and terminal commands that aren't the defaults, and
// the servers' and plugins' tables, key by key
@(private = "file")
user_tables :: proc(entries: ^[dynamic]File_Entry, s: ^Settings) {
	keybindings := SECTION_KEYS[.Keybindings]
	for info, cmd in COMMANDS {
		if s.bindings[cmd] == default_bindings(cmd) do continue
		append(entries, File_Entry{keybindings, "", info.key, chords_toml(s.bindings[cmd])})
	}

	if s.terminal_commands != DEFAULT_TERMINAL_COMMANDS {
		value := terminal_commands_toml(s)
		append(entries, File_Entry{TERMINAL_COMMANDS_SECTION, "", TERMINAL_COMMANDS_NAME, value})
	}

	lsp := SECTION_KEYS[.Language_Servers]
	for o in s.servers {
		append(entries, File_Entry{section = lsp, table = o.name})
		for line in langs.override_lines(o) {
			append(entries, File_Entry{lsp, o.name, line.key, line.value})
		}
	}

	if len(s.plugins.disabled) > 0 {
		value := strings_toml(s.plugins.disabled[:])
		append(entries, File_Entry{PLUGINS_SECTION, "", PLUGINS_DISABLED, value})
	}
	for t in s.plugins.tables {
		append(entries, File_Entry{section = PLUGINS_SECTION, table = t.name})
		for v in t.values {
			append(entries, File_Entry{PLUGINS_SECTION, t.name, v.key, v.toml})
		}
	}
}


// The edits that take a file from what `old` writes to what `new` does (temp):
// keys set where new or changed, removed where gone (a table at once), and the
// old place of a moved setting removed wherever it is written
settings_edits :: proc(old, new: []File_Entry) -> []File_Entry {
	edits := make([dynamic]File_Entry, context.temp_allocator)

	// Set what is new or changed (a table needs nothing: its keys make it)
	for e in new {
		if e.key == "" do continue

		was, found := find_entry(old, e)
		unchanged := found && was.value == e.value
		if unchanged do continue

		append(&edits, e)
		moved_out(&edits, e)
	}

	// Remove what went (a key whose table went goes with it)
	for e in old {
		_, kept := find_entry(new, e)
		if kept do continue

		in_gone_table := e.key != "" && table_went(old, new, e)
		if in_gone_table do continue

		append(&edits, File_Entry{e.section, e.table, e.key, ""})
		moved_out(&edits, e)
	}
	return edits[:]
}


// The entry for the same key or table as `e`
@(private = "file")
find_entry :: proc(list: []File_Entry, e: File_Entry) -> (File_Entry, bool) {
	for x in list {
		if x.section == e.section && x.table == e.table && x.key == e.key {
			return x, true
		}
	}
	return {}, false
}


// Whether the table a key is in went as a whole
@(private = "file")
table_went :: proc(old, new: []File_Entry, e: File_Entry) -> bool {
	if e.table == "" do return false

	table := File_Entry{section = e.section, table = e.table}
	_, was := find_entry(old, table)
	_, is := find_entry(new, table)
	return was && !is
}


// Where a setting written by `e` was before it moved, removed
@(private = "file")
moved_out :: proc(edits: ^[dynamic]File_Entry, e: File_Entry) {
	if e.table != "" do return
	if e.key == "" do return

	for info, x in SETTINGS {
		same := SECTION_KEYS[info.section] == e.section && info.key == e.key
		if !same do continue

		old := MOVED_SETTINGS[x]
		dot := strings.index_byte(old, '.')
		if dot > 0 {
			append(edits, File_Entry{section = old[:dot], key = old[dot + 1:]})
		}
		return
	}
}


// The keys an entry names, from the file's root (temp)
@(private = "file")
entry_path :: proc(e: File_Entry) -> []string {
	path := make([dynamic]string, context.temp_allocator)
	append(&path, e.section)
	if e.table != "" do append(&path, e.table)
	if e.key != "" do append(&path, e.key)
	return path[:]
}


// Puts copies of `entries` in place of a list's (owned)
@(private = "file")
file_entries_set :: proc(list: ^[dynamic]File_Entry, entries: []File_Entry) {
	copies := file_entries_clone(entries)
	file_entries_delete(list^)
	list^ = copies
}


// Copies of entries (owned)
file_entries_clone :: proc(entries: []File_Entry) -> [dynamic]File_Entry {
	out := make([dynamic]File_Entry, 0, len(entries))
	for e in entries {
		cloned := File_Entry {
			section = strings.clone(e.section),
			table   = strings.clone(e.table),
			key     = strings.clone(e.key),
			value   = strings.clone(e.value),
		}
		append(&out, cloned)
	}
	return out
}


file_entries_delete :: proc(list: [dynamic]File_Entry) {
	for e in list {
		delete(e.section)
		delete(e.table)
		delete(e.key)
		delete(e.value)
	}
	delete(list)
}


// --- Values as TOML ----------------------------------------------------------------

// A setting's value as TOML (temp)
@(private = "file")
toml_value :: proc(s: ^Setting_Values, x: Setting) -> string {
	switch v in setting_value(s, x) {
	case ^bool:   return fmt.tprintf("%v", v^)
	case ^int:    return fmt.tprintf("%d", v^)
	case ^f64:    return format_decimal(v^)
	case ^string: return toml.quote(v^)
	}
	return ""
}


// A setting's default as TOML (temp)
@(private = "file")
default_toml :: proc(x: Setting) -> string {
	switch v in SETTINGS[x].default {
	case bool:   return fmt.tprintf("%v", v)
	case int:    return fmt.tprintf("%d", v)
	case f64:    return format_decimal(v)
	case string: return toml.quote(v)
	}
	return ""
}


// A command's chords: one as a string, else a list (temp)
@(private = "file")
chords_toml :: proc(chords: [MAX_CHORDS]Chord) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for c in chords {
		if chord_bound(c) do append(&names, format_chord(c))
	}
	if len(names) == 1 do return toml.quote(names[0])
	return strings_toml(names[:])
}


// The commands that work while a terminal has focus, as a TOML list (temp)
@(private = "file")
terminal_commands_toml :: proc(s: ^Settings) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for cmd in s.terminal_commands do append(&names, COMMANDS[cmd].key)
	return strings_toml(names[:])
}


// Strings as a TOML list on one line (temp)
@(private = "file")
strings_toml :: proc(list: []string) -> string {
	quoted := make([]string, len(list), context.temp_allocator)
	for s, i in list do quoted[i] = toml.quote(s)
	return fmt.tprintf("[%s]", strings.join(quoted, ", ", context.temp_allocator))
}


// The pinned files as a TOML list, one to a line (temp)
@(private = "file")
pinned_toml :: proc(pinned: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "[\n")
	for path in pinned do fmt.sbprintf(&sb, "\t%s,\n", toml.quote(path))
	strings.write_string(&sb, "]")
	return strings.to_string(sb)
}


// --- On the config thread ----------------------------------------------------------

// A settings file's text with edits made
Edited_Text :: struct {
	text:     string, // temp
	ok:       bool,   // false when the text doesn't parse: nothing is edited
	problems: string, // owned: its settings' problems as edited, or why it wasn't
	refused:  string, // owned: the edits left out, by key, and why
}


// Makes edits in a settings file's text. None are made when it doesn't parse
// (ok false). An edit that can't be made there (under a value that isn't a
// table, in an array of tables) is left out, the others made; none are when
// the text they make wouldn't parse. Lines are the text's as given
settings_edit_text :: proc(
	text: string,
	edits: []File_Entry,
	scope: Settings_Scope,
) -> (
	r: Edited_Text,
) {
	name := scope == .User ? "settings.toml" : ".typo/settings.toml"
	toml_edits := make([]toml.Edit, len(edits), context.temp_allocator)
	for e, i in edits do toml_edits[i] = {entry_path(e), e.value}

	out, failures, err := toml.edit(text, toml_edits, context.temp_allocator)
	if err.line != 0 {
		r.problems = fmt.aprintf("%s line %d: %s", name, err.line, err.msg)
		return
	}
	r.ok = true

	// The edits left out, by key
	refused := make([dynamic]string, context.temp_allocator)
	for failure in failures {
		e := toml_edits[failure.index]
		verb := e.value == "" ? "remove" : "set"
		key := toml.dotted(e.path)
		line := failure.err.line
		at := line != 0 ? fmt.tprintf(" (%s line %d)", name, line) : ""
		append(&refused, fmt.tprintf("could not %s %s%s: %s", verb, key, at, failure.err.msg))
	}

	// Never edited into text that doesn't parse
	loaded := settings_parse(out, scope)
	if !loaded.read {
		problem := fmt.tprintf("typo could not edit %s: %s", name, loaded.problems)
		append(&refused, problem)
		loaded_settings_destroy(&loaded)
		out = text
		loaded = settings_parse(text, scope)
	}
	defer loaded_settings_destroy(&loaded)

	r.text = out
	r.problems = strings.clone(loaded.problems)
	if len(refused) > 0 do r.refused = strings.join(refused[:], "; ")
	return
}


// --- On the UI thread --------------------------------------------------------------

// An edit of a settings file was made, or not: its problems are shown, and a
// change not saved is said in a notice. Refused because the file doesn't
// parse, nothing more is written to it until it is read again
settings_file_edited :: proc(r: ^Config_Edited) {
	s := &g.settings
	f := &s.files[r.scope]
	problem := r.scope == .User ? &s.error : &s.project_error
	was_pending := f.pending
	f.pending = r.pending

	switch {
	case r.unreadable:
		f.unreadable = true
		set_string(problem, not_saved(r.problems))
		settings_not_saved(f, r.scope, problem^)

	case r.pending:
		// Said once, not at every try
		set_string(problem, r.problems)
		if !was_pending do settings_not_saved(f, r.scope, r.problems)

	case r.refused != "":
		both := r.problems == "" ? r.refused : fmt.tprintf("%s; %s", r.refused, r.problems)
		set_string(problem, both)
		settings_not_saved(f, r.scope, r.refused)

	case:
		set_string(problem, r.problems)
	}
}
