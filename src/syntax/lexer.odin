package syntax

import "core:strings"
import "core:time"

import "../buffer"

// Lexer backend: a line-based tokenizer whose only cross-line state is "inside
// a block comment (how deep)" or "inside a multi-line raw string". That state is
// saved every CHECKPOINT_LINES lines, so highlighting the visible lines only
// needs to lex from the nearest checkpoint above them, at any file size.
//
// Edits discard checkpoints after the edited line; they are rebuilt a little
// each frame (lexer_catch_up), working towards the line the view is showing.
// Until then the visible lines are lexed from the nearest valid checkpoint, or
// from a blank state if that is too far away, which can only mis-color text
// inside a multi-line comment/string for a moment


CHECKPOINT_LINES :: 256
CATCH_UP_BUDGET  :: 2 * time.Millisecond
MAX_LEAD_LINES   :: 4 * CHECKPOINT_LINES // lexed above the view to reach it exactly, at most

// Bytes of a line that are lexed (and read), so a minified file's enormous line
// costs a frame no more than a screenful of code. Past them the line is drawn
// unhighlighted, and the next line starts in the state the long line started
// in, as VS Code does past maxTokenizationLineLength: a comment or string
// opened in it doesn't run on into the lines below
LEX_LINE_MAX :: 20_000

// Bytes read from the buffer at a time while lexing, more than a capped line
LEX_WINDOW :: 64 << 10

Lex_State :: struct {
	comment_depth: u8,   // > 0 inside a block comment
	raw_string:    u8,   // closing quote of a multi-line string, or 0
	triple:        bool, // the multi-line string closes with three quotes (Python)
}

Lexer_State :: struct {
	rules:       ^Lang_Rules,
	checkpoints: [dynamic]Lex_State, // [k]: the state where line k*CHECKPOINT_LINES starts
	wanted_line: int,                // first visible line at the last highlight call
}


lexer_open :: proc(lx: ^Lexer_State, lang: Language) {
	lx.rules = rules_for(lang)
	append(&lx.checkpoints, Lex_State{})
}


lexer_close :: proc(lx: ^Lexer_State) {
	delete(lx.checkpoints)
	lx^ = {}
}


lexer_edit :: proc(lx: ^Lexer_State, changes: []buffer.Change) {
	for c in changes {
		// Checkpoint k depends only on lines before k*CHECKPOINT_LINES
		keep := c.start.row / CHECKPOINT_LINES + 1
		if len(lx.checkpoints) > keep do resize(&lx.checkpoints, keep)
	}
}


// Rebuilds missing checkpoints up to the wanted line, within a time budget
lexer_catch_up :: proc(lx: ^Lexer_State, b: ^buffer.Buffer) {
	target := min(lx.wanted_line, buffer.line_count(b) - 1) / CHECKPOINT_LINES
	if len(lx.checkpoints) > target do return

	deadline := time.tick_now()
	for len(lx.checkpoints) <= target {
		k := len(lx.checkpoints) - 1
		first := k * CHECKPOINT_LINES
		last := first + CHECKPOINT_LINES
		state := lex_lines(lx.rules, lx.checkpoints[k], b, first, last, 0, nil)
		append(&lx.checkpoints, state)

		if time.tick_since(deadline) > CATCH_UP_BUDGET do break
	}
}


lexer_behind :: proc(lx: ^Lexer_State, b: ^buffer.Buffer) -> bool {
	target := min(lx.wanted_line, buffer.line_count(b) - 1) / CHECKPOINT_LINES
	return len(lx.checkpoints) <= target
}


lexer_highlight :: proc(lx: ^Lexer_State, b: ^buffer.Buffer, start: int, out: []Highlight) {
	first_line := buffer.offset_to_line(b, start)
	last_line := buffer.offset_to_line(b, start + len(out))
	lx.wanted_line = first_line
	if past_cut(b, start, start + len(out)) do return

	// Start from the nearest valid checkpoint if it isn't too far above
	k := min(first_line / CHECKPOINT_LINES, len(lx.checkpoints) - 1)
	from := k * CHECKPOINT_LINES
	state := lx.checkpoints[k]
	if first_line - from > MAX_LEAD_LINES {
		from, state = first_line, Lex_State{}
	}

	lex_lines(lx.rules, state, b, from, last_line + 1, start, out)
}


