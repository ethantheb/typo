package syntax

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:sync"
import "core:text/regex"
import "core:thread"
import "core:time"

import "../buffer"
import "../uitime"

// Tree-sitter backend. The parser reads straight from the piece tree through
// TSInput (no contiguous copy of the document), re-parses incrementally after
// each batch of edits, and highlight queries run only over the visible range.
//
// As Zed does, a re-parse runs on a thread of its own, from a snapshot of the
// text and a copy of the edited tree, and the UI thread waits for it at most
// SYNC_PARSE_BUDGET: most are done by then and show in the same frame. A slower
// one (an opened block comment or string near the top of a large file) lands
// in a later frame; meanwhile highlighting uses the edited old tree (its nodes
// moved by the edits). The new tree takes the edits made since it began, and
// the loop is woken to show it. (Waiting bounds the UI thread's time where a
// parse's own deadline can't: tree-sitter checks it only between operations,
// never while lexing one long token)
//
// What typing decides by (is the caret in a string or a comment?) mustn't come
// from an old tree: ts_highlight_exact lexes the text the tree is behind on,
// from a line the tree still has right, instead of waiting for the parse. The
// lexer's states are kept while the text and the tree stay as they are
// (Exact_Lex), so the carets of one keystroke, asked about in order, lex the
// text between them once


TS_State :: struct {
	parser: ^TSParser, // the job's while one runs
	tree:   ^TSTree,
	cursor: ^TSQueryCursor,
	query:  ^Lang_Query,

	job:    ^Parse_Job,           // a parse under way on another thread, or nil
	since:  [dynamic]TSInputEdit, // edits made after the job's snapshot
	// The tree may be wrong from this byte on (edits it hasn't been parsed
	// for); max(int) when it is a parse of the text
	dirty:  int,
	exact:  Exact_Lex, // what ts_highlight_exact lexed past `dirty`
}

// The lexer's states over the text the tree is behind on, for one version of
// the text and one tree
@(private)
Exact_Lex :: struct {
	valid:   bool,
	version: u64,                // the buffer's
	from:    int,                // the line lexing starts at (clean_line_before)
	from_at: int,                // where that line starts
	states:  [dynamic]Lex_State, // [k]: the state where line from + k * EXACT_STEP starts
	lexed:   int,                // lines lexed, in all (the tests read it)
}

// Lines between the lexer states ts_highlight_exact keeps
@(private)
EXACT_STEP :: 64

// Bytes past the line it starts at ts_highlight_exact lexes to, at most, so a
// keystroke at carets far apart in a large file costs a frame a millisecond or
// so: past them the tree's highlights stay, as they do past a long line's cut,
// until the parse lands
@(private)
EXACT_MAX_BYTES :: 128 << 10

// A parse on another thread. Its fields are the job's until `done`
@(private = "file")
Parse_Job :: struct {
	text:   buffer.Snapshot,
	old:    ^TSTree,   // a copy of the edited tree, to parse incrementally from
	parser: ^TSParser, // the highlighter's
	tree:   ^TSTree,   // the result; nil if cancelled or failed
	done:   bool,      // atomic
	cancel: bool,      // atomic: the parse stops early
	thread: ^thread.Thread,
}

// How long the UI thread waits for a re-parse before going on without it
SYNC_PARSE_BUDGET :: 1 * time.Millisecond

// A budget in place of SYNC_PARSE_BUDGET on this thread (a test sets 0 to send
// every parse to another thread)
@(thread_local)
parse_budget_override: Maybe(time.Duration)

// Called (from the parse's thread) when a parse on another thread lands, so an
// idle main loop runs a frame to take it
wake: proc "contextless" (userdata: rawptr)

// The highlighter's share of the UI thread: re-parsing and highlighting
@(thread_local)
ui_share: uitime.Share

// A compiled highlights query plus everything needed to evaluate it. Shared by
// all files of a language and kept for the lifetime of the program
Lang_Query :: struct {
	query:      ^TSQuery,
	capture_hl: []Maybe(Highlight), // by capture id; nil = paints nothing
	predicates: [][]Predicate,      // by pattern index
	capture:    regex.Capture,      // scratch for regex matching
}

