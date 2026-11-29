package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import "buffer"
import "syntax"
import "textedit"
import sdl "../vendor/sdl3"

// Perf phases: typing near the top of a file the lexer highlights what changes
// how every line below it reads (a string opener, a block comment), and taken
// back. The lexer keeps its state every CHECKPOINT_LINES lines and lexes only
// from the one above the view, so these keys cost what any other does. Then a
// caret at each of thousands of lines types a line comment, as commenting out
// the lines would


@(private = "file")
PY_TEMPLATE :: `# Item %d, generated for the performance suite.
class Item%d:
    """A generated class with a docstring."""

    def total(self, values, scale=%d):
        total = 0.0
        for i, v in enumerate(values):
            if i %% 2 == 0:
                total += v * scale  # even
            else:
                total -= i * 0.5
        name = "item-%d\n"
        return total, len(name) > 0

`

// A format string: "{{" prints "{"
@(private = "file")
C_TEMPLATE :: `// Item %d, generated for the performance suite.
static float item_%d(const float *values, int count, float scale) {{
	/* block comment %d */
	float total = 0.0f;
	for (int i = 0; i < count; i++) {{
		if (i %% 2 == 0) {{
			total += values[i] * scale;
		} else {{
			total -= (float)i * 0.5f;
		}
	}
	const char *name = "item-%d\n";
	return total;
}

`

@(private = "file")
LEXER_FILE_BYTES :: 400 << 10

@(private = "file")
TYPED_LINE :: 10 // the line typed at; the line below it is checked

@(private = "file")
ROUNDS :: 5 // of typing the keys and taking them back

@(private = "file")
COMMENT_CARETS :: 3000


@(private = "file")
generate_lexer_file :: proc(template: string, bytes: int) -> string {
	sb := strings.builder_make_len_cap(0, bytes + 512, context.temp_allocator)
	for i := 0; strings.builder_len(sb) < bytes; i += 1 {
		fmt.sbprintf(&sb, template, i, i, i, i)
	}
	return strings.to_string(sb)
}


// In a 400 KB Python file, one key per frame: """ at the start of line 10,
// which makes the rest of the file read the other way round (strings become
// code and code strings), then three Backspaces; then a caret at each of 3000
// lines types "# " and one undo takes it back
@(private)
phase_lexer_string :: proc(p: ^Perf, frame: int) -> bool {
	return type_and_take_back(p, frame, "code.py", PY_TEMPLATE, "\"\"\"", .String, "# ")
}


// The same in a 400 KB C file with "/*", which comments out everything down to
// the next "*/"
@(private)
phase_lexer_comment :: proc(p: ^Perf, frame: int) -> bool {
	return type_and_take_back(p, frame, "code.c", C_TEMPLATE, "/*", .Comment, "// ")
}


// Opens the file, types `keys` one per frame and takes them back with
// Backspace, ROUNDS times, checking the line below turns `hl` and back. Then
// `comment` at COMMENT_CARETS line starts, and one undo
@(private = "file")
type_and_take_back :: proc(
	p: ^Perf,
	frame: int,
	name, template, keys: string,
	hl: syntax.Highlight,
	comment: string,
) -> bool {
	e := focused_editor()
	keys_frames := ROUNDS * 2 * len(keys)

	// The file, the caret at the start of TYPED_LINE
	if frame == 0 {
		text := generate_lexer_file(template, LEXER_FILE_BYTES)
		_ = os.write_entire_file(path_in_dir(p, name), transmute([]u8)text)
		close_files()
		e = open_loaded(path_in_dir(p, name)).content.(^Editor)

		at := buffer.line_start(&e.buf, TYPED_LINE)
		textedit.show_caret(e, true)
		textedit.set_single_selection(e, {at, at, -1})
		e.reveal = true
		return false
	}

	// The keys typed, then taken back, one per frame, checking what the frame
	// before showed
	k := frame - 1
	if k <= keys_frames {
		step := k % (2 * len(keys))
		switch {
		case k > 0 && step == len(keys):
			check_below(p, e, hl, true, k == len(keys))
		case k > 0 && step == 0:
			check_below(p, e, hl, false, k == keys_frames)
		}
		if k == keys_frames do return false

		if step < len(keys) {
			editor_text_input(e, keys[step:][:1])
		} else {
			editor_handle_key(e, {key = sdl.K_BACKSPACE})
		}
		return false
	}

	// A caret at the start of each line, typing a line comment
	switch k - keys_frames {
	case 1:
		clear(&e.sels)
		for line in 0 ..< COMMENT_CARETS {
			at := buffer.line_start(&e.buf, line)
			append(&e.sels, textedit.Selection{at, at, -1})
		}
		e.primary = 0
		textedit.normalize(e)

		length := buffer.length(&e.buf)
		t := time.tick_now()
		editor_text_input(e, comment)
		textedit.take_changes(e)
		label := fmt.tprintf("typing at %d carets", COMMENT_CARETS)
		result(p, label, ms_since(t), "ms", 16)

		grown := buffer.length(&e.buf) - length
		check(p, "every caret types", grown == COMMENT_CARETS * len(comment))
		return false

	case 2:
		t := time.tick_now()
		textedit.undo(e)
		textedit.take_changes(e)
		result(p, "one undo takes it back", ms_since(t), "ms", 16)

		at := buffer.line_start(&e.buf, TYPED_LINE)
		textedit.set_single_selection(e, {at, at, -1})
		return false
	}

	return k - keys_frames > 4
}


// Checks the first character of the line below the typed one is highlighted
// `hl` (or not), as drawn. Printed once, failures always
@(private = "file")
check_below :: proc(p: ^Perf, e: ^Editor, hl: syntax.Highlight, want: bool, print: bool) {
	text, start := textedit.line_text(e, TYPED_LINE + 1)
	at := start + textedit.indent_len(text)
	out: [1]syntax.Highlight
	syntax.highlight_range(&e.hl, &e.buf, at, out[:])

	ok := (out[0] == hl) == want
	if ok && !print {
		return
	}

	label := want ? "the line below turns" : "and turns back"
	check(p, label, ok)
}
