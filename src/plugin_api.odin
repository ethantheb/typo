package editor

// The API table: what plugins can ask the app to do (docs/plugins.md, The
// API). A call arrives from a plugin's thread as a name and JSON arguments,
// runs here on the UI thread with the code the UI runs, and answers with JSON.
// `api_run` is the one gate every call passes: an entry names the capability
// the manifest must grant to make it at all, and its `run` applies the rules
// that depend on the arguments. Checks that need the disk (where a path really
// leads) run before the call is handed over, on the plugin's thread
// (`prepare`, through plugins.env). Every call has a prepare: the plugin's
// JSON is decoded there into the fields the call takes, each within its size,
// and encoded again, so the UI thread reads only those few bytes, and what a
// prepare adds can't come from the plugin. While the user is being asked
// something (a dialog, the unsaved-changes flow), notices wait and commands
// are refused, as typo ctl's requests are

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "buffer"
import "lsp"
import "plugins"
import "textedit"


Api_Call :: struct {
	name:    string,
	doc:     string,  // one line, for docs and stubs
	cap:     Api_Cap, // what the manifest must grant to make the call
	run:     proc(p: ^plugins.Plugin, args: string) -> (result: string, problem: string),
	// On the plugin's thread before the call is handed over: the arguments
	// decoded into the call's fields and encoded again (temp), or why the call
	// can't go
	prepare: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string),
}

// A capability a call needs (plugins.Capabilities)
Api_Cap :: enum u8 {
	None,
	Fs,        // any `fs`; the call checks paths against it
	Clipboard,
	Process,   // starting programs
}

@(private = "file")
API_CAP_NAMES := [Api_Cap]string {
	.None      = "",
	.Fs        = "fs",
	.Clipboard = "clipboard",
	.Process   = "process",
}

API := [?]Api_Call {
	{
		name    = "notify",
		doc     = "Shows a notice, once the user isn't being asked something: {title, text}",
		run     = api_notify,
		prepare = prepare_notify,
	},
	{
		name    = "project.root",
		doc     = "The project's folder -> {root}",
		run     = api_project_root,
		prepare = prepare_no_args,
	},
	{
		name    = "editor.current",
		doc     = "The file in use, its caret's line and its selected text (of a file the " +
		"plugin may read) -> {path, line, selection, readable}",
		cap     = .Fs,
		run     = api_editor_current,
		prepare = prepare_reach,
	},
	{
		name    = "panes.open",
		doc     = "Opens a file beside the pane in use (outside the project with fs = " +
		"\"any\"), at a line and column if given: {path, line?, column?, focus?} -> {pane}",
		run     = api_open_file,
		prepare = prepare_open_file,
	},
	{
		name    = "panes.open_plugin",
		doc     = "Opens a pane of one of the plugin's kinds (at most 8 open): " +
		"{kind, side?, focus?} -> {pane, view}",
		run     = api_open_plugin,
		prepare = prepare_open_plugin,
	},
	{
		name    = "panes.focus_view",
		doc     = "Shows and focuses one of the plugin's panes: {view}",
		run     = api_focus_view,
		prepare = prepare_view,
	},
	{
		name    = "panes.close_view",
		doc     = "Closes one of the plugin's panes: {view}",
		run     = api_close_view,
		prepare = prepare_view,
	},
	{
		name    = "panes.set_state",
		doc     = "Keeps a small table (at most 4 KB as JSON) with one of the plugin's " +
		"panes; a restored pane's open gets it: {view, state}",
		run     = api_set_state,
		prepare = prepare_set_state,
	},
	{
		name    = "commands.run",
		doc     = "Runs a command by its settings.toml key (one that changes the file in " +
		"use needs fs and that file, one that starts a shell process, closing a pane " +
		"not the plugin's control): {command} -> {ran}",
		run     = api_command,
		prepare = prepare_command,
	},
	{
		name    = "terminal.run",
		doc     = "Opens a typo terminal running a command, in the project's folder or " +
		"`cwd`: {command, cwd?} -> {pane}",
		cap     = .Process,
		run     = api_terminal_run,
		prepare = prepare_terminal_run,
	},
	{
		name    = "files.open",
		doc     = "A token to read or write a file through (typo.files): an open file's " +
		"text as its editor has it: {path, write?} -> {token, open}",
		cap     = .Fs,
		run     = api_files_open,
		prepare = prepare_files_open,
	},
	{
		name    = "control.reply",
		doc     = "Answers a typo ctl request for one of the plugin's panes (typo.control): " +
		"{id, ok, json} with the answer encoded, or {id, ok = false, message}",
		run     = api_control_reply,
		prepare = prepare_control_reply,
	},
	{
		name    = "files.apply",
		doc     = "Applies edits typo.files.write worked out to an open file, then saves it " +
		"as it is (no trimming, no final line break added): {edits}",
		cap     = .Fs,
		run     = api_files_apply,
		prepare = prepare_files_apply,
	},
}