Predicate :: struct {
	kind:    enum {
		Eq,
		Not_Eq,
		Any_Of,
		Match,
		Not_Match,
		Not_Has_Parent,
	},
	capture: u32,
	strings: []string,   // literal operands (owned by the query's string table)
	other:   Maybe(u32), // second capture operand for #eq?
	re:      regex.Regular_Expression,
}

ODIN_HIGHLIGHTS :: #load("../../vendor/tree-sitter-odin/queries/highlights.scm", string)
TOML_HIGHLIGHTS :: #load("../../vendor/tree-sitter-toml/queries/highlights.scm", string)

// Files open (ts_open) on the loader threads too: the cache is filled under a lock
@(private = "file")
queries: [Language]^Lang_Query

@(private = "file")
queries_mutex: sync.Mutex


@(private = "file")
ts_language :: proc(lang: Language) -> (^TSLanguage, string) {
	#partial switch lang {
	case .Odin:
		return tree_sitter_odin(), ODIN_HIGHLIGHTS
	case .Toml:
		return tree_sitter_toml(), TOML_HIGHLIGHTS
	}
	return nil, ""
}


// Opens the parser and parses the buffer. May run on any thread; the state is
// then used on one thread at a time
ts_open :: proc(s: ^TS_State, b: ^buffer.Buffer, lang: Language) -> bool {
	language, source := ts_language(lang)
	if language == nil do return false

	// The language's query, loaded once
	s.query = language_query(lang, language, source) or_return

	// The parser, and the first parse
	s.parser = ts_parser_new()
	if !ts_parser_set_language(s.parser, language) {
		ts_parser_delete(s.parser)
		s^ = {}
		return false
	}
	s.cursor = ts_query_cursor_new()
	s.tree = ts_parser_parse(s.parser, nil, buffer_input(b))
	s.dirty = max(int)

	return s.tree != nil
}


ts_close :: proc(s: ^TS_State) {
	// A parse under way stops at its next progress check
	if j := s.job; j != nil {
		sync.atomic_store(&j.cancel, true)
		job_finish(j)
	}
	delete(s.since)
	delete(s.exact.states)

	if s.tree != nil do delete_trees_later({s.tree, nil, nil})
	if s.cursor != nil do ts_query_cursor_delete(s.cursor)
	if s.parser != nil do ts_parser_delete(s.parser)
	s^ = {}
}


// Applies the buffer's edits to the tree and re-parses (on another thread,
// waiting for it a moment). Also takes a parse that landed
ts_update :: proc(s: ^TS_State, b: ^buffer.Buffer, changes: []buffer.Change) {
	uitime.timed(&ui_share)
	if len(changes) > 0 do s.exact.valid = false

	for c in changes {
		edit := TSInputEdit {
			start_byte    = u32(c.offset),
			old_end_byte  = u32(c.offset + c.old_len),
			new_end_byte  = u32(c.offset + c.new_len),
			start_point   = to_point(c.start),
			old_end_point = to_point(c.old_end),
			new_end_point = to_point(c.new_end),
		}
		ts_tree_edit(s.tree, &edit)
		if s.job != nil do append(&s.since, edit)
		s.dirty = min(s.dirty, c.offset)
	}

	// A parse that landed takes the edits made since it began, and needs a
	// re-parse if there were any
	edited := len(changes) > 0
	if j := s.job; j != nil && sync.atomic_load(&j.done) {
		edited = take_job(s) || edited
	}
	if edited && s.job == nil {
		reparse(s, b)
	}
}


// Whether a parse is under way on another thread
ts_parsing :: proc(s: ^TS_State) -> bool {
	return s.job != nil
}


