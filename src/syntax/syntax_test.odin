package syntax

import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

import "../buffer"

// Run with: python build.py --test  (builds the tree-sitter library first)


SAMPLE :: `package demo

import "core:fmt"

/* outer /* nested */ still comment */
Point :: struct {
	x, y: f32,
}

// add two numbers
add :: proc(a: int, b: int) -> int {
	s := "hi\n"
	return a + b + 42
}
`


@(private = "file")
make_buffer :: proc(s: string) -> buffer.Buffer {
	b: buffer.Buffer
	buffer.buffer_init(&b, transmute([]u8)strings.clone(s))
	return b
}


@(private = "file")
highlight_all :: proc(h: ^Highlighter, b: ^buffer.Buffer) -> []Highlight {
	out := make([]Highlight, buffer.length(b), context.temp_allocator)
	highlight_range(h, b, 0, out)
	return out
}


// Highlight of the n-th occurrence (0-based) of `needle` in `text`, at its first byte
@(private = "file")
hl_at :: proc(hl: []Highlight, text, needle: string, nth := 0, offset := 0) -> Highlight {
	pos := -1
	from := 0
	for _ in 0 ..= nth {
		i := strings.index(text[from:], needle)
		if i < 0 do return .None
		pos = from + i
		from = pos + 1
	}
	return hl[pos + offset]
}


@(private = "file")
check_sample :: proc(t: ^testing.T, hl: []Highlight, structural: bool) {
	testing.expect_value(t, hl_at(hl, SAMPLE, "package"), Highlight.Keyword)
	testing.expect_value(t, hl_at(hl, SAMPLE, `"core:fmt"`), Highlight.String)
	testing.expect_value(t, hl_at(hl, SAMPLE, "outer"), Highlight.Comment)
	testing.expect_value(t, hl_at(hl, SAMPLE, "still"), Highlight.Comment) // after the nested */
	testing.expect_value(t, hl_at(hl, SAMPLE, "add two"), Highlight.Comment)
	testing.expect_value(t, hl_at(hl, SAMPLE, "proc"), Highlight.Keyword)
	testing.expect_value(t, hl_at(hl, SAMPLE, "f32"), Highlight.Type)
	testing.expect_value(t, hl_at(hl, SAMPLE, "a: int", 0, 3), Highlight.Type)
	testing.expect_value(t, hl_at(hl, SAMPLE, "42"), Highlight.Number)
	testing.expect_value(t, hl_at(hl, SAMPLE, "return"), Highlight.Keyword)
	testing.expect_value(t, hl_at(hl, SAMPLE, `\n`), Highlight.Escape)
	testing.expect_value(t, hl_at(hl, SAMPLE, "Point"), Highlight.Type)

	// Only a parser knows these from context
	if structural {
		testing.expect_value(t, hl_at(hl, SAMPLE, "add ::"), Highlight.Function)
		testing.expect_value(t, hl_at(hl, SAMPLE, "a: int"), Highlight.Parameter)
		testing.expect_value(t, hl_at(hl, SAMPLE, "x, y"), Highlight.Property)
	}
}


@(test)
test_tree_sitter_odin :: proc(t: ^testing.T) {
	b := make_buffer(SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "demo.odin")
	defer highlighter_close(&h)

	testing.expect_value(t, h.backend, Backend.Tree_Sitter)
	check_sample(t, highlight_all(&h, &b), true)
}


