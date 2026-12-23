package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

import "safejson"


// Two windows: what the other one wrote since this one read state.json stays,
// this one's changes go in front, a folder that is gone goes, and what neither
// changed is as it was
@(test)
test_state_of_two_windows :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("two-windows")
	defer os.remove_all(dir)
	a, b, c := in_dir(dir, "a"), in_dir(dir, "b"), in_dir(dir, "c")
	gone := in_dir(dir, "gone")
	for folder in ([]string{a, b, c}) do _ = os.make_directory(folder)

	saved_path, saved_width := g.settings.path, g.sidebar_size.width
	g.settings.path = in_dir(dir, "settings.toml")
	defer {
		state_destroy()
		g.settings.path = saved_path
		g.sidebar_size.width = saved_width
	}

	write_state(dir, {a, gone}, `"commands": ["save"], "sidebar_width": 300`)
	state_init()

	// The other window opens b, runs a command this typo doesn't have and
	// drags its sidebar
	write_state(dir, {b, a, gone}, `"commands": ["newer", "save"], "sidebar_width": 400`)

	state_project_opened(c)
	state_command_run(.Find_File)
	state_plugin_command_run("p/x")

	text := read_in(dir, "state.json")
	saved: App_State
	_, _ = safejson.unmarshal_fields(text, &saved)
	testing.expectf(t, slice.equal(saved.recent, []string{c, b, a}), "%v", saved.recent)
	commands := []string{COMMANDS[.Find_File].key, "newer", "save"}
	testing.expectf(t, slice.equal(saved.commands, commands), "%v", saved.commands)
	testing.expectf(t, slice.equal(saved.plugin_commands, []string{"p/x"}), "%s", text)
	testing.expect_value(t, saved.sidebar_width, 400)

	// One opened in both is there once, however it is written
	state_project_opened(strings.to_upper(b, context.temp_allocator))
	_, _ = safejson.unmarshal_fields(read_in(dir, "state.json"), &saved)
	testing.expect_value(t, len(saved.recent), ODIN_OS == .Windows ? 3 : 4)
}


// The lists stay as long as a window keeps them, whatever the file holds
@(test)
test_state_lists_are_bounded :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("state-bounds")
	defer os.remove_all(dir)

	many := make([]string, 40, context.temp_allocator)
	for &path, i in many do path = fmt.tprintf("C:/p%d", i)
	write_state(dir, many, `"project": ""`)

	saved_path := g.settings.path
	g.settings.path = in_dir(dir, "settings.toml")
	defer {
		state_destroy()
		g.settings.path = saved_path
	}
	state_project_opened("C:/new")

	saved: App_State
	_, _ = safejson.unmarshal_fields(read_in(dir, "state.json"), &saved)
	testing.expect_value(t, len(saved.recent), RECENT_PROJECTS_MAX)
	testing.expect_value(t, saved.recent[0], "C:/new")
	testing.expect_value(t, saved.recent[1], "C:/p0")
}


// state.json cut short while a window runs, twice: it is kept aside, and what
// it held last is written back with the window's change, other windows' and
// newer typos' fields too
@(test)
test_state_cut_short :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("state-cut")
	defer os.remove_all(dir)
	a, b, c := in_dir(dir, "a"), in_dir(dir, "b"), in_dir(dir, "c")
	for folder in ([]string{a, b, c}) do _ = os.make_directory(folder)

	saved_path, saved_width := g.settings.path, g.sidebar_size.width
	g.settings.path = in_dir(dir, "settings.toml")
	defer {
		state_destroy()
		g.settings.path = saved_path
		g.sidebar_size.width = saved_width
	}
	write_state(dir, {a}, `"commands": ["save"], "sidebar_width": 300, "newer": 7`)
	state_init()

	// Before this window wrote it, then after
	opened := make([dynamic]string, context.temp_allocator)
	append(&opened, a)
	for folder, i in ([]string{b, c}) {
		cut := fmt.tprintf(`{{"recent": ["C:/x%d", "C:/`, i)
		write_in(dir, "state.json", cut)
		state_project_opened(folder)
		inject_at(&opened, 0, folder)

		text := read_in(dir, "state.json")
		saved: App_State
		_, _ = safejson.unmarshal_fields(text, &saved)
		testing.expectf(t, slice.equal(saved.recent, opened[:]), "%s", text)
		testing.expectf(t, slice.equal(saved.commands, []string{"save"}), "%s", text)
		testing.expect_value(t, saved.sidebar_width, 300)
		newer, _ := safejson.member(text, "newer")
		testing.expect_value(t, newer, "7")
		testing.expect_value(t, read_in(dir, "state.json" + KEPT_ASIDE), cut)
	}
}


// A project gone as typo starts, then made again and opened in another window
// before this one writes, stays listed
@(test)
test_state_gone_then_opened :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	dir := temp_project("state-gone")
	defer os.remove_all(dir)
	a, gone := in_dir(dir, "a"), in_dir(dir, "gone")
	_ = os.make_directory(a)

	saved_path, saved_width := g.settings.path, g.sidebar_size.width
	g.settings.path = in_dir(dir, "settings.toml")
	defer {
		state_destroy()
		g.settings.path = saved_path
		g.sidebar_size.width = saved_width
	}
	write_state(dir, {a, gone}, `"sidebar_width": 300`)
	state_init()

	_ = os.make_directory(gone)
	write_state(dir, {gone, a}, `"sidebar_width": 300`)
	state_command_run(.Find_File)
	saved: App_State
	_, _ = safejson.unmarshal_fields(read_in(dir, "state.json"), &saved)
	testing.expectf(t, slice.equal(saved.recent, []string{gone, a}), "%v", saved.recent)
}


@(private = "file")
write_state :: proc(dir: string, recent: []string, rest: string) {
	sb := strings.builder_make(context.temp_allocator)
	for path, i in recent {
		comma := i > 0 ? ", " : ""
		fmt.sbprintf(&sb, "%s%q", comma, path)
	}
	text := fmt.tprintf(`{{"recent": [%s], %s}}`, strings.to_string(sb), rest)
	write_in(dir, "state.json", text)
}