// Re-parses the edited tree (incrementally) on another thread, from a snapshot,
// and waits for it at most the budget: done by then, its tree is taken now
@(private = "file")
reparse :: proc(s: ^TS_State, b: ^buffer.Buffer) {
	j := new(Parse_Job)
	j.text = buffer.snapshot(b)
	j.old = ts_tree_copy(s.tree)
	j.parser = s.parser
	j.thread = thread.create_and_start_with_poly_data(j, parse_job_proc)
	s.job = j

	// Polled, not a timed wait: those round up to the system's timer tick (about
	// 16 ms on Windows). No edits can come meanwhile, so the tree taken is up
	// to date
	budget := parse_budget_override.? or_else SYNC_PARSE_BUDGET
	start := time.tick_now()
	for !sync.atomic_load(&j.done) {
		if time.tick_since(start) >= budget do return
		thread.yield()
	}
	_ = take_job(s)
}


// Takes a parse that landed: its tree, with the edits since applied, replaces
// the tree. Returns whether the tree must be parsed again (edits since, or the
// parse failed)
@(private = "file")
take_job :: proc(s: ^TS_State) -> (stale: bool) {
	j := s.job
	s.job = nil
	tree := j.tree
	j.tree = nil

	// Failed: the edited tree stays, every edit already applied to it
	if tree == nil {
		job_finish(j)
		clear(&s.since)
		return true
	}

	// The parse is of the text as the job began; the edits since are ahead of it
	s.dirty = max(int)
	s.exact.valid = false
	for &edit in s.since {
		ts_tree_edit(tree, &edit)
		s.dirty = min(s.dirty, int(edit.start_byte))
	}
	stale = len(s.since) > 0
	clear(&s.since)

	old := s.tree
	s.tree = tree
	job_finish(j, also = old)
	return stale
}


// Waits for the job's thread and frees what it holds, and `also`
@(private = "file")
job_finish :: proc(j: ^Parse_Job, also: ^TSTree = nil) {
	thread.join(j.thread)
	thread.destroy(j.thread)

	delete_trees_later({j.old, j.tree, also})
	buffer.snapshot_release(&j.text)
	free(j)
}


// Trees to free on another thread (nil ones are skipped)
@(private = "file")
Old_Trees :: [3]^TSTree


// Frees trees on another thread: one the new tree shares little with (after an
// opened comment) holds a node for most of the file, and freeing them takes a
// while. Trees share nodes through atomic reference counts, so any thread may
// let go of one
@(private = "file")
delete_trees_later :: proc(trees: Old_Trees) {
	// From the heap, not the caller's allocator: the thread may outlive a test
	context.allocator = runtime.heap_allocator()
	thread.create_and_start_with_poly_data(trees, delete_trees, self_cleanup = true)
}


@(private = "file")
delete_trees :: proc(trees: Old_Trees) {
	for tree in trees {
		if tree != nil do ts_tree_delete(tree)
	}
}


// The job's thread: parses the snapshot with the highlighter's parser (only
// one job runs at a time, and nothing else uses the parser meanwhile)
@(private = "file")
parse_job_proc :: proc(j: ^Parse_Job) {
	input := TSInput{payload = &j.text, read = read_snapshot_chunk, encoding = .UTF8}
	options := TSParseOptions{payload = j, progress_callback = job_cancelled}
	j.tree = ts_parser_parse_with_options(j.parser, j.old, input, options)

	sync.atomic_store(&j.done, true)
	if wake != nil do wake(nil)
}


@(private = "file")
job_cancelled :: proc "c" (state: ^TSParseState) -> bool {
	j := (^Parse_Job)(state.payload)
	return sync.atomic_load(&j.cancel)
}


// TSInput's read for a snapshot: the span holding byte_index
@(private = "file")
read_snapshot_chunk :: proc "c" (
	payload: rawptr,
	byte_index: u32,
	position: TSPoint,
	bytes_read: ^u32,
) -> [^]u8 {
	context = runtime.default_context()
	chunk := buffer.snapshot_chunk_at((^buffer.Snapshot)(payload), int(byte_index))
	bytes_read^ = u32(len(chunk))
	return raw_data(chunk)
}


@(private = "file")
to_point :: proc(p: buffer.Point) -> TSPoint {
	return {u32(p.row), u32(p.col)}
}


