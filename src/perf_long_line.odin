package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "textedit"

// Perf phase: many things marked on long lines. A line of minified JSON as
// long as the text view shows (textedit.MAX_LINE_SCAN), a shorter one of tabs
// and other scripts and two as long of tabs and CJK, the view scrolled
// sideways across them a step a frame: the lines alone, find's matches of
// ",", Select all occurrences, problems on every value, a caret at every
// object, and problems from the start of a tabs and CJK line with carets all
// along it. Each frame costs the columns in view (textedit.Line_Cols), counted
// from the line's mark before them (textedit.Col_Table), not each place's
// column counted from its line's start, wherever the view is along the lines.
// Down, Up, word moves and Home at ten thousand carets on a tabs and CJK line
// cost a pass over the lines, not one per caret. Then all of them at once, each
// frame read back and drawn again with every column counted from its line's
// start and waves drawn whole (text_exact_columns): the same pixels


// Frames a scenario scrolls across the lines for
@(private = "file")
SWEEP_FRAMES :: 24
// A frame this slow ends its scenario: the cost is plain (ms)
@(private = "file")
SLOW_FRAME :: 1000
// The slowest frame a scenario may take, an editor's frame budget wherever the
// view is along the lines, and its median (ms)
@(private = "file")
SWEEP_WORST :: 8
@(private = "file")
SWEEP_MEDIAN :: 4
// The longest a key at the carets on a tabs and CJK line may take (ms)
@(private = "file")
KEY_LIMIT :: 25

// The lines: JSON, tabs and other scripts, tabs and CJK twice
@(private = "file")
JSON_LINE :: 1
@(private = "file")
TABS_LINE :: 2
@(private = "file")
WIDE_LINE :: 3
@(private = "file")
WIDE_PIECE :: "漢字\té,"

@(private = "file")
Long_Step :: enum {
	Plain,
	Find,
	Occurrences,
	Problems,
	Carets,
	Wide,
	Keys,
	Compare,
	Done,
}

// Where the view is scrolled for the comparison, in turn
@(private = "file")
Compare_At :: enum {
	Start,
	Tabs_Line,
	Long_Line,
	Wide_Line,
}

@(private = "file")
long_state: struct {
	step:     Long_Step,
	stage:    int, // within the step
	sweep:    int, // the frame its sweep began, or -1 before it began
	before:   string, // owned: the file open before, reopened at the end
	problems: [dynamic]textedit.Problem,
	marks:    [dynamic][2]int,
	at:       Compare_At,
	drawn:    [][4]u8, // owned: the area read back as drawn as usual
	animated: bool, // the animated caret setting before
}


phase_long_line_marks :: proc(p: ^Perf, frame: int) -> bool {
	s := &long_state
	if frame == 0 {
		long_line_open(p)
		return false
	}

	e := focused_editor()
	switch s.step {
	case .Plain:
		// The lines alone, for what the marks add, once first drawn
		if s.stage < 3 {
			s.stage += 1
		} else if sweep(p, e, frame, "nothing marked") {
			next_step(.Find)
		}
	case .Find:        long_find(p, e, frame)
	case .Occurrences: long_occurrences(p, e, frame)
	case .Problems:    long_problems(p, e, frame)
	case .Carets:      long_carets(p, e, frame)
	case .Wide:        long_wide(p, e, frame)
	case .Keys:        long_keys(p, e)
	case .Compare:     long_compare(p, e)
	case .Done:
		long_line_close(p)
		return true
	}
	return false
}


// The file written and opened, the one open before kept to reopen
@(private = "file")
long_line_open :: proc(p: ^Perf) {
	s := &long_state
	e := focused_editor()
	s^ = {sweep = -1, before = e != nil ? strings.clone(e.path) : ""}

	text := long_lines_text()
	defer delete(text)
	path := path_in_dir(p, "minified.json")
	_ = os.write_entire_file(path, transmute([]u8)text)

	close_files()
	open_loaded(path)
	g.mouse_pos = {-100, -100} // nothing hovered
}


// The file closed and gone, the one before back
@(private = "file")
long_line_close :: proc(p: ^Perf) {
	s := &long_state
	text_exact_columns = false
	close_files()
	_ = os.remove(path_in_dir(p, "minified.json"))
	if s.before != "" do open_loaded(s.before)

	delete(s.before)
	delete(s.problems)
	delete(s.marks)
	delete(s.drawn)
	s^ = {}
}