@(test)
test_lexer_odin :: proc(t: ^testing.T) {
	b := make_buffer(SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	h.lang = .Odin
	h.backend = .Lexer
	lexer_open(&h.lx, .Odin)
	defer highlighter_close(&h)

	check_sample(t, highlight_all(&h, &b), false)
}


// After random edits, the incrementally re-parsed tree highlights exactly like
// a fresh parse of the same text
@(test)
test_tree_sitter_incremental :: proc(t: ^testing.T) {
	rand.reset(31337)
	b := make_buffer(SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "demo.odin")
	defer highlighter_close(&h)

	snippets := []string{"x", " ", "\n", "/*", "*/", `"`, "proc", "::", "{", "}", "// c\n", "123"}
	for step in 0 ..< 200 {
		// A random edit, sometimes undone
		n := buffer.length(&b)
		offset := rand.int_max(n + 1)
		buffer.begin(&b, .Other, u64(step) << 40, {})
		remove := min(rand.int_max(4), n - offset)
		buffer.replace(&b, offset, remove, rand.choice(snippets))
		buffer.end(&b, {})
		if rand.int_max(5) == 0 do buffer.undo(&b)
		highlighter_update(&h, &b, buffer.take_changes(&b))
		if !wait_for_parse(t, &h, &b) do return

		expect_fresh_parse(t, &h, &b, step)
		free_all(context.temp_allocator)
		if t.error_count > 0 do break
	}
}


// Every re-parse sent to another thread (no budget on this one), with edits
// going on while parses are under way: once they land, the tree highlights
// exactly like a fresh parse of the text
@(test)
test_tree_sitter_parse_on_thread :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	rand.reset(4242)
	b := make_buffer(SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "demo.odin")
	defer highlighter_close(&h)

	snippets := []string{"x", "\n", "/*", "*/", `"`, "proc", "{", "}", "// c\n"}
	went_to_thread := false
	for step in 0 ..< 60 {
		// Edits, a few while a parse is under way
		for _ in 0 ..< 1 + rand.int_max(3) {
			n := buffer.length(&b)
			offset := rand.int_max(n + 1)
			buffer.begin(&b, .Other, u64(step) << 40, {})
			remove := min(rand.int_max(4), n - offset)
			buffer.replace(&b, offset, remove, rand.choice(snippets))
			buffer.end(&b, {})
			highlighter_update(&h, &b, buffer.take_changes(&b))
			went_to_thread ||= ts_parsing(&h.ts)
		}

		if !wait_for_parse(t, &h, &b) do return

		expect_fresh_parse(t, &h, &b, step)
		free_all(context.temp_allocator)
		if t.error_count > 0 do break
	}
	testing.expect(t, went_to_thread, "no parse went to another thread")
}


// The tree highlights the text exactly like a fresh parse of it
@(private = "file")
expect_fresh_parse :: proc(t: ^testing.T, h: ^Highlighter, b: ^buffer.Buffer, step: int) {
	incremental := highlight_all(h, b)
	text := buffer.text(b)
	fresh_b := make_buffer(text)
	fresh: Highlighter
	highlighter_open(&fresh, &fresh_b, "demo.odin")
	expected := highlight_all(&fresh, &fresh_b)

	got := string(transmute([]u8)incremental)
	want := string(transmute([]u8)expected)
	if !testing.expect_value(t, got, want) {
		log.infof("step %d text:\n%s", step, text)
	}

	highlighter_close(&fresh)
	buffer.buffer_destroy(&fresh_b)
}


// Frames until a parse under way on another thread has landed; false (and a
// failure) if it never does
@(private = "file")
wait_for_parse :: proc(t: ^testing.T, h: ^Highlighter, b: ^buffer.Buffer) -> bool {
	for i := 0; ts_parsing(&h.ts); i += 1 {
		if !testing.expect(t, i < 5000, "a parse never landed") do return false
		time.sleep(time.Millisecond)
		highlighter_update(h, b, nil)
	}
	return true
}


// A parse under way when its highlighter closes is stopped, and nothing leaks
@(test)
test_tree_sitter_close_while_parsing :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	// Long enough that the parse checks its progress before it ends
	b := make_buffer(strings.repeat(SAMPLE, 200, context.temp_allocator))
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "demo.odin")
	buffer.begin(&b, .Other, 0, {})
	buffer.replace(&b, 0, 0, "/*")
	buffer.end(&b, {})
	highlighter_update(&h, &b, buffer.take_changes(&b))
	testing.expect(t, ts_parsing(&h.ts))
	highlighter_close(&h)
}


