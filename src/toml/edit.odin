package toml

// Editing a TOML text in place, as Zed and VS Code edit their settings files:
// a key set to a value or removed, and everything else left as written
// (comments, formatting, keys typo doesn't know). Each edit parses the text
// and works from its spans (toml.odin):
//   - a key already there gets the new value in place of its old one;
//   - a new key goes after the last key of its table's section, indented and
//     lined up as that one is, else in a new [table] at the end;
//   - a key inside an inline table has that whole value written again;
//   - removing takes the key's line (its comment with it), or a table's header
//     and keys; a [table] left with nothing under it goes too.
// Comments on lines of their own stay. Nothing is edited inside an array of
// tables, and a text that doesn't parse isn't edited at all

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"


// A key to set, or to remove
Edit :: struct {
	path:  []string, // from the root: its tables', then its own name
	value: string,   // TOML text, as written after "key = "; "" removes the key or table
}

// An edit that couldn't be made: its place in the edits, and why. The line is
// the text's as given; 0 when only an earlier edit of the batch made it fail
Edit_Failure :: struct {
	index: int,
	err:   Error,
}


// Applies edits to a TOML text, in order; the result in `allocator`. An edit
// that can't be made there (a path into an array of tables, or into a value
// that isn't a table) is left out and named in `failures`, the others made.
// When the text doesn't parse nothing is edited (`err`). Messages are in
// `allocator` too. New lines break as the text's do before the edits
edit :: proc(
	text: string,
	edits: []Edit,
	allocator := context.allocator,
) -> (
	out: string,
	failures: []Edit_Failure,
	err: Error,
) {
	doc, parse_err := parse(text, context.temp_allocator)
	destroy(doc, context.temp_allocator)
	if parse_err.line != 0 {
		return "", nil, {parse_err.line, strings.clone(parse_err.msg, allocator)}
	}

	nl := line_break(text)
	failed := make([dynamic]Edit_Failure, allocator)
	current := text
	for e, i in edits {
		next, problem := edit_one(current, e, nl)
		if problem.line == 0 {
			current = next
			continue
		}

		// Said of the text as given: an earlier edit may have moved its lines
		if current != text {
			_, as_given := edit_one(text, e, nl)
			problem = as_given.line != 0 ? as_given : {0, problem.msg}
		}
		append(&failed, Edit_Failure{i, {problem.line, strings.clone(problem.msg, allocator)}})
	}
	return strings.clone(current, allocator), failed[:], {}
}


// The path as a dotted key: each part bare, or quoted when it can't be (temp)
dotted :: proc(path: []string) -> string {
	parts := make([]string, len(path), context.temp_allocator)
	for k, i in path do parts[i] = key(k)
	return strings.join(parts, ".", context.temp_allocator)
}


// One edit (temp), new lines breaking with `nl`: each step parses the text
// again, until the key is set or nothing defines it any more. On an error
// the text is as it was
@(private = "file")
edit_one :: proc(text: string, e: Edit, nl: string) -> (string, Error) {
	if len(e.path) == 0 do return "", {1, "an edit needs a key"}

	// A value's own new lines break as the file's do
	e := e
	if nl == "\r\n" {
		e.value, _ = strings.replace_all(e.value, "\n", "\r\n", context.temp_allocator)
	}

	// Each step takes a line or more, so there are no more steps than lines
	text := text
	steps := strings.count(text, "\n") + 2
	for _ in 0 ..< steps {
		doc, err := parse(text, context.temp_allocator)
		if err.line != 0 do return "", err
		defer destroy(doc, context.temp_allocator)

		// Nothing is edited inside an array of tables
		for s in doc.spans {
			if s.kind == .Array_Table && has_prefix(e.path, s.path) {
				msg := fmt.tprintf("'%s' is an array of tables", dotted(s.path))
				return "", {line_of(text, s.start), msg}
			}
		}

		next: string
		again: bool
		if e.value == "" {
			next, again, err = remove_step(text, doc, e.path, nl)
		} else {
			next, again, err = set_step(text, doc, e, nl)
		}
		if err.line != 0 do return "", err
		if !again do return next, {}

		text = next
	}
	return "", {1, fmt.tprintf("could not edit '%s'", dotted(e.path))}
}


