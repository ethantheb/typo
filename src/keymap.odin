package editor

import "core:slice"
import "core:strings"

import sdl "../vendor/sdl3"

// Commands that can be bound to keys, and the chords that trigger them. Text
// navigation (arrows, Home/End, Backspace, ...) is fixed (editor_handle_key)


Command :: enum {
	Find_File,
	Find,
	Find_Next,
	Find_Previous,
	Find_Match_Case,
	Find_Whole_Word,
	Find_Regex,
	Toggle_Sidebar,
	Toggle_Terminal,
	New_Terminal,
	Maximize_Pane,
	Close_Pane,
	Rename,
	Rename_Symbol,
	Focus_Next_Pane,
	Open_Settings,
	Save,
	Undo,
	Redo,
	Select_All,
	Copy,
	Cut,
	Paste,
	Add_Cursor_Above,
	Add_Cursor_Below,
	Add_Next_Occurrence,
	Select_All_Occurrences,
	Skip_Occurrence,
	Remove_Last_Cursor,
	Add_Cursors_To_Line_Ends,
	Column_Select_Up,
	Column_Select_Down,
	Column_Select_Left,
	Column_Select_Right,
	Expand_Selection,
	Shrink_Selection,
	Go_To_Bracket,
	Subword_Left,
	Subword_Right,
	Select_Subword_Left,
	Select_Subword_Right,
	Move_Line_Up,
	Move_Line_Down,
	Copy_Line_Up,
	Copy_Line_Down,
	Delete_Line,
	Join_Lines,
	Insert_Line_Below,
	Insert_Line_Above,
	Indent_Lines,
	Outdent_Lines,
	Sort_Lines,
	Toggle_Line_Comment,
	Toggle_Block_Comment,
	Upper_Case,
	Lower_Case,
	Title_Case,
	Transpose,
	Trim_Trailing_Whitespace,
	Indent_With_Spaces,
	Indent_With_Tabs,
	Toggle_Markdown_View,
	Go_To_Definition,
	Find_References,
	Go_To_File_Symbol,
	Go_To_Symbol,
	Go_To_Line,
	Trigger_Completion,
	Show_Signature_Help,
	Go_Back,
	Go_Forward,
	Show_Hover,
	Next_Problem,
	Previous_Problem,
	Zoom_In,
	Zoom_Out,
	Reset_Zoom,
	Open_Git,
	Toggle_Inline_Diff,
	Toggle_All_Inline_Diffs,
	Open_Project,
	Open_Folder,
	New_File,
	New_Window,
	Split_Right,
	Split_Down,
	Command_Palette,
	Restart_App,
	Quit,
	Markdown_Bold,
	Markdown_Italic,
	Markdown_Strikethrough,
	Markdown_Inline_Code,
	Markdown_Link,
	Markdown_Table,
	Markdown_Code_Block,
	Markdown_Rule,
	Markdown_Task,
	Markdown_Bullets,
	Markdown_Numbers,
	Markdown_Heading_Up,
	Markdown_Heading_Down,
}

Command_Info :: struct {
	key:      string, // name in settings.toml
	name:     string, // shown in the settings window
	defaults: []string,
}