// The most a pane's state (panes.set_state) is as JSON
PLUGIN_STATE_MAX :: 4 * 1024

// The most of a path, a name (a pane kind, a command's key) and a command
// line a call takes
@(private)
PATH_ARG_MAX :: 32 * 1024
@(private = "file")
NAME_ARG_MAX :: 256
@(private = "file")
COMMAND_LINE_MAX :: 32 * 1024

// The most of a selection editor.current hands over
@(private = "file")
SELECTION_MAX :: 64 * 1024

// The most of a notice's title and text shown
@(private = "file")
NOTIFY_TITLE_MAX :: 200
@(private = "file")
NOTIFY_TEXT_MAX :: 2000

// Commands that use the clipboard: with the clipboard capability. Every other
// command typo ctl refuses (DO_REFUSED) plugins can't run either
@(private = "file")
CLIPBOARD_COMMANDS :: bit_set[Command]{.Copy, .Cut, .Paste}

// Commands a plugin runs without a capability: they move the view, the
// carets, the find bar's options and the panes, and change no file. Close
// pane closes the plugin's own panes freely, any other with `control` (which
// drives the window anyway). Any other command changes the file in use, saves
// it or copies from it: with fs, and only on a file the plugin may reach
@(private = "file")
VIEW_COMMANDS :: bit_set[Command]{
	.Find_Next,
	.Find_Previous,
	.Find_Match_Case,
	.Find_Whole_Word,
	.Find_Regex,
	.Toggle_Sidebar,
	.Maximize_Pane,
	.Focus_Next_Pane,
	.Open_Settings,
	.Select_All,
	.Add_Cursor_Above,
	.Add_Cursor_Below,
	.Add_Next_Occurrence,
	.Select_All_Occurrences,
	.Skip_Occurrence,
	.Remove_Last_Cursor,
	.Add_Cursors_To_Line_Ends,
	.Column_Select_Up,
	.Column_Select_Down,
	.Column_Select_Left,
	.Column_Select_Right,
	.Expand_Selection,
	.Shrink_Selection,
	.Go_To_Bracket,
	.Subword_Left,
	.Subword_Right,
	.Select_Subword_Left,
	.Select_Subword_Right,
	.Toggle_Markdown_View,
	.Go_To_Definition,
	.Trigger_Completion,
	.Show_Signature_Help,
	.Go_Back,
	.Go_Forward,
	.Show_Hover,
	.Next_Problem,
	.Previous_Problem,
	.Zoom_In,
	.Zoom_Out,
	.Reset_Zoom,
	.Open_Git,
}

// Commands that may start a shell: with the process capability
@(private = "file")
SHELL_COMMANDS :: bit_set[Command]{.Toggle_Terminal, .New_Terminal, .Split_Right, .Split_Down}

// The most panes of its own a plugin has open, and the most panes the window
// has before plugins' calls stop adding more
@(private)
PLUGIN_VIEWS_MAX :: 8
@(private)
PLUGIN_PANES_MAX :: 32

// The most notices waiting for the user to answer what they are asked
@(private = "file")
NOTICES_MAX :: 4

// The most a JSON text from a plugin or the session nests: the parser
// recurses, so deeper text isn't parsed at all
@(private)
JSON_DEPTH_MAX :: 128

// The project's folder, for calls prepared on plugins' threads
@(private = "file")
api_shared: struct {
	mutex: sync.Mutex,
	root:  string, // owned, on the heap; written by the UI thread only
}

// A notice waiting to be shown (strings owned)
@(private = "file")
Plugin_Notice :: struct {
	title: string,
	text:  string,
}