ts_highlight :: proc(s: ^TS_State, b: ^buffer.Buffer, start: int, out: []Highlight) {
	q := s.query
	end := start + len(out)
	ts_query_cursor_set_byte_range(s.cursor, u32(start), u32(end))
	ts_query_cursor_exec(s.cursor, q.query, ts_tree_root_node(s.tree))

	// Captures arrive ordered by node start, and by pattern order for the same
	// node; painting in that order makes later, more specific patterns win
	match: TSQueryMatch
	ci: u32
	checked_match := max(u32)
	match_ok := false
	for ts_query_cursor_next_capture(s.cursor, &match, &ci) {
		if match.id != checked_match {
			checked_match = match.id
			match_ok = predicates_pass(q, b, match)
		}
		if !match_ok do continue

		cap := match.captures[ci]
		hl, paints := q.capture_hl[cap.index].?
		if !paints do continue

		lo := max(int(ts_node_start_byte(cap.node)), start)
		hi := min(int(ts_node_end_byte(cap.node)), end)
		for i in lo ..< hi do out[i - start] = hl
	}
}


// Fills out (all None) as ts_highlight does, right about comments and strings
// while the tree is behind the text: from the first edit it hasn't been parsed
// for, the text is lexed with `rules`, from a line the tree puts outside any
// comment or string, on from the nearest lexer state kept (Exact_Lex). Past a
// long line's cut, where the lexer stops, and past EXACT_MAX_BYTES, the tree's
// highlights stay
ts_highlight_exact :: proc(
	s: ^TS_State,
	b: ^buffer.Buffer,
	rules: ^Lang_Rules,
	start: int,
	out: []Highlight,
) {
	end := start + len(out)
	if s.dirty >= end || past_cut(b, start, end) {
		ts_highlight(s, b, start, out)
		return
	}

	// The lexer's states from the clean line, kept for this text and tree
	x := &s.exact
	if !x.valid || x.version != b.version {
		clear(&x.states)
		append(&x.states, Lex_State{})
		x.from = clean_line_before(s, b, min(s.dirty, buffer.length(b)))
		x.from_at = buffer.line_start(b, x.from)
		x.version = b.version
		x.valid = true
	}
	if start - x.from_at > EXACT_MAX_BYTES {
		ts_highlight(s, b, start, out)
		return
	}

	// The tree's highlights, where some of them stay: above that line, and past
	// a line's cut, which the range reaches only if its first line's is in it
	first_line := buffer.offset_to_line(b, start)
	lexed_whole := start >= x.from_at && end - buffer.line_start(b, first_line) <= LEX_LINE_MAX
	if !lexed_whole do ts_highlight(s, b, start, out)

	// The state kept at or above the range's first line
	k := max(first_line - x.from, 0) / EXACT_STEP
	state := exact_state(x, rules, b, k)
	line := x.from + k * EXACT_STEP

	// What the lexer redoes: from that line's start (or `start`) on
	lo := max(start, buffer.line_start(b, line))
	redone := out[lo - start:]
	tree := lexed_whole ? nil : slice.clone(redone, context.temp_allocator)
	for &h in redone do h = .None

	last := buffer.offset_to_line(b, end - 1)
	lex_lines(rules, state, b, line, last + 1, start, out)
	x.lexed += last + 1 - line
	if !lexed_whole do keep_past_cut(b, lo, redone, tree)
}


// The lexer's state where line from + k * EXACT_STEP starts: kept, or lexed on
// from the furthest state kept
@(private = "file")
exact_state :: proc(x: ^Exact_Lex, rules: ^Lang_Rules, b: ^buffer.Buffer, k: int) -> Lex_State {
	for len(x.states) <= k {
		j := len(x.states) - 1
		first := x.from + j * EXACT_STEP
		state := lex_lines(rules, x.states[j], b, first, first + EXACT_STEP, 0, nil)
		append(&x.states, state)
		x.lexed += EXACT_STEP
	}
	return x.states[k]
}


