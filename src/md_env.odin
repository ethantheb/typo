package editor

import "core:fmt"
import "core:strings"

import sdl "../vendor/sdl3"
import "mdview"
import "textedit"

// Connects the rendered Markdown view (package mdview) to the app's state


md_env_init :: proc() {
	mdview.env = {
		config           = md_config,
		input            = md_input,
		text_line_height = text_line_height,
		text_line_top    = md_text_line_top,
		text_line_at     = md_text_line_at,
		wake             = wake_main_loop,
		index_generation = md_index_generation,
		index_hold       = finder_index_hold,
		index_release    = finder_index_release,
		ensure_index     = finder_ensure_index,
		open_file        = md_open_file,
		open_url         = md_open_url,
		table_menu       = md_table_menu,
	}
}


@(private = "file")
md_text_line_top :: proc(v: ^textedit.View, line: int) -> f64 {
	return text_line_top(editor_of(v), line)
}


@(private = "file")
md_text_line_at :: proc(v: ^textedit.View, y: f64) -> int {
	line, _ := text_line_at(editor_of(v), y)
	return line
}


@(private = "file")
md_table_menu :: proc(v: ^textedit.View, ref: mdview.Table_Ref, at: [2]f32) {
	open_table_menu(editor_of(v), ref, at)
}


@(private = "file")
md_config :: proc() -> mdview.Config {
	s := &g.settings
	return {
		font_size       = s.markdown_font_size,
		line_height     = s.markdown_line_height,
		max_width       = s.markdown_max_width,
		text_by_default = s.markdown_view == "text",
		letter_spacing  = s.letter_spacing != 0,
	}
}


@(private = "file")
md_input :: proc() -> mdview.Input {
	return {g.mouse_pos, g.mouse_down, g.mouse_pressed, sdl.GetModState(), g.frame}
}


@(private = "file")
md_index_generation :: proc() -> u64 {
	return g.finder.generation
}


// Opens a linked file next frame, with the caret at the heading it names
@(private = "file")
md_open_file :: proc(path, heading: string) {
	if !defer_action(Open_File(strings.clone(path))) do return

	delete(g.open_heading)
	g.open_heading = strings.clone(heading)
}


// A link with a scheme the system may hand to any program (file:, ms-msdt:,
// search-ms: ...): opened only once the user has seen it whole and agreed
@(private)
md_open_url :: proc(url: string) {
	message := fmt.tprintf("This link isn't a web or mail address:\n\n%s", url)
	buttons := []Dialog_Button{{"Cancel", .Normal}, {"Open", .Primary}}
	dialog_show("Open link?", message, .Alert, buttons, 0, 0, Opening_Link{strings.clone(url)})
}
