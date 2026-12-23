package editor

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"

import "safejson"

// Writing state.json, which every typo window shares. A window writes what it
// changed, not what it has: each change is made on the config thread in the
// file as it is then, so the projects opened and commands run in other windows
// stay, with their marks (restore_mark.odin) and what a newer typo keeps there


// state.json's fields a window changes, by their names in the file
State_Field :: enum {
	project,
	imported,
	recent,
	commands,
	plugin_commands,
	sidebar_width,
}

State_Change_Kind :: enum {
	Set,   // the whole field, `text` its JSON
	First, // `text` is an entry used: first in its list
	Gone,  // `text` is an entry taken out
}

// A change of the file
State_Change :: struct {
	field: State_Field,
	what:  State_Change_Kind,
	text:  string, // owned
}

// Makes changes in state.json
Config_State :: struct {
	path:    string,                // owned
	changes: [dynamic]State_Change, // owned
}

// What state.json held as typo started (state_hold)
Config_State_Read :: struct {
	path: string, // owned
	text: string, // owned
}

// Changes whose write failed (the file held by another program), made with the
// next ones or as typo quits. Config thread only
@(private = "file")
unwritten: Config_State

// What state.json held when this typo last read or wrote it. Config thread only
@(private = "file")
held: struct {
	path: string, // both the heap's
	text: string,
}


state_changes_delete :: proc(changes: [dynamic]State_Change) {
	for c in changes do delete(c.text)
	delete(changes)
}


// Makes changes (taking them) in state.json, with those kept from before.
// False, keeping them, if the file is there but can't be read, or can't be
// written
state_change_file :: proc(job: ^Config_State) -> bool {
	if unwritten.path == job.path {
		append(&unwritten.changes, ..job.changes[:])
		delete(job.path)
		delete(job.changes)
	} else {
		unwritten_forget()
		unwritten = job^
	}
	job^ = {}

	return state_write_kept()
}


// Makes the changes kept, if any
state_write_kept :: proc() -> bool {
	if len(unwritten.changes) == 0 do return true
	if !state_file_write(unwritten.path, unwritten.changes[:]) do return false

	unwritten_forget()
	return true
}


// Quitting: the changes kept get a last try
state_file_finish :: proc() {
	state_write_kept()
	unwritten_forget()
}


@(private = "file")
unwritten_forget :: proc() {
	delete(unwritten.path)
	state_changes_delete(unwritten.changes)
	unwritten = {}
}


// Makes changes in state.json, keeping the rest of it. A file that is there
// but can't be read is left as it is
state_file_write :: proc(path: string, changes: []State_Change) -> bool {
	current, readable := state_text(path)
	if !readable do return false

	saved: App_State
	_, _ = safejson.unmarshal_fields(current, &saved)
	changed: bit_set[State_Field]
	for c in changes {
		change_state(&saved, c)
		changed += {c.field}
	}
	return state_compose(path, current, saved, changed, saved.restoring)
}


// state.json's text (temp), "" without the file. One that isn't an object (cut
// short as the computer went off, a sync client's) is kept aside, and what the
// file last held is its text. False if it can't be read, or kept
state_text :: proc(path: string) -> (text: string, ok: bool) {
	data, err := read_file_waiting(path, context.temp_allocator)
	if err != .None do return "", err == .Missing

	nothing: struct {}
	_, valid := safejson.unmarshal_fields(string(data), &nothing)
	if valid {
		state_hold(path, string(data))
		return string(data), true
	}

	if strings.trim_space(string(data)) != "" {
		if !keep_aside(path, data, false, "it can't be read as typo's state") {
			return "", false
		}
	}
	if held.path != path do return "", true
	return strings.clone(held.text, context.temp_allocator), true
}


// Keeps what state.json holds, for when it can't be read (state_text)
state_hold :: proc(path, text: string) {
	heap := runtime.heap_allocator()
	delete(held.path, heap)
	delete(held.text, heap)
	held = {strings.clone(path, heap), strings.clone(text, heap)}
}


@(private = "file")
change_state :: proc(s: ^App_State, c: State_Change) {
	switch c.field {
	case .project, .sidebar_width:
		_, _ = safejson.unmarshal_fields(set_text(c), s)

	case .imported:
		if c.what == .Set {
			_, _ = safejson.unmarshal_fields(set_text(c), s)
			return
		}
		kept := make([dynamic]Imported_Project, context.temp_allocator)
		for imported in s.imported {
			if !same_path(imported.root, c.text) do append(&kept, imported)
		}
		s.imported = kept[:]

	case .recent:
		// Made again since it was found gone, by another window perhaps
		if c.what == .Gone && os.is_dir(c.text) {
			return
		}
		change_list(&s.recent, c, RECENT_PROJECTS_MAX)

	case .commands:        change_list(&s.commands, c, RECENT_COMMANDS_MAX)
	case .plugin_commands: change_list(&s.plugin_commands, c, RECENT_COMMANDS_MAX)
	}
}


// A field set, as an object holding it (temp)
@(private = "file")
set_text :: proc(c: State_Change) -> string {
	name := state_field_name(c.field)
	return strings.concatenate({`{"`, name, `": `, c.text, "}"}, context.temp_allocator)
}


@(private = "file")
change_list :: proc(list: ^[]string, c: State_Change, most: int) {
	entries := make([dynamic]string, context.temp_allocator)
	if c.what == .First do append(&entries, c.text)

	for entry in list {
		same := entry == c.text || (c.field == .recent && same_path(entry, c.text))
		if !same && len(entries) < most {
			append(&entries, entry)
		}
	}
	list^ = entries[:]
}


@(private = "file")
state_field_name :: proc(field: State_Field) -> string {
	switch field {
	case .project:         return "project"
	case .imported:        return "imported"
	case .recent:          return "recent"
	case .commands:        return "commands"
	case .plugin_commands: return "plugin_commands"
	case .sidebar_width:   return "sidebar_width"
	}
	return ""
}


// Writes state.json: the members of `current` as they are, but the `changed`
// ones as `saved` has them, and the marks
state_compose :: proc(
	path: string,
	current: string,
	saved: App_State,
	changed: bit_set[State_Field],
	marks: []Restoring,
) -> bool {
	MARKS :: "restoring"
	sb := strings.builder_make(context.temp_allocator)

	it := safejson.items(current)
	for key, value in safejson.next(&it) {
		replaced := key == MARKS
		for field in changed {
			if state_field_name(field) == key do replaced = true
		}
		if !replaced do write_member(&sb, key, value)
	}

	if changed != {} {
		text, err := json.marshal(saved, {pretty = true}, context.temp_allocator)
		if err != nil do return false
		for field in changed {
			name := state_field_name(field)
			value, found := safejson.member(string(text), name)
			if found do write_member(&sb, name, value)
		}
	}

	if len(marks) > 0 {
		value, err := json.marshal(marks, {}, context.temp_allocator)
		if err == nil do write_member(&sb, MARKS, string(value))
	}
	strings.write_string(&sb, strings.builder_len(sb) > 0 ? "\n}" : "{}")

	_, ok := write_file_atomic(path, strings.to_string(sb))
	if ok do state_hold(path, strings.to_string(sb))
	return ok
}


@(private = "file")
write_member :: proc(sb: ^strings.Builder, key, value: string) {
	strings.write_string(sb, strings.builder_len(sb^) == 0 ? "{" : ",")
	strings.write_string(sb, "\n\t\"")
	strings.write_string(sb, key)
	strings.write_string(sb, "\": ")
	strings.write_string(sb, value)
}