// The line holding `offset`, or the nearest above it, that starts outside any
// comment or string by the tree, which is right about the text before `offset`
@(private = "file")
clean_line_before :: proc(s: ^TS_State, b: ^buffer.Buffer, offset: int) -> int {
	line := buffer.offset_to_line(b, offset)
	for line > 0 {
		// The line break before it
		at := buffer.line_start(b, line) - 1
		hl: [1]Highlight
		ts_highlight(s, b, at, hl[:])
		if hl[0] != .Comment && hl[0] != .String && hl[0] != .Escape {
			break
		}

		// Inside a comment or string: on to the line where it starts
		root := ts_tree_root_node(s.tree)
		node := ts_node_descendant_for_byte_range(root, u32(at), u32(at + 1))
		token := min(int(ts_node_start_byte(node)), at)
		line = min(buffer.offset_to_line(b, token), line - 1)
	}
	return line
}


// Puts back the tree's highlights (`tree`, for the bytes from `lo`) past each
// line's cut in `out`, which the lexer left None
@(private = "file")
keep_past_cut :: proc(b: ^buffer.Buffer, lo: int, out, tree: []Highlight) {
	end := lo + len(out)
	n := buffer.line_count(b)
	for line := buffer.offset_to_line(b, lo); line < n; line += 1 {
		line_lo := buffer.line_start(b, line)
		if line_lo >= end do break

		line_hi := line + 1 < n ? buffer.line_start(b, line + 1) : buffer.length(b)
		cut := line_lo + LEX_LINE_MAX
		for i in max(cut, lo) ..< min(line_hi, end) {
			out[i - lo] = tree[i - lo]
		}
	}
}


@(private = "file")
buffer_input :: proc(b: ^buffer.Buffer) -> TSInput {
	return {payload = b, read = read_chunk, encoding = .UTF8}
}


// TSInput's read: the piece holding byte_index, straight from the piece tree
@(private = "file")
read_chunk :: proc "c" (
	payload: rawptr,
	byte_index: u32,
	position: TSPoint,
	bytes_read: ^u32,
) -> [^]u8 {
	context = runtime.default_context()
	chunk := buffer.chunk_at((^buffer.Buffer)(payload), int(byte_index))
	bytes_read^ = u32(len(chunk))
	return raw_data(chunk)
}


// --- Query loading -----------------------------------------------------------------

// The language's highlights query, compiled the first time it is asked for
@(private = "file")
language_query :: proc(
	lang: Language,
	language: ^TSLanguage,
	source: string,
) -> (
	q: ^Lang_Query,
	ok: bool,
) {
	sync.guard(&queries_mutex)

	if queries[lang] == nil {
		queries[lang] = load_query(language, source) or_return
	}
	return queries[lang], true
}


@(private = "file")
load_query :: proc(language: ^TSLanguage, source: string) -> (q: ^Lang_Query, ok: bool) {
	// Queries are cached for the life of the program: allocate them outside
	// whatever (possibly tracking) allocator the caller uses
	context.allocator = runtime.heap_allocator()

	// Compile it
	err_offset: u32
	err_type: TSQueryError
	query := ts_query_new(language, raw_data(source), u32(len(source)), &err_offset, &err_type)
	if query == nil {
		fmt.eprintfln("tree-sitter query error %v at byte %d", err_type, err_offset)
		return nil, false
	}

	q = new(Lang_Query)
	q.query = query
	q.capture = regex.preallocate_capture()

	// What each capture paints
	q.capture_hl = make([]Maybe(Highlight), ts_query_capture_count(query))
	for &hl, id in q.capture_hl {
		h, paints := highlight_for_capture(capture_name(query, u32(id)))
		if paints do hl = h
	}

	// Each pattern's predicates
	q.predicates = make([][]Predicate, ts_query_pattern_count(query))
	for &preds, pattern in q.predicates {
		preds = parse_predicates(query, u32(pattern))
	}

	return q, true
}


@(private = "file")
capture_name :: proc(query: ^TSQuery, id: u32) -> string {
	n: u32
	p := ts_query_capture_name_for_id(query, id, &n)
	return string(p[:n])
}


