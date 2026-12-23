package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "buffer"
import "git"

// Hunks reverted (in an open editor from the diff view or a change mark, and
// in a file not open), staged (from the diff view or a change mark) and
// unstaged keep every line ending: in files with LF, CRLF or both, with a last
// line break or without, the hunk at the start, in the middle or at the end,
// lines changed, added or removed, and texts at the edges (an empty file, a
// whole file's hunk, CR alone). Each case is a file of one repository, and
// git, which counts line endings (autocrlf is off), then sees exactly the
// change asked for. A side whose line endings differ from the other's (a file
// converted in the work tree) keeps its own. The diff loader isn't started, so
// loads run at once; the Git worker is


@(private = "file")
Case_Endings :: enum {
	LF,
	CRLF,
	Mixed_CRLF_First, // CRLF, LF, CRLF, ...
	Mixed_LF_First,   // LF, CRLF, LF, ...
}

@(private = "file")
Case_At :: enum {
	Start,
	Middle,
	End,
}

@(private = "file")
Case_Change :: enum {
	Changed,
	Added,
	Removed,
}

// A line of a case's text and its line break ("" for a last one without)
@(private = "file")
Case_Line :: struct {
	text: string,
	end:  string,
}

// A file with one hunk: `base` committed, `changed` the hunk applied
@(private = "file")
Endings_Case :: struct {
	name:    string,
	base:    string,
	changed: string,
}


// Every case: each kind of line ending (one, or both mixed), with a last line
// break or without, each place and change (temp)
@(private = "file")
endings_cases :: proc() -> []Endings_Case {
	cases := make([dynamic]Endings_Case, context.temp_allocator)
	for endings in Case_Endings {
		for final in ([]bool{false, true}) {
			for at in Case_At {
				for change in Case_Change {
					base := case_lines(endings, final)
					changed := changed_lines(base, endings, final, at, change)
					last := final ? "nl" : "open"
					c := Endings_Case {
						name    = fmt.tprintf("%v-%s-%v-%v.txt", endings, last, at, change),
						base    = joined(base[:]),
						changed = joined(changed[:]),
					}
					append(&cases, c)
				}
			}
		}
	}
	append(&cases, ..EDGE_CASES)
	return cases[:]
}


// Texts at the edges: an empty file, a hunk of the whole file, a file of line
// breaks alone, CR alone (no line break to git or typo) and a last line ending
// in a lone CR
@(private = "file")
EDGE_CASES := []Endings_Case {
	{"edge-from-empty.txt", "", "one\r\ntwo\r\n"},
	{"edge-to-empty.txt", "one\r\ntwo\r\n", ""},
	{"edge-whole-file.txt", "one\r\ntwo\r\nthree", "ONE\r\nTWO\r\nTHREE"},
	{"edge-only-crlf.txt", "\r\n", "\r\nadded\r\n"},
	{"edge-only-crlf-changed.txt", "\r\n\r\n", "\r\nchanged\r\n"},
	{"edge-cr-only.txt", "one\rtwo\rthree\r", "one\rTWO\rthree\r"},
	{"edge-lone-cr-last.txt", "one\r\ntwo\r", "one\r\nTWO\r"},
	{"edge-lone-cr-before.txt", "one\r\ntwo\r", "ONE\r\ntwo\r"},
}


// Five lines with these line endings, the last with one or not (temp)
@(private = "file")
case_lines :: proc(endings: Case_Endings, final: bool) -> [dynamic]Case_Line {
	words := []string{"one", "two", "three", "four", "five"}
	lines := make([dynamic]Case_Line, context.temp_allocator)
	for word, i in words {
		end := line_break(endings, i)
		if i == len(words) - 1 && !final {
			end = ""
		}
		append(&lines, Case_Line{word, end})
	}
	return lines
}


// The line break after line i
@(private = "file")
line_break :: proc(endings: Case_Endings, i: int) -> string {
	switch endings {
	case .LF:               return "\n"
	case .CRLF:             return "\r\n"
	case .Mixed_CRLF_First: return i % 2 == 0 ? "\r\n" : "\n"
	case .Mixed_LF_First:   return i % 2 == 0 ? "\n" : "\r\n"
	}
	return "\n"
}