@(private = "file")
api_notices: [dynamic]Plugin_Notice

// The project's folder as a plugin's thread saw it, and where it really
// leads: what calls about the file in use check it against (`prepare_reach`)
@(private)
Api_Reach :: struct {
	root:      string,
	real_root: string,
}


// Runs a call; whether it went, and its result or why not (a JSON string)
api_run :: proc(p: ^plugins.Plugin, name, args: string) -> (ok: bool, result: string) {
	for call in API {
		if call.name != name do continue

		if !api_granted(p, call.cap) {
			why := fmt.tprintf("%s needs the %s capability", name, API_CAP_NAMES[call.cap])
			return false, json_quote(why)
		}
		out, problem := call.run(p, args)
		if problem != "" do return false, json_quote(problem)
		return true, out
	}
	return false, json_quote(fmt.tprintf("typo has no call %q", name))
}


// From a plugin's thread (plugins.env): the call's arguments decoded there,
// checked (the disk too) and encoded again; or why the call can't go
api_prepare :: proc(p: ^plugins.Plugin, name, args: string) -> (out: string, problem: string) {
	for call in API {
		if call.name == name do return call.prepare(p, args)
	}
	return "", fmt.tprintf("typo has no call %q", utf8_prefix(name, NAME_ARG_MAX))
}


// Whether the plugin's manifest grants a capability
@(private = "file")
api_granted :: proc(p: ^plugins.Plugin, cap: Api_Cap) -> bool {
	caps := &p.manifest.caps
	switch cap {
	case .None:      return true
	case .Fs:        return caps.fs != .None
	case .Clipboard: return caps.clipboard
	case .Process:   return caps.process
	}
	return false
}


// Whether the plugin may read and change an editor's file, by where its path
// really leads (the loader found it): anywhere with fs = "any", in the
// project with fs = "project", as `reach` resolved the project's folder
@(private)
api_may_reach :: proc(p: ^plugins.Plugin, e: ^Editor, reach: Api_Reach) -> bool {
	switch p.manifest.caps.fs {
	case .Any:
		return true
	case .Project:
		same_project := reach.root != "" && reach.root == g.workspace.root
		return same_project && e.real != "" && path_within(e.real, reach.real_root)
	case .None:
		return false
	}
	return false
}


// On the plugin's thread: the arguments of a call about the file in use,
// with the project's folder and where it really leads
@(private = "file")
prepare_reach :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	return api_result(struct {
			reach: Api_Reach,
		}{project_reach()}), ""
}


// The project's folder and where it really leads (temp). Reads the disk: on a
// plugin's thread
@(private = "file")
project_reach :: proc() -> Api_Reach {
	root := plugin_api_root()
	if root == "" do return {}
	return {root = root, real_root = resolved_path(root)}
}


// Per frame: plugins' threads see the project's folder as the UI does
api_follow_project :: proc() {
	if api_shared.root == g.workspace.root do return

	sync.guard(&api_shared.mutex)
	delete(api_shared.root, runtime.heap_allocator())
	api_shared.root = strings.clone(g.workspace.root, runtime.heap_allocator())
}


api_destroy :: proc() {
	// Under the lock: a plugin's thread left running may be preparing a call
	sync.lock(&api_shared.mutex)
	delete(api_shared.root, runtime.heap_allocator())
	api_shared.root = ""
	sync.unlock(&api_shared.mutex)

	for n in api_notices {
		delete(n.title)
		delete(n.text)
	}
	delete(api_notices)
	api_notices = nil
}


// Per frame: the next notice held while the user was asked something, once
// they aren't
api_notices_frame :: proc() {
	if !api_notice_ready() do return

	n := pop_front(&api_notices)
	show_notice(n.title, n.text)
	delete(n.title)
	delete(n.text)
}


// A notice held can show now (a frame should come for it)
api_notice_ready :: proc() -> bool {
	return len(api_notices) > 0 && !user_asked()
}


// Whether `text` is one JSON value and nothing after it (plain JSON, not
// JSON5), never parsing text nested past JSON_DEPTH_MAX
@(private)
json_valid :: proc(text: string) -> bool {
	if json_too_deep(text, JSON_DEPTH_MAX) do return false

	p := json.make_parser(text, .JSON, false, mem.nil_allocator())
	return json.validate_value(&p) && p.curr_token.kind == .EOF
}