// Sets a key: its value replaced, else written into the inline table holding
// it, else a table where it goes removed (and again), else a new line
@(private = "file")
set_step :: proc(
	text: string,
	doc: ^Document,
	e: Edit,
	nl: string,
) -> (
	out: string,
	again: bool,
	err: Error,
) {
	for s in doc.spans {
		if s.kind == .Pair && slice.equal(s.path, e.path) {
			return splice(text, s.value[0], s.value[1], e.value), false, {}
		}
	}

	for s in doc.spans {
		if s.kind == .Pair && has_prefix(e.path, s.path) {
			out, err = edit_inline(text, s, e)
			return out, false, err
		}
	}

	for s, i in doc.spans {
		if has_prefix(s.path, e.path) {
			return remove_span(text, doc, i, nl), true, {}
		}
	}

	return insert(text, doc, e, nl), false, {}
}


// Removes one thing that defines a key or table: its line, a table's section,
// a key under it, or its place in an inline table. `again` while there may be
// more
@(private = "file")
remove_step :: proc(
	text: string,
	doc: ^Document,
	path: []string,
	nl: string,
) -> (
	out: string,
	again: bool,
	err: Error,
) {
	for s, i in doc.spans {
		if has_prefix(s.path, path) {
			return remove_span(text, doc, i, nl), true, {}
		}
	}

	for s in doc.spans {
		if s.kind == .Pair && has_prefix(path, s.path) {
			out, err = edit_inline(text, s, Edit{path = path})
			return out, false, err
		}
	}
	return text, false, {}
}


// Sets or removes a key inside the inline table that line `s` holds: that
// value is written again with the change (its keys in name order)
@(private = "file")
edit_inline :: proc(text: string, s: Span, e: Edit) -> (string, Error) {
	context.allocator = context.temp_allocator

	// The line's own value, parsed again so it can change
	line_text := fmt.tprintf("v = %s", text[s.value[0]:s.value[1]])
	holder_doc, holder_err := parse(line_text, context.temp_allocator)
	defer destroy(holder_doc, context.temp_allocator)

	// A key under a value that isn't a table can't be set, nor is it there to
	// remove
	removing := e.value == ""
	holder: Value
	if holder_err.line == 0 do holder = holder_doc.root["v"]
	t, is_table := holder.(^Table)
	nothing_there := !is_table && removing
	if nothing_there do return text, {}
	if !is_table {
		return "", {line_of(text, s.start), fmt.tprintf("'%s' is not a table", dotted(s.path))}
	}

	// Down to the key's table, made where missing
	rest := e.path[len(s.path):]
	for k in rest[:len(rest) - 1] {
		inner, found := t[k]
		nothing_to_remove := !found && removing
		if nothing_to_remove do return text, {}
		if !found {
			made := new(Table)
			t[k] = made
			t = made
			continue
		}

		next, next_is_table := inner.(^Table)
		not_there := !next_is_table && removing
		if not_there do return text, {}
		if !next_is_table {
			msg := fmt.tprintf("'%s.%s' is not a table", dotted(s.path), key(k))
			return "", {line_of(text, s.start), msg}
		}
		t = next
	}

	// The change
	name := rest[len(rest) - 1]
	value_doc: ^Document
	defer destroy(value_doc, context.temp_allocator)
	if e.value == "" {
		if name not_in t do return text, {}
		delete_key(t, name)
	} else {
		value_err: Error
		value_doc, value_err = parse(fmt.tprintf("v = %s", e.value), context.temp_allocator)
		if value_err.line != 0 {
			return "", {line_of(text, s.start), fmt.tprintf("invalid value for '%s'", name)}
		}
		t[name] = value_doc.root["v"]
	}

	return splice(text, s.value[0], s.value[1], inline_text(holder)), {}
}


