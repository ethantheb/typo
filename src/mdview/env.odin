package mdview

import sdl "../../vendor/sdl3"
import "../textedit"

// What the rendered view needs from the app, which sets `env` at startup. The
// procs are called whenever the value is needed, so a change in the app
// (a setting, the mouse) is seen at once


// The settings the view reads. Sizes are at 100%; a view scales them by its
// zoom (textedit.zoom)
Config :: struct {
	font_size:       int,  // of rendered text
	line_height:     f64,  // of rendered text, as a multiple of its size
	max_width:       int,  // of the text column; 0 for the whole pane
	text_by_default: bool, // Markdown files open as text
	letter_spacing:  bool, // the editor font has letter spacing (code is drawn char by char)
}

// The pointer, the keyboard's modifiers and the frame count
Input :: struct {
	mouse_pos:     [2]f32,
	mouse_down:    bool,
	mouse_pressed: bool, // went down this frame
	mods:          sdl.Keymod,
	frame:         u64,
}

Env :: struct {
	config:       proc() -> Config,
	input:        proc() -> Input,

	// The text view's row height at the view's zoom, kept when switching views
	text_line_height: proc(v: ^textedit.View) -> int,

	// Where a line's top is in the text view, and the line at a place there
	// (logical pixels from the text's top), with the rows it shows between
	// lines (an expanded change's removed lines)
	text_line_top:    proc(v: ^textedit.View, line: int) -> f64,
	text_line_at:     proc(v: ^textedit.View, y: f64) -> int,

	// Makes an idle main loop run a frame; called from the media threads
	wake:         proc "contextless" (userdata: rawptr),

	// The workspace's index of files, which wikilinks are found in: its
	// generation changes when a walk of the folder ends or the index is
	// dropped. Once built whole, a media thread may search it: held, it stays
	// as it is until let go (index_release, on the UI thread); not ok while it
	// is built. And a request to build it
	index_generation: proc() -> u64,
	index_hold:       proc() -> (files: []string, ok: bool),
	index_release:    proc(),
	ensure_index:     proc(),

	// A link to another file, at the heading it names ("" for none)
	open_file:    proc(path, heading: string),

	// A link with a scheme typo doesn't open without asking: the app asks
	open_url:     proc(url: string),

	// A press on a table's row or column handle: the app opens its menu at
	// `at` (logical window coordinates), whose items call table_edit
	table_menu:   proc(v: ^textedit.View, ref: Table_Ref, at: [2]f32),
}

env: Env