COMMANDS := [Command]Command_Info {
	.Find_File            = {"find_file", "Find file", {"Ctrl+E"}},
	.Find                 = {"find", "Find", {"Ctrl+F"}},
	.Find_Next            = {"find_next", "Find next", {"F3"}},
	.Find_Previous        = {"find_previous", "Find previous", {"Shift+F3"}},
	.Find_Match_Case      = {"find_match_case", "Find: match case", {"Alt+C"}},
	.Find_Whole_Word      = {"find_whole_word", "Find: whole word", {"Alt+W"}},
	.Find_Regex           = {"find_regex", "Find: regular expression", {"Alt+R"}},
	.Toggle_Sidebar       = {"toggle_sidebar", "Toggle sidebar", {"Ctrl+B"}},
	.Toggle_Terminal      = {"toggle_terminal", "Toggle terminal", {"Ctrl+`"}},
	.New_Terminal         = {"new_terminal", "New terminal", {"Ctrl+Shift+`"}},
	.Maximize_Pane        = {"maximize_pane", "Maximize pane", {"Ctrl+Shift+Return"}},
	.Close_Pane           = {"close_pane", "Close pane", {"Ctrl+W"}},
	.Rename               = {"rename", "Rename symbol or pane", {"F2"}},
	.Rename_Symbol        = {"rename_symbol", "Rename symbol", {}},
	.Focus_Next_Pane      = {"focus_next_pane", "Focus next pane", {"Ctrl+Tab"}},
	.Open_Settings        = {"open_settings", "Open settings", {"Ctrl+,"}},
	.Save                 = {"save", "Save file", {"Ctrl+S"}},
	.Undo                 = {"undo", "Undo", {"Ctrl+Z"}},
	.Redo                 = {"redo", "Redo", {"Ctrl+Y", "Ctrl+Shift+Z"}},
	.Select_All           = {"select_all", "Select all", {"Ctrl+A"}},
	.Copy                 = {"copy", "Copy", {"Ctrl+C"}},
	.Cut                  = {"cut", "Cut", {"Ctrl+X"}},
	.Paste                = {"paste", "Paste", {"Ctrl+V"}},
	.Add_Cursor_Above     = {"add_cursor_above", "Add cursor above", {"Ctrl+Alt+Up"}},
	.Add_Cursor_Below     = {"add_cursor_below", "Add cursor below", {"Ctrl+Alt+Down"}},
	.Add_Next_Occurrence  = {"add_next_occurrence", "Add next occurrence", {"Ctrl+D"}},
	.Select_All_Occurrences = {
		"select_all_occurrences",
		"Select all occurrences",
		{"Ctrl+Shift+L"},
	},
	.Skip_Occurrence      = {"skip_occurrence", "Skip occurrence", {}},
	.Remove_Last_Cursor   = {"remove_last_cursor", "Remove last cursor", {"Ctrl+U"}},
	.Add_Cursors_To_Line_Ends = {
		"add_cursors_to_line_ends",
		"Add cursors to line ends",
		{"Shift+Alt+I"},
	},
	.Column_Select_Up     = {"column_select_up", "Column select up", {"Ctrl+Shift+Alt+Up"}},
	.Column_Select_Down   = {"column_select_down", "Column select down", {"Ctrl+Shift+Alt+Down"}},
	.Column_Select_Left   = {"column_select_left", "Column select left", {"Ctrl+Shift+Alt+Left"}},
	.Column_Select_Right  = {
		"column_select_right",
		"Column select right",
		{"Ctrl+Shift+Alt+Right"},
	},
	.Expand_Selection     = {"expand_selection", "Expand selection", {"Shift+Alt+Right"}},
	.Shrink_Selection     = {"shrink_selection", "Shrink selection", {"Shift+Alt+Left"}},
	.Go_To_Bracket        = {"go_to_bracket", "Go to bracket", {"Ctrl+M"}},
	.Subword_Left         = {"subword_left", "Move to previous word part", {"Ctrl+Alt+Left"}},
	.Subword_Right        = {"subword_right", "Move to next word part", {"Ctrl+Alt+Right"}},
	.Select_Subword_Left  = {"select_subword_left", "Select to previous word part", {}},
	.Select_Subword_Right = {"select_subword_right", "Select to next word part", {}},
	.Move_Line_Up         = {"move_line_up", "Move line up", {"Alt+Up"}},
	.Move_Line_Down       = {"move_line_down", "Move line down", {"Alt+Down"}},
	.Copy_Line_Up         = {"copy_line_up", "Copy line up", {"Shift+Alt+Up"}},
	.Copy_Line_Down       = {"copy_line_down", "Copy line down", {"Shift+Alt+Down"}},
	.Delete_Line          = {"delete_line", "Delete line", {"Ctrl+Shift+K"}},
	.Join_Lines           = {"join_lines", "Join lines", {"Ctrl+J"}},
	.Insert_Line_Below    = {"insert_line_below", "Insert line below", {"Ctrl+Return"}},
	.Insert_Line_Above    = {"insert_line_above", "Insert line above", {}},
	.Indent_Lines         = {"indent_lines", "Indent lines", {"Ctrl+]"}},
	.Outdent_Lines        = {"outdent_lines", "Outdent lines", {"Ctrl+["}},
	.Sort_Lines           = {"sort_lines", "Sort lines", {}},
	.Toggle_Line_Comment  = {"toggle_line_comment", "Toggle line comment", {"Ctrl+/"}},
	.Toggle_Block_Comment = {"toggle_block_comment", "Toggle block comment", {"Shift+Alt+A"}},
	.Upper_Case           = {"upper_case", "Transform to upper case", {}},
	.Lower_Case           = {"lower_case", "Transform to lower case", {}},
	.Title_Case           = {"title_case", "Transform to title case", {}},
	.Transpose            = {"transpose", "Transpose characters", {}},
	.Trim_Trailing_Whitespace = {
		"trim_trailing_whitespace",
		"Trim trailing whitespace",
		{},
	},
	.Indent_With_Spaces   = {"indent_with_spaces", "Convert indentation to spaces", {}},
	.Indent_With_Tabs     = {"indent_with_tabs", "Convert indentation to tabs", {}},
	.Toggle_Markdown_View = {"toggle_markdown_view", "Toggle Markdown view", {"Ctrl+Shift+V"}},
	.Go_To_Definition     = {"go_to_definition", "Go to definition", {"F12"}},
	.Find_References      = {"find_references", "Find references", {"Shift+F12"}},
	.Go_To_File_Symbol    = {"go_to_file_symbol", "Go to symbol in file", {"Ctrl+Shift+O"}},
	.Go_To_Symbol         = {"go_to_symbol", "Go to symbol in project", {"Ctrl+T"}},
	.Go_To_Line           = {"go_to_line", "Go to line", {"Ctrl+G"}},
	.Trigger_Completion   = {"trigger_completion", "Trigger completion", {"Ctrl+Space"}},
	.Show_Signature_Help  = {"show_signature_help", "Show signature help", {"Ctrl+Shift+Space"}},
	.Go_Back              = {"go_back", "Go back", {"Alt+Left", "Mouse4"}},
	.Go_Forward           = {"go_forward", "Go forward", {"Alt+Right", "Mouse5"}},
	.Show_Hover           = {"show_hover", "Show hover", {"Ctrl+K"}},
	.Next_Problem         = {"next_problem", "Next problem", {"F8"}},
	.Previous_Problem     = {"previous_problem", "Previous problem", {"Shift+F8"}},

	// Plus is Shift+= on some layouts and a key of its own on others
	.Zoom_In              = {
		"zoom_in",
		"Zoom in",
		{"Ctrl+=", "Ctrl+Shift+=", "Ctrl++", "Ctrl+Keypad +"},
	},
	.Zoom_Out             = {"zoom_out", "Zoom out", {"Ctrl+-", "Ctrl+Keypad -"}},
	.Reset_Zoom           = {"reset_zoom", "Reset zoom", {"Ctrl+0", "Ctrl+Keypad 0"}},
	.Open_Git             = {"open_git", "Open Git pane", {"Ctrl+Shift+G"}},
	.Toggle_Inline_Diff   = {"toggle_inline_diff", "Show or hide change", {"Ctrl+'"}},
	.Toggle_All_Inline_Diffs = {
		"toggle_all_inline_diffs",
		"Show or hide all changes",
		{"Ctrl+Shift+'"},
	},
	.Open_Project         = {"open_project", "Open project", {"Ctrl+R"}},
	.Open_Folder          = {"open_folder", "Open folder…", {}},
	.New_File             = {"new_file", "New file", {"Ctrl+N"}},
	.New_Window           = {"new_window", "New window", {"Ctrl+Shift+N"}},
	.Split_Right          = {"split_right", "Split right", {"Ctrl+\\"}},
	.Split_Down           = {"split_down", "Split down", {"Ctrl+Shift+\\"}},
	.Command_Palette      = {"command_palette", "Command palette", {"Ctrl+Shift+P"}},
	.Restart_App          = {"restart_typo", "Restart typo", {}},
	.Quit                 = {"quit", "Quit", {}},

	// Markdown files only (MARKDOWN_COMMANDS). Keys as in Obsidian, Typora and
	// Markdown All in One; Ctrl+B and Ctrl+K are another command's elsewhere
	.Markdown_Bold            = {"markdown_bold", "Markdown: toggle bold", {"Ctrl+B"}},
	.Markdown_Italic          = {"markdown_italic", "Markdown: toggle italic", {"Ctrl+I"}},
	.Markdown_Strikethrough   = {
		"markdown_strikethrough",
		"Markdown: toggle strikethrough",
		{"Alt+S"},
	},
	.Markdown_Inline_Code     = {"markdown_inline_code", "Markdown: toggle inline code", {}},
	.Markdown_Link            = {"markdown_link", "Markdown: insert link", {"Ctrl+K"}},
	.Markdown_Table           = {"markdown_table", "Markdown: insert table", {}},
	.Markdown_Code_Block      = {"markdown_code_block", "Markdown: insert code block", {}},
	.Markdown_Rule            = {"markdown_rule", "Markdown: insert horizontal rule", {}},
	.Markdown_Task            = {"markdown_task", "Markdown: toggle task", {"Ctrl+L"}},
	.Markdown_Bullets         = {"markdown_bullet_list", "Markdown: toggle bulleted list", {}},
	.Markdown_Numbers         = {"markdown_numbered_list", "Markdown: toggle numbered list", {}},
	.Markdown_Heading_Up      = {
		"markdown_heading_up",
		"Markdown: heading level up",
		{"Ctrl+Shift+]"},
	},
	.Markdown_Heading_Down    = {
		"markdown_heading_down",
		"Markdown: heading level down",
		{"Ctrl+Shift+["},
	},
}