// Writes a new key: into its table's section, else beside the dotted keys
// that make its table, else in a new [table] at the end
@(private = "file")
insert :: proc(text: string, doc: ^Document, e: Edit, nl: string) -> string {
	table := e.path[:len(e.path) - 1]
	name := key(e.path[len(e.path) - 1])

	// After the last key of the table's section
	for s, i in doc.spans {
		if len(table) > 0 && s.kind == .Table && slice.equal(s.path, table) {
			last := last_pair(doc, i)
			if last < 0 {
				return insert_line(text, s.end, pair_line(text, doc, -1, name, e.value), nl)
			}
			line := pair_line(text, doc, last, name, e.value)
			return insert_line(text, doc.spans[last].end, line, nl)
		}
	}

	// Beside the dotted keys that make its table, as one of them (at the top
	// level: after its keys)
	last := -1
	for s, i in doc.spans {
		under := len(s.path) > len(table) && has_prefix(s.path, table)
		if s.kind == .Pair && under && s.table_len <= len(table) {
			last = i
		}
	}
	if last >= 0 {
		s := doc.spans[last]
		line := pair_line(text, doc, last, dotted(e.path[s.table_len:]), e.value)
		return insert_line(text, s.end, line, nl)
	}

	// At the top level with no keys there: before the first table
	if len(table) == 0 {
		at := len(doc.spans) > 0 ? doc.spans[0].line_start : len(text)
		line := fmt.tprintf("%s = %s%s", name, e.value, len(doc.spans) > 0 ? nl : "")
		return insert_line(text, at, line, nl)
	}

	// A new table at the end, after a blank line
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, text)
	if text != "" && !strings.has_suffix(text, "\n") {
		strings.write_string(&sb, nl)
	}
	if text != "" && !blank_before(strings.to_string(sb), len(sb.buf)) {
		strings.write_string(&sb, nl)
	}
	fmt.sbprintf(&sb, "[%s]%s%s = %s%s", dotted(table), nl, name, e.value, nl)
	return strings.to_string(sb)
}


// The key line spans[i] is, or the section of a table spans[i] heads,
// deleted. A table whose last key goes is deleted too, if nothing else is
// under its header
@(private = "file")
remove_span :: proc(text: string, doc: ^Document, i: int, nl: string) -> string {
	s := doc.spans[i]
	if s.kind != .Pair {
		last := last_pair(doc, i)
		end := last >= 0 ? doc.spans[last].end : s.end
		return delete_lines(text, s.line_start, end, nl)
	}

	out := splice(text, s.line_start, s.end, "")

	// Its table's header, if it heads nothing now
	header := -1
	for j := i - 1; j >= 0; j -= 1 {
		if doc.spans[j].kind != .Pair {
			header = j
			break
		}
	}
	if header < 0 || doc.spans[header].kind != .Table {
		return close_gap(out, s.line_start, nl)
	}

	next := len(text)
	for j in i + 1 ..< len(doc.spans) {
		if doc.spans[j].kind != .Pair {
			next = doc.spans[j].line_start
			break
		}
	}
	next -= s.end - s.line_start

	h := doc.spans[header]
	if strings.trim_space(out[h.end:next]) != "" {
		return close_gap(out, s.line_start, nl)
	}
	return delete_lines(out, h.line_start, next, nl)
}


// The last key line of the section spans[i] heads, or -1
@(private = "file")
last_pair :: proc(doc: ^Document, i: int) -> int {
	last := -1
	for j in i + 1 ..< len(doc.spans) {
		if doc.spans[j].kind != .Pair do break
		last = j
	}
	return last
}


// A key's line after the key line spans[prev] (-1: none): indented as that
// one, its '=' lined up with that one's when its section lines them up
@(private = "file")
pair_line :: proc(text: string, doc: ^Document, prev: int, name, value: string) -> string {
	if prev < 0 do return fmt.tprintf("%s = %s", name, value)

	s := doc.spans[prev]
	indent := text[s.line_start:s.start]
	pad := 0
	if lined_up(text, doc, prev) {
		column := s.equals - s.line_start
		pad = column - len(indent) - len(name) - 1
	}

	spaces := strings.repeat(" ", max(pad, 0), context.temp_allocator)
	return fmt.tprintf("%s%s%s = %s", indent, name, spaces, value)
}


// Whether the section of the key line spans[i] lines its '='s up: a key in it
// has more than a space before its '='
@(private = "file")
lined_up :: proc(text: string, doc: ^Document, i: int) -> bool {
	first := i
	for first > 0 && doc.spans[first - 1].kind == .Pair {
		first -= 1
	}

	for j := first; j < len(doc.spans) && doc.spans[j].kind == .Pair; j += 1 {
		s := doc.spans[j]
		before := text[s.start:s.equals]
		if len(before) - len(strings.trim_right(before, " \t")) >= 2 {
			return true
		}
	}
	return false
}


