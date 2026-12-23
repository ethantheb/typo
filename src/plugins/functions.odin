package plugins

// The C functions in a plugin's `typo` table, which the prelude wraps:
// calls of the app's API (`_call` waits for the answer, `_send` doesn't),
// the log, JSON, UI trees, the plugin's own source files and, with the
// `process` capability, processes

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

import "../diff"
import lua "../../vendor/luajit"


// The largest text typo.json.encode makes
@(private = "file")
JSON_ENCODE_MAX :: 32 * 1024 * 1024

// The most views whose tree's problem is kept (to log it only when it changes)
@(private)
PROBLEM_VIEWS_MAX :: 64


// Sets the global `typo` to a table of the C functions the plugin may use
@(private)
register_functions :: proc(p: ^Plugin) {
	L := p.host.L
	lua.newtable(L)

	set_function(L, "_call", fn_call)
	set_function(L, "_send", fn_send)
	set_function(L, "_log", fn_log)
	set_function(L, "_json_encode", fn_json_encode)
	set_function(L, "_json_decode", fn_json_decode)
	set_function(L, "_tree", fn_tree)
	set_function(L, "_source", fn_source)
	set_function(L, "_diff_counts", fn_diff_counts)
	set_function(L, "_words", fn_words)
	set_function(L, "_marked", fn_marked)
	set_function(L, "_json_members", fn_json_members)

	set_function(L, "_settings_problems", fn_settings_problems)
	set_function(L, "_later", fn_later)
	set_function(L, "_after", fn_after)
	set_function(L, "_cancel", fn_cancel)

	// Only with the capability, so a plugin without it can't reach them at all
	if p.manifest.caps.process {
		set_function(L, "_spawn", fn_spawn)
		set_function(L, "_write", fn_write)
		set_function(L, "_close_stdin", fn_close_stdin)
		set_function(L, "_kill", fn_kill)
	}
	if p.manifest.caps.fs != .None {
		set_function(L, "_file_text", fn_file_text)
		set_function(L, "_file_edits", fn_file_edits)
		set_function(L, "_file_write", fn_file_write)
	}

	// The metatable typo.json.array marks a table with (an empty one is "[]"),
	// kept in the registry too, where the encoder finds it without allocating
	lua.newtable(L)
	lua.pushlightuserdata(L, &array_tag)
	lua.pushvalue(L, -2)
	lua.rawset(L, lua.REGISTRYINDEX)
	lua.setfield(L, -2, "_array_mt")

	// For the prelude: the settings the manifest declares and the user's table
	push_setting_specs(L, p.manifest.settings)
	lua.setfield(L, -2, "_setting_specs")
	if pushed, _ := json_push(L, user_settings_json(p.name)); !pushed {
		lua.newtable(L)
	}
	lua.setfield(L, -2, "_settings_user")

	// For the prelude: the tag of a task's call, and the mark of the hook's errors
	lua.pushlightuserdata(L, &host_tag)
	lua.setfield(L, -2, "_host_tag")
	push_string(L, STOP_MARK)
	lua.setfield(L, -2, "_stop_mark")

	// The plugin's name, for its own messages
	push_string(L, p.name)
	lua.setfield(L, -2, "name")

	lua.setglobal(L, "typo")
}


@(private = "file")
set_function :: proc(L: ^lua.State, name: cstring, f: lua.CFunction) {
	lua.pushcclosure(L, f, 0)
	lua.setfield(L, -2, name)
}


// --- Calls -------------------------------------------------------------------------

// typo._call(name, args): yields the task to the host (resume_task), which
// hands the call over and resumes the task with (ok, result) once answered.
// Where Lua can't yield (in a sort's comparator, a gsub callback) the yield
// fails here, before anything was handed over
@(private = "file")
fn_call :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	// pushthread answers 1 for the main thread, which isn't a task
	main_thread := c.int(lua.pushthread(L)) == 1
	lua.pop(L, 1)
	if main_thread {
		return raise(L, "typo.call works inside a callback (it waits for its answer)")
	}
	if lua.type(L, 1) != .STRING do return raise(L, "a call needs a name")

	lua.settop(L, 2)
	lua.pushlightuserdata(L, &host_tag)
	lua.insert(L, 1)
	return c.int(lua.yield(L, 3))
}