// "[", a line of minified JSON as long as a line is shown, one of tabs, text
// in other scripts and emoji, two as long of tabs and CJK, ordinary lines, "]"
@(private = "file")
long_lines_text :: proc() -> string {
	sb := strings.builder_make()
	strings.write_string(&sb, "[\n")

	OBJECT :: `{{"id":%d,"name":"user_%d","tags":["a","b"],"score":%d.5}},`
	start := len(sb.buf)
	for i := 0; len(sb.buf) - start < textedit.MAX_LINE_SCAN - 128; i += 1 {
		fmt.sbprintf(&sb, OBJECT, i, i, i % 100)
	}
	strings.write_string(&sb, "\n")

	start = len(sb.buf)
	for i := 0; len(sb.buf) - start < 64 << 10; i += 1 {
		fmt.sbprintf(&sb, "\t{{\"name\":\"Zoë %d\",\t\"city\":\"東京\",\"mood\":\"🙂\"}},", i)
	}
	strings.write_string(&sb, "\n")

	for _ in 0 ..< 2 {
		start = len(sb.buf)
		for len(sb.buf) - start < textedit.MAX_LINE_SCAN - 128 {
			strings.write_string(&sb, WIDE_PIECE)
		}
		strings.write_string(&sb, "\n")
	}

	for i in 0 ..< 20 {
		fmt.sbprintf(&sb, "\t{{\"id\": %d, \"name\": \"short_%d\"}},\n", i, i)
	}
	strings.write_string(&sb, "]\n")
	return strings.to_string(sb)
}


// --- The scenarios ---------------------------------------------------------------

// Find's matches of ",": every one marked, then the sweep
@(private = "file")
long_find :: proc(p: ^Perf, e: ^Editor, frame: int) {
	s := &long_state
	f := &g.find

	switch s.stage {
	case 0:
		textedit.set_single_selection(e, {0, 0, -1})
		check(p, "Find opens the bar", run_command(.Find) && f.open)
		perf_type(",")
		s.stage = 1

	case 1:
		if !f.done && frame < 600 {
			return
		}

		// As many as find marks
		commas := min(strings.count(whole_text(e), ","), FIND_MAX_MATCHES)
		check(p, "every comma is marked", f.done && len(e.marks) == commas)
		s.stage = 2

	case 2:
		if !sweep(p, e, frame, fmt.tprintf("find's %d matches", len(e.marks))) do return

		perf_press(sdl.K_ESCAPE)
		check(p, "Escape closes the bar", !f.open && e.marks == nil)
		next_step(.Occurrences)
	}
}


// Select all occurrences of a key: as many selections as it takes
@(private = "file")
long_occurrences :: proc(p: ^Perf, e: ^Editor, frame: int) {
	s := &long_state
	if s.stage == 0 {
		text, start := textedit.line_text(e, JSON_LINE)
		at := start + strings.index(text, "score")
		textedit.set_single_selection(e, {at, at + len("score"), -1})
		run_command(.Select_All_Occurrences)
		check(p, "it selects as many as it may", len(e.sels) == textedit.MAX_OCCURRENCES)
		s.stage = 1
		return
	}

	name := fmt.tprintf("%d selections", len(e.sels))
	if !sweep(p, e, frame, name) do return

	textedit.set_single_selection(e, {0, 0, -1})
	next_step(.Problems)
}


// A problem on the whole long line, one on each object's id and a hint on its
// tags; on the tabs line one on each city and one across most of it
@(private = "file")
long_problems :: proc(p: ^Perf, e: ^Editor, frame: int) {
	s := &long_state
	if s.stage == 0 {
		long_problems_make(e)
		e.problems = s.problems[:]
		s.stage = 1
		return
	}

	if !sweep(p, e, frame, fmt.tprintf("%d problems", len(e.problems))) do return

	e.problems = nil
	next_step(.Carets)
}


@(private = "file")
long_problems_make :: proc(e: ^Editor) {
	s := &long_state
	clear(&s.problems)

	text, start := textedit.line_text(e, JSON_LINE)
	append(&s.problems, textedit.Problem{start, start + len(text), .Warning})
	for at in offsets_of(text, `"id":`) {
		value := start + at + len(`"id":`)
		append(&s.problems, textedit.Problem{value, value + 4, .Error})
	}
	for at in offsets_of(text, `"tags"`) {
		append(&s.problems, textedit.Problem{start + at, start + at + len(`"tags"`), .Hint})
	}

	tabs, tabs_start := textedit.line_text(e, TABS_LINE)
	append(&s.problems, textedit.Problem{tabs_start + 10, tabs_start + len(tabs) - 10, .Info})
	for at in offsets_of(tabs, "東京") {
		append(&s.problems, textedit.Problem{tabs_start + at, tabs_start + at + 6, .Error})
	}

	slice.stable_sort_by(s.problems[:], proc(a, b: textedit.Problem) -> bool {
		return a.lo < b.lo
	})
}