// Commands that act only in a Markdown file. A chord may run one of these and
// another command too: in a Markdown file the Markdown command runs, elsewhere
// the other (so Ctrl+B can bold in Markdown and toggle the sidebar elsewhere)
MARKDOWN_COMMANDS :: bit_set[Command]{
	.Markdown_Bold,
	.Markdown_Italic,
	.Markdown_Strikethrough,
	.Markdown_Inline_Code,
	.Markdown_Link,
	.Markdown_Table,
	.Markdown_Code_Block,
	.Markdown_Rule,
	.Markdown_Task,
	.Markdown_Bullets,
	.Markdown_Numbers,
	.Markdown_Heading_Up,
	.Markdown_Heading_Down,
}

// The app commands that work while a terminal has focus, unless the user's
// settings.toml lists others (terminal.commands); every other chord goes to the
// shell, which needs many (Ctrl+R, Ctrl+E, Ctrl+W...)
DEFAULT_TERMINAL_COMMANDS :: bit_set[Command]{
	.Find,
	.Find_Next,
	.Find_Previous,
	.Toggle_Terminal,
	.New_Terminal,
	.Maximize_Pane,
	.Focus_Next_Pane,
	.Open_Settings,
	.Zoom_In,
	.Zoom_Out,
	.Reset_Zoom,
	.Open_Git,
	.Split_Right,
	.Split_Down,
	.Command_Palette,
	.New_Window,
}

