package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Several bindings per command: adding one, taking a chord from the command
// that had it, removing one, and settings.toml keeping them


@(test)
test_bindings_add_remove :: proc(t: ^testing.T) {
	b: Bindings
	for cmd in Command do b[cmd] = default_bindings(cmd)

	ctrl_g, _ := parse_chord("Ctrl+G")
	ctrl_b, _ := parse_chord("Ctrl+B")
	f6, _ := parse_chord("F6")

	// A second binding, after the first
	result, _, taken := bindings_add(&b, .Save, f6)
	testing.expect_value(t, result, Binding_Added.Added)
	testing.expect(t, !taken)
	testing.expect_value(t, bindings_label(b[.Save], " "), "Ctrl+S F6")

	// The same again does nothing
	result, _, _ = bindings_add(&b, .Save, f6)
	testing.expect_value(t, result, Binding_Added.Already_Bound)

	// A chord another command has is taken from it
	from: Command
	result, from, taken = bindings_add(&b, .Save, ctrl_g)
	testing.expect_value(t, result, Binding_Added.Added)
	testing.expect(t, taken && from == .Go_To_Line, "Ctrl+G wasn't taken from Go to line")
	testing.expect_value(t, bindings_count(b[.Go_To_Line]), 0)
	testing.expect_value(t, bindings_label(b[.Save], " "), "Ctrl+S F6 Ctrl+G")

	// Full at MAX_CHORDS
	result, _, _ = bindings_add(&b, .Save, ctrl_b)
	testing.expect_value(t, result, Binding_Added.Added)
	f7, _ := parse_chord("F7")
	result, _, _ = bindings_add(&b, .Save, f7)
	testing.expect_value(t, result, Binding_Added.Full)

	// Removing one moves the rest up; each still runs the command
	bindings_remove(&b, .Save, 1)
	testing.expect_value(t, bindings_label(b[.Save], " "), "Ctrl+S Ctrl+G Ctrl+B")
	testing.expect(t, !chord_bound(b[.Save][3]))
	for chord in b[.Save][:3] {
		cmd, ok := bindings_command(&b, chord)
		testing.expect(t, ok && cmd == .Save, "a binding doesn't run its command")
	}
	_, f6_bound := bindings_command(&b, f6)
	testing.expect(t, !f6_bound, "a removed binding still runs")
}


// A Markdown command shares its chord with another command: in a Markdown file
// it runs, elsewhere the other; taking a chord takes it only from commands of
// the same scope
@(test)
test_markdown_bindings_scoped :: proc(t: ^testing.T) {
	b: Bindings
	for cmd in Command do b[cmd] = default_bindings(cmd)

	ctrl_b, _ := parse_chord("Ctrl+B")
	ctrl_k, _ := parse_chord("Ctrl+K")
	ctrl_g, _ := parse_chord("Ctrl+G")
	f6, _ := parse_chord("F6")

	// Both of Ctrl+B's commands, by where it is pressed
	cmd, ok := bindings_command(&b, ctrl_b, in_markdown = true)
	testing.expect(t, ok && cmd == .Markdown_Bold, "Ctrl+B doesn't bold in Markdown")
	cmd, ok = bindings_command(&b, ctrl_b, in_markdown = false)
	testing.expect(t, ok && cmd == .Toggle_Sidebar, "Ctrl+B doesn't toggle the sidebar")
	cmd, ok = bindings_command(&b, ctrl_k, in_markdown = true)
	testing.expect(t, ok && cmd == .Markdown_Link, "Ctrl+K doesn't insert a link in Markdown")
	cmd, ok = bindings_command(&b, ctrl_k, in_markdown = false)
	testing.expect(t, ok && cmd == .Show_Hover, "Ctrl+K doesn't show hover")

	// A chord only another command has runs it in Markdown too
	cmd, ok = bindings_command(&b, ctrl_g, in_markdown = true)
	testing.expect(t, ok && cmd == .Go_To_Line, "Ctrl+G doesn't go to a line in Markdown")

	// A Markdown command taking Ctrl+B takes it from bold, not the sidebar
	result, from, taken := bindings_add(&b, .Markdown_Italic, ctrl_b)
	testing.expect_value(t, result, Binding_Added.Added)
	testing.expect(t, taken && from == .Markdown_Bold, "Ctrl+B wasn't taken from bold")
	testing.expect_value(t, bindings_label(b[.Toggle_Sidebar], " "), "Ctrl+B")
	cmd, _ = bindings_command(&b, ctrl_b, in_markdown = true)
	testing.expect_value(t, cmd, Command.Markdown_Italic)

	// Another command taking F6 from a Markdown command leaves it there
	bindings_add(&b, .Markdown_Table, f6)
	result, _, taken = bindings_add(&b, .Save, f6)
	testing.expect(t, result == .Added && !taken, "F6 was taken from a Markdown command")
	cmd, _ = bindings_command(&b, f6, in_markdown = true)
	testing.expect_value(t, cmd, Command.Markdown_Table)
	cmd, _ = bindings_command(&b, f6, in_markdown = false)
	testing.expect_value(t, cmd, Command.Save)
}