// Lexes lines [first, last) starting in `state` and returns the state after
// them. Highlights for document bytes [out_start, out_start+len(out)) are
// written to out; when there is an `out`, lexing stops at its end. The text is
// read a window at a time, and no more than LEX_LINE_MAX bytes of a line
@(private)
lex_lines :: proc(
	rules: ^Lang_Rules,
	state: Lex_State,
	b: ^buffer.Buffer,
	first, last: int,
	out_start: int,
	out: []Highlight,
) -> Lex_State {
	// The range to lex
	n := buffer.line_count(b)
	last := min(last, n)
	if first >= last do return state

	lo := buffer.line_start(b, first)
	hi := last >= n ? buffer.length(b) : buffer.line_start(b, last)
	if out != nil do hi = min(hi, out_start + len(out))

	window := make([]u8, min(hi - lo, LEX_WINDOW), context.temp_allocator)
	text: []u8
	text_lo := lo

	// Line by line
	state := state
	line := first
	pos := lo
	for pos < hi {
		// The line's first bytes, reading on from its start when the window
		// ends before its end or its cut (or before it starts, past a capped line)
		rest := text[min(pos - text_lo, len(text)):]
		nl := line_feed(rest)
		if nl < 0 && len(rest) <= LEX_LINE_MAX && text_lo + len(text) < hi {
			text = buffer.read(b, pos, min(hi, pos + len(window)), window)
			text_lo = pos
			rest = text
			nl = line_feed(rest)
		}
		capped := nl < 0 && len(rest) > LEX_LINE_MAX
		bytes := rest[:nl >= 0 ? nl : min(len(rest), LEX_LINE_MAX)]

		// Only produce highlights for lines overlapping the output range,
		// straight into `out` unless the line starts before it
		line_state := state
		out_end := out_start + len(out)
		switch {
		case len(out) == 0 || pos + len(bytes) <= out_start || pos >= out_end:
			state = lex_line(rules, state, bytes, nil)
		case pos >= out_start:
			state = lex_line(rules, state, bytes, out[pos - out_start:][:len(bytes)])
		case:
			hl := make([]Highlight, len(bytes), context.temp_allocator)
			state = lex_line(rules, state, bytes, hl)
			copy(out, hl[out_start - pos:])
		}

		// The next line, past the unread rest of a capped one, which leaves
		// the state as it found it
		switch {
		case nl >= 0:
			paint_line_break(state, pos + nl, out_start, out)
			pos += nl + 1
		case capped:
			state = line_state
			pos = line + 1 < n ? min(hi, buffer.line_start(b, line + 1)) : hi
		case:
			pos = hi
		}
		line += 1
	}

	return state
}


// Colors the line break at document byte `at` as what the line ends inside (a
// block comment or a multi-line string continues past it), as tree-sitter does
@(private = "file")
paint_line_break :: proc(state: Lex_State, at, out_start: int, out: []Highlight) {
	if at < out_start || at >= out_start + len(out) {
		return
	}

	switch {
	case state.comment_depth > 0: out[at - out_start] = .Comment
	case state.raw_string != 0:   out[at - out_start] = .String
	}
}


// Where the line starting the text ends, looking no further than its cut, or -1
@(private = "file")
line_feed :: proc(text: []u8) -> int {
	head := text[:min(len(text), LEX_LINE_MAX + 1)]
	return strings.index_byte(string(head), '\n')
}


// Whether the lexer colors the byte at `offset`: not past a line's cut
@(private)
lexer_covers :: proc(b: ^buffer.Buffer, offset: int) -> bool {
	line := buffer.offset_to_line(b, offset)
	return offset - buffer.line_start(b, line) < LEX_LINE_MAX
}


// Whether [start, end) is all past one line's cut: nothing for the lexer to do,
// however many places on the line are asked about
@(private)
past_cut :: proc(b: ^buffer.Buffer, start, end: int) -> bool {
	line := buffer.offset_to_line(b, start)
	if start - buffer.line_start(b, line) <= LEX_LINE_MAX {
		return false
	}
	return buffer.offset_to_line(b, end - 1) == line
}


// --- Line tokenizer ----------------------------------------------------------------

