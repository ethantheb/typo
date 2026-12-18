package editor

import "core:fmt"
import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import "fuzzy"
import "gfx"
import "ipc"
import "plugins"

// The command palette (Ctrl+Shift+P): the commands that do something where it
// opens, each by name with its key, listed and searched by the finder (its
// .Commands source). As in VS Code, the commands run from it last come first,
// then the others by name; with a query those keep FINDER_BOOST. The palette
// never takes the focus, so Enter runs a command on the pane it opened over


// A command a plugin's manifest lists: the plugin answers it
Plugin_Command :: struct {
	plugin: ^plugins.Plugin,
	spec:   int, // in its manifest's commands
}


// Commands that act on the focused pane, whatever it holds
@(private = "file")
PANE_COMMANDS :: bit_set[Command]{
	.Close_Pane,
	.Rename,
	.Split_Right,
	.Split_Down,
	.Find,
	.Find_Next,
	.Find_Previous,
	.Zoom_In,
	.Zoom_Out,
	.Reset_Zoom,
}

// Commands that need a project (a window opened empty has none)
@(private = "file")
PROJECT_COMMANDS :: bit_set[Command]{.New_File}


// Opens the palette, or closes it
command_palette_toggle :: proc() {
	f := &g.finder
	if f.open && f.source == .Commands {
		finder_close()
		return
	}

	finder_open(.Commands)
	f.recent = command_palette_list(&f.commands)
	plugin_commands_list(&f.plugin_commands)
}


// Every running plugin's commands, after typo's: those run lately first,
// most recent first. A plugin that failed is left out, as one turned off is:
// its thread has ended, so nothing would answer them
@(private)
plugin_commands_list :: proc(out: ^[dynamic]Plugin_Command) {
	clear(out)
	for p in plugin_host.list {
		if plugins.failure(p) != "" do continue

		for _, i in p.manifest.commands {
			append(out, Plugin_Command{p, i})
		}
	}
	slice.stable_sort_by(out[:], by_recency)
}


@(private = "file")
by_recency :: proc(a, b: Plugin_Command) -> bool {
	return plugin_command_recency(a) < plugin_command_recency(b)
}


// Where a plugin's command is among those run lately (0 the latest), or past
// them all
@(private = "file")
plugin_command_recency :: proc(pc: Plugin_Command) -> int {
	recent := state_recent_plugin_commands()
	at, found := slice.linear_search(recent, plugin_command_key(pc))
	return found ? at : len(recent)
}


// "<plugin>/<id>", as state.json keeps it (temp)
@(private = "file")
plugin_command_key :: proc(pc: Plugin_Command) -> string {
	spec := pc.plugin.manifest.commands[pc.spec]
	return fmt.tprintf("%s/%s", pc.plugin.name, spec.id)
}


// Runs a plugin's command chosen in the palette and remembers it: the plugin
// is told, with the command's id
plugin_command_run :: proc(pc: Plugin_Command) {
	state_plugin_command_run(plugin_command_key(pc))

	spec := pc.plugin.manifest.commands[pc.spec]
	info := fmt.tprintf(`{{"id":%s}}`, ipc.json_string(spec.id))
	plugins.post_event(pc.plugin, "command", info)
}


// Fills the palette's rows: the recently run commands that apply, then the
// others that apply by name. Returns how many are recent
@(private)
command_palette_list :: proc(out: ^[dynamic]Command) -> (recent: int) {
	clear(out)
	for cmd in state_recent_commands() {
		if command_applies(cmd) do append(out, cmd)
	}
	recent = len(out)

	for cmd in Command {
		if command_applies(cmd) && !slice.contains(out[:recent], cmd) {
			append(out, cmd)
		}
	}
	slice.sort_by(out[recent:], by_name)
	return
}


@(private = "file")
by_name :: proc(a, b: Command) -> bool {
	x := strings.to_lower(COMMANDS[a].name, context.temp_allocator)
	y := strings.to_lower(COMMANDS[b].name, context.temp_allocator)
	return x < y
}


// Whether a command does something where the palette opens: those on an
// editor's text need an editor, those on a pane a pane. The palette itself
// isn't listed
@(private)
command_applies :: proc(cmd: Command) -> bool {
	p := g.panes.focused
	e := focused_editor()

	switch {
	case cmd == .Command_Palette:      return false
	case cmd == .Maximize_Pane:        return p != nil && pane_fill(p) != .Alone
	case cmd == .Toggle_Markdown_View: return e != nil && e.md != nil
	case cmd in MARKDOWN_COMMANDS:     return e != nil && e.md != nil && e.status == .Text
	case cmd in EDITOR_COMMANDS:       return e != nil && e.status == .Text
	case cmd in PANE_COMMANDS:         return p != nil
	case cmd in PROJECT_COMMANDS:      return g.workspace.root != ""
	}
	return true
}


// How well row i matches the query: its name, a recent command's ranked up
@(private)
command_palette_score :: proc(query: string, i: int) -> (score: f32, ok: bool) {
	f := &g.finder
	if i >= len(f.commands) {
		pc := f.plugin_commands[i - len(f.commands)]
		score, ok = fuzzy.score(query, plugin_command_name(pc.plugin, pc.spec))
		recent := plugin_command_recency(pc) < len(state_recent_plugin_commands())
		if ok && recent {
			score += FINDER_BOOST
		}
		return
	}

	score, ok = fuzzy.score(query, COMMANDS[f.commands[i]].name)
	if ok && i < f.recent {
		score += FINDER_BOOST
	}
	return
}


// Runs a command chosen in the palette, which has closed, and remembers it
command_palette_run :: proc(cmd: Command) {
	state_command_run(cmd)
	run_command(cmd)
}


// A command: its name, then "recent" for one run lately, and its key
@(private)
command_row :: proc(index, row: int, query: string, selected: bool) -> bool {
	f := &g.finder
	cmd := f.commands[row]
	note := row < f.recent ? "recent" : ""
	return palette_row(index, COMMANDS[cmd].name, query, selected, note, first_chord_label(cmd))
}


// A plugin's command: its name, then the plugin's
@(private)
plugin_command_row :: proc(index, row: int, query: string, selected: bool) -> bool {
	pc := g.finder.plugin_commands[row]
	name := plugin_command_name(pc.plugin, pc.spec)
	return palette_row(index, name, query, selected, pc.plugin.name, "")
}


// A palette row: the name, then at its right `note` and `key` if they are set
@(private = "file")
palette_row :: proc(index: int, name, query: string, selected: bool, note, key: string) -> bool {
	id := clay.ID("FinderRow", u32(index))
	if clay.UI(id)(finder_row_box(selected, gap = 10)) {
		// The name's pieces side by side, without the row's gap between them
		name_id := clay.ID("PaletteName", u32(index))
		if clay.UI(name_id)({layout = {childAlignment = {y = .Center}}}) {
			matched := fuzzy.positions(query, name, context.temp_allocator)
			highlighted_text(name, 0, len(name), matched, gfx.theme.text_bright)
		}
		push_right()

		if note != "" do label(note, gfx.theme.text_faint, FONT_SIZE_SMALL)
		if key != "" do label(key, gfx.theme.text_dim, FONT_SIZE_SMALL)
	}
	return clicked(id, clay.ID("FinderResults"))
}