// A caret at every object of the long line, the animated caret on: the keys
// move them all twice during the sweep
@(private = "file")
long_carets :: proc(p: ^Perf, e: ^Editor, frame: int) {
	s := &long_state
	if s.stage == 0 {
		s.animated = g.settings.animated_caret
		g.settings.animated_caret = true
		carets_at(e, "{", JSON_LINE)
		s.stage = 1
		return
	}

	// Moved by the keys a third and two thirds of the way
	along := frame - s.sweep
	if along == SWEEP_FRAMES / 3 || along == 2 * SWEEP_FRAMES / 3 {
		perf_press(sdl.K_RIGHT)
	}

	if !sweep(p, e, frame, fmt.tprintf("%d carets", len(e.sels))) do return

	textedit.set_single_selection(e, {0, 0, -1})
	g.settings.animated_caret = s.animated
	next_step(.Wide)
}


// On a line of tabs and CJK: problems from its start, which each frame finds
// the columns of before the view, and carets all along it
@(private = "file")
long_wide :: proc(p: ^Perf, e: ^Editor, frame: int) {
	s := &long_state
	if s.stage == 0 {
		clear(&s.problems)
		wide_problems_add(e)
		e.problems = s.problems[:]
		carets_at(e, ",", WIDE_LINE)

		// Every sixth
		k := 0
		for sel, i in e.sels {
			if i % 6 != 0 do continue
			e.sels[k] = sel
			k += 1
		}
		resize(&e.sels, k)
		s.stage = 1
		return
	}

	name := fmt.tprintf("tabs, CJK: %d carets", len(e.sels))
	if !sweep(p, e, frame, name) do return

	e.problems = nil
	textedit.set_single_selection(e, {0, 0, -1})
	next_step(.Keys)
}


// A warning on the whole tabs and CJK line, an info on all but its ends, an
// error on every 64th 漢字
@(private = "file")
wide_problems_add :: proc(e: ^Editor) {
	s := &long_state
	text, start := textedit.line_text(e, WIDE_LINE)
	append(&s.problems, textedit.Problem{start, start + len(text), .Warning})
	append(&s.problems, textedit.Problem{start + 10, start + len(text) - 10, .Info})
	for at, k in offsets_of(text, "漢字") {
		if k % 64 != 0 do continue
		append(&s.problems, textedit.Problem{start + at, start + at + 6, .Error})
	}

	slice.stable_sort_by(s.problems[:], proc(a, b: textedit.Problem) -> bool {
		return a.lo < b.lo
	})
}