// The lines with one hunk: a line changed, added (with the line break Enter
// types there, the text's first) or removed (temp)
@(private = "file")
changed_lines :: proc(
	base: [dynamic]Case_Line,
	endings: Case_Endings,
	final: bool,
	at: Case_At,
	change: Case_Change,
) -> [dynamic]Case_Line {
	lines := make([dynamic]Case_Line, context.temp_allocator)
	append(&lines, ..base[:])
	last := len(lines) - 1
	typed := line_break(endings, 0)

	switch change {
	case .Changed:
		i := at == .Start ? 0 : at == .Middle ? 2 : last
		lines[i].text = "CHANGED"

	case .Added:
		switch at {
		case .Start:  inject_at(&lines, 0, Case_Line{"added", typed})
		case .Middle: inject_at(&lines, 2, Case_Line{"added", typed})
		case .End:
			if final {
				append(&lines, Case_Line{"added", typed})
			} else {
				lines[last].end = typed
				append(&lines, Case_Line{"added", ""})
			}
		}

	case .Removed:
		switch at {
		case .Start:  ordered_remove(&lines, 0)
		case .Middle: ordered_remove(&lines, 2)
		case .End:
			ordered_remove(&lines, last)
			if !final do lines[last - 1].end = ""
		}
	}
	return lines
}


// The text of lines; with `every`, each line break is that one (temp)
@(private = "file")
joined :: proc(lines: []Case_Line, every := "") -> string {
	sb := strings.builder_make(context.temp_allocator)
	for line in lines {
		strings.write_string(&sb, line.text)
		end := line.end
		if every != "" && end != "" {
			end = every
		}
		strings.write_string(&sb, end)
	}
	return strings.to_string(sb)
}


// A repository with each case's base committed, or "" without git
@(private = "file")
cases_repo :: proc(t: ^testing.T, tag: string, cases: []Endings_Case) -> string {
	dir := repo_init(t, tag)
	if dir == "" do return ""

	for c in cases do write_in(dir, c.name, c.base)
	run_git(t, dir, "add", "-A")
	run_git(t, dir, "commit", "-q", "-m", "bases")
	return dir
}


// A loaded diff pane on a case's file, which must have the case's one hunk
@(private = "file")
case_diff :: proc(t: ^testing.T, pane: ^Pane, c: Endings_Case, area: git.Area) -> ^Diff_View {
	dv := new(Diff_View)
	diff_view_open(dv, git_full_path(c.name), area)
	pane^ = {id = 900, content = dv}
	append(&g.panes.open, pane)

	// Loaded, then again with the text of its editor on the right
	diff_views_frame()
	diff_views_frame()

	ready := dv.status == .Ready && len(dv.rows.hunks) == 1
	testing.expectf(t, ready, "%s: %v, %d hunks", c.name, dv.status, len(dv.rows.hunks))
	return ready ? dv : nil
}


@(private = "file")
press_case_hunk :: proc(dv: ^Diff_View, kind: type_of(Hunk_Action{}.kind)) {
	dv.clicked = Hunk_Action{kind, 0}
	diff_views_frame()
}


// An editor pane on a case's file showing `text`, with its change marks
// loaded, which must be the case's one change
@(private = "file")
case_editor :: proc(t: ^testing.T, pane: ^Pane, c: Endings_Case, text: string) -> ^Editor {
	e := open_repo_editor(pane, git_full_path(c.name), text)
	git_marks_frame()

	ready := e.changes.known && len(e.changes.hunks) == 1
	testing.expectf(t, ready, "%s: %d marks", c.name, len(e.changes.hunks))
	return ready ? e : nil
}


// Waits for the Git worker to finish every request
@(private = "file")
settle_all :: proc() {
	start := time.tick_now()
	for git_busy() && time.tick_since(start) < 60 * time.Second {
		git_settle()
	}
	git_settle()
}