@(private = "file")
string_value :: proc(query: ^TSQuery, id: u32) -> string {
	n: u32
	p := ts_query_string_value_for_id(query, id, &n)
	return string(p[:n])
}


// Predicates arrive as flat step lists: name, operands..., Done. We keep the
// ones we understand; unknown ones (#set!, directives) are ignored, which
// means "pass"
@(private = "file")
parse_predicates :: proc(query: ^TSQuery, pattern: u32) -> []Predicate {
	count: u32
	steps := ts_query_predicates_for_pattern(query, pattern, &count)
	out := make([dynamic]Predicate)
	i: u32 = 0
	for i < count {
		// The next group of steps
		j := i
		for j < count && steps[j].type != .Done {
			j += 1
		}
		group := steps[i:j]
		i = j + 1
		if len(group) < 2 || group[0].type != .String || group[1].type != .Capture {
			continue
		}

		// Its name; the Lua patterns used with lua-match? are also valid regexes
		p := Predicate{capture = group[1].value_id}
		switch string_value(query, group[0].value_id) {
		case "eq?":                  p.kind = .Eq
		case "not-eq?":              p.kind = .Not_Eq
		case "any-of?":              p.kind = .Any_Of
		case "match?", "lua-match?": p.kind = .Match
		case "not-match?":           p.kind = .Not_Match
		case "not-has-parent?":      p.kind = .Not_Has_Parent
		case:                        continue
		}

		// Its operands
		args := make([dynamic]string)
		for step in group[2:] {
			if step.type == .Capture {
				p.other = step.value_id
			} else {
				append(&args, string_value(query, step.value_id))
			}
		}
		p.strings = args[:]

		// A pattern to match is compiled once
		if p.kind == .Match || p.kind == .Not_Match {
			if len(p.strings) == 0 do continue

			re, err := regex.create(p.strings[0], {.No_Capture})
			if err != nil {
				fmt.eprintfln("tree-sitter query: bad regex %q: %v", p.strings[0], err)
				continue
			}
			p.re = re
		}

		append(&out, p)
	}

	return out[:]
}


// --- Predicate evaluation ----------------------------------------------------------

@(private = "file")
predicates_pass :: proc(q: ^Lang_Query, b: ^buffer.Buffer, match: TSQueryMatch) -> bool {
	for p in q.predicates[match.pattern_index] {
		node, found := capture_node(match, p.capture)
		if !found do continue

		ok: bool
		switch p.kind {
		case .Eq, .Not_Eq:
			text := node_text(b, node)
			equal: bool
			if other, is_capture := p.other.?; is_capture {
				other_node, _ := capture_node(match, other)
				equal = text == node_text(b, other_node)
			} else {
				equal = len(p.strings) > 0 && text == p.strings[0]
			}
			ok = equal == (p.kind == .Eq)

		case .Any_Of:
			text := node_text(b, node)
			for s in p.strings {
				if s == text do ok = true
			}

		case .Match, .Not_Match:
			text := node_text(b, node)
			_, matched := regex.match_with_preallocated_capture(p.re, text, &q.capture)
			ok = matched == (p.kind == .Match)

		case .Not_Has_Parent:
			ok = true
			parent := ts_node_parent(node)
			if !ts_node_is_null(parent) {
				type := string(ts_node_type(parent))
				for s in p.strings {
					if s == type do ok = false
				}
			}
		}

		if !ok do return false
	}

	return true
}


@(private = "file")
capture_node :: proc(match: TSQueryMatch, capture: u32) -> (TSNode, bool) {
	for i in 0 ..< match.capture_count {
		if match.captures[i].index == capture do return match.captures[i].node, true
	}
	return {}, false
}


// Text of a node, for predicates. Capped: predicates compare short identifiers
@(private = "file")
node_text :: proc(b: ^buffer.Buffer, node: TSNode) -> string {
	lo := int(ts_node_start_byte(node))
	hi := min(int(ts_node_end_byte(node)), lo + 256)
	return string(buffer.read_alloc(b, lo, hi))
}