// typo._send(name, args): a call whose answer isn't wanted
@(private = "file")
fn_send :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	_, problem := hand_call(current, L, 1, 2, false)
	if problem != "" do return raise(L, problem)
	return 0
}


// typo._later(fn): runs fn as a task of its own once the message under way
// (or the entry) is done
@(private = "file")
fn_later :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if lua.type(L, 1) != .FUNCTION do return raise(L, "later takes a function")

	lua.settop(L, 1)
	ref := lua.L_ref(L, lua.REGISTRYINDEX)
	append(&current.host.later, ref)
	return 0
}


// typo._after(ms, fn): runs fn as a task of its own once ms have passed; the
// timer's id, for typo._cancel
@(private = "file")
fn_after :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	h := &current.host
	if lua.type(L, 1) != .NUMBER do return raise(L, "after takes a time in ms")
	if lua.type(L, 2) != .FUNCTION do return raise(L, "after takes a function")
	if len(h.timers) >= TIMERS_MAX {
		return raise(L, fmt.tprintf("a plugin has at most %d timers waiting", TIMERS_MAX))
	}

	// When, within the longest wait (NaN isn't a time)
	ms := f64(lua.tonumber(L, 1))
	if math.is_nan(ms) do return raise(L, "after takes a time in ms")
	most := f64(TIMER_MAX_WAIT / time.Millisecond)
	wait := time.Duration(clamp(ms, 0, most) * 1e6)
	due := time.tick_add(time.tick_now(), wait)

	lua.settop(L, 2)
	ref := lua.L_ref(L, lua.REGISTRYINDEX)
	h.next_timer += 1
	timer := Timer{h.next_timer, due, ref}

	// In order: after those due no later
	at := len(h.timers)
	for t, i in h.timers {
		if time.tick_diff(due, t.due) > 0 {
			at = i
			break
		}
	}
	inject_at(&h.timers, at, timer)

	lua.pushinteger(L, lua.Integer(timer.id))
	return 1
}


// typo._cancel(id): the timer won't run; whether it was waiting
@(private = "file")
fn_cancel :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	h := &current.host
	id := u32(lua.tointeger(L, 1))

	for t, i in h.timers {
		if t.id != id do continue

		lua.L_unref(L, lua.REGISTRYINDEX, t.ref)
		ordered_remove(&h.timers, i)
		lua.pushboolean(L, true)
		return 1
	}
	lua.pushboolean(L, false)
	return 1
}


// --- Log and JSON ------------------------------------------------------------------

// typo._log(text, is_error)
@(private = "file")
fn_log :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	p := current

	text := utf8_cut(lua_string(L, 1), LOG_LINE_MAX)
	log_line(p, bool(lua.toboolean(L, 2)), "%s: %s", p.name, text)
	return 0
}


// The longest text diff_counts compares
@(private = "file")
DIFF_COUNTS_MAX :: 1024 * 1024


// typo._diff_counts(old, new) -> the lines added and removed, as a diff node
// of them shows, or nothing for text too long to compare
@(private = "file")
fn_diff_counts :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	if lua.type(L, 1) != .STRING || lua.type(L, 2) != .STRING {
		return raise(L, "diff_counts takes two strings")
	}
	old, new := lua_string(L, 1), lua_string(L, 2)
	if max(len(old), len(new)) > DIFF_COUNTS_MAX do return 0

	added, removed := 0, 0
	hunks, _, _ := diff.line_hunks(transmute([]u8)old, transmute([]u8)new, context.temp_allocator)
	for h in hunks {
		added += h.new_hi - h.new_lo
		removed += h.old_hi - h.old_lo
	}
	lua.pushinteger(L, lua.Integer(added))
	lua.pushinteger(L, lua.Integer(removed))
	return 2
}


// typo._words(text) -> the words of it a tree counts (TREE_MAX_WORDS)
@(private = "file")
fn_words :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if lua.type(L, 1) != .STRING do return raise(L, "words takes a string")

	lua.pushinteger(L, lua.Integer(words_in(lua_string(L, 1))))
	return 1
}