// A line lexed only for its state ends in the state it does lexed for its
// colors, in every language and from every state
@(test)
test_state_lexed_alone_is_the_same :: proc(t: ^testing.T) {
	PIECES := [?]string {
		"/", "*", "/*", "*/", "//", "#", "\"", "'", "`", "\"\"\"", "'''", "\\", "\\\"", " ", "a",
		"r", "f", "1", "1.5e+3", "..", "x'", "@b", "#c", "é", "\x00", "\xff", "-", "{", "word",
	}
	rand.reset(909)

	differ := 0
	changed := 0
	for lang in Language {
		rules := rules_for(lang)
		states := [?]Lex_State {
			{},
			{comment_depth = 1},
			{comment_depth = 2},
			{raw_string = '`'},
			{raw_string = '"', triple = true},
			{raw_string = '\'', triple = true},
		}
		for _ in 0 ..< 3000 {
			sb := strings.builder_make(context.temp_allocator)
			for _ in 0 ..< rand.int_max(12) {
				strings.write_string(&sb, rand.choice(PIECES[:]))
			}
			line := sb.buf[:]
			colors := make([]Highlight, len(line), context.temp_allocator)

			for state in states {
				// An empty slice is no `out` either: a line of no bytes changes nothing
				if len(line) == 0 do continue

				want := lex_line(rules, state, line, colors)
				got := lex_line(rules, state, line, nil)
				if got != want do differ += 1
				if want != state do changed += 1
			}
		}
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, differ, 0)
	testing.expect(t, changed > 1000, "the states hardly changed: nothing was tested")
}


// While a re-parse is under way, highlight_exact tells comments and strings as
// a fresh parse of the text does, where the edited old tree can't. Each text's
// "|" is where `insert` goes
@(test)
test_highlight_exact_while_parsing :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	ODIN :: "package demo\n\ns := `raw\nstill raw\n`\n/* outer /* inner */ still\nouter */\n" +
		"x := \"a // b\"\ny := 1\nz := 2 // */\nw := 3\n"
	TOML :: "title = \"a # b\"\npath = 'C:\\'\ntext = '''\nline\n'''\nx = 1\nz = 2 # \"\"\"\n"

	cases := []struct {
		path, text, insert: string,
	} {
		// A comment or string opened by the edit runs on to lines below
		{"a.odin", at_marker(ODIN, "y := 1"), "/*"},
		{"a.odin", at_marker(ODIN, "x := "), "t := \"/*\"\n"},
		{"a.toml", at_marker(TOML, "1\nz"), "\"\"\" "},

		// Edits inside a comment or string opened on a line above
		{"a.odin", at_marker(ODIN, " raw\n`"), "x"},
		{"a.odin", at_marker(ODIN, " */\nx"), "/* y */"},
		{"a.toml", at_marker(TOML, "line"), "y"},

		// A literal string ends at its next quote, a backslash or not
		{"a.toml", at_marker(TOML, "\ntext"), " # it's"},
	}

	// Asked a byte at a time, as at carets, too: a range from the text's start
	// has the tree's highlights above the edit, one byte below it none
	single: [1]Highlight

	stale_wrong := 0
	for c in cases {
		at := strings.index_byte(c.text, '|')
		text := strings.concatenate({c.text[:at], c.text[at + 1:]}, context.temp_allocator)
		b := make_buffer(text)
		h: Highlighter
		highlighter_open(&h, &b, c.path)

		// The edit, its parse left under way
		buffer.begin(&b, .Other, 0, {})
		buffer.replace(&b, at, 0, c.insert)
		buffer.end(&b, {})
		highlighter_update(&h, &b, buffer.take_changes(&b))
		testing.expect(t, ts_parsing(&h.ts), "no parse under way")

		n := buffer.length(&b)
		exact := make([]Highlight, n, context.temp_allocator)
		stale := make([]Highlight, n, context.temp_allocator)
		highlight_exact(&h, &b, 0, exact)
		highlight_range(&h, &b, 0, stale)
		whole := string(buffer.read_alloc(&b, 0, n))
		for i in 0 ..< n {
			// A range ending inside a comment's marker reads only half of it
			rest := whole[i:]
			if strings.has_prefix(rest, "//") || strings.has_prefix(rest, "/*") {
				continue
			}

			highlight_exact(&h, &b, i, single[:])
			alone, within := scope_class(single[0]), scope_class(exact[i])
			testing.expectf(t, alone == within, "%q: byte %d alone: %v", c.insert, i, single[0])
		}

		// What a fresh parse of the edited text says
		edited := string(buffer.read_alloc(&b, 0, n))
		fresh_b := make_buffer(edited)
		fresh: Highlighter
		highlighter_open(&fresh, &fresh_b, c.path)
		want := make([]Highlight, n, context.temp_allocator)
		highlight_range(&fresh, &fresh_b, 0, want)

		for i in 0 ..< n {
			if scope_class(exact[i]) == scope_class(want[i]) do continue

			testing.expectf(
				t,
				false,
				"%s, %q inserted: byte %d (%q) is %v, a fresh parse says %v",
				c.path,
				c.insert,
				i,
				edited[max(0, i - 8):min(n, i + 8)],
				exact[i],
				want[i],
			)
			break
		}
		for i in 0 ..< n {
			if scope_class(stale[i]) != scope_class(want[i]) {
				stale_wrong += 1
				break
			}
		}

		highlighter_close(&fresh)
		buffer.buffer_destroy(&fresh_b)
		highlighter_close(&h)
		buffer.buffer_destroy(&b)
	}
	testing.expect(t, stale_wrong > 0, "the old trees were never wrong: nothing was tested")
}