// Commands that act on an editor's text, which a terminal has no use for: their
// chords always go to the shell
EDITOR_COMMANDS :: bit_set[Command]{
	.Find_Match_Case,
	.Find_Whole_Word,
	.Find_Regex,
	.Rename_Symbol,
	.Save,
	.Toggle_Markdown_View,
	.Go_To_Definition,
	.Find_References,
	.Go_To_File_Symbol,
	.Go_To_Line,
	.Show_Hover,
	.Next_Problem,
	.Previous_Problem,
	.Undo,
	.Redo,
	.Select_All,
	.Copy,
	.Cut,
	.Paste,
	.Add_Cursor_Above,
	.Add_Cursor_Below,
	.Move_Line_Up,
	.Move_Line_Down,
	.Toggle_Inline_Diff,
	.Toggle_All_Inline_Diffs,
	.Trigger_Completion,
	.Show_Signature_Help,
} | TEXT_COMMANDS | MARKDOWN_COMMANDS


// The command settings.toml calls `key`
command_from_key :: proc(key: string) -> (Command, bool) {
	for info, cmd in COMMANDS {
		if info.key == key do return cmd, true
	}
	return {}, false
}


// A key or a mouse button, with modifiers. Mouse buttons are the side buttons,
// named "Mouse4" (back, SDL's X1) and "Mouse5" (forward, X2)
Chord :: struct {
	key:    sdl.Keycode,
	button: u8, // sdl.BUTTON_X1 or sdl.BUTTON_X2 instead of a key
	ctrl:   bool,
	shift:  bool,
	alt:    bool,
}