// Whether arrays and objects in `text` nest deeper than `most`, strings
// skipped; a scan, not a parse
@(private = "file")
json_too_deep :: proc(text: string, most: int) -> bool {
	depth := 0
	in_string := false
	escaped := false
	for c in transmute([]u8)text {
		if in_string {
			switch {
			case escaped:   escaped = false
			case c == '\\': escaped = true
			case c == '"':  in_string = false
			}
			continue
		}

		switch c {
		case '"':
			in_string = true
		case '[', '{':
			depth += 1
			if depth > most do return true
		case ']', '}':
			depth -= 1
		}
	}
	return false
}


// The project's folder, from any thread (temp)
plugin_api_root :: proc() -> string {
	sync.guard(&api_shared.mutex)
	return strings.clone(api_shared.root, context.temp_allocator)
}


// A string as JSON, quotes included (temp)
@(private)
json_quote :: proc(s: string) -> string {
	out, _ := json.marshal(s, allocator = context.temp_allocator)
	return string(out)
}


// The arguments as `T`; false if they aren't
@(private = "file")
api_args :: proc(args: string, out: ^$T) -> bool {
	return json.unmarshal_string(args, out, allocator = context.temp_allocator) == nil
}


// A result as JSON (temp)
@(private = "file")
api_result :: proc(value: $T) -> string {
	out, err := json.marshal(value, allocator = context.temp_allocator)
	if err != nil do return "null"
	return string(out)
}


// `s`, at most `n` bytes of it, not ending inside a UTF-8 sequence
@(private)
utf8_prefix :: proc(s: string, n: int) -> string {
	if len(s) <= n do return s

	end := n
	for end > 0 && s[end] & 0xC0 == 0x80 {
		end -= 1
	}
	return s[:end]
}


// --- Calls -------------------------------------------------------------------------

// On the plugin's thread: a call that takes no arguments gets none
@(private = "file")
prepare_no_args :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	return "{}", ""
}


@(private = "file")
Notify_Args :: struct {
	title: string,
	text:  string,
}


// On the plugin's thread: the title and text, cut to what a notice shows
@(private = "file")
prepare_notify :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Notify_Args
	if !api_args(args, &a) do return "", "notify takes {title, text}"

	a.title = utf8_prefix(a.title, NOTIFY_TITLE_MAX)
	a.text = utf8_prefix(a.text, NOTIFY_TEXT_MAX)
	return api_result(a), ""
}


@(private = "file")
api_notify :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Notify_Args
	if !api_args(args, &a) do return "", "notify takes {title, text}"

	title := utf8_prefix(a.title, NOTIFY_TITLE_MAX)
	text := utf8_prefix(a.text, NOTIFY_TEXT_MAX)
	if !user_asked() && len(api_notices) == 0 {
		show_notice(title, text)
		return "null", ""
	}

	// Held, as showing it would take the place of what the user is asked
	if len(api_notices) >= NOTICES_MAX {
		oldest := pop_front(&api_notices)
		delete(oldest.title)
		delete(oldest.text)
	}
	append(&api_notices, Plugin_Notice{strings.clone(title), strings.clone(text)})
	return "null", ""
}


@(private = "file")
api_project_root :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	return api_result(struct {
			root: string,
		}{g.workspace.root}), ""
}


@(private = "file")
api_editor_current :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	Current :: struct {
		path:      string,
		line:      int,
		selection: string,
		readable:  bool, // whether the plugin may read the file (else no selection)
	}

	// Prepared by prepare_reach
	a: struct {
		reach: Api_Reach,
	}
	if !api_args(args, &a) do return "", "editor.current takes no arguments"

	e := focused_editor()
	if e == nil && g.panes.last_editor != nil {
		e, _ = g.panes.last_editor.content.(^Editor)
	}
	if e == nil || e.status != .Text {
		return "null", ""
	}

	// The primary selection, up to SELECTION_MAX, of a file the plugin may read
	line, _ := caret_line_col(e)
	out := Current {
		path     = e.path,
		line     = line + 1,
		readable = api_may_reach(p, e, a.reach),
	}
	if out.readable {
		s := e.sels[e.primary]
		lo := textedit.sel_lo(s)
		hi := min(textedit.sel_hi(s), lo + SELECTION_MAX + 4)
		text := string(buffer.read_alloc(&e.buf, lo, hi))
		out.selection = utf8_prefix(text, SELECTION_MAX)
	}
	return api_result(out), ""
}