// Several bindings are saved as a list and read back the same
@(test)
test_bindings_saved :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock) // saving goes through the config thread's state
	tmp := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s/typo-bindings-test-%d.toml", tmp, os.get_pid())
	defer os.remove(path)

	s: Settings
	settings_reset_all(&s)
	s.path = path
	f6, _ := parse_chord("F6")
	mouse4, _ := parse_chord("Mouse4")
	bindings_add(&s.bindings, .Find, f6)
	bindings_add(&s.bindings, .Find, mouse4) // taken from Go back
	settings_save(&s)
	s.path = ""
	settings_destroy(&s)

	again: Settings
	settings_reset_all(&again)
	again.path = path
	settings_load(&again)
	testing.expect_value(t, again.error, "")
	testing.expect_value(t, bindings_label(again.bindings[.Find], " "), "Ctrl+F F6 Mouse4")
	testing.expect_value(t, bindings_label(again.bindings[.Go_Back], " "), "Alt+Left")
	again.path = ""
	settings_destroy(&again)
}


// The commands that work in terminals are saved as a list and read back the
// same; editor commands and unknown names are refused, and a project can't set
// them
@(test)
test_terminal_commands_saved :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock) // saving goes through the config thread's state
	tmp := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s/typo-terminal-commands-test-%d.toml", tmp, os.get_pid())
	defer os.remove(path)

	s: Settings
	settings_reset_all(&s)
	testing.expect_value(t, s.terminal_commands, DEFAULT_TERMINAL_COMMANDS)
	s.path = path
	s.terminal_commands = {.Find_File, .Toggle_Sidebar}
	settings_save(&s)
	s.path = ""
	settings_destroy(&s)

	again: Settings
	settings_reset_all(&again)
	again.path = path
	settings_load(&again)
	testing.expect_value(t, again.error, "")
	testing.expect_value(t, again.terminal_commands, bit_set[Command]{.Find_File, .Toggle_Sidebar})
	again.path = ""
	settings_destroy(&again)

	// Refused names, and the defaults where the list is left out
	text := "[terminal]\ncommands = [\"find\", \"save\", \"nope\"]\n"
	l := settings_parse(text, .User)
	testing.expect_value(t, l.terminal_commands, bit_set[Command]{.Find})
	testing.expect(t, strings.contains(l.problems, "save only acts in editors"))
	testing.expect(t, strings.contains(l.problems, "unknown command \"nope\""))
	loaded_settings_destroy(&l)

	l = settings_parse("[terminal]\n", .User)
	testing.expect_value(t, l.terminal_commands, DEFAULT_TERMINAL_COMMANDS)
	loaded_settings_destroy(&l)

	l = settings_parse(text, .Project)
	testing.expect(t, strings.contains(l.problems, "terminal.commands is set in your own"))
	loaded_settings_destroy(&l)
}


// No command's defaults hold one chord twice, whichever names the layout gives
// its keys (Zoom in lists "Ctrl+=" and "Ctrl++", one key where + is Shift+=)
@(test)
test_default_bindings_distinct :: proc(t: ^testing.T) {
	for cmd in Command {
		chords := default_bindings(cmd)
		for c, i in chords {
			if !chord_bound(c) do continue

			for other in chords[i + 1:] {
				testing.expect(t, other != c, COMMANDS[cmd].key)
			}
		}
	}
}


// A settings file naming one chord twice for a command binds it once, so the
// next save writes it once
@(test)
test_bindings_read_each_chord_once :: proc(t: ^testing.T) {
	text := "[keybindings]\nzoom_in = [\"Ctrl+=\", \"Ctrl+Shift+=\", \"Ctrl+=\"]\n"
	l := settings_parse(text, .User)
	defer loaded_settings_destroy(&l)

	testing.expect_value(t, bindings_label(l.bindings[.Zoom_In], " "), "Ctrl+= Ctrl+Shift+=")
	testing.expect_value(t, l.problems, "")
}