// `line` inserted at `at` (a line's start, or the end of a text not ending
// in a line break), with its line break
@(private = "file")
insert_line :: proc(text: string, at: int, line, nl: string) -> string {
	before := at > 0 && text[at - 1] != '\n' ? nl : ""
	return strings.concatenate({text[:at], before, line, nl, text[at:]}, context.temp_allocator)
}


// Lines from..to (from a line's start to past a line break) deleted, and the
// blank lines that leaves doubled
@(private = "file")
delete_lines :: proc(text: string, from, to: int, nl: string) -> string {
	return close_gap(splice(text, from, to, ""), from, nl)
}


// After lines were deleted at `at`: blank lines there go when a blank line,
// or the text's start, is just before them; at the text's end, the blank
// lines before it go, leaving one line break
@(private = "file")
close_gap :: proc(text: string, at: int, nl: string) -> string {
	out := text
	if at == 0 || blank_before(out, at) {
		for {
			n := blank_line_len(out, at)
			if n == 0 do break
			out = splice(out, at, at + n, "")
		}
	}

	if strings.trim_space(out[at:]) != "" do return out

	kept := strings.trim_right(out[:at], " \t\r\n")
	if kept == "" do return ""
	return strings.concatenate({kept, nl}, context.temp_allocator)
}


// Whether the line before `at` (a line's start) is blank
@(private = "file")
blank_before :: proc(text: string, at: int) -> bool {
	if at == 0 do return false
	if text[at - 1] != '\n' do return false

	end := at - 1
	start := strings.last_index_byte(text[:end], '\n') + 1
	return strings.trim_space(text[start:end]) == ""
}


// The length of the blank line at `at`, its line break included; 0 if it
// isn't blank or has no line break
@(private = "file")
blank_line_len :: proc(text: string, at: int) -> int {
	i := at
	for i < len(text) && (text[i] == ' ' || text[i] == '\t' || text[i] == '\r') {
		i += 1
	}
	if i == len(text) do return 0
	return text[i] == '\n' ? i + 1 - at : 0
}


// A value as inline TOML text (temp): tables' keys in name order
@(private = "file")
inline_text :: proc(v: Value) -> string {
	sb := strings.builder_make(context.temp_allocator)
	write_inline(&sb, v)
	return strings.to_string(sb)
}


@(private = "file")
write_inline :: proc(sb: ^strings.Builder, v: Value) {
	switch x in v {
	case string:
		strings.write_string(sb, quote(x))

	case i64:
		fmt.sbprintf(sb, "%d", x)

	case f64:
		switch {
		case math.is_nan(x):  strings.write_string(sb, "nan")
		case math.is_inf(x):  strings.write_string(sb, x > 0 ? "inf" : "-inf")
		case:                 write_float(sb, x)
		}

	case bool:
		fmt.sbprintf(sb, "%v", x)

	case []Value:
		strings.write_byte(sb, '[')
		for item, i in x {
			if i > 0 do strings.write_string(sb, ", ")
			write_inline(sb, item)
		}
		strings.write_byte(sb, ']')

	case ^Table:
		keys := make([dynamic]string, context.temp_allocator)
		for k in x do append(&keys, k)
		slice.sort(keys[:])

		strings.write_byte(sb, '{')
		for k, i in keys {
			strings.write_string(sb, i > 0 ? ", " : " ")
			fmt.sbprintf(sb, "%s = ", key(k))
			write_inline(sb, x[k])
		}
		strings.write_string(sb, len(keys) > 0 ? " }" : "}")
	}
}


// Whether `prefix` is the start of `path` (or all of it)
@(private = "file")
has_prefix :: proc(path, prefix: []string) -> bool {
	return len(prefix) <= len(path) && slice.equal(path[:len(prefix)], prefix)
}


// text[from:to] replaced with `with` (temp)
@(private = "file")
splice :: proc(text: string, from, to: int, with: string) -> string {
	return strings.concatenate({text[:from], with, text[to:]}, context.temp_allocator)
}


// The line break a text uses
@(private = "file")
line_break :: proc(text: string) -> string {
	return strings.contains(text, "\r\n") ? "\r\n" : "\n"
}


// The line number of a byte offset, from 1
@(private = "file")
line_of :: proc(text: string, pos: int) -> int {
	return strings.count(text[:pos], "\n") + 1
}
