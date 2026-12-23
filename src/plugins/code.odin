package plugins

// Highlighted code and line diffs for plugins' trees (`ui.code` with a `lang`,
// `ui.diff`), prepared on the plugin's thread: the text cut into lines, each
// line's runs of one highlight from the language's lexer (syntax.lex_line,
// whose rules are constant data, so any thread may use them) and, for a diff,
// which lines were removed and added (the diff package's Myers diff) with a
// few lines of context around them. The UI thread only draws the runs

import "core:mem"
import "core:strings"

import "../diff"
import "../syntax"


// Lines of context shown around a diff's changes
DIFF_CONTEXT :: 3

// A line of a code block or a diff: bytes [start, end) of the node's text,
// its runs runs[first:][:count]
Code_Line :: struct {
	start, end:   u32,
	first, count: u32,
	mark:         Line_Mark,
}

Line_Mark :: enum u8 {
	None,
	Added,
	Removed,
	Gap,     // lines of the diff not shown
}

// Bytes [start, end) of the node's text in one highlight
Run :: struct {
	start, end: u32,
	hl:         syntax.Highlight,
}

// A code block or diff as built: its text and lines, in `allocator`
@(private)
Code :: struct {
	text:  string,
	lines: [dynamic]Code_Line,
	runs:  [dynamic]Run,
	tabs:  [dynamic]Text_Tab, // a diff's, whose lines had them
}

// A line a diff shows: one of the new text's, or a removed one of the old's
@(private = "file")
Shown_Line :: struct {
	line: int,
	mark: Line_Mark,
}


// Code (cleaned) cut into lines with their runs for `lang`
@(private)
code_highlight :: proc(text: string, lang: syntax.Language, a: mem.Allocator) -> Code {
	out := Code {
		text  = text,
		lines = make([dynamic]Code_Line, a),
		runs  = make([dynamic]Run, a),
	}

	rules := syntax.rules_for(lang)
	state: syntax.Lex_State
	for span in line_spans(text) {
		state = add_line(&out, rules, state, span[0], span[1], .None)
	}
	return out
}


// The diff of `old` and `new` (both cleaned): the lines removed and added with
// DIFF_CONTEXT lines around them, a gap line between changes further apart,
// each side highlighted for `lang`
@(private)
code_diff :: proc(old, new: string, lang: syntax.Language, a: mem.Allocator) -> Code {
	// A line break both end in is left out, so it shows no empty line; the
	// lines are then the diff's
	old, new := old, new
	if strings.has_suffix(old, "\n") && strings.has_suffix(new, "\n") {
		old = old[:len(old) - 1]
		new = new[:len(new) - 1]
	}
	old_lines := diff_spans(old)
	new_lines := diff_spans(new)
	old_states := lex_states(old, old_lines, lang)
	new_states := lex_states(new, new_lines, lang)
	hunks, _, _ := diff.line_hunks(transmute([]u8)old, transmute([]u8)new, context.temp_allocator)

	// The text: the shown lines, one after another
	sb := strings.builder_make(a)
	out := Code {
		lines = make([dynamic]Code_Line, a),
		runs  = make([dynamic]Run, a),
		tabs  = make([dynamic]Text_Tab, a),
	}
	rules := syntax.rules_for(lang)

	// Into the node's text, each line lexed from its own side's state
	for shown, i in shown_lines(hunks, len(new_lines)) {
		if i > 0 do strings.write_byte(&sb, '\n')
		start := strings.builder_len(sb)

		state: syntax.Lex_State
		#partial switch shown.mark {
		case .Gap:
		case .Removed:
			write_expanded(&sb, span_text(old, old_lines[shown.line]), &out.tabs)
			state = old_states[shown.line]
		case:
			write_expanded(&sb, span_text(new, new_lines[shown.line]), &out.tabs)
			state = new_states[shown.line]
		}
		out.text = strings.to_string(sb)
		add_line(&out, rules, state, start, len(out.text), shown.mark)
	}
	out.text = strings.to_string(sb)
	return out
}