MAX_CHORDS :: 4

// The mouse buttons a chord may name, by name
MOUSE_BUTTONS := [?]struct {
	name:   string,
	button: u8,
}{
	{"Mouse4", sdl.BUTTON_X1},
	{"Mouse5", sdl.BUTTON_X2},
}

// Unused slots are zero (chord_bound is false)
Bindings :: [Command][MAX_CHORDS]Chord


// Runs a command. Returns false if it doesn't apply (e.g. Save with no file open)
run_command :: proc(cmd: Command) -> bool {
	#partial switch cmd {
	case .Find_File:       finder_toggle()
	case .Go_To_Symbol:    lsp_find_workspace_symbols()
	case .Toggle_Sidebar:  g.sidebar_visible = !g.sidebar_visible
	case .Toggle_Terminal: terminal_toggle()
	case .New_Terminal:    panes_new_terminal()
	case .Focus_Next_Pane: pane_focus_next()
	case .Open_Settings:   settings_window_toggle()

	case .Maximize_Pane:
		if g.panes.focused == nil do return false
		pane_toggle_maximized()

	case .Close_Pane:
		if g.panes.focused == nil do return false
		pane_close(g.panes.focused)

	case .Rename:
		// The symbol at the caret, when the editor's server renames
		e := focused_editor()
		if e != nil && e.status == .Text && lsp_rename_start(e) {
			return true
		}
		return rename_focused_pane()

	case .Go_Back:
		return jump_back()

	case .Go_Forward:
		return jump_forward()

	case .Go_To_Line:
		return goto_line_open()

	case .Open_Git:
		return git_pane_open()

	case .Open_Project:
		project_picker_toggle()

	case .Open_Folder:
		show_open_folder_dialog()

	case .New_File:
		return new_file()

	case .New_Window:
		launch_window("") // an empty window, as VS Code and Zed open

	case .Quit:
		request_quit()

	case .Split_Right:
		return pane_split(.Right)

	case .Split_Down:
		return pane_split(.Bottom)

	case .Command_Palette:
		command_palette_toggle()

	case .Restart_App:
		restart_app()

	case .Find, .Find_Next, .Find_Previous, .Find_Match_Case, .Find_Whole_Word, .Find_Regex:
		return find_run_command(cmd)

	case .Zoom_In, .Zoom_Out, .Reset_Zoom:
		return zoom_run_command(cmd)

	case:
		e := focused_editor()
		return e != nil && editor_run_command(e, cmd)
	}
	return true
}


// The command bound to a key press, if any
command_for_key :: proc(key: sdl.KeyboardEvent) -> (cmd: Command, ok: bool) {
	return command_for_chord(chord_from_event(key))
}


// The command bound to a chord (a key or a mouse button), if any
command_for_chord :: proc(pressed: Chord) -> (cmd: Command, ok: bool) {
	return command_for_chord_on(pressed, g.panes.focused)
}


// The command a chord runs on pane p: a Markdown file's own when p is one and
// no field has the keys (from the finder, Ctrl+B toggles the sidebar)
command_for_chord_on :: proc(pressed: Chord, p: ^Pane) -> (cmd: Command, ok: bool) {
	in_markdown := is_markdown_pane(p) && !field_has_keys()
	return bindings_command(&g.settings.bindings, pressed, in_markdown)
}


// Whether a pane shows a Markdown file
is_markdown_pane :: proc(p: ^Pane) -> bool {
	return p != nil && renders_markdown(pane_editor(p))
}


// The command a chord runs in a set of bindings, if any. In a Markdown file a
// Markdown command bound to it comes first; elsewhere those don't run
bindings_command :: proc(
	b: ^Bindings,
	pressed: Chord,
	in_markdown := false,
) -> (
	cmd: Command,
	ok: bool,
) {
	for chords, c in b {
		if ok && c not_in MARKDOWN_COMMANDS {
			continue
		}

		for chord in chords {
			if !chord_bound(chord) || chord != pressed {
				continue
			}

			if c in MARKDOWN_COMMANDS {
				if in_markdown do return c, true
			} else if !ok {
				cmd, ok = c, true
			}
		}
	}
	return
}


// Whether a binding slot holds a chord
chord_bound :: proc(c: Chord) -> bool {
	return c.key != 0 || c.button != 0
}