// A range over a long line's cut, asked for while a re-parse is under way: the
// lexer stops at the cut, and past it the tree's highlights stay
@(test)
test_highlight_exact_over_a_long_lines_cut :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "package demo\n\nmain :: proc() {\n")
	at := strings.builder_len(sb)
	for strings.builder_len(sb) < at + LEX_LINE_MAX + 200 {
		strings.write_string(&sb, "f(\"a\"); ")
	}
	strings.write_string(&sb, "\n}\n")

	b := make_buffer(strings.to_string(sb))
	defer buffer.buffer_destroy(&b)
	h: Highlighter
	highlighter_open(&h, &b, "a.odin")
	defer highlighter_close(&h)

	// An edit at the long line's start, its parse left under way
	buffer.begin(&b, .Other, 0, {})
	buffer.replace(&b, at, 0, "f(1); ")
	buffer.end(&b, {})
	highlighter_update(&h, &b, buffer.take_changes(&b))
	testing.expect(t, ts_parsing(&h.ts), "no parse under way")

	// 100 bytes to each side of the cut
	out: [200]Highlight
	start := at + LEX_LINE_MAX - 100
	highlight_exact(&h, &b, start, out[:])

	past := 0
	for c, i in buffer.read_alloc(&b, start, start + len(out)) {
		if c != 'a' do continue
		testing.expectf(t, out[i] == .String, "%d from the cut: %v", i - 100, out[i])
		if i > 100 do past += 1
	}
	testing.expect(t, past > 0, "no string past the cut: nothing was tested")
}


// The carets of one keystroke, asked about in order down a long file while a
// re-parse is under way, lex the text between them once, and each is told what
// a fresh parse says. One asked about again above them costs a step
@(test)
test_highlight_exact_lexes_once :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	LINES :: 2000 // within EXACT_MAX_BYTES
	b, h := exact_setup(t, LINES)
	defer buffer.buffer_destroy(&b)
	defer highlighter_close(&h)

	// What a fresh parse says
	n := buffer.length(&b)
	fresh_b := make_buffer(string(buffer.read_alloc(&b, 0, n)))
	defer buffer.buffer_destroy(&fresh_b)
	fresh: Highlighter
	highlighter_open(&fresh, &fresh_b, "a.odin")
	defer highlighter_close(&fresh)
	want := make([]Highlight, n, context.temp_allocator)
	highlight_range(&fresh, &fresh_b, 0, want)

	// A caret inside each line's string, every 70 lines, then one above them
	lines := make([dynamic]int, context.temp_allocator)
	for line := 10; line < LINES; line += 70 {
		append(&lines, line)
	}
	append(&lines, 100)
	for line in lines {
		offset := buffer.line_start(&b, line) + len("v_1000 := \"")
		got: [1]Highlight
		highlight_exact(&h, &b, offset, got[:])
		testing.expectf(
			t,
			scope_class(got[0]) == scope_class(want[offset]),
			"line %d: %v, a fresh parse says %v",
			line,
			got[0],
			want[offset],
		)
	}

	// The distance to the last caret, once, and a step for each caret
	furthest := lines[len(lines) - 2]
	most := furthest + (len(lines) + 1) * EXACT_STEP
	lexed := h.ts.exact.lexed
	testing.expectf(t, lexed <= most, "%d lines lexed for carets %d lines down", lexed, furthest)
}


