package editor

import "core:slice"
import "core:strings"

import clay "../vendor/clay-odin"
import "fuzzy"
import "gfx"

// The command palette (Ctrl+Shift+P): the commands that do something where it
// opens, each by name with its key, listed and searched by the finder (its
// .Commands source). As in VS Code, the commands run from it last come first,
// then the others by name; with a query those keep FINDER_BOOST. The palette
// never takes the focus, so Enter runs a command on the pane it opened over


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


// Opens the palette, or closes it
command_palette_toggle :: proc() {
	f := &g.finder
	if f.open && f.source == .Commands {
		finder_close()
		return
	}

	finder_open(.Commands)
	f.recent = command_palette_list(&f.commands)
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
	case cmd in EDITOR_COMMANDS:       return e != nil && e.status == .Text
	case cmd in PANE_COMMANDS:         return p != nil
	}
	return true
}


// How well row i matches the query: its name, a recent command's ranked up
@(private)
command_palette_score :: proc(query: string, i: int) -> (score: f32, ok: bool) {
	f := &g.finder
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
	name := COMMANDS[cmd].name

	id := clay.ID("FinderRow", u32(index))
	if clay.UI(id)({
		layout = {
			sizing = {clay.SizingGrow(), clay.SizingFixed(FINDER_ROW_HEIGHT)},
			padding = {left = 10, right = 10},
			childGap = 10,
			childAlignment = {y = .Center},
		},
		backgroundColor = finder_row_color(selected),
		cornerRadius = clay.CornerRadiusAll(3),
	}) {
		// The name's pieces side by side, without the row's gap between them
		name_id := clay.ID("PaletteName", u32(index))
		if clay.UI(name_id)({layout = {childAlignment = {y = .Center}}}) {
			matched := fuzzy.positions(query, name, context.temp_allocator)
			highlighted_text(name, 0, len(name), matched, gfx.theme.text_bright)
		}
		push_right()

		if row < f.recent {
			label("recent", gfx.theme.text_faint, FONT_SIZE_SMALL)
		}
		if key := first_chord_label(cmd); key != "" {
			label(key, gfx.theme.text_dim, FONT_SIZE_SMALL)
		}
	}
	return clicked(id, clay.ID("FinderResults"))
}