// Down, Up, word moves and Home at a caret every hundred bytes of a tabs and
// CJK line, the view scrolled along it: each key a pass over the lines, the
// carets where they were on the next line and back, a word on and back, then
// at the line's start
@(private = "file")
long_keys :: proc(p: ^Perf, e: ^Editor) {
	text, start := textedit.line_text(e, WIDE_LINE)
	below := buffer.line_start(e.buf, WIDE_LINE + 1)

	// The carets, the primary halfway with the view there
	clear(&e.sels)
	for at := 0; at < len(text); at += 100 {
		append(&e.sels, textedit.Selection{start + at, start + at, -1})
	}
	e.primary = len(e.sels) / 2
	textedit.normalize(e)
	count := len(e.sels)
	half := textedit.visual_col(text, e.sels[e.primary].head - start)
	x := math.round(f32(half) * e.char_w - e.view.w / 2)
	e.scroll_x, e.target_x = x, x

	// Down: each on the next line, the same line, at its place
	t := time.tick_now()
	perf_press(sdl.K_DOWN)
	result(p, fmt.tprintf("Down at %d carets on a long line", count), ms_since(t), "ms", KEY_LIMIT)
	moved := len(e.sels) == count
	for sel, i in e.sels {
		if !moved do break
		moved = sel.head == below + 100 * i
	}
	check(p, "Down puts each caret at its place on the next line", moved)

	// Up: back
	t = time.tick_now()
	perf_press(sdl.K_UP)
	result(p, fmt.tprintf("Up at %d carets on a long line", count), ms_since(t), "ms", KEY_LIMIT)
	back := len(e.sels) == count
	for sel, i in e.sels {
		if !back do break
		back = sel.head == start + 100 * i
	}
	check(p, "Up puts them back", back)

	// Ctrl+Right and Ctrl+Left: each past the word it is at and back, reading
	// what is near it
	right := key_event(sdl.K_RIGHT, sdl.KMOD_LCTRL)
	left := key_event(sdl.K_LEFT, sdl.KMOD_LCTRL)
	t = time.tick_now()
	handle_key_event(&right)
	result(p, fmt.tprintf("a word right at %d carets", count), ms_since(t), "ms", KEY_LIMIT)
	past := e.sels[0].head - start
	by_word := len(e.sels) == count && past > 0
	for sel, i in e.sels {
		if !by_word do break
		by_word = sel.head == start + 100 * i + past
	}
	check(p, "Ctrl+Right moves each caret past its word", by_word)

	handle_key_event(&left)
	check(p, "Ctrl+Left puts them back", e.sels[count - 1].head == start + 100 * (count - 1))

	// Home: all at the line's start, as it has no indentation
	t = time.tick_now()
	perf_press(sdl.K_HOME)
	result(p, fmt.tprintf("Home at %d carets on a long line", count), ms_since(t), "ms", KEY_LIMIT)
	home := len(e.sels) == 1 && e.sels[0].head == start
	check(p, "Home leaves one caret at the line's start", home)

	textedit.set_single_selection(e, {0, 0, -1})
	next_step(.Compare)
}


// An empty caret after each `text` on a line
@(private = "file")
carets_at :: proc(e: ^Editor, text: string, line: int) {
	line_text, start := textedit.line_text(e, line)
	clear(&e.sels)
	for at in offsets_of(line_text, text) {
		after := start + at + len(text)
		append(&e.sels, textedit.Selection{after, after, -1})
	}
	e.primary = 0
	textedit.normalize(e)
	e.reveal = false
}


// Where `needle` is in `text`, each after the last (temp)
@(private = "file")
offsets_of :: proc(text, needle: string) -> []int {
	found := make([dynamic]int, context.temp_allocator)
	i := 0
	for {
		at := strings.index(text[i:], needle)
		if at < 0 do break

		append(&found, i + at)
		i += at + len(needle)
	}
	return found[:]
}


@(private = "file")
next_step :: proc(step: Long_Step) {
	s := &long_state
	s.step = step
	s.stage = 0
	s.sweep = -1
}


// Scrolls the view sideways across the lines, slowly near their start where
// the tabs line is, a step a frame. Done after SWEEP_FRAMES, or after a frame
// over SLOW_FRAME, with the frames' results
@(private = "file")
sweep :: proc(p: ^Perf, e: ^Editor, frame: int, name: string) -> bool {
	s := &long_state
	if s.sweep < 0 do s.sweep = frame

	// The frames drawn since it began, each after its step
	drawn := p.frames[min(s.sweep, len(p.frames)):]
	slow := len(drawn) > 0 && frame_cpu(drawn[len(drawn) - 1]) > SLOW_FRAME
	along := frame - s.sweep
	if along < SWEEP_FRAMES && !slow {
		max_x, _ := editor_sideways(e)
		t := f32(along) / (SWEEP_FRAMES - 1)
		x := math.round(t * t * t * max_x)
		e.scroll_x, e.target_x = x, x
		return false
	}

	cpu := make([]f64, len(drawn), context.temp_allocator)
	for f, i in drawn do cpu[i] = frame_cpu(f)
	slice.sort(cpu)
	worst := len(cpu) > 0 ? cpu[len(cpu) - 1] : 0
	median := len(cpu) > 0 ? cpu[len(cpu) / 2] : 0

	result(p, fmt.tprintf("%s: frames, median", name), median, "ms", SWEEP_MEDIAN)
	result(p, fmt.tprintf("%s: frames, worst", name), worst, "ms", SWEEP_WORST)
	check(p, fmt.tprintf("%s: the sweep went across", name), !slow)
	return true
}


@(private = "file")
frame_cpu :: proc(f: Frame_Time) -> f64 {
	return f[.Update] + f[.Render]
}


// The editor's whole text (temp)
@(private = "file")
whole_text :: proc(e: ^Editor) -> string {
	return string(buffer.read_alloc(e.buf, 0, buffer.length(e.buf)))
}


// --- Drawn alike -------------------------------------------------------------------