// Past EXACT_MAX_BYTES below the first unparsed edit nothing is lexed: the
// tree's highlights stay until the parse lands
@(test)
test_highlight_exact_stops_at_its_cap :: proc(t: ^testing.T) {
	parse_budget_override = 0
	defer parse_budget_override = nil

	b, h := exact_setup(t, 8000)
	defer buffer.buffer_destroy(&b)
	defer highlighter_close(&h)

	offset := buffer.line_start(&b, 7900) + len("v_1000 := \"")
	testing.expect(t, offset > 2 * EXACT_MAX_BYTES, "the file is too short")
	tree, exact: [1]Highlight
	highlight_range(&h, &b, offset, tree[:])
	highlight_exact(&h, &b, offset, exact[:])
	testing.expect_value(t, exact[0], tree[0])
	testing.expect_value(t, h.ts.exact.lexed, 0)
}


// A long Odin file with a raw string and a block comment typed over lines
// near its top, their parse left under way
@(private = "file")
exact_setup :: proc(t: ^testing.T, lines: int) -> (b: buffer.Buffer, h: Highlighter) {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< lines {
		fmt.sbprintf(&sb, "v_%d := \"s // in a string\" // a comment\n", i)
	}
	b = make_buffer(strings.to_string(sb))
	highlighter_open(&h, &b, "a.odin")

	at := buffer.line_start(&b, 3)
	buffer.begin(&b, .Other, 0, {})
	buffer.replace(&b, at, 0, "s := `raw \" /*\nstill raw`\n/* a \"\nb */\n")
	buffer.end(&b, {})
	highlighter_update(&h, &b, buffer.take_changes(&b))
	testing.expect(t, ts_parsing(&h.ts), "no parse under way")
	return
}


// `text` with a "|" put before the first `before`
@(private = "file")
at_marker :: proc(text, before: string) -> string {
	i := strings.index(text, before)
	return strings.concatenate({text[:i], "|", text[i:]}, context.temp_allocator)
}


// What a highlight says about strings and comments: 1 a comment, 2 a string, else 0
@(private = "file")
scope_class :: proc(h: Highlight) -> int {
	#partial switch h {
	case .Comment:         return 1
	case .String, .Escape: return 2
	}
	return 0
}


// Lexer state carries across checkpoints, and edits/undo invalidate correctly
@(test)
test_lexer_checkpoints :: proc(t: ^testing.T) {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 3000 do strings.write_string(&sb, "x := 1 // line\n")

	b := make_buffer(strings.to_string(sb))
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	h.lang = .Odin
	h.backend = .Lexer
	lexer_open(&h.lx, .Odin)
	defer highlighter_close(&h)

	testing.expect_value(t, line_hl(&h, &b, 2500), Highlight.None) // "x"

	// Open a block comment at the top: everything below becomes comment
	buffer.begin(&b, .Other, 0, {})
	buffer.replace(&b, 0, 0, "/*")
	buffer.end(&b, {})
	highlighter_update(&h, &b, buffer.take_changes(&b))
	testing.expect_value(t, line_hl(&h, &b, 2500), Highlight.Comment)

	buffer.undo(&b)
	highlighter_update(&h, &b, buffer.take_changes(&b))
	testing.expect_value(t, line_hl(&h, &b, 2500), Highlight.None)
}