// Expects each file's staged text to be the one wanted, byte for byte
@(private = "file")
expect_staged :: proc(t: ^testing.T, dir: string, names, want: []string) {
	git.library_init()
	defer git.library_shutdown()
	r: git.Repo
	found, problem := git.repo_open(&r, dir)
	defer git.repo_close(&r)
	testing.expectf(t, found, "the repository opens: %s", problem)

	for name, i in names {
		text, _, _, _ := git.read_version(&r, name, .Index, context.temp_allocator)
		testing.expectf(t, string(text) == want[i], "%s: staged %q", name, string(text))
	}
}


// The cases' file names, base texts and changed texts (temp)
@(private = "file")
case_texts :: proc(cases: []Endings_Case) -> (names, bases, changed: []string) {
	names = make([]string, len(cases), context.temp_allocator)
	bases = make([]string, len(cases), context.temp_allocator)
	changed = make([]string, len(cases), context.temp_allocator)
	for c, i in cases {
		names[i], bases[i], changed[i] = c.name, c.base, c.changed
	}
	return
}


// --- Each operation, every case ----------------------------------------------------

@(test)
test_hunk_endings_revert_in_an_editor :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := endings_cases()
	dir := cases_repo(t, "endings-revert-editor", cases)
	if dir == "" do return
	defer os.remove_all(dir)
	open_repo(t, dir)
	defer close_repo_panes()

	// From the diff view, then from the change mark; saved as reverted
	for c in cases {
		for from_mark in ([]bool{false, true}) {
			defer close_test_panes()
			editor_pane, diff_pane: Pane
			e := case_editor(t, &editor_pane, c, c.changed)
			if e == nil do continue

			if from_mark {
				git_change_revert(e, {0, e.changes.generation})
			} else {
				dv := case_diff(t, &diff_pane, c, .Changes)
				if dv == nil do continue
				press_case_hunk(dv, .Revert)
			}

			text := buffer.text(e.buf)
			testing.expectf(t, text == c.base, "%s (mark %v): %q", c.name, from_mark, text)
			write_in(dir, c.name, text)
		}
	}
	testing.expect_value(t, run_git(t, dir, "diff", "--name-only"), "")
}


@(test)
test_hunk_endings_revert_on_disk :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := endings_cases()
	dir := cases_repo(t, "endings-revert-disk", cases)
	if dir == "" do return
	defer os.remove_all(dir)
	for c in cases do write_in(dir, c.name, c.changed)
	open_repo(t, dir)
	defer close_repo_panes()

	for c in cases {
		defer close_test_panes()
		pane: Pane
		dv := case_diff(t, &pane, c, .Changes)
		if dv == nil do continue

		press_case_hunk(dv, .Revert)
		text := read_in(dir, c.name)
		testing.expectf(t, text == c.base, "%s: %q", c.name, text)
	}
	testing.expect_value(t, run_git(t, dir, "diff", "--name-only"), "")
}


@(test)
test_hunk_endings_stage :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := endings_cases()
	dir := cases_repo(t, "endings-stage", cases)
	if dir == "" do return
	defer os.remove_all(dir)
	for c in cases do write_in(dir, c.name, c.changed)
	open_repo(t, dir)
	defer close_repo_panes()

	// Half from the diff view, half from the change mark
	for c, i in cases {
		defer close_test_panes()
		pane: Pane
		if i % 2 == 0 {
			dv := case_diff(t, &pane, c, .Changes)
			if dv != nil do press_case_hunk(dv, .Stage)
		} else {
			e := case_editor(t, &pane, c, c.changed)
			if e != nil do git_change_stage(e, {0, e.changes.generation})
		}
	}
	settle_all()

	names, _, changed := case_texts(cases)
	expect_staged(t, dir, names, changed)
	testing.expect_value(t, run_git(t, dir, "diff", "--name-only"), "")
	staged := run_git(t, dir, "diff", "--cached", "--name-only")
	testing.expect_value(t, strings.count(staged, "\n") + 1, len(cases))
}