// All of them at once, at each place in Compare_At: drawn as usual and read
// back, then drawn with every column worked out and read back, the same
@(private = "file")
long_compare :: proc(p: ^Perf, e: ^Editor) {
	s := &long_state
	switch s.stage {
	case 0:
		long_compare_make(e)
		s.at = .Start
		s.stage = 1

	case 1:
		// Drawn as usual
		long_compare_scroll(e)
		text_exact_columns = false
		want_frame(p, e.view)
		s.stage = 2

	case 2:
		// Drawn with every column worked out
		delete(s.drawn)
		s.drawn = slice.clone(p.read_back)
		text_exact_columns = true
		want_frame(p, e.view)
		s.stage = 3

	case 3:
		text_exact_columns = false
		same := len(s.drawn) > 0 && slice.equal(s.drawn, p.read_back)
		check(p, fmt.tprintf("drawn alike with every column worked out (%v)", s.at), same)
		if s.at == max(Compare_At) {
			e.marks = nil
			e.problems = nil
			textedit.set_single_selection(e, {0, 0, -1})
			next_step(.Done)
			return
		}
		s.at += Compare_At(1)
		s.stage = 1
	}
}


// Marks on every comma, a selection on each "name" and "score", one from the
// tabs line's end into the next, carets after each "{" of the tabs line, one
// from the middle of a tabs and CJK line into the next with carets along both,
// the problems, and the primary caret at a bracket in the middle of the JSON
// line
@(private = "file")
long_compare_make :: proc(e: ^Editor) {
	s := &long_state
	text := whole_text(e)

	clear(&s.marks)
	for at in offsets_of(text, ",") {
		append(&s.marks, [2]int{at, at + 1})
	}
	e.marks = s.marks[:]

	long_problems_make(e)
	wide_problems_add(e)
	e.problems = s.problems[:]

	// The selections
	clear(&e.sels)
	for word in ([]string{`"name"`, `"score"`}) {
		for at in offsets_of(text, word) {
			append(&e.sels, textedit.Selection{at, at + len(word), -1})
		}
	}

	tabs, tabs_start := textedit.line_text(e, TABS_LINE)
	wide, wide_start := textedit.line_text(e, WIDE_LINE)
	tabs_end := tabs_start + len(tabs)
	append(&e.sels, textedit.Selection{tabs_end - 100, wide_start + 3, -1})
	for at in offsets_of(tabs, "{") {
		after := tabs_start + at + 1
		append(&e.sels, textedit.Selection{after, after, -1})
	}

	// From the middle of the first tabs and CJK line into the second, carets
	// after every sixth comma on both
	half := len(wide) / 2 - len(wide) / 2 % len(WIDE_PIECE)
	below := buffer.line_start(e.buf, WIDE_LINE + 1)
	append(&e.sels, textedit.Selection{wide_start + half, below + half + 30, -1})
	for line_start in ([]int{wide_start, below}) {
		for at, k in offsets_of(wide, ",") {
			if k % 6 != 0 do continue
			after := line_start + at + 1
			append(&e.sels, textedit.Selection{after, after, -1})
		}
	}

	// The primary at a bracket halfway along the long line
	long, long_start := textedit.line_text(e, JSON_LINE)
	mid := len(long) / 2
	bracket := long_start + mid + strings.index(long[mid:], "{")
	append(&e.sels, textedit.Selection{bracket, bracket, -1})

	textedit.normalize(e)
	for sel, i in e.sels {
		if sel == {bracket, bracket, -1} do e.primary = i
	}
	e.reveal = false
}


@(private = "file")
long_compare_scroll :: proc(e: ^Editor) {
	s := &long_state
	x: f32
	switch s.at {
	case .Start:
	case .Tabs_Line:
		tabs, _ := textedit.line_text(e, TABS_LINE)
		x = f32(textedit.visual_col(tabs, len(tabs) / 2)) * e.char_w
	case .Long_Line:
		long, long_start := textedit.line_text(e, JSON_LINE)
		col := textedit.visual_col(long, e.sels[e.primary].head - long_start)
		x = f32(col) * e.char_w - e.view.w / 2
	case .Wide_Line:
		// Where the selection across the two starts
		wide, _ := textedit.line_text(e, WIDE_LINE)
		col := textedit.visual_col(wide, len(wide) / 2)
		x = f32(col) * e.char_w - e.view.w / 2
	}
	x = math.round(max(x, 0))
	e.scroll_x, e.target_x = x, x
}