// A line is lexed up to LEX_LINE_MAX: the rest of it, a block comment opening
// there included, is unhighlighted and not known (highlight_covers), whether
// the whole text or a range past the cut is asked for
@(test)
test_lexer_long_line :: proc(t: ^testing.T) {
	// A line of numbers longer than the cap, a block comment opening past it,
	// then a short line
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for strings.builder_len(sb) < LEX_LINE_MAX + 100 do strings.write_string(&sb, "x := 1; ")
	strings.write_string(&sb, "/* open\ny := 2\n")
	text := strings.to_string(sb)

	b := make_buffer(text)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	h.lang = .Odin
	h.backend = .Lexer
	lexer_open(&h.lx, .Odin)
	defer highlighter_close(&h)

	// The whole text at once
	out := make([]Highlight, len(text))
	defer delete(out)
	highlight_range(&h, &b, 0, out)

	testing.expect_value(t, out[5], Highlight.Number) // the first "1"
	cut := LEX_LINE_MAX + 5
	testing.expect_value(t, out[cut], Highlight.None) // a "1" past the cut
	second := strings.index_byte(text, '\n') + 1
	testing.expect_value(t, out[second], Highlight.None) // "y", not a comment

	// A range starting past the cut, inside the long line
	tail: [16]Highlight
	highlight_range(&h, &b, LEX_LINE_MAX + 50, tail[:])
	for x in tail do testing.expect_value(t, x, Highlight.None)

	// Bytes past the cut aren't known
	testing.expect(t, highlight_covers(&h, &b, LEX_LINE_MAX - 1))
	testing.expect(t, !highlight_covers(&h, &b, LEX_LINE_MAX))
	testing.expect(t, highlight_covers(&h, &b, second))
}


// A string or block comment that opens before a long line's cut and closes past
// it is drawn up to the cut, and the lines below start as the long line did,
// whether lexed through checkpoints or from the line itself
@(test)
test_lexer_long_line_straddles :: proc(t: ^testing.T) {
	Case :: struct {
		lang:   Language,
		open:   string,
		close:  string,
		inside: Highlight,
	}
	cases := []Case {
		{.Go, "s := `", "`", .String},
		{.Odin, "x := 1 /* ", " */", .Comment},
	}

	for c in cases {
		// The long line, then more lines than a checkpoint covers
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, c.open)
		for strings.builder_len(sb) < LEX_LINE_MAX + 100 do strings.write_string(&sb, "word ")
		strings.write_string(&sb, c.close)
		strings.write_string(&sb, "\n")
		for _ in 0 ..< 3 * CHECKPOINT_LINES do strings.write_string(&sb, "y := 2\n")
		text := strings.to_string(sb)

		b := make_buffer(text)
		defer buffer.buffer_destroy(&b)

		h: Highlighter
		h.lang = c.lang
		h.backend = .Lexer
		lexer_open(&h.lx, c.lang)
		defer highlighter_close(&h)

		// Inside up to the cut, nothing past it
		out := make([]Highlight, buffer.line_start(&b, 2))
		defer delete(out)
		highlight_range(&h, &b, 0, out)
		testing.expect_value(t, out[LEX_LINE_MAX - 1], c.inside)
		testing.expect_value(t, out[LEX_LINE_MAX + 10], Highlight.None)

		// The next lines start as the long line did
		testing.expect_value(t, out[buffer.line_start(&b, 1)], Highlight.None)
		testing.expect_value(t, line_hl(&h, &b, 1), Highlight.None)
		testing.expect_value(t, line_hl(&h, &b, 2 * CHECKPOINT_LINES + 5), Highlight.None)
		testing.expect_value(t, line_hl(&h, &b, 3 * CHECKPOINT_LINES - 1), Highlight.None)
	}
}