// The lines a diff shows, in order: its changes with the context around them,
// and the gaps between (temp)
@(private = "file")
shown_lines :: proc(hunks: []diff.Line_Hunk, new_count: int) -> []Shown_Line {
	shown := make([dynamic]Shown_Line, context.temp_allocator)

	// The context before each change, the change, and what follows the last
	context_from := 0 // the first new line not shown yet
	for h, i in hunks {
		lo := max(h.new_lo - DIFF_CONTEXT, context_from)
		if lo > context_from do append(&shown, Shown_Line{mark = .Gap})
		for k in lo ..< h.new_lo {
			append(&shown, Shown_Line{k, .None})
		}
		for k in h.old_lo ..< h.old_hi {
			append(&shown, Shown_Line{k, .Removed})
		}
		for k in h.new_lo ..< h.new_hi {
			append(&shown, Shown_Line{k, .Added})
		}

		// Context after it, up to the next change
		hi := min(h.new_hi + DIFF_CONTEXT, new_count)
		if i + 1 < len(hunks) do hi = min(hi, hunks[i + 1].new_lo)
		for k in h.new_hi ..< hi {
			append(&shown, Shown_Line{k, .None})
		}
		context_from = hi
	}
	if len(hunks) > 0 && context_from < new_count {
		append(&shown, Shown_Line{mark = .Gap})
	}
	return shown[:]
}


// Adds text[start:end] as a line with its runs; the lexer's state after it
@(private = "file")
add_line :: proc(
	out: ^Code,
	rules: ^syntax.Lang_Rules,
	state: syntax.Lex_State,
	start, end: int,
	mark: Line_Mark,
) -> syntax.Lex_State {
	line := Code_Line{start = u32(start), end = u32(end), first = u32(len(out.runs)), mark = mark}
	if mark == .Gap {
		append(&out.lines, line)
		return state
	}

	bytes := transmute([]u8)out.text[start:end]
	hl := make([]syntax.Highlight, len(bytes), context.temp_allocator)
	after := syntax.lex_line(rules, state, bytes, hl)

	for i := 0; i < len(bytes); {
		j := i + 1
		for j < len(bytes) && hl[j] == hl[i] {
			j += 1
		}
		append(&out.runs, Run{u32(start + i), u32(start + j), hl[i]})
		i = j
	}
	line.count = u32(len(out.runs)) - line.first
	append(&out.lines, line)
	return after
}


// Each line's bytes [start, end), without its line ending (temp); text
// ending in a line break has no empty line after it
@(private = "file")
line_spans :: proc(text: string) -> [][2]int {
	out := make([dynamic][2]int, context.temp_allocator)
	start := 0
	ends_line := strings.has_suffix(text, "\n")
	for start < len(text) || start == len(text) && !ends_line {
		end := strings.index_byte(text[start:], '\n')
		end = end < 0 ? len(text) : start + end
		append(&out, [2]int{start, end})
		start = end + 1
	}
	return out[:]
}


// Each line's bytes as diff.line_hunks counts the lines: with an empty one
// after a last line break, whose hunks index them (temp)
@(private = "file")
diff_spans :: proc(text: string) -> [][2]int {
	spans := line_spans(text)
	if !strings.has_suffix(text, "\n") do return spans

	out := make([dynamic][2]int, 0, len(spans) + 1, context.temp_allocator)
	append(&out, ..spans)
	append(&out, [2]int{len(text), len(text)})
	return out[:]
}


@(private = "file")
span_text :: proc(text: string, span: [2]int) -> string {
	return text[span[0]:span[1]]
}


// The lexer's state where each line starts (temp)
@(private = "file")
lex_states :: proc(
	text: string,
	lines: [][2]int,
	lang: syntax.Language,
) -> []syntax.Lex_State {
	rules := syntax.rules_for(lang)
	out := make([]syntax.Lex_State, len(lines), context.temp_allocator)
	state: syntax.Lex_State

	for span, i in lines {
		out[i] = state
		bytes := transmute([]u8)text[span[0]:span[1]]
		hl := make([]syntax.Highlight, len(bytes), context.temp_allocator)
		state = syntax.lex_line(rules, state, bytes, hl)
	}
	return out
}
