package editor

import "core:strings"
import "core:sync"
import "core:testing"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "fuzzy"
import "gfx"

// The sidebar: the folders marked for unsaved files in them, the search
// field's keys replayed through its handler over a small file index, and how
// its panel's rows cut what doesn't fit


@(test)
test_unsaved_marks :: proc(t: ^testing.T) {
	root := path_of({"", "w"})
	deep := path_of({root, "src", "gfx", "draw.odin"})
	top := path_of({root, "notes.md"})
	outside := path_of({"", "other", "x.txt"})

	marks := unsaved_marks(root, {deep, top, outside})

	// The files themselves, and every folder between them and the root
	testing.expect(t, marked(marks, deep))
	testing.expect(t, marked(marks, top))
	testing.expect(t, marked(marks, path_of({root, "src"})))
	testing.expect(t, marked(marks, path_of({root, "src", "gfx"})))

	// Not the root, nor folders outside it or beside the marked ones
	testing.expect(t, !marked(marks, root))
	testing.expect(t, !marked(marks, path_of({"", "other"})))
	testing.expect(t, !marked(marks, path_of({root, "src", "lsp"})))

	// Paths ignore case and either separator on Windows; a drive root works
	when ODIN_OS == .Windows {
		upper := unsaved_marks(`C:\`, {`C:/Proj/Src/A.odin`})
		testing.expect(t, marked(upper, `c:\proj\src`))
		testing.expect(t, marked(upper, `C:\PROJ`))
		testing.expect(t, !marked(upper, `C:\`))
	}
}


// A path from its parts, with the platform's separator
@(private = "file")
path_of :: proc(parts: []string) -> string {
	SEP :: "\\" when ODIN_OS == .Windows else "/"
	return strings.join(parts, SEP, context.temp_allocator)
}


@(private = "file")
marked :: proc(marks: map[string]bool, path: string) -> bool {
	buf: [512]u8
	return path_key_ascii(path, buf[:]) in marks
}


// With the panel open, typing filters the index, Up/Down move through the rows
// within their bounds, Backspace and Enter work, Escape empties the field and
// closes the panel, and a shortcut closes it and runs
@(test)
test_sidebar_search_keys :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	saved := g.settings.bindings
	saved_visible := g.sidebar_visible
	defer {
		g.settings.bindings = saved
		g.sidebar_visible = saved_visible
	}
	for cmd in Command do g.settings.bindings[cmd] = default_bindings(cmd)

	// A small index
	f := &g.finder
	for path in ([]string{"/w/src/sidebar.odin", "/w/src/main.odin", "/w/README.md"}) {
		append(&f.files, strings.clone(path))
	}
	f.root_len = len("/w/")
	s := &g.sidebar_search
	defer {
		for path in f.files do delete(path)
		delete(f.files)
		f.files = nil
		sidebar_search_destroy()
		s^ = {}
		fuzzy.destroy()
	}

	// Closed, the field doesn't take keys
	testing.expect(t, !send_text("s"))

	// Typing, with a slip taken back
	sidebar_search_open()
	for text in ([]string{"s", "i", "x"}) {
		testing.expect(t, send_text(text))
	}
	testing.expect(t, send_key(sdl.K_BACKSPACE))
	testing.expect(t, send_text("d"))
	testing.expect_value(t, line_edit_string(&s.field), "sid")
	testing.expect(t, s.open)

	// The search, as the frames run it
	query := line_edit_string(&s.field)
	for search_busy(&s.search) do search_step(&s.search, query)
	testing.expect(t, len(s.search.results) >= 1)
	if len(s.search.results) > 0 {
		testing.expect_value(t, f.files[s.search.results[0].index], "/w/src/sidebar.odin")
	}

	// A wider query has two rows; Up/Down stay within them
	testing.expect(t, send_key(sdl.K_BACKSPACE))
	testing.expect(t, send_key(sdl.K_BACKSPACE))
	testing.expect_value(t, s.search.scanned, 0) // started again
	query = line_edit_string(&s.field)
	for search_busy(&s.search) do search_step(&s.search, query)
	rows := len(s.search.results)
	testing.expect(t, rows >= 2)

	testing.expect(t, send_key(sdl.K_UP))
	testing.expect_value(t, s.selected, 0)
	for _ in 0 ..< rows + 2 do send_key(sdl.K_DOWN)
	testing.expect_value(t, s.selected, rows - 1)
	testing.expect(t, s.reveal)

	// Page Up goes to the first row
	testing.expect(t, send_key(sdl.K_PAGEUP))
	testing.expect_value(t, s.selected, 0)
	testing.expect(t, send_key(sdl.K_PAGEDOWN))
	testing.expect_value(t, s.selected, rows - 1)

	// Enter opens the selected file, next frame, empties the field and closes
	// the panel
	chosen := f.files[s.search.results[rows - 1].index]
	testing.expect(t, send_key(sdl.K_RETURN))
	opened, is_open := g.pending.(Open_File)
	testing.expect(t, is_open)
	if is_open {
		testing.expect_value(t, string(opened), chosen)
		delete(string(opened))
	}
	g.pending = nil
	testing.expect_value(t, len(s.field.text), 0)
	testing.expect(t, !s.open)
	testing.expect(t, !send_key(sdl.K_DOWN)) // the field doesn't have the keys

	// Escape empties the field and closes the panel
	sidebar_search_open()
	testing.expect(t, send_text("s"))
	testing.expect(t, send_key(sdl.K_ESCAPE))
	testing.expect_value(t, len(s.field.text), 0)
	testing.expect(t, !s.open)

	// Typing selects the first row again, to be scrolled to
	sidebar_search_open()
	s.selected = 2
	s.reveal = false // as the panel's layout takes it
	testing.expect(t, send_text("s"))
	testing.expect_value(t, s.selected, 0)
	testing.expect(t, s.reveal)
	testing.expect(t, send_key(sdl.K_ESCAPE))

	// A shortcut closes it and runs
	sidebar_search_open()
	visible := g.sidebar_visible
	testing.expect(t, send_chord(.B, sdl.KMOD_LCTRL)) // Toggle sidebar
	testing.expect(t, g.sidebar_visible != visible)
	testing.expect(t, !s.open)
}


// The panel's rows cut what doesn't fit: a folder from its start, keeping
// the deepest folders, a name in its middle, keeping its extension, else at
// its end; matched characters (bold) measured as drawn. Without a text engine
// every character is half the font size wide: 5 pixels at 10, "…" too
@(test)
test_search_row_cuts :: proc(t: ^testing.T) {
	assert(gfx.text_system.engine == nil)
	SIZE :: 10

	// A folder keeps its end: 45 pixels after "…", 9 characters
	folder := "pkg/deep/folder"
	fit := fit_highlighted(folder, 0, len(folder), nil, SIZE, 50, .Start)
	testing.expect_value(t, fit, Text_Fit{0, 6, true})

	// The same with "folder" matched: its run measured whole, then the rest
	matched := make([]bool, len(folder), context.temp_allocator)
	for i in 9 ..< len(folder) do matched[i] = true
	fit = fit_highlighted(folder, 0, len(folder), matched, SIZE, 50, .Start)
	testing.expect_value(t, fit, Text_Fit{0, 6, true})

	// A name keeps its extension, and as much of its start as fits
	name := "a_very_long_name.tsx"
	fit = fit_highlighted(name, 0, len(name), nil, SIZE, 60, .Middle)
	testing.expect_value(t, fit, Text_Fit{7, 16, true})

	// An extension too long for half the room: cut at the end
	long_ext := "name.extension_too_long"
	fit = fit_highlighted(long_ext, 0, len(long_ext), nil, SIZE, 60, .Middle)
	testing.expect_value(t, fit, Text_Fit{11, len(long_ext), true})

	// At the end, no space left before "…"; all of it when it fits
	spaced := "one two three"
	fit = fit_highlighted(spaced, 0, len(spaced), nil, SIZE, 25, .End)
	testing.expect_value(t, fit, Text_Fit{3, len(spaced), true})
	fit = fit_highlighted(name, 0, len(name), nil, SIZE, 100, .Middle)
	testing.expect_value(t, fit, Text_Fit{len(name), len(name), false})

	// Part of a string: the name after its folder
	path := "src/a_very_long_name.tsx"
	fit = fit_highlighted(path, 4, len(path), nil, SIZE, 60, .Middle)
	testing.expect_value(t, fit, Text_Fit{11, 20, true})
}


// A list with padding above its rows scrolls a row below the view into it
// whole, and back up to show the padding above the first row
@(test)
test_list_reveal_row_padding :: proc(t: ^testing.T) {
	ROW :: 38
	PAD :: 4
	pos: [2]f32
	scroll := clay.ScrollContainerData {
		scrollPosition            = &pos,
		scrollContainerDimensions = {width = 100, height = 3 * ROW},
		found                     = true,
	}

	// Row 3's bottom at the view's bottom: padding and four rows, less the view
	list_reveal_row(scroll, 3, ROW, PAD)
	testing.expect_value(t, -pos.y, f32(PAD + 4 * ROW - 3 * ROW))

	// Back to the first: the padding shows
	list_reveal_row(scroll, 0, ROW, PAD)
	testing.expect_value(t, pos.y, 0)
}


@(private = "file")
send_text :: proc(text: string) -> bool {
	event: sdl.Event
	event.type = .TEXT_INPUT
	event.text.text = strings.clone_to_cstring(text, context.temp_allocator)
	return sidebar_search_handle_event(&event)
}


@(private = "file")
send_key :: proc(key: sdl.Keycode) -> bool {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.key = key
	return sidebar_search_handle_event(&event)
}


// A shortcut, with the scancode the chords match on
@(private = "file")
send_chord :: proc(scancode: sdl.Scancode, mod: sdl.Keymod) -> bool {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.scancode = scancode
	event.key.key = sdl.GetKeyFromScancode(scancode, {}, true)
	event.key.mod = mod
	return sidebar_search_handle_event(&event)
}