// typo._marked(text) -> what a question shows marked in a text (marked_in): how
// many characters as codes, how long its longest long run of spaces is, and how
// much in it only looks like such a mark
@(private = "file")
fn_marked :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if lua.type(L, 1) != .STRING do return raise(L, "marked takes a string")

	codes, blanks, alike := marked_in(lua_string(L, 1))
	lua.pushinteger(L, lua.Integer(codes))
	lua.pushinteger(L, lua.Integer(blanks))
	lua.pushinteger(L, lua.Integer(alike))
	return 3
}


// typo._json_encode(value) -> text
@(private = "file")
fn_json_encode :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	// Raised once the text is let go, so failures in a loop don't pile up
	if !push_encoded(L) do return c.int(lua.error(L))
	return 1
}


// Pushes the value at 1 as JSON text, or why it can't be. The text is the
// host's memory, let go before this returns
@(private = "file")
push_encoded :: proc(L: ^lua.State) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	text, problem := json_encode(L, 1, context.temp_allocator, JSON_ENCODE_MAX)
	switch {
	case problem != "":
		push_string(L, problem)
		return false
	case len(text) > state_room():
		push_string(L, "not enough memory")
		return false
	}
	push_string(L, text)
	return true
}


// typo._json_decode(text) -> value, or nil and why not
@(private = "file")
fn_json_decode :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	if lua.type(L, 1) != .STRING do return raise(L, "json.decode takes a string")
	pushed, problem := json_push(L, lua_string(L, 1))
	if pushed do return 1

	lua.pushnil(L)
	push_string(L, problem)
	return 2
}


// --- UI trees ----------------------------------------------------------------------

// typo._tree(view, root, title): flattens a view's tree and hands it over; its
// handlers (on_click, ...) go to typo._handlers[view]. A tree past the limits
// is cut: the log says why and the plugin gets the "tree_cut" event
@(private = "file")
fn_tree :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	p := current

	view := u32(lua.tointeger(L, 1))
	if lua.type(L, 2) != .TABLE do return raise(L, "a view's render returns a node")

	tree, problem, cut := tree_build(L, view, 2, lua_string(L, 3))
	report_tree(p, view, problem, cut)
	if tree != nil do hand_over(p, Out_Tree{view, tree})
	return 0
}


// Logs a view's tree's problem when it changes, and tells the plugin when the
// tree is cut. The problems kept are per view the plugin names, so past
// PROBLEM_VIEWS_MAX of them they are forgotten (each may be logged once more)
@(private = "file")
report_tree :: proc(p: ^Plugin, view: u32, problem: string, cut: bool) {
	heap := runtime.heap_allocator()
	h := &p.host

	// The plugin hears of every tree cut, so one that shows less each time gets
	// to one that isn't
	if cut {
		info := fmt.tprintf(`{{"view":%d,"problem":%s}}`, view, json_quote(problem))
		post(p, Msg_Event{strings.clone("tree_cut", heap), strings.clone(info, heap)})
	}

	last := h.problems[view]
	if problem == last do return

	delete(last, heap)
	if problem == "" {
		delete_key(&h.problems, view)
		return
	}
	if view not_in h.problems && len(h.problems) >= PROBLEM_VIEWS_MAX {
		for _, kept in h.problems do delete(kept, heap)
		clear(&h.problems)
	}
	h.problems[view] = strings.clone(problem, heap)

	log_line(p, true, "%s: %s", p.name, problem)
}


// --- Settings --------------------------------------------------------------------

// {{key, type, default, options}, ...}
@(private = "file")
push_setting_specs :: proc(L: ^lua.State, specs: []Setting_Spec) {
	lua.createtable(L, c.int(len(specs)), 0)
	for spec, i in specs {
		lua.createtable(L, 0, 4)
		push_string(L, spec.key)
		lua.setfield(L, -2, "key")
		push_string(L, SETTING_TYPE_NAMES[spec.type])
		lua.setfield(L, -2, "type")
		if pushed, _ := json_push(L, spec.default); pushed {
			lua.setfield(L, -2, "default")
		}

		lua.createtable(L, c.int(len(spec.options)), 0)
		for o, j in spec.options {
			push_string(L, o)
			lua.rawseti(L, -2, c.int(j + 1))
		}
		lua.setfield(L, -2, "options")
		lua.rawseti(L, -2, c.int(i + 1))
	}
}