// Key names may be upper or lower case ("Ctrl+E", "ctrl+e")
@(private = "file")
normalize_key :: proc(k: sdl.Keycode) -> sdl.Keycode {
	if k >= 'A' && k <= 'Z' {
		return k + ('a' - 'A')
	}
	return k
}


parse_chord :: proc(s: string) -> (c: Chord, ok: bool) {
	// The key follows the last '+' between parts. A key's name may end in '+'
	// itself: "Ctrl++" is Ctrl and the '+' key, "Ctrl+Keypad +" the numpad's
	search := strings.has_suffix(s, "+") ? s[:len(s) - 1] : s
	sep := strings.last_index_byte(search, '+')
	name := strings.trim_space(s[sep + 1:])
	if name == "" do return {}, false

	// The modifiers
	if sep >= 0 {
		for part in strings.split(s[:sep], "+", context.temp_allocator) {
			switch strings.to_lower(strings.trim_space(part), context.temp_allocator) {
			case "ctrl", "control", "cmd": c.ctrl = true
			case "shift":                 c.shift = true
			case "alt", "option":         c.alt = true
			case:                         return {}, false
			}
		}
	}

	// The key or mouse button
	for m in MOUSE_BUTTONS {
		if strings.equal_fold(name, m.name) {
			c.button = m.button
			return c, true
		}
	}

	// SDL's names, and what these keys are called elsewhere
	switch strings.to_lower(name, context.temp_allocator) {
	case "enter": name = "Return"
	case "esc":   name = "Escape"
	}
	cname := strings.clone_to_cstring(name, context.temp_allocator)
	c.key = normalize_key(sdl.GetKeyFromName(cname))
	return c, c.key != sdl.K_UNKNOWN
}


format_chord :: proc(c: Chord, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	if c.ctrl do strings.write_string(&sb, "Ctrl+")
	if c.shift do strings.write_string(&sb, "Shift+")
	if c.alt do strings.write_string(&sb, "Alt+")

	if c.button != 0 {
		strings.write_string(&sb, mouse_button_name(c.button))
	} else {
		strings.write_string(&sb, string(sdl.GetKeyName(c.key)))
	}
	return strings.to_string(sb)
}


@(private = "file")
mouse_button_name :: proc(button: u8) -> string {
	for m in MOUSE_BUTTONS {
		if m.button == button do return m.name
	}
	return "?"
}


chord_from_event :: proc(key: sdl.KeyboardEvent) -> Chord {
	c := chord_with_mods(key.mod)
	c.key = base_key(key)
	return c
}


// The chord of a mouse button press, if a chord may name that button, with the
// modifiers held
chord_from_button :: proc(button: u8) -> (c: Chord, ok: bool) {
	for m in MOUSE_BUTTONS {
		if m.button == button {
			c = chord_with_mods(sdl.GetModState())
			c.button = button
			return c, true
		}
	}
	return {}, false
}


@(private = "file")
chord_with_mods :: proc(mod: sdl.Keymod) -> Chord {
	return {
		ctrl  = mod & sdl.KMOD_CTRL != {},
		shift = mod & sdl.KMOD_SHIFT != {},
		alt   = mod & sdl.KMOD_ALT != {},
	}
}


// The key without modifiers. SDL applies Shift to `key.key` ('A' for a, '~'
// for `), while chords name the key and Shift separately
base_key :: proc(key: sdl.KeyboardEvent) -> sdl.Keycode {
	return sdl.GetKeyFromScancode(key.scancode, {}, true)
}


is_modifier_key :: proc(k: sdl.Keycode) -> bool {
	switch k {
	case sdl.K_LCTRL, sdl.K_RCTRL,
	     sdl.K_LSHIFT, sdl.K_RSHIFT,
	     sdl.K_LALT, sdl.K_RALT,
	     sdl.K_LGUI, sdl.K_RGUI:
		return true
	}
	return false
}


// --- Key events made up (typo ctl, the perf suite, tests) ---------------------------

// A key pressed with `mod` held, without its scancode
key_event :: proc(key: sdl.Keycode, mod: sdl.Keymod = {}) -> (event: sdl.Event) {
	event.type = .KEY_DOWN
	event.key.key = key
	event.key.mod = mod
	return
}


