package editor

import "core:hash"
import "core:math"

import clay "../vendor/clay-odin"
import "gfx"
import "textedit"

// The animated caret in the app (the animated_caret and caret_trail settings;
// the motion itself is gfx/caret_motion.odin): each frame's setting, time and
// what the user did, keeping frames coming while a caret moves, and what each
// kind of caret owner tells it: editors, text fields, text areas and
// terminals. Only carets that have the keys move, and where the keys go
// (keys_holder) follows the order handle_key_event offers them in. With the
// setting on, the caret is one cursor: a pane's isn't drawn while the keys
// are in a field over it (caret_away), and travels back when they return


// Where the keys go: a field over the panes, else the focused pane. A field
// says which it is (Field_Look.holder); None is a field that didn't
Keys_Holder :: enum {
	None,
	Pane,
	Rename,
	Lsp_Rename,
	Settings,
	Finder,
	Project_Picker,
	Goto_Line,
	Find,
}


// The fields over the panes, in the order handle_key_event offers them the
// keys, and the handler it offers them through (test_keys_holder_order holds
// the two to it)
KEYS_ORDER :: [?]Keys_Holder{
	.Rename,
	.Lsp_Rename,
	.Settings,
	.Finder,
	.Project_Picker,
	.Goto_Line,
	.Find,
}

KEYS_HANDLERS :: [Keys_Holder]string {
	.None           = "",
	.Pane           = "",
	.Rename         = "rename_handle_event",
	.Lsp_Rename     = "lsp_rename_handle_event",
	.Settings       = "settings_window_handle_event",
	.Finder         = "finder_handle_event",
	.Project_Picker = "project_picker_handle_event",
	.Goto_Line      = "goto_line_handle_event",
	.Find           = "find_handle_event",
}


// What has the keys: the first field over the panes in KEYS_ORDER that takes
// them, else the focused pane
keys_holder :: proc() -> Keys_Holder {
	for holder in KEYS_ORDER {
		if takes_keys(holder) do return holder
	}
	return .Pane
}


@(private = "file")
takes_keys :: proc(holder: Keys_Holder) -> bool {
	switch holder {
	case .Rename:         return rename_has_keys()
	case .Lsp_Rename:     return g.lsp.rename.open
	case .Settings:       return g.settings_window.open
	case .Finder:         return g.finder.open
	case .Project_Picker: return g.project_picker.open
	case .Goto_Line:      return g.goto_line.open
	case .Find:           return find_has_keys()
	case .None, .Pane:
	}
	return false
}


// Whether a pane's caret is away: the animated caret is on and the keys are
// in a field over the panes, where the caret is drawn instead
caret_away :: proc() -> bool {
	return g.settings.animated_caret && keys_holder() != .Pane
}


// What the user did since the last frame that edits text, which tells the
// caret motion how a change of text moves carets: a command wins over typing
@(private = "file")
caret_input: gfx.Caret_Input


// Text typed (or deleted, or a line broken) into what has the keys
caret_typed :: proc() {
	if caret_input == .None do caret_input = .Typed
}


// An editing command (paste, undo) run on what has the keys
caret_commanded :: proc() {
	caret_input = .Command
}


// What the user did since the last frame, forgotten once taken
caret_input_take :: proc() -> gfx.Caret_Input {
	input := caret_input
	caret_input = .None
	return input
}


// Before the frame is drawn: the setting, the frame's time and what the user did
carets_frame_begin :: proc() {
	s := &g.settings
	gfx.carets_frame_begin(s.animated_caret, f32(s.caret_trail), g.dt, caret_input_take())
}


// After everything is drawn: frames keep coming (this one doesn't sleep after)
// while a caret is on its way
carets_frame_end :: proc() {
	if !gfx.carets_frame_end() do return

	g.animating = true
	g.sleeping = false
}


// An owner id from what draws the carets (an editor, a terminal, a text area)
@(private = "file")
owner_of :: proc(p: rawptr) -> u64 {
	return u64(uintptr(p))
}


// An owner id from a field's element id, apart from any pointer's
@(private)
field_owner :: proc(id: u32) -> u64 {
	return 1 << 63 | u64(id)
}


// An editor's carets this frame, drawn in `b` (pixels). Like the other
// owners', nothing is worked out for carets that don't have the keys
editor_carets :: proc(
	e: ^Editor,
	b: clay.BoundingBox,
	scale: f32,
	caret_on: bool,
) -> gfx.Caret_Owner {
	// A kind's hidden caret (rendered Markdown after a press in the margin)
	// doesn't move
	shown := caret_on && !textedit.caret_hidden(e)
	if !g.settings.animated_caret || !shown || keys_holder() != .Pane {
		return {}
	}

	// Code doesn't wrap, so only its font lays it out; rendered Markdown wraps
	// in its column
	zoom := textedit.zoom(e)
	rendered := md_rendered(e)
	gutter := rendered ? 0 : math.round(e.gutter_w * scale)
	line_height := f32(editor_line_height(zoom))
	layout := gfx.caret_layout(
		zoom,
		e.char_w,
		line_height,
		scale,
		f32(gfx.text_system.generation),
		rendered ? e.md_view.mdv.col_w : -1,
		rendered ? f32(g.settings.markdown_font_size) : -1,
	)

	return {
		id      = owner_of(e),
		keys    = true,
		count   = len(e.sels),
		primary = e.primary,
		at      = e.sels[e.primary].head,
		version = e.buf.version,
		layout  = layout,
		origin  = {b.x, b.y},
		clip    = {b.x + gutter, b.y, b.width - gutter, b.height},
		cell    = e.char_w * scale,
	}
}


// A text field's caret this frame, in its box `b` (pixels)
field_carets :: proc(d: Field_Draw, b: clay.BoundingBox, scale: f32) -> gfx.Caret_Owner {
	keys := d.focused && d.holder == keys_holder()
	if !g.settings.animated_caret || !keys {
		return {}
	}

	size := f32(d.size)
	return {
		id      = field_owner(d.id),
		keys    = true,
		count   = 1,
		at      = d.caret,
		version = hash.fnv64a(transmute([]u8)d.text) ~ u64(d.placeholder),
		layout  = gfx.caret_layout(size, scale, f32(gfx.text_system.generation)),
		origin  = {b.x, b.y},
		clip    = {b.x, b.y, b.width, b.height},
		cell    = size * 0.55 * scale,
	}
}


// A text area's carets this frame, in its box `b` (pixels)
area_carets :: proc(ta: ^Text_Area, b: gfx.Rect, scale: f32) -> gfx.Caret_Owner {
	keys := ta.focused && keys_holder() == .Pane
	if !g.settings.animated_caret || !keys {
		return {}
	}

	// Only a wrapping box's width lays out its text
	return {
		id      = owner_of(ta),
		keys    = true,
		count   = len(ta.sels),
		primary = ta.primary,
		at      = ta.sels[ta.primary].head,
		version = ta.buf.version,
		layout  = gfx.caret_layout(ta.wrap ? b.w : -1, scale, f32(gfx.text_system.generation)),
		origin  = {b.x, b.y},
		clip    = b,
		cell    = TEXT_AREA_SIZE * 0.55 * scale,
	}
}