// typo._settings_problems({text, ...}): what is wrong with the user's settings
@(private = "file")
fn_settings_problems :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	p := current

	parts := make([dynamic]string, context.temp_allocator)
	if lua.type(L, 1) == .TABLE {
		for i in 1 ..= int(lua.objlen(L, 1)) {
			lua.rawgeti(L, 1, c.int(i))
			append(&parts, strings.clone(lua_string(L, -1), context.temp_allocator))
			lua.pop(L, 1)
		}
	}
	joined := strings.join(parts[:], "; ", context.temp_allocator)

	sync.guard(&p.mutex)
	delete(p.settings_problems, runtime.heap_allocator())
	p.settings_problems = strings.clone(joined, runtime.heap_allocator())
	return 0
}


// --- Files -------------------------------------------------------------------------

// typo._file_text(token, line?, limit?) -> the file's text (from its line
// `line`, 1-based, at most `limit` lines), or nil and why not
@(private = "file")
fn_file_text :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if env.file_text == nil do return raise(L, "typo has no files")

	// The file's text is the host's memory, let go before this returns
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text, problem := env.file_text(current, u64(lua.tonumber(L, 1)))
	if problem == "" {
		line := int(lua.tointeger(L, 2))
		limit := lua.type(L, 3) == .NUMBER ? int(lua.tointeger(L, 3)) : -1
		text = lines_from(text, line, limit)
		if len(text) > state_room() do problem = "not enough memory for the file's text"
	}
	if problem != "" {
		lua.pushnil(L)
		push_string(L, problem)
		return 2
	}
	push_string(L, text)
	return 1
}


// Lines `first` (1-based; 0 is 1) onward of a text, at most `limit` of them (-1:
// all), without copying
@(private)
lines_from :: proc(text: string, first, limit: int) -> string {
	start := 0
	for _ in 1 ..< max(first, 1) {
		next := strings.index_byte(text[start:], '\n')
		if next < 0 do return ""
		start += next + 1
	}
	if limit < 0 do return text[start:]

	end := start
	for i in 0 ..< limit {
		next := strings.index_byte(text[end:], '\n')
		if next < 0 do return text[start:]
		end += next + (i + 1 < limit ? 1 : 0)
	}
	return text[start:end]
}


// typo._file_edits(token, text) -> a token for "files.apply", or nil and why not
@(private = "file")
fn_file_edits :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if env.file_edits == nil do return raise(L, "typo has no files")
	if lua.type(L, 2) != .STRING do return raise(L, "files.write takes text")

	edits, problem := env.file_edits(current, u64(lua.tonumber(L, 1)), lua_string(L, 2))
	if problem != "" {
		lua.pushnil(L)
		push_string(L, problem)
		return 2
	}
	lua.pushnumber(L, lua.Number(edits))
	return 1
}


// typo._file_write(token, text) -> true, or nil and why not
@(private = "file")
fn_file_write :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	if env.file_write == nil do return raise(L, "typo has no files")
	if lua.type(L, 2) != .STRING do return raise(L, "files.write takes text")

	problem := env.file_write(current, u64(lua.tonumber(L, 1)), lua_string(L, 2))
	if problem != "" {
		lua.pushnil(L)
		push_string(L, problem)
		return 2
	}
	lua.pushboolean(L, true)
	return 1
}


// --- Source files ------------------------------------------------------------------

// typo._source(path) -> the text of one of the plugin's own files, or nil
@(private = "file")
fn_source :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()

	text, found := source_file(current, lua_string(L, 1))
	if !found {
		lua.pushnil(L)
		return 1
	}
	push_string(L, text)
	return 1
}


// A file of the plugin's (temp, or embedded): only a relative path inside its
// folder
@(private)
source_file :: proc(p: ^Plugin, path: string) -> (text: string, found: bool) {
	if path == "" || filepath.is_abs(path) || strings.contains(path, "..") {
		return "", false
	}

	if p.source.dir == "" {
		for f in p.source.files {
			if f.name == path do return string(f.data), true
		}
		return "", false
	}

	full, _ := filepath.join({p.source.dir, path}, context.temp_allocator)
	data, err := os.read_entire_file(full, context.temp_allocator)
	if err != nil do return "", false
	return string(data), true
}