// A long line costs its cut, not its length: highlighting lines below one of
// several megabytes reads only its first LEX_LINE_MAX bytes
@(test)
test_lexer_long_line_read :: proc(t: ^testing.T) {
	LONG :: 4 << 20

	// The long line, then a few short ones
	data := make([]u8, LONG + 64)
	for &c in data do c = 'a'
	copy(data[LONG:], "\nx := 1\ny := 2\nz := 3\n")
	b: buffer.Buffer
	buffer.buffer_init(&b, data)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	h.lang = .Odin
	h.backend = .Lexer
	lexer_open(&h.lx, .Odin)
	defer highlighter_close(&h)

	// Highlight the short lines with a temp allocator that keeps count
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&track)
	temp := context.temp_allocator
	context.temp_allocator = mem.tracking_allocator(&track)

	first := buffer.line_start(&b, 1)
	out: [16]Highlight
	highlight_range(&h, &b, first, out[:])
	context.temp_allocator = temp

	testing.expect_value(t, out[5], Highlight.Number) // "1"
	testing.expect(t, track.peak_memory_allocated < 2 * LEX_WINDOW)
}


// The highlight at the start of a line, once the lexer has caught up with it
@(private = "file")
line_hl :: proc(h: ^Highlighter, b: ^buffer.Buffer, line: int) -> Highlight {
	out: [1]Highlight

	// Pretend the view is there, and give the catch-up enough frames
	highlight_range(h, b, buffer.line_start(b, line), out[:])
	for _ in 0 ..< 100 do highlighter_update(h, b, buffer.take_changes(b))

	highlight_range(h, b, buffer.line_start(b, line), out[:])
	return out[0]
}


PY_SAMPLE :: `# a comment
@dataclass
class Point:
    """Doc string
    spanning lines"""
    def norm(self, k=2):
        return f"{self.x}" + 'y' if True else None  # trailing
`


@(test)
test_lexer_python :: proc(t: ^testing.T) {
	b := make_buffer(PY_SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "point.py")
	defer highlighter_close(&h)
	testing.expect_value(t, h.backend, Backend.Lexer) // no Python grammar yet

	hl := highlight_all(&h, &b)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "a comment"), Highlight.Comment)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "@dataclass"), Highlight.Attribute)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "class Point"), Highlight.Keyword)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "Doc"), Highlight.String)
	// The second line of """
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "spanning"), Highlight.String)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "def"), Highlight.Keyword)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "self"), Highlight.Variable_Builtin)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "2"), Highlight.Number)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "'y'"), Highlight.String)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "True"), Highlight.Constant)
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "trailing"), Highlight.Comment)
	// After the """ closed
	testing.expect_value(t, hl_at(hl, PY_SAMPLE, "return"), Highlight.Keyword)
}


TOML_SAMPLE :: `# settings
[appearance]
theme = "dark" # trailing
font_size = 15
"quoted key".inner = 'C:\path'
date = 1979-05-27T07:32:00-08:00
neg = -inf
redo = [
	"Ctrl+Y",
	{ key = "x" },
]
after = true
text = """
multi \t line
"""
last = 0x1F

[[servers.alpha]]
`


@(test)
test_tree_sitter_toml :: proc(t: ^testing.T) {
	b := make_buffer(TOML_SAMPLE)
	defer buffer.buffer_destroy(&b)

	h: Highlighter
	highlighter_open(&h, &b, "settings.toml")
	defer highlighter_close(&h)
	testing.expect_value(t, h.backend, Backend.Tree_Sitter)

	hl := highlight_all(&h, &b)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "settings"), Highlight.Comment)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "appearance"), Highlight.Type) // table names
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "theme"), Highlight.Property)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "dark"), Highlight.String)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "trailing"), Highlight.Comment)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "15"), Highlight.Number)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, `"quoted key"`), Highlight.String)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "inner"), Highlight.Property)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, `\path`), Highlight.String)
	// Dates are @string.special
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "1979"), Highlight.String)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "-inf"), Highlight.Number)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "Ctrl+Y"), Highlight.String)
	// The key in the inline table
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "key", nth = 1), Highlight.Property)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "after"), Highlight.Property)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "true"), Highlight.Constant)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "multi"), Highlight.String)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "last"), Highlight.Property)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "0x1F"), Highlight.Number)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "[["), Highlight.Punctuation)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "servers"), Highlight.Type)
	testing.expect_value(t, hl_at(hl, TOML_SAMPLE, "alpha"), Highlight.Type)
}