// Highlights one line (no '\n') and returns the state at its end. `out` may be
// nil when only the state is needed
lex_line :: proc(r: ^Lang_Rules, state: Lex_State, line: []u8, out: []Highlight) -> Lex_State {
	state := state
	n := len(line)
	i := 0
	for i < n {
		// Continuation of a block comment
		if state.comment_depth > 0 {
			start := i
			for i < n {
				if i + 1 < n && line[i] == '*' && line[i + 1] == '/' {
					i += 2
					state.comment_depth -= 1
					if state.comment_depth == 0 do break
				} else if r.nested_comments && i + 1 < n && line[i] == '/' && line[i + 1] == '*' {
					i += 2
					state.comment_depth += 1
				} else {
					i += 1
				}
			}
			paint(out, start, i, .Comment)
			continue
		}

		// Continuation of a multi-line string
		if state.raw_string != 0 {
			start := i
			q := state.raw_string
			escapes := q != r.literal_quote
			if state.triple {
				for i < n {
					if line[i] == '\\' && escapes {
						i += 2
					} else if i + 2 < n && line[i] == q && line[i + 1] == q && line[i + 2] == q {
						i += 3
						state.raw_string, state.triple = 0, false
						break
					} else {
						i += 1
					}
				}
				i = min(i, n)
			} else {
				for i < n && line[i] != q {
					i += 1
				}
				if i < n {
					i += 1
					state.raw_string = 0
				}
			}
			paint(out, start, i, .String)
			continue
		}

		// Only lexed for its state: on to what can open a comment or a string
		if out == nil {
			for i < n {
				if can_open(r, line[i]) do break
				i += 1
			}
			if i >= n do break
		}

		// The token starting here
		c := line[i]
		start := i
		switch {
		case r.line_comment != "" && strings.has_prefix(string(line[i:]), r.line_comment):
			paint(out, i, n, .Comment)
			return state
		case r.block_comments && c == '/' && i + 1 < n && line[i + 1] == '*':
			state.comment_depth = 1
			i += 2
			paint(out, start, i, .Comment)

		case r.triple_quotes &&
		     (c == '"' || c == '\'') &&
		     i + 2 < n &&
		     line[i + 1] == c &&
		     line[i + 2] == c:
			// Triple-quoted strings may span lines; the continuation code above finishes them
			i += 3
			state.raw_string, state.triple = c, true
			paint(out, start, i, .String)

		case c == '"' || (c == '\'' && r.char_quote):
			escapes := c != r.literal_quote
			i += 1
			for i < n && line[i] != c {
				if line[i] == '\\' && escapes && i + 1 < n {
					paint(out, start, i, .String)
					paint(out, i, i + 2, .Escape)
					i += 2
					start = i
					continue
				}
				i += 1
			}
			if i < n do i += 1
			paint(out, start, i, .String)

		case r.raw_quote != 0 && c == r.raw_quote:
			state.raw_string = c
			i += 1
			paint(out, start, i, .String)

		case is_digit(c) || (c == '.' && i + 1 < n && is_digit(line[i + 1])):
			i += 1
			for i < n {
				// Letters, digits, dots and an exponent's sign
				ch := line[i]
				after_e := line[i - 1] == 'e' || line[i - 1] == 'E'
				exponent_sign := (ch == '+' || ch == '-') && after_e
				if !is_ident(ch) && ch != '.' && !exponent_sign {
					break
				}

				// Don't swallow a range operator (1..<n)
				if ch == '.' && i + 1 < n && line[i + 1] == '.' {
					break
				}
				i += 1
			}
			paint(out, start, i, .Number)

		case is_ident_start(c):
			for i < n && is_ident(line[i]) {
				i += 1
			}
			if out != nil {
				paint(out, start, i, classify_ident(r, string(line[start:i]), line[i:]))
			}

		case c == '#' && r.directives:
			i += 1
			for i < n && is_ident(line[i]) {
				i += 1
			}
			paint(out, start, i, r.directive_hl)

		case c == '@' && r.attributes:
			i += 1
			for i < n && is_ident(line[i]) {
				i += 1
			}
			paint(out, start, i, .Attribute)

		case c == '(' || c == ')' || c == '[' || c == ']' || c == '{' || c == '}' ||
		     c == ',' || c == ';' || c == '.' || c == ':':
			i += 1
			paint(out, start, i, .Punctuation)

		case is_operator(c):
			i += 1
			paint(out, start, i, .Operator)

		case:
			i += 1
		}
	}

	return state
}


// Whether a token starting with `c` can be a comment or a string, which alone
// change the state
@(private = "file")
can_open :: #force_inline proc(r: ^Lang_Rules, c: u8) -> bool {
	switch c {
	case '/', '"', '\'', r.raw_quote:
		return true
	}
	return r.line_comment != "" && c == r.line_comment[0]
}


@(private = "file")
paint :: proc(out: []Highlight, lo, hi: int, h: Highlight) {
	if out == nil do return
	for i in lo ..< hi do out[i] = h
}


@(private = "file")
classify_ident :: proc(r: ^Lang_Rules, word: string, rest: []u8) -> Highlight {
	// Listed words
	for k in r.keywords {
		if k == word do return .Keyword
	}
	for k in r.types {
		if k == word do return .Type
	}
	for k in r.constants {
		if k == word do return .Constant
	}
	for k in r.builtins {
		if k == word do return .Variable_Builtin
	}

	// Heuristics: a call, an ALL_CAPS constant, a Capitalized type name
	j := 0
	for j < len(rest) && (rest[j] == ' ' || rest[j] == '\t') {
		j += 1
	}
	if j < len(rest) && rest[j] == '(' {
		return .Function
	}

	upper, lower := false, false
	for ch in transmute([]u8)word {
		if ch >= 'A' && ch <= 'Z' {
			upper = true
		}
		if ch >= 'a' && ch <= 'z' {
			lower = true
		}
	}
	if upper && !lower && len(word) > 1 {
		return .Constant
	}
	if word[0] >= 'A' && word[0] <= 'Z' && lower {
		return .Type
	}
	return .None
}


@(private = "file")
is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}


@(private = "file")
is_ident_start :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}


@(private = "file")
is_ident :: proc(c: u8) -> bool {
	return is_ident_start(c) || is_digit(c)
}


@(private = "file")
is_operator :: proc(c: u8) -> bool {
	switch c {
	case '+', '-', '*', '/', '%', '=', '<', '>', '!', '&', '|', '^', '~', '?':
		return true
	}
	return false
}