@(private = "file")
Open_Args :: struct {
	path:   string,
	line:   int,
	column: int,
	col:    int, // the same as `column`
	focus:  bool,
}


// On the plugin's thread: the path made absolute and resolved to where it
// really leads (links, junctions, ".."), which must be in the project unless
// the plugin has fs = "any". Opening a file there needs no capability: the
// user sees it, the plugin doesn't (editor.current checks reading)
@(private = "file")
prepare_open_file :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Open_Args
	if !api_args(args, &a) || a.path == "" || len(a.path) > PATH_ARG_MAX {
		return "", "panes.open takes {path}"
	}

	// A path relative to the project
	root := plugin_api_root()
	path := a.path
	if !filepath.is_abs(path) {
		if root == "" do return "", "a relative path needs a project open"
		path, _ = filepath.join({root, path}, context.temp_allocator)
	}
	if reason := open_problem(path); reason != "" {
		return "", fmt.tprintf("%s: %s", a.path, reason)
	}

	// Inside the project, where it really is
	real := resolved_path(path)
	if p.manifest.caps.fs != .Any {
		inside := root != "" && path_within(real, resolved_path(root))
		if !inside do return "", `opening a file outside the project needs fs = "any"`
	}

	a.path = real
	return api_result(a), ""
}


@(private = "file")
api_open_file :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	// Made absolute and checked by prepare_open_file
	a: Open_Args
	if !api_args(args, &a) || !filepath.is_abs(a.path) {
		return "", "panes.open takes {path}"
	}

	// The editor showing it by any path that leads there, else a new one
	pane := pane_with_real_file(a.path)
	if pane == nil {
		if why := panes_full(); why != "" {
			return "", why
		}
		pane = pane_for_file(a.path)
	}
	if !pane_shown(pane) do pane_move(pane, place_beside(pane, nil))
	if a.focus do pane_focus(pane)

	if e, is_editor := pane.content.(^Editor); is_editor && a.line > 0 {
		column := a.column > 0 ? a.column : a.col
		position := lsp.Position{a.line - 1, max(column - 1, 0)}
		editor_when_ready(e, {target = Lsp_Target{position, .UTF8}})
	}
	return fmt.tprintf(`{{"pane":"p%d"}}`, pane.id), ""
}


@(private = "file")
Open_Plugin_Args :: struct {
	kind:  string,
	side:  string,
	focus: bool,
}


@(private = "file")
prepare_open_plugin :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Open_Plugin_Args
	ok := api_args(args, &a)
	if !ok || a.kind == "" || len(a.kind) > NAME_ARG_MAX || len(a.side) > NAME_ARG_MAX {
		return "", "panes.open_plugin takes {kind}"
	}
	return api_result(a), ""
}


@(private = "file")
api_open_plugin :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Open_Plugin_Args
	if !api_args(args, &a) || a.kind == "" {
		return "", "panes.open_plugin takes {kind}"
	}
	if why := panes_full(); why != "" {
		return "", why
	}
	if plugin_view_count(p) >= PLUGIN_VIEWS_MAX {
		return "", fmt.tprintf("a plugin has at most %d panes open", PLUGIN_VIEWS_MAX)
	}

	pane := plugin_pane_open(p, a.kind, a.side == "left" ? .Left : .Right)
	if a.focus do pane_focus(pane)

	v := pane.content.(^Plugin_View)
	return fmt.tprintf(`{{"pane":"p%d","view":%d}}`, pane.id, v.id), ""
}


@(private = "file")
api_focus_view :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	pane := api_view_pane(p, args)
	if pane == nil do return "", "no such view of the plugin's is open"

	pane_show(pane)
	return "null", ""
}


@(private = "file")
api_close_view :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	pane := api_view_pane(p, args)
	if pane == nil do return "null", ""

	pane_close(pane)
	return "null", ""
}


// Why a call can't add a pane: the window has PLUGIN_PANES_MAX, or ""
@(private = "file")
panes_full :: proc() -> string {
	if len(g.panes.open) < PLUGIN_PANES_MAX do return ""
	return fmt.tprintf("the window has %d panes open, the most a plugin adds to", PLUGIN_PANES_MAX)
}