// A key pressed by its scancode (what chords match on), with `mod` held
scancode_event :: proc(scancode: sdl.Scancode, mod: sdl.Keymod) -> (event: sdl.Event) {
	event.type = .KEY_DOWN
	event.key.scancode = scancode
	event.key.key = sdl.GetKeyFromScancode(scancode, {}, true)
	event.key.mod = mod
	return
}


// A chord's key pressed with its modifiers (the left ones) held
chord_event :: proc(c: Chord) -> (event: sdl.Event) {
	event.type = .KEY_DOWN
	event.key.key = c.key
	event.key.scancode = sdl.GetScancodeFromKey(c.key, nil)
	if c.ctrl do event.key.mod |= sdl.KMOD_LCTRL
	if c.shift do event.key.mod |= sdl.KMOD_LSHIFT
	if c.alt do event.key.mod |= sdl.KMOD_LALT
	return
}


// Text typed, as one event (its text in the temp allocator)
text_event :: proc(text: string) -> (event: sdl.Event) {
	event.type = .TEXT_INPUT
	event.text.text = strings.clone_to_cstring(text, context.temp_allocator)
	return
}


// What adding a binding did
Binding_Added :: enum {
	Added,
	Already_Bound, // cmd has the chord already
	Full,          // cmd has MAX_CHORDS chords
}


// Adds a chord to cmd's bindings, taking it from the command that had it
// (`taken_from`, when `taken`). A Markdown command and another share a chord
// (see MARKDOWN_COMMANDS)
bindings_add :: proc(
	b: ^Bindings,
	cmd: Command,
	chord: Chord,
) -> (
	result: Binding_Added,
	taken_from: Command,
	taken: bool,
) {
	slot := -1
	for c, i in b[cmd] {
		if c == chord do return .Already_Bound, {}, false
		if !chord_bound(c) && slot < 0 {
			slot = i
		}
	}
	if slot < 0 do return .Full, {}, false

	// Taken from the command that has it
	markdown := cmd in MARKDOWN_COMMANDS
	for &chords, other in b {
		if (other in MARKDOWN_COMMANDS) != markdown do continue

		for i := MAX_CHORDS - 1; i >= 0; i -= 1 {
			if chord_bound(chords[i]) && chords[i] == chord {
				bindings_remove(b, other, i)
				taken_from, taken = other, true
			}
		}
	}

	b[cmd][slot] = chord
	return .Added, taken_from, taken
}


// Removes the chord in slot i of cmd's bindings; the ones after it move up, so
// bound chords stay first
bindings_remove :: proc(b: ^Bindings, cmd: Command, i: int) {
	if i < 0 || i >= MAX_CHORDS {
		return
	}

	chords := &b[cmd]
	copy(chords[i:], chords[i + 1:])
	chords[MAX_CHORDS - 1] = {}
}


// How many chords a command has
bindings_count :: proc(chords: [MAX_CHORDS]Chord) -> (n: int) {
	for c in chords {
		if chord_bound(c) do n += 1
	}
	return
}


// A command's default chords, each once: on some layouts two of them are the
// same key ("Ctrl++" is Ctrl+= where + is Shift+=)
default_bindings :: proc(cmd: Command) -> (chords: [MAX_CHORDS]Chord) {
	n := 0
	for text in COMMANDS[cmd].defaults {
		c, ok := parse_chord(text)
		if !ok || slice.contains(chords[:n], c) {
			continue
		}

		chords[n] = c
		n += 1
	}
	return
}


// The bound chords, formatted and joined with `sep`
bindings_label :: proc(chords: [MAX_CHORDS]Chord, sep: string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for c in chords {
		if chord_bound(c) do append(&parts, format_chord(c))
	}
	return strings.join(parts[:], sep, context.temp_allocator)
}


// "Ctrl+E" (the first binding that runs the command on the focused pane) for
// showing in the UI, or "" if none does: with a Markdown file focused, Toggle
// sidebar's Ctrl+B is bold's
first_chord_label :: proc(cmd: Command) -> string {
	b := &g.settings.bindings
	in_markdown := is_markdown_pane(g.panes.focused)
	for c in b[cmd] {
		if !chord_bound(c) do continue

		runs, _ := bindings_command(b, c, in_markdown)
		if runs == cmd do return format_chord(c)
	}
	return ""
}