@(test)
test_hunk_endings_unstage :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	cases := endings_cases()
	dir := cases_repo(t, "endings-unstage", cases)
	if dir == "" do return
	defer os.remove_all(dir)
	for c in cases do write_in(dir, c.name, c.changed)
	run_git(t, dir, "add", "-A")
	open_repo(t, dir)
	defer close_repo_panes()

	for c in cases {
		defer close_test_panes()
		pane: Pane
		dv := case_diff(t, &pane, c, .Staged)
		if dv != nil do press_case_hunk(dv, .Unstage)
	}
	settle_all()

	names, bases, _ := case_texts(cases)
	expect_staged(t, dir, names, bases)
	testing.expect_value(t, run_git(t, dir, "diff", "--cached", "--name-only"), "")
}


// --- Sides with other line endings ------------------------------------------------

// A file whose work tree version was converted to other line endings than the
// index has, with one hunk besides: reverting it keeps the work tree's line
// endings, staging or unstaging it the index's
@(test)
test_hunk_endings_of_each_side :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)

	// LF in the index and CRLF in the work tree, and the other way around.
	// Each case's base and changed texts as git has them, `converted` the base
	// with the work tree's line endings and `staged` the change with the index's
	cases := make([dynamic]Endings_Case, context.temp_allocator)
	converted := make([dynamic]string, context.temp_allocator)
	staged := make([dynamic]string, context.temp_allocator)
	for endings in ([]Case_Endings{.LF, .CRLF}) {
		other := endings == .LF ? "\r\n" : "\n"
		for at in Case_At {
			for change in Case_Change {
				base := case_lines(endings, false)
				changed := changed_lines(base, endings, false, at, change)
				c := Endings_Case {
					name    = fmt.tprintf("%v-converted-%v-%v.txt", endings, at, change),
					base    = joined(base[:]),
					changed = joined(changed[:], other),
				}
				append(&cases, c)
				append(&converted, joined(base[:], other))
				append(&staged, joined(changed[:]))
			}
		}
	}
	names, _, _ := case_texts(cases[:])

	dir := repo_init(t, "endings-sides")
	if dir == "" do return
	defer os.remove_all(dir)
	for c in cases do write_in(dir, c.name, c.base)
	run_git(t, dir, "add", "-A")
	run_git(t, dir, "commit", "-q", "-m", "bases")
	for c in cases do write_in(dir, c.name, c.changed)
	open_repo(t, dir)
	defer close_repo_panes()

	// Reverted in an open editor and in the file: the work tree's line endings
	for c, i in cases {
		defer close_test_panes()
		editor_pane, diff_pane: Pane
		e := case_editor(t, &editor_pane, c, c.changed)
		if e != nil {
			git_change_revert(e, {0, e.changes.generation})
			text := buffer.text(e.buf)
			testing.expectf(t, text == converted[i], "%s in an editor: %q", c.name, text)
		}
		close_test_panes()

		dv := case_diff(t, &diff_pane, c, .Changes)
		if dv == nil do continue
		press_case_hunk(dv, .Revert)
		text := read_in(dir, c.name)
		testing.expectf(t, text == converted[i], "%s on disk: %q", c.name, text)
	}

	// Staged: the index's
	for c in cases do write_in(dir, c.name, c.changed)
	for c in cases {
		defer close_test_panes()
		pane: Pane
		dv := case_diff(t, &pane, c, .Changes)
		if dv != nil do press_case_hunk(dv, .Stage)
	}
	settle_all()
	expect_staged(t, dir, names, staged[:])

	// Unstaged once the converted file is staged whole: the index's, now the
	// work tree's
	run_git(t, dir, "add", "-A")
	for c in cases {
		defer close_test_panes()
		pane: Pane
		dv := case_diff(t, &pane, c, .Staged)
		if dv != nil do press_case_hunk(dv, .Unstage)
	}
	settle_all()
	expect_staged(t, dir, names, converted[:])
}