// The plugin's panes open
@(private = "file")
plugin_view_count :: proc(p: ^plugins.Plugin) -> (count: int) {
	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.plugin == p {
			count += 1
		}
	}
	return
}


@(private = "file")
View_Args :: struct {
	view: u32,
}


@(private = "file")
prepare_view :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: View_Args
	if !api_args(args, &a) do return "", "the call takes {view}"
	return api_result(a), ""
}


// The pane of the view `{view}` names, if it is the plugin's
@(private = "file")
api_view_pane :: proc(p: ^plugins.Plugin, args: string) -> ^Pane {
	a: View_Args
	if !api_args(args, &a) do return nil

	for pane in g.panes.open {
		v, is_view := pane.content.(^Plugin_View)
		if is_view && v.id == a.view && v.plugin == p {
			return pane
		}
	}
	return nil
}


@(private = "file")
Command_Args :: struct {
	command: string,
	reach:   Api_Reach, // set by prepare_command
}


// On the plugin's thread: the command, with the project's folder and where it
// really leads, for the file it may change
@(private = "file")
prepare_command :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: struct {
		command: string,
	}
	if !api_args(args, &a) || len(a.command) > NAME_ARG_MAX {
		return "", "commands.run takes {command}"
	}

	return api_result(Command_Args{command = a.command, reach = project_reach()}), ""
}


@(private = "file")
api_command :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Command_Args
	if !api_args(args, &a) do return "", "commands.run takes {command}"

	cmd, known := command_from_key(a.command)
	if !known do return "", fmt.tprintf("typo has no command %q", a.command)

	// What only a person at the keys may do, as for typo ctl, except the
	// clipboard's commands with the capability
	caps := &p.manifest.caps
	switch {
	case cmd in CLIPBOARD_COMMANDS:
		if !caps.clipboard {
			return "", fmt.tprintf("%s needs the clipboard capability", a.command)
		}
	case cmd in DO_REFUSED:
		return "", fmt.tprintf("%s needs a person at the keys", a.command)
	}
	if user_asked() {
		return "", "the user is being asked something: try again once they answer"
	}

	// A pane not the plugin's closed needs `control`; a shell started needs
	// `process`; a file changed, saved or copied from needs `fs` and to be one
	// the plugin may reach
	switch {
	case cmd == .Close_Pane:
		if !closes_own_pane(p) && !caps.control {
			why := "%s closes the plugin's own panes; any other needs the control capability"
			return "", fmt.tprintf(why, a.command)
		}
	case cmd in SHELL_COMMANDS:
		if !caps.process {
			return "", fmt.tprintf("%s needs the process capability", a.command)
		}
	case cmd not_in VIEW_COMMANDS:
		e := focused_editor()
		if caps.fs == .None {
			return "", fmt.tprintf("%s needs the fs capability", a.command)
		}
		if e == nil || e.status != .Text || !api_may_reach(p, e, a.reach) {
			return "", fmt.tprintf("%s needs a file in use the plugin may change", a.command)
		}
	}

	ran := run_command(cmd)
	return ran ? `{"ran":true}` : `{"ran":false}`, ""
}


// Whether the pane in use is one of the plugin's own
@(private = "file")
closes_own_pane :: proc(p: ^plugins.Plugin) -> bool {
	focused := g.panes.focused
	if focused == nil do return false

	v, is_view := focused.content.(^Plugin_View)
	return is_view && v.plugin == p
}


@(private = "file")
Set_State_Args :: struct {
	view:  u32,
	state: json.Value,
}


// On the plugin's thread: the state as JSON, a state too large refused
@(private = "file")
prepare_set_state :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	too_large := fmt.tprintf("a pane's state is at most %d KB", PLUGIN_STATE_MAX / 1024)
	if len(args) > PLUGIN_STATE_MAX + 64 do return "", too_large

	a: Set_State_Args
	if !api_args(args, &a) do return "", "panes.set_state takes {view, state}"

	state, err := json.marshal(a.state, allocator = context.temp_allocator)
	if err != nil do return "", "a pane's state is a table"
	if len(state) > PLUGIN_STATE_MAX do return "", too_large
	return fmt.tprintf(`{{"view":%d,"state":%s}}`, a.view, string(state)), ""
}


@(private = "file")
api_set_state :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Set_State_Args
	if !api_args(args, &a) do return "", "panes.set_state takes {view, state}"

	v := plugin_view_by_id(p, a.view)
	if v == nil do return "", "no such view of the plugin's is open"

	data, err := json.marshal(a.state, allocator = context.temp_allocator)
	if err != nil do return "", "a pane's state is a table"
	if len(data) > PLUGIN_STATE_MAX {
		return "", fmt.tprintf("a pane's state is at most %d KB", PLUGIN_STATE_MAX / 1024)
	}
	set_string(&v.state, string(data))
	return "null", ""
}


@(private = "file")
Terminal_Args :: struct {
	command: string,
	cwd:     string,
}


// On the plugin's thread: `cwd` made absolute (relative to the project), a
// folder that is there
@(private = "file")
prepare_terminal_run :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Terminal_Args
	ok := api_args(args, &a)
	if !ok || strings.trim_space(a.command) == "" || len(a.command) > COMMAND_LINE_MAX {
		return "", "terminal.run takes {command}"
	}
	if a.cwd == "" do return api_result(a), ""
	if len(a.cwd) > PATH_ARG_MAX do return "", "terminal.run's cwd is a folder's path"

	root := plugin_api_root()
	if !filepath.is_abs(a.cwd) {
		if root == "" do return "", "a relative cwd needs a project open"
		a.cwd, _ = filepath.join({root, a.cwd}, context.temp_allocator)
	}
	if !os.is_dir(a.cwd) do return "", fmt.tprintf("%s isn't a folder", a.cwd)
	return api_result(a), ""
}


@(private = "file")
api_terminal_run :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Terminal_Args
	if !api_args(args, &a) || strings.trim_space(a.command) == "" {
		return "", "terminal.run takes {command}"
	}
	if why := panes_full(); why != "" {
		return "", why
	}

	pane := panes_run_in_terminal(a.command, a.cwd)
	return fmt.tprintf(`{{"pane":"p%d"}}`, pane.id), ""
}


@(private = "file")
Control_Reply_Args :: struct {
	id:      u64,
	ok:      bool,
	json:    string, // the answer, encoded (ok)
	message: string, // why it failed (not ok)
}


// On the plugin's thread: an answer typo ctl can print, checked here (never
// parsing past JSON_DEPTH_MAX); one too long for its frame becomes a failure
// saying so, and a message is cut to fit
@(private = "file")
prepare_control_reply :: proc(p: ^plugins.Plugin, args: string) -> (out: string, problem: string) {
	a: Control_Reply_Args
	if !api_args(args, &a) do return "", "control.reply takes {id, ok, json} or {id, message}"

	if a.ok && !json_valid(a.json) {
		return "", "control.reply's json isn't valid JSON (or nests too deep)"
	}
	if a.ok && len(a.json) > REPLY_MAX {
		too_long := fmt.tprintf("the answer is too long (%d KB at most)", REPLY_MAX / 1024)
		a = {id = a.id, message = too_long}
	}
	if !a.ok do a.json = ""
	a.message = utf8_prefix(a.message, MESSAGE_MAX)
	return api_result(a), ""
}


@(private = "file")
api_control_reply :: proc(p: ^plugins.Plugin, args: string) -> (result, problem: string) {
	a: Control_Reply_Args
	if !api_args(args, &a) do return "", "control.reply takes {id, ok, json} or {id, message}"

	// The answer must be JSON typo ctl can print, never parsed past
	// JSON_DEPTH_MAX (the parser recurses on the UI thread's stack)
	value := a.ok ? a.json : a.message
	if a.ok && !json_valid(a.json) {
		return "", "control.reply's json isn't valid JSON (or nests too deep)"
	}
	if !plugin_control_reply(p, a.id, a.ok, value) {
		return "", "no request of the plugin's waits with that id"
	}
	return "true", ""
}


// For the palette: a plugin command's name, from its manifest
plugin_command_name :: proc(p: ^plugins.Plugin, spec: int) -> string {
	if spec < 0 || spec >= len(p.manifest.commands) {
		return ""
	}

	name := p.manifest.commands[spec].name
	return name != "" ? name : strings.clone(p.manifest.commands[spec].id, context.temp_allocator)
}
