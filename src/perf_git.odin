package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "diff"
import "gfx"
import "git"
import "process"
import "textedit"

// Perf phases: the Git pane and diff views (git_pane.odin, diff_view.odin) on a
// repository of their own in the workspace's temp folder, opened as the
// workspace: its status, the pane's keys and message box, a diff of a large
// file loaded, scrolled and its hunks reverted and staged with their buttons;
// the large file's change marks in an editor, their menu opening the diff at a
// change, reverting and staging it; the history, its unpushed commits and
// where the upstream is. The workspace and the file open before come back at
// the end


@(private = "file")
WAIT_LIMIT :: 15 * time.Second

@(private = "file")
BIG_LINES :: 200_000

@(private = "file")
BIG_EVERY :: 1000 // a line in this many is changed

// A message as an agent sets it: a few lines, each narrower than the box
@(private = "file")
DRAFT_MESSAGE :: "Draft the commit message\n\nIts lines are narrower than\nthe message box"

// The untracked file: a name far wider than the Git pane's list
@(private = "file")
LONG_NAME ::
	"an-untracked-file-whose-name-is-far-wider-than-the-git-pane-and-its-list-" +
	"so-its-row-cuts-it-short-and-hovering-it-moves-nothing-else-in-the-list.txt"

@(private = "file")
git_perf: struct {
	repo:   string, // owned; the repository's folder, "" when git isn't on PATH
	remote: string, // owned; a bare repository it pushes to, once made
	before: string, // owned; the file open before
	since:  time.Tick,
}


// A line of the large file, changed or as committed
@(private = "file")
big_line :: proc(sb: ^strings.Builder, i: int, changed: bool) {
	fmt.sbprintf(sb, "\tvalue_%d := compute(%d, %d) // line %d", i, i, i * 7, i)
	if changed do strings.write_string(sb, " changed")
	strings.write_byte(sb, '\n')
}


// The large file's text: committed, or with every BIG_EVERY-th line changed
@(private = "file")
big_text :: proc(changed: bool) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "package big\n\n")
	for i in 0 ..< BIG_LINES {
		big_line(&sb, i, changed && i % BIG_EVERY == 0)
	}
	return strings.to_string(sb)
}


// A commit message whose summary is "second", with a word wider than any tip
// and more lines than the window holds
@(private = "file")
long_commit_message :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "second\n\nSee ")
	for _ in 0 ..< 40 do strings.write_string(&sb, "a_long_path_segment/")
	strings.write_string(&sb, "\n\n")
	for i in 0 ..< 150 {
		fmt.sbprintf(&sb, "Line %d of a long message, which goes on past the tip's width.\n", i)
	}
	return strings.to_string(sb)
}


@(private = "file")
perf_git :: proc(dir: string, args: ..string) -> string {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, "git")
	append(&all, ..args)
	_, output := git.run(all[:], dir, nil, context.temp_allocator)
	return output
}


@(private = "file")
repo_file :: proc(name: string) -> string {
	return fmt.tprintf("%s%c%s", git_perf.repo, os.Path_Separator, name)
}


// The Git pane, or nil
@(private = "file")
perf_git_view :: proc() -> ^Git_View {
	p := git_pane()
	if p == nil do return nil
	return p.content.(^Git_View)
}


// The diff pane, or nil
@(private)
perf_diff_view :: proc() -> (^Pane, ^Diff_View) {
	for p in g.panes.open {
		dv, ok := p.content.(^Diff_View)
		if ok do return p, dv
	}
	return nil, nil
}


@(private = "file")
git_waiting :: proc(done: bool) -> bool {
	return !done && time.tick_since(git_perf.since) < WAIT_LIMIT
}


// A single press on an element laid out last frame, as the mouse would
@(private = "file")
click_once :: proc(id: clay.ElementId) -> bool {
	click_element(id) or_return
	g.mouse_clicks = 1
	return true
}


// The repository with a large file and small ones, committed, then changed in
// each way the pane lists; then it becomes the workspace and the Git pane opens
phase_git_pane :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) mouse: [2]f32
	@(static) before_letters: [2]gfx.Rect
	gp := &git_perf

	if frame == 0 {
		step = 0
		if process.find_executable("git", context.temp_allocator) == "" {
			check(p, "git is on PATH", false)
			return true
		}

		// The repository, committed
		gp.repo = strings.clone(path_in_dir(p, "git-repo"))
		_ = os.remove_all(gp.repo)
		_ = os.make_directory_all(gp.repo)
		perf_git(gp.repo, "init", "-q", "-b", "main")
		perf_git(gp.repo, "config", "user.name", "Typo Perf")
		perf_git(gp.repo, "config", "user.email", "perf@example.com")
		perf_git(gp.repo, "config", "core.autocrlf", "false")
		_ = os.write_entire_file(repo_file("big.odin"), big_text(changed = false))
		_ = os.write_entire_file(repo_file("main.odin"), "package big\n\nmain :: proc() {}\n")
		_ = os.write_entire_file(repo_file("notes.md"), "# Notes\n\nFirst.\n")
		perf_git(gp.repo, "add", "-A")
		perf_git(gp.repo, "commit", "-q", "-m", "first")

		// Changed, staged and untracked
		_ = os.write_entire_file(repo_file("big.odin"), big_text(changed = true))
		_ = os.write_entire_file(repo_file("main.odin"), "package big\n\nmain :: proc() {\n}\n")
		_ = os.write_entire_file(repo_file("notes.md"), "# Notes\n\nFirst.\nSecond.\n")
		perf_git(gp.repo, "add", "notes.md")
		_ = os.write_entire_file(repo_file(LONG_NAME), "new\n")

		// The repository as the workspace
		if e := focused_editor(); e != nil {
			gp.before = strings.clone(e.path)
		}
		close_files()
		open_folder(gp.repo)
		gp.since = time.tick_now()
		return false
	}

	s := &g.git.status
	switch step {
	case 0: // the repository and its status
		counted := s.counts[.Staged] == 1 && s.counts[.Changes] == 2 && s.counts[.Untracked] == 1
		ready := git_available() && g.git.loaded && counted
		if git_waiting(ready) do return false

		check(p, "the workspace's repository opens with its status", ready)
		result(p, "status after opening", ms_since(gp.since), "ms", 3000)
		check(p, "the branch is known", s.branch == "main" && len(s.head) == git.SHORT_ID)
		run_command(.Open_Git)

		// A message set before the box was ever laid out (typo ctl git message)
		if gv := perf_git_view(); gv != nil {
			text_area_set(&gv.message, DRAFT_MESSAGE)
		}
		p.mark_frame = frame
		step = 1

	case 1: // the pane, focused with its message box, once it settled
		if frame < p.mark_frame + 3 || g.animating {
			return false
		}

		gp_pane := git_pane()
		gv := perf_git_view()
		focused := gp_pane != nil && g.panes.focused == gp_pane && gv.typing
		check(p, "Open Git pane opens it, its message box with the keys", focused)
		if gv == nil do return true

		_, bar := element_rect(clay.ID("GitStatus"))
		_, list := element_rect(clay.ID("GitFiles", gp_pane.id))
		check(p, "the status bar shows the branch, the pane its files", bar && list)
		check(p, "nothing to commit without a message", !git_can_commit(""))
		fits := text_area_widest(&gv.message) <= gv.message.view.w - FIELD_CARET_WIDTH
		in_view := gv.message.scroll_x == 0 && gv.message.view.w > 0
		check(p, "the draft message's lines fit its box", fits)
		check(p, "a message set before the box's first layout stays in view", in_view)
		text_area_clear(&gv.message)

		// A message typed, then the list's keys
		perf_type("Perf commit")
		message := text_area_string(&gv.message)
		check(p, "typing goes to the message box", message == "Perf commit")
		check(p, "a message and staged changes can commit", git_can_commit(message))

		perf_press(sdl.K_ESCAPE)
		perf_press(sdl.K_DOWN)
		perf_press(sdl.K_DOWN)
		moved := !gv.typing && gv.selected.area == .Staged && gv.selected.path == "notes.md"
		check(p, "Esc leaves the box; Down selects rows", moved)

		// Opening it again focuses the one there is
		run_command(.Open_Git)
		panes := 0
		for q in g.panes.open {
			_, is_git := q.content.(^Git_View)
			if is_git do panes += 1
		}
		check(p, "Open Git pane again keeps one Git pane", panes == 1)

		// The status bar's button closes it
		check(p, "the status bar's Git button is there", click_once(clay.ID("GitStatus")))
		p.mark_frame = frame
		step = 20

	case 20: // closed; the button again
		if frame < p.mark_frame + 3 || g.animating {
			return false
		}
		check(p, "the status bar's Git button closes the pane", git_pane() == nil)
		check(p, "the button is there still", click_once(clay.ID("GitStatus")))
		p.mark_frame = frame
		step = 21

	case 21: // open again, with the message typed; the same row selected
		if frame < p.mark_frame + 3 || g.animating {
			return false
		}
		gv := perf_git_view()
		check(p, "the button again opens the pane", gv != nil)
		if gv == nil do return true

		message := text_area_string(&gv.message)
		check(p, "the pane opens with the message it had", message == "Perf commit")
		perf_press(sdl.K_ESCAPE)
		perf_press(sdl.K_DOWN)
		perf_press(sdl.K_DOWN)

		// Rows unclipped, as when a tall list has spent the frame's budget
		row_clips_off = true
		p.mark_frame = frame
		step = 10

	case 10: // settled again: the pointer on the long name's row, its letters read first
		if frame < p.mark_frame + 3 || g.animating {
			return false
		}

		// The row within the pane, its change letter within the row
		gp_pane := git_pane()
		long_row, _ := git_file_row_ids(gp_pane, .Untracked, LONG_NAME)
		long_r, _ := element_rect(long_row)
		before_letters = file_letters(gp_pane)
		pane_right := gp_pane.rect.x + gp_pane.rect.w - GIT_PADDING
		row_right := long_r.x + long_r.w
		letter_right := before_letters[1].x + before_letters[1].w
		inside := long_r.w > 0 && row_right <= pane_right + 0.5 && letter_right <= row_right
		check(p, "a file's long name is cut to its row", inside)
		section := clay.ID("GitSection", u32(gp_pane.id) << 4 | u32(git.Area.Untracked))
		section_r, _ := element_rect(section)
		check(p, "a file's highlight leaves its indent out", long_r.x >= section_r.x + 10)
		mouse = g.mouse_pos
		g.mouse_pos = {long_r.x + long_r.w / 2, long_r.y + long_r.h / 2}
		p.mark_frame = frame
		step = 11

	case 11: // hovered: its buttons show, no letter moves
		if frame < p.mark_frame + 3 || g.animating {
			return false
		}

		gp_pane := git_pane()
		letters := file_letters(gp_pane)
		long_row, _ := git_file_row_ids(gp_pane, .Untracked, LONG_NAME)
		hovered := pointer_in(long_row)
		same := letters[0] == before_letters[0] && letters[1] == before_letters[1]
		check(p, "hovering a long name's row moves no change letter", hovered && same)
		row_clips_off = false

		// Staged with its button, the status after it held back
		hold_status()
		stage, _ := git_file_button_ids(gp_pane, .Untracked, LONG_NAME)
		check(p, "the hovered row has its Stage button", click_once(stage))
		gp.since = time.tick_now()
		step = 12

	case 12: // a spinner in the button's place, a press on it doing nothing
		gp_pane := git_pane()
		stage, changing := git_file_button_ids(gp_pane, .Untracked, LONG_NAME)
		_, spins := element_rect(changing)
		if git_waiting(spins) do return false

		_, has_button := element_rect(stage)
		check(p, "a file being staged shows a spinner, not its button", spins && !has_button)
		check(p, "the spinner can be pressed", click_once(changing))
		p.mark_frame = frame
		step = 13

	case 13: // the pointer away
		if frame < p.mark_frame + 2 do return false

		_, dv := perf_diff_view()
		check(p, "a press on the spinner opens no diff", dv == nil)
		g.mouse_pos = mouse
		p.mark_frame = frame
		step = 14

	case 14: // still going round; then the status comes
		if frame < p.mark_frame + 3 do return false

		_, changing := git_file_button_ids(git_pane(), .Untracked, LONG_NAME)
		_, spins := element_rect(changing)
		check(p, "the spinner stays with the pointer away, and turns", spins && g.animating)
		sync.post(&status_let_go)
		gp.since = time.tick_now()
		step = 15

	case 15: // staged; put back for the steps after
		done := s.counts[.Staged] == 2 && !git_busy()
		if git_waiting(done) do return false

		_, changing := git_file_button_ids(git_pane(), .Staged, LONG_NAME)
		_, spins := element_rect(changing)
		staged := s.counts[.Staged] == 2 && !git_is_changing(.Untracked, LONG_NAME)
		check(p, "the file staged, no spinner is left", staged && !spins)
		for e in git.entries_in(s, .Staged) {
			if e.path == LONG_NAME do git_unstage({e})
		}
		gp.since = time.tick_now()
		step = 16

	case 16:
		done := s.counts[.Untracked] == 1 && !git_busy()
		if git_waiting(done) do return false

		// The large file's diff
		git_open_diff("big.odin", .Changes, focus = true)
		gp.since = time.tick_now()
		step = 2

	case 2: // the diff loaded
		_, dv := perf_diff_view()
		ready := dv != nil && dv.status == .Ready && dv.areas[.Right].w > 0
		if git_waiting(ready) do return false

		check(p, "a diff of the large file loads", ready)
		if dv == nil do return true
		result(p, "diff of the large file shown after", ms_since(gp.since), "ms", 5000)

		hunks := BIG_LINES / BIG_EVERY
		counted := len(dv.rows.hunks) == hunks && dv.added == hunks && dv.removed == hunks
		check(p, "each changed line is a hunk, side by side", counted)
		if len(dv.rows.hunks) == 0 do return true

		h := dv.rows.hunks[0]
		row := diff.row_at(&dv.rows, dv.rows.starts[0])
		paired := h.old_hi - h.old_lo == 1 && row.kind == .Changed && row.old == row.new
		check(p, "a changed line is paired with its old one", paired)
		check(p, "changed words are found", len(dv.right_words) == hunks)
		return true
	}
	return false
}


@(private = "file")
status_let_go: sync.Sema


// The Git worker's next status waits, once it lists files, for status_let_go
@(private = "file")
hold_status :: proc() {
	w := &g.git.worker
	sync.guard(&w.mutex)
	w.files_listed = proc(r: ^git.Repo) {
		sync.wait(&status_let_go)
	}
}


// Where the change letters of the large file's row and the long name's are
@(private = "file")
file_letters :: proc(git_p: ^Pane) -> [2]gfx.Rect {
	_, big := git_file_row_ids(git_p, .Changes, "big.odin")
	_, long := git_file_row_ids(git_p, .Untracked, LONG_NAME)
	big_r, _ := element_rect(big)
	long_r, _ := element_rect(long)
	return {big_r, long_r}
}


// Scrolling the large diff with the keys, a few lines each frame
phase_git_diff_scroll :: proc(p: ^Perf, frame: int) -> bool {
	pane, dv := perf_diff_view()
	if dv == nil || dv.status != .Ready {
		check(p, "the diff is open", false)
		return true
	}
	if frame == 0 do pane_focus(pane)

	FRAMES :: 240
	if frame < FRAMES {
		perf_press(frame % 40 == 39 ? sdl.K_PAGEDOWN : sdl.K_DOWN)
		return false
	}

	check(p, "the keys scroll the diff", dv.target_y > 0 && dv.scroll_y > 0)

	// Next problem (F8) goes to the next change
	before := dv.target_y
	perf_press_chord(.F8, {})
	check(p, "F8 goes to the next change", dv.target_y > before)
	return true
}


// The hunk buttons, clicked: the first hunk reverted in the diff's editor and
// saved (no other editor has the file open), the next staged. Then the
// workspace comes back
phase_git_hunks :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) hunks: int
	gp := &git_perf
	pane, dv := perf_diff_view()

	if frame == 0 {
		step = 0
		if dv == nil || dv.status != .Ready {
			check(p, "the diff is open", false)
			git_perf_end()
			return true
		}
		hunks = len(dv.rows.hunks)
		diff_view_scroll_to(dv, 0)
		return false
	}

	switch step {
	case 0: // the first hunk's arrow
		if frame < 3 do return false // laid out at the top

		key := u32(pane.id) << 20 | 0
		check(p, "the first hunk has its buttons", click_once(clay.ID("DiffRevert", key)))
		gp.since = time.tick_now()
		step = 1

	case 1: // reverted and saved, and the diff loads again
		reverted := dv.status == .Ready && len(dv.rows.hunks) == hunks - 1
		reverted &= dv.editor == nil || !editor_is_modified(dv.editor)
		if git_waiting(reverted) do return false

		check(p, "the arrow reverts its hunk, and the diff follows", reverted)
		data, _ := os.read_entire_file(repo_file("big.odin"), context.temp_allocator)
		first := strings.contains(string(data), "// line 0\n")
		check(p, "the file on disk has the old line back", first)
		result(p, "reverted and shown again after", ms_since(gp.since), "ms", 5000)

		// The next hunk at the top
		lh := f64(diff_line_height(dv))
		diff_view_scroll_to(dv, f64(dv.rows.starts[0]) * lh)
		p.mark_frame = frame
		step = 2

	case 2: // its +, once laid out there
		if frame < p.mark_frame + 3 do return false

		key := u32(pane.id) << 20 | 0
		check(p, "the next hunk stages", click_once(clay.ID("DiffStageHunk", key)))
		gp.since = time.tick_now()
		step = 3

	case 3: // staged: the large file is in both lists
		s := &g.git.status
		_, staged := git.find_entry(s, .Staged, "big.odin")
		_, changed := git.find_entry(s, .Changes, "big.odin")
		both := staged && changed
		if git_waiting(both) do return false

		// The staged diff: one hunk, the line staged
		check(p, "+ stages only its hunk", both)
		cached := perf_git(gp.repo, "diff", "--cached", "--unified=0", "--no-color", "big.odin")
		one_hunk := strings.count(cached, "\n@@") == 1
		has_line := strings.contains(cached, "// line 1000 changed")
		check(p, "the index has just the staged line", one_hunk && has_line)
		return true
	}
	return false
}


@(private = "file")
NARROW :: 120 // narrower than either pane's content


// Dragging the Git list's scroll bar: the list follows the pointer out of the
// pane (over the diff pane beside it, then lower), and a release there ends
// the drag
phase_git_list_drag :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) mouse: [2]f32
	@(static) window: [2]i32
	@(static) scrolled: f32
	@(static) move: f32 // a quarter of the room the thumb moves in
	git_p := git_pane()
	diff_p, _ := perf_diff_view()

	if frame == 0 {
		step = 0
		mouse = g.mouse_pos
		window = {g.window_w, g.window_h}
		laid_out := git_p != nil && diff_p != nil && git_left_of(git_p, diff_p)
		check(p, "the Git and diff panes are side by side", laid_out)
		if !laid_out {
			git_perf_end()
			return true
		}

		// Rows enough to scroll
		git_p.content.(^Git_View).history_collapsed = false
		set_window_size({g.window_w, max(g.window_h - 400, 300)})
		p.mark_frame = frame
		return false
	}
	if frame < p.mark_frame + 3 || g.animating {
		return false
	}

	gv := git_p.content.(^Git_View)
	list := clay.GetScrollContainerData(git_list(git_p))
	scroll := -list.scrollPosition.y
	switch step {
	case 0: // a press on the thumb, the list at its top
		area, _ := element_rect(git_list(git_p))
		room := list.scrollContainerDimensions.height
		most := f64(list.contentDimensions.height - room)
		track, thumb, scrolls := scrollbar_geometry(area, .Vertical, 0, most)
		move = (track.h - thumb.h) / 4
		scrolls = scrolls && list.found && move >= 4
		check(p, "the Git list scrolls", scrolls)
		if !scrolls {
			git_list_drag_end(gv, mouse, window)
			p.mark_frame = frame
			step = 5
			return false
		}

		git_list_scroll(git_p, top = true)
		g.mouse_pos = {thumb.x + thumb.w / 2, thumb.y + thumb.h / 2}
		g.mouse_pressed, g.mouse_down = true, true
		p.mark_frame = frame
		step = 1

	case 1: // held, then moved over the diff pane
		check(p, "a press on the thumb takes it", gv.list_drag != nil)
		g.mouse_pos = {diff_p.rect.x + 60, g.mouse_pos.y + move}
		p.mark_frame = frame
		step = 2

	case 2: // lower, still outside the Git pane
		check(p, "the pointer is out of the Git pane", !pointer_over_pane(git_p))
		check(p, "the list follows a drag out of its pane", scroll > 0)
		scrolled = scroll
		g.mouse_pos.y += move
		p.mark_frame = frame
		step = 3

	case 3: // released there
		check(p, "and keeps following it there", scroll > scrolled)
		g.mouse_down = false
		p.mark_frame = frame
		step = 4

	case 4:
		check(p, "a release outside the pane ends the drag", gv.list_drag == nil)
		git_list_scroll(git_p, top = true)

		// The Git pane over the status bar's Git button
		g.sidebar_visible = false
		p.mark_frame = frame
		step = 6

	case 6: // rows the pane cuts off lie over the button, out of view
		check(p, "all of the Git button takes a press", git_button_whole())
		g.sidebar_visible = true
		git_list_drag_end(gv, mouse, window)
		p.mark_frame = frame
		step = 5

	case 5: // done once the window is its height again, which the next phase keeps
		back := [2]i32{g.window_w, g.window_h} == window
		return back || frame > p.mark_frame + 120
	}
	return false
}


// Whether the status bar's Git button is typo's and under the pointer at every
// point of it, none of it the window's background
@(private = "file")
git_button_whole :: proc() -> bool {
	defer clay.SetPointerState(g.mouse_pos, g.mouse_down)

	id := clay.ID("GitStatus")
	button, found := element_rect(id)
	if !found do return false

	size := [2]f32{f32(g.window_w), f32(g.window_h)}
	for y := button.y + 0.5; y < button.y + button.h; y += 1 {
		for x := button.x + 0.5; x < button.x + button.w; x += 1 {
			if window_frame_hit({x, y}, size, true) != .Client do return false

			clay.SetPointerState({x, y}, false)
			if !clay.PointerOver(id) do return false
		}
	}
	return true
}


// The Git pane, pointer and window as they were before phase_git_list_drag
@(private = "file")
git_list_drag_end :: proc(gv: ^Git_View, mouse: [2]f32, window: [2]i32) {
	gv.history_collapsed = true
	g.mouse_down = false
	g.mouse_pos = mouse
	set_window_size(window)
}


// The Git pane beside the diff pane: dragging the divider between them stops at
// the Git pane's least width. In a window too narrow for both, each is cut off
// at its edge, nothing of it (its scroll bar included) shows beside it, and a
// button laid out past the edge doesn't take a press there
phase_git_narrow :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) mouse: [2]f32
	@(static) window: [2]i32
	@(static) strip: gfx.Rect
	@(static) with_bar: [][4]u8
	git_p := git_pane()
	diff_p, _ := perf_diff_view()

	if frame == 0 {
		step = 0
		mouse = g.mouse_pos
		window = {g.window_w, g.window_h}
		laid_out := git_p != nil && diff_p != nil && git_left_of(git_p, diff_p)
		check(p, "the Git and diff panes are side by side", laid_out)
		if !laid_out {
			git_perf_end()
			return true
		}

		// A press on the divider between them
		gap := gap_right_of(git_p)
		g.mouse_pos = {gap.x + gap.w / 2, gap.y + gap.h / 2}
		g.mouse_pressed, g.mouse_down = true, true
		p.mark_frame = frame
		return false
	}
	if frame < p.mark_frame + 3 || g.animating {
		return false
	}

	switch step {
	case 0: // dragged to the Git pane's left edge
		check(p, "the divider is held", g.panes.divider.tile != nil)
		g.mouse_pos.x = git_p.rect.x + 20
		p.mark_frame = frame
		step = 1

	case 1: // then the window too narrow for both
		check(p, "the divider keeps the Git pane its least width", git_p.rect.w >= GIT_MIN_WIDTH)
		g.mouse_down = false
		g.mouse_pos = mouse
		narrow_window(git_p)
		git_p.content.(^Git_View).history_collapsed = false // rows enough to scroll
		p.mark_frame = frame
		step = 2

	case 2: // the Git pane narrow: the gap right of it read back
		check(p, "the Git pane is narrower than its content", git_p.rect.w < GIT_MIN_WIDTH)
		list := clay.GetScrollContainerData(git_list(git_p))
		room := list.scrollContainerDimensions.height
		scrolls := list.found && list.contentDimensions.height > room
		check(p, "its list scrolls, with a scroll bar at its edge", scrolls)
		want_frame(p, gap_right_of(git_p))
		p.mark_frame = frame
		step = 3

	case 3: // nothing beside it; a press on Fetch, laid out past its edge
		check(p, "nothing of the Git pane shows beside it", read_back_clean(p))

		fetch, found := element_rect(clay.ID("GitFetch"))
		past := found && fetch.x > git_p.rect.x + git_p.rect.w
		check(p, "its controls go on past its edge", past)
		git_set_note("", false) // any command run sets it
		click_once(clay.ID("GitFetch"))
		p.mark_frame = frame
		step = 4

	case 4: // the press went to the diff pane, narrow too
		ran := g.git.remote != nil || g.git.note.text != "" || g.dialog.open
		missed := !ran && g.panes.focused == diff_p
		check(p, "a button past the edge doesn't take a press there", missed)
		g.mouse_pos = mouse
		check(p, "the diff pane is narrower than its content", diff_p.rect.w < DIFF_MIN_WIDTH)
		want_frame(p, gap_right_of(diff_p))
		p.mark_frame = frame
		step = 5

	case 5: // the strip where the Git list's scroll bar is laid out, over the diff pane
		check(p, "nothing of the diff pane shows beside it", read_back_clean(p))
		list, _ := element_rect(git_list(git_p))
		strip = {list.x + list.w - SCROLLBAR_GUTTER, list.y, SCROLLBAR_GUTTER, list.h}
		git_list_scroll(git_p, top = true)
		p.mark_frame = frame
		step = 6

	case 6: // read with the list at its top, then at its bottom
		want_frame(p, strip)
		p.mark_frame = frame
		step = 7

	case 7:
		delete(with_bar)
		with_bar = p.read_back
		p.read_back = nil
		git_list_scroll(git_p, top = false)
		p.mark_frame = frame
		step = 8

	case 8:
		want_frame(p, strip)
		p.mark_frame = frame
		step = 9

	case 9:
		same := len(with_bar) > 0 && slice.equal(with_bar, p.read_back)
		check(p, "the Git list's scroll bar doesn't show over the diff pane", same)
		delete(with_bar)
		with_bar = nil
		git_p.content.(^Git_View).history_collapsed = true
		set_window_size(window)
		return true
	}
	return false
}


// Where a change's mark is, in the middle of its first line
@(private = "file")
mark_point :: proc(e: ^Editor, hunk: int) -> [2]f32 {
	h := e.changes.hunks[hunk]
	lh := f32(text_line_height(e))
	y := e.view.y + (f32(h.new_lo) + 0.5) * lh - f32(e.scroll_y)
	return {e.view.x + e.gutter_w - MARK_RIGHT - 1, y}
}


// A right-click on a change's mark
@(private = "file")
right_click_mark :: proc(e: ^Editor, hunk: int) {
	g.mouse_pos = mark_point(e, hunk)
	g.right_pressed = true
}


// A press on a change's mark
@(private = "file")
press_mark :: proc(e: ^Editor, hunk: int) {
	g.mouse_pos = mark_point(e, hunk)
	g.mouse_pressed, g.mouse_clicks = true, 1
}


// Whether every change is the large file's changed line, `count` of them
@(private = "file")
big_marks :: proc(e: ^Editor, count: int) -> bool {
	if len(e.changes.hunks) != count do return false

	for h in e.changes.hunks {
		if change_kind(h) != .Modified || h.new_hi - h.new_lo != 1 {
			return false
		}
	}
	return true
}


// The text of a line of an editor (temp)
line_of :: proc(e: ^Editor, line: int) -> string {
	text, _ := textedit.line_text(e, line)
	return text
}


// The large file's change marks in an editor: loaded, following typing, under
// the pointer; their menu opening the diff beside the editor at a change,
// reverting one (undone again) and staging one
phase_git_marks :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) pane: ^Pane
	gp := &git_perf
	BIG_CHANGES :: BIG_LINES / BIG_EVERY - 1 // the hunks' phase reverted one
	CHANGE      :: 2                         // the one worked on: after a line typed and one staged

	if frame == 0 {
		step = 0
		for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
			_, is_diff := g.panes.open[i].content.(^Diff_View)
			if is_diff do pane_close(g.panes.open[i], ask = false)
		}
		pane = open_loaded(repo_file("big.odin"))
		pane_focus(pane)
		gp.since = time.tick_now()
		return false
	}

	e, is_editor := pane.content.(^Editor)
	if !is_editor {
		check(p, "the large file opens", false)
		return true
	}

	switch step {
	case 0: // its marks, then a line typed at the top
		if git_waiting(e.changes.known) do return false

		check(p, "each changed line of the large file is marked", big_marks(e, BIG_CHANGES))
		staged := len(e.changes.hunks) > 0 && e.changes.hunks[0].parts == {.Staged}
		check(p, "the change staged keeps its mark", staged)
		result(p, "change marks of the large file after opening", ms_since(gp.since), "ms", 3000)

		textedit.set_single_selection(e, {0, 0, -1})
		perf_type("x")
		perf_press(sdl.K_RETURN)
		gp.since = time.tick_now()
		step = 1

	case 1: // the typed line marked once typing rests; the next change into view
		hunks := e.changes.hunks
		added := len(hunks) == BIG_CHANGES + 1 && change_kind(hunks[0]) == .Added
		if git_waiting(added) do return false

		check(p, "a line typed is marked as added", added)
		result(p, "change marks after typing, the rest included", ms_since(gp.since), "ms", 2000)
		if !added do return true

		lh := f64(text_line_height(e))
		e.scroll_y = f64(hunks[CHANGE].new_lo - 2) * lh
		e.target_y = e.scroll_y
		p.mark_frame = frame
		step = 2

	case 2: // a press on its mark
		if frame < p.mark_frame + 2 do return false

		under := change_at(e, mark_point(e, CHANGE))
		check(p, "a change's mark is under the pointer", under == CHANGE)
		press_mark(e, CHANGE)
		p.mark_frame = frame
		step = 11

	case 11: // the change shown in place; a press on it again
		if frame < p.mark_frame + 2 || e.gaps.moving {
			return false
		}
		shown := len(e.inline.open) == 1 && inline_is_open(e, e.changes.hunks[CHANGE])
		check(p, "a press on a change's mark expands it", shown && !g.menu.open)

		// Its buttons aren't text to the pointer, which is an arrow there
		buttons, placed := element_rect(e.inline.buttons)
		middle := [2]f32{buttons.x + buttons.w / 2, buttons.y + buttons.h / 2}
		beside := [2]f32{buttons.x - 20, middle.y}
		arrow := placed && !editor_text_hit(e, middle) && editor_text_hit(e, beside)
		check(p, "the pointer isn't over text on the change's buttons", arrow)

		press_mark(e, CHANGE)
		p.mark_frame = frame
		step = 12

	case 12: // collapsed; a right-click on its mark
		if frame < p.mark_frame + 2 || e.gaps.moving {
			return false
		}
		check(p, "another collapses it", len(e.inline.open) == 0)
		right_click_mark(e, CHANGE)
		step = 3

	case 3: // its menu: Open diff
		menu := g.menu.open && g.menu.count == 4 && g.menu.title == "Changed lines"
		check(p, "a right-click on a change's mark opens its menu", menu)
		check(p, "Open diff is the menu's first item", click_once(clay.ID("MenuItem", 0)))
		gp.since = time.tick_now()
		step = 4

	case 4: // the diff beside the editor, scrolled to the change
		diff_pane, dv := perf_diff_view()
		ready := dv != nil && dv.status == .Ready && dv.reveal == nil && dv.areas[.Right].h > 0
		settled := ready && !g.animating
		if git_waiting(settled) do return false

		check(p, "Open diff opens the file's changes", ready)
		if !ready do return true
		result(p, "diff at a change shown after", ms_since(gp.since), "ms", 5000)

		beside := diff_pane.rect.x > pane.rect.x && dv.area == .Changes
		check(p, "the diff opens right of the editor", beside)
		lh := f64(diff_line_height(dv))
		row_y := f64(diff.row_of_line(&dv.rows, e.changes.hunks[CHANGE].new_lo, true)) * lh
		in_view := row_y >= dv.target_y && row_y < dv.target_y + f64(dv.areas[.Right].h)
		check(p, "the diff shows the change", in_view)

		right_click_mark(e, CHANGE)
		step = 5

	case 5: // the menu again: Revert change
		check(p, "Revert change is the menu's last item", click_once(clay.ID("MenuItem", 3)))
		p.mark_frame = frame
		step = 6

	case 6: // reverted in the editor (the item runs the frame after the click); then undone
		if frame < p.mark_frame + 2 do return false

		line := e.changes.hunks[CHANGE].new_lo
		reverted := !strings.contains(line_of(e, line), "changed")
		check(p, "Revert change puts the staged line back", reverted)
		check(p, "the editor is left unsaved", editor_is_modified(e))
		editor_run_command(e, .Undo)
		check(p, "one undo brings the change back", strings.contains(line_of(e, line), "changed"))
		gp.since = time.tick_now()
		step = 7

	case 7: // marked again, and in view again (the undo showed the caret)
		marked := len(e.changes.hunks) == BIG_CHANGES + 1 && e.changes.serial == 0
		marked &= e.changes.signature.version == e.buf.version
		if git_waiting(marked) do return false

		check(p, "the change undone is marked again", marked)
		lh := f64(text_line_height(e))
		e.scroll_y = f64(e.changes.hunks[CHANGE].new_lo - 2) * lh
		e.target_y = e.scroll_y
		p.mark_frame = frame
		step = 8

	case 8: // its menu
		if frame < p.mark_frame + 2 do return false
		right_click_mark(e, CHANGE)
		step = 9

	case 9: // Stage change
		check(p, "Stage change is the menu's second item", click_once(clay.ID("MenuItem", 1)))
		gp.since = time.tick_now()
		step = 10

	case 10: // staged: its mark says so with the new status
		same := len(e.changes.hunks) == BIG_CHANGES + 1
		staged := same && e.changes.hunks[CHANGE].parts == {.Staged}
		if git_waiting(staged) do return false

		check(p, "Stage change keeps the change's mark, as staged", staged)
		cached := perf_git(gp.repo, "diff", "--cached", "--unified=0", "--no-color", "big.odin")
		check(p, "the index has the staged line", strings.contains(cached, "// line 2000 changed"))

		// The editor closes unsaved, the diff with it
		pane_close(pane, ask = false)
		if diff_pane, _ := perf_diff_view(); diff_pane != nil {
			pane_close(diff_pane, ask = false)
		}
		pane = nil
		return true
	}
	return false
}


// The sidebar's Git items on a folder of untracked files and on one of them:
// the folder's Stage all, then the file's items as staged and its Open changes,
// the folder's Unstage all, the project's Stage all (under the files), and the
// folder's Discard all changes asking first (cancelled). The folder leaves the
// index and the work tree at the end, however the phase ends, so the
// repository is as it was
phase_git_menus :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) sidebar_was: bool
	gp := &git_perf
	folder := repo_file(MENU_FOLDER)
	one := fmt.tprintf("%s%cone.txt", folder, os.Path_Separator) // as the tree has it
	two := fmt.tprintf("%s%ctwo.txt", folder, os.Path_Separator)
	one_rel := MENU_FOLDER + "/one.txt"
	two_rel := MENU_FOLDER + "/two.txt"

	if frame == 0 {
		step = 0
		sidebar_was = g.sidebar_visible
		g.sidebar_visible = true

		_ = os.make_directory_all(folder)
		_ = os.write_entire_file(one, "one\n")
		_ = os.write_entire_file(two, "two\n")
		perf_refresh_tree()
		git_workspace_changed()
		gp.since = time.tick_now()
		return false
	}

	switch step {
	case 0: // listed as untracked, the folder in the tree: it opens
		shown := both_in(.Untracked, one_rel, two_rel) && tree_has(folder) && !g.animating
		if git_waiting(shown) do return false

		check(p, "the folder's untracked files are listed", shown)
		if !shown do return git_menus_end(sidebar_was)
		workspace_expand(&g.workspace, {folder})
		workspace_wait()
		p.mark_frame = frame
		step = 1

	case 1: // the folder's menu
		if frame < p.mark_frame + 2 || g.animating {
			return false
		}
		check(p, "the folder's row is laid out", right_click_row(folder))
		step = 2

	case 2: // Stage all and Discard all changes, nothing to unstage; Stage all
		stage := menu_item_index(.Git_Stage)
		applies := stage >= 0 && menu_item_index(.Git_Discard) >= 0
		applies &= menu_item_index(.Git_Unstage) < 0 && menu_item_index(.Git_Open_Changes) < 0
		check(p, "a folder's menu has its Git items", g.menu.open && applies)
		if stage < 0 do return git_menus_end(sidebar_was)

		check(p, "Stage all names what it does", g.menu.items[stage].label == "Stage all")
		click_once(clay.ID("MenuItem", u32(stage)))
		gp.since = time.tick_now()
		step = 3

	case 3: // staged; the file's menu
		staged := both_in(.Staged, one_rel, two_rel)
		if git_waiting(staged) do return false

		check(p, "Stage all stages the folder's files", staged)
		check(p, "the file's row is laid out", right_click_row(one))
		step = 4

	case 4: // Open changes and Unstage, no Stage or Discard; Open changes
		open := menu_item_index(.Git_Open_Changes)
		applies := open >= 0 && menu_item_index(.Git_Unstage) >= 0
		applies &= menu_item_index(.Git_Stage) < 0 && menu_item_index(.Git_Discard) < 0
		check(p, "a staged file's menu has Open changes and Unstage", g.menu.open && applies)
		if open < 0 do return git_menus_end(sidebar_was)

		click_once(clay.ID("MenuItem", u32(open)))
		gp.since = time.tick_now()
		step = 5

	case 5: // its staged diff; the folder's menu again
		_, dv := perf_diff_view()
		ready := dv != nil && dv.status == .Ready && dv.rel == one_rel && dv.area == .Staged
		settled := ready && !g.animating
		if git_waiting(settled) do return false

		check(p, "Open changes opens the file's diff", ready)
		check(p, "the folder's row is laid out again", right_click_row(folder))
		step = 6

	case 6: // Unstage all
		unstage := menu_item_index(.Git_Unstage)
		check(p, "a staged folder's menu has Unstage all", unstage >= 0)
		if unstage < 0 do return git_menus_end(sidebar_was)

		click_once(clay.ID("MenuItem", u32(unstage)))
		gp.since = time.tick_now()
		step = 7

	case 7: // untracked again; the folder's menu
		untracked := both_in(.Untracked, one_rel, two_rel)
		if git_waiting(untracked) do return false

		check(p, "Unstage all unstages the folder's files", untracked)
		files, _ := element_rect(clay.ID("SidebarFiles"))
		g.mouse_pos = {files.x + 40, files.y + files.h - 10}
		g.right_pressed = true
		step = 11

	case 11: // the project's menu (under the files): Stage all; the folder's menu
		root := g.menu.open && g.menu.path == g.workspace.root
		check(p, "the project's menu has Stage all", root && menu_item_index(.Git_Stage) >= 0)
		menu_close()
		right_click_row(folder)
		step = 8

	case 8: // Discard all changes
		discard := menu_item_index(.Git_Discard)
		check(p, "the folder's menu has Discard all changes", discard >= 0)
		if discard < 0 do return git_menus_end(sidebar_was)

		click_once(clay.ID("MenuItem", u32(discard)))
		p.mark_frame = frame
		step = 9

	case 9: // it asks first; Cancel keeps the files
		if frame < p.mark_frame + 2 do return false

		purpose, asking := g.dialog.purpose.(Git_Discarding)
		asks := g.dialog.open && asking && len(purpose.untracked) == 2
		check(p, "Discard all changes asks first", asks)
		check(p, "the dialog counts the files", g.dialog.title == "Discard 2 files?")
		g.dialog.choice = g.dialog.cancel
		p.mark_frame = frame
		step = 10

	case 10: // nothing discarded
		if frame < p.mark_frame + 2 do return false

		kept := !g.dialog.open && os.exists(one) && os.exists(two)
		check(p, "Cancel discards nothing", kept)
		return git_menus_end(sidebar_was)
	}
	return false
}


// A folder of the repository phase_git_menus makes and removes
@(private = "file")
MENU_FOLDER :: "menu-folder"


// Whether the status lists both files in an area
@(private = "file")
both_in :: proc(area: git.Area, a, b: string) -> bool {
	_, found_a := git.find_entry(&g.git.status, area, a)
	_, found_b := git.find_entry(&g.git.status, area, b)
	return found_a && found_b
}


@(private = "file")
tree_has :: proc(path: string) -> bool {
	for n in g.workspace.nodes {
		if n.path == path do return true
	}
	return false
}


// A right-click on a row of the tree, as the mouse would; false if it isn't
// laid out
@(private = "file")
right_click_row :: proc(path: string) -> bool {
	r, found := element_rect(tree_row_id(path))
	if !found do return false

	g.mouse_pos = {r.x + r.w / 2, r.y + r.h / 2}
	g.right_pressed = true
	return true
}


// Closes the diff phase_git_menus opened, takes its folder out of the index
// and the work tree, and puts the sidebar back as it was
@(private = "file")
git_menus_end :: proc(sidebar_was: bool) -> bool {
	menu_close()
	dialog_close()
	if diff_pane, _ := perf_diff_view(); diff_pane != nil {
		pane_close(diff_pane, ask = false)
	}

	// Out of the index first (a check that failed may have left it staged),
	// so the phases after it find the repository as it was
	perf_git(git_perf.repo, "reset", "-q", "--", MENU_FOLDER)
	_ = os.remove_all(repo_file(MENU_FOLDER))
	perf_refresh_tree()
	git_workspace_changed()
	g.sidebar_visible = sidebar_was
	return true
}


// The history: the branch's commits listed, collapsed until its header is
// pressed, the newest's long message in a tip
// (wrapped, cut at the window, scrolled with the pointer on it), the newest
// opened to its files, one file's commit diff opened (nothing in it stages or
// reverts), the diff's divider dragged left; another commit clicked while one is open (its rows
// were declared with the open one's strings); the open commit amended away,
// which closes it. The first commit is pushed to an upstream of its own: the
// second shows as unpushed, the upstream's name on the first. The workspace of
// before comes back at the end
phase_git_history :: proc(p: ^Perf, frame: int) -> bool {
	@(static) step: int
	@(static) left_before: f32
	gs := &g.git
	_, dv := perf_diff_view()

	if frame == 0 {
		step = 0
		git_perf.since = time.tick_now()

		// The first commit pushed to a bare repository, the branch's upstream
		git_perf.remote = strings.clone(path_in_dir(p, "git-remote.git"))
		_ = os.remove_all(git_perf.remote)
		perf_git(git_perf.repo, "init", "-q", "--bare", git_perf.remote)
		perf_git(git_perf.repo, "remote", "add", "origin", git_perf.remote)
		perf_git(git_perf.repo, "push", "-q", "-u", "origin", "main")

		// A second commit (what the Git pane's phase staged), with a long message;
		// the panes wide again
		message_file := path_in_dir(p, "commit-message.txt")
		_ = os.write_entire_file(message_file, long_commit_message())
		perf_git(git_perf.repo, "commit", "-q", "-F", message_file)
		if t := tile_find(g.panes.root, git_pane()); t != nil && t.parent != nil {
			t.parent.ratio = 0.4
		}
		return false
	}

	switch step {
	case 0: // the log, read once the pane shows
		listed := len(gs.log.commits) == 2 && gs.log.upstream != ""
		if git_waiting(listed) do return false

		check(p, "the history lists the branch's commits", listed)
		if !listed {
			git_perf_end()
			return true
		}
		summaries := gs.log.commits[0].summary == "second" && gs.log.commits[1].summary == "first"
		check(p, "newest first, with each one's summary", summaries)
		unpushed := gs.log.commits[0].unpushed && !gs.log.commits[1].unpushed
		check(p, "the commit not pushed is marked", unpushed)
		at := gs.log.upstream == "origin/main" && gs.log.upstream_at == 1
		check(p, "the upstream is at the pushed commit", at)

		// Collapsed at first: a press on its header opens it
		gv := git_pane().content.(^Git_View)
		check(p, "the history starts collapsed", gv.history_collapsed)
		header, _ := element_rect(clay.ID("GitHistory", git_pane().id))
		g.mouse_pos = {header.x + 60, header.y + GIT_ROW_HEIGHT / 2}
		g.mouse_pressed, g.mouse_clicks = true, 1
		p.mark_frame = frame
		step = 11

	case 11: // open: the pointer rests on the newest commit, under the header
		if frame < p.mark_frame + 2 do return false
		gv := git_pane().content.(^Git_View)
		check(p, "a press on the history's header opens it", !gv.history_collapsed)

		// Pressed with the mouse it isn't highlighted; Enter then only highlights it
		unmarked := gv.selected.kind == .History && gv.unmarked
		check(p, "the header pressed keeps no highlight", unmarked)
		perf_press(sdl.K_RETURN)
		marked := !gv.unmarked && !gv.history_collapsed
		check(p, "the first Enter highlights it, closing nothing", marked)

		// The upstream's tag on the older commit's row, the arrow on the newer's
		tag, tagged := element_rect(clay.ID("GitUpstreamTag", git_pane().id))
		arrow, arrowed := element_rect(git_unpushed_id(git_pane(), &gs.log.commits[0]))
		check(p, "the history shows the upstream and the unpushed commit", tagged && arrowed)
		check(p, "the upstream's tag is below the unpushed commit", tag.y > arrow.y)

		header, _ := element_rect(clay.ID("GitHistory", git_pane().id))
		g.mouse_pos = {header.x + 60, header.y + GIT_ROW_HEIGHT * 1.5}
		git_perf.since = time.tick_now()
		step = 8

	case 8: // its message's tip, placed: wrapped within it, cut at the window
		tip, shown := element_rect(clay.ID("Tooltip"))
		shown &= g.tooltip.placed
		if git_waiting(shown) do return false

		check(p, "a commit's message shows in a tip", shown)
		if !shown {
			git_perf_end()
			return true
		}
		within_window := tip.x >= 0 &&
		                 tip.y >= 0 &&
		                 tip.x + tip.w <= f32(g.window_w) &&
		                 tip.y + tip.h <= f32(g.window_h)
		check(p, "the tip stays in the window", within_window)

		body := clay.GetScrollContainerData(clay.ID("TooltipBody", g.tooltip.id))
		fits := body.found && body.contentDimensions.width <= tip.w + 0.5
		check(p, "the message wraps within the tip, a long word too", fits)
		scrolls := body.found && body.contentDimensions.height > tip.h
		check(p, "a message taller than the window scrolls", scrolls)

		// The pointer onto the tip, and the wheel there
		g.mouse_pos = {tip.x + tip.w / 2, tip.y + tip.h / 2}
		p.mark_frame = frame
		step = 9

	case 9:
		if frame == p.mark_frame + 2 do g.wheel = {0, -3}
		if frame < p.mark_frame + 4 do return false

		body := clay.GetScrollContainerData(clay.ID("TooltipBody", g.tooltip.id))
		stays := g.tooltip.shown && g.tooltip.placed && tooltip_covers_pointer()
		check(p, "the tip stays with the pointer on it", stays)
		scrolled := body.found && body.scrollPosition.y < 0
		check(p, "the wheel scrolls the tip", scrolled)

		// The pointer away: the tip goes once its grace is over
		g.mouse_pos = {4, f32(g.window_h) - 4}
		git_perf.since = time.tick_now()
		step = 10

	case 10:
		gone := !g.tooltip.shown
		if git_waiting(gone) do return false
		check(p, "the tip goes once the pointer leaves it", gone)

		git_commit_toggle(gs.log.commits[0].id)
		git_perf.since = time.tick_now()
		step = 1

	case 1: // its files, then one's commit diff
		if git_waiting(git_commit_loaded()) do return false

		files := len(gs.detail.files)
		check(p, "a commit opens to the files it changed", files > 0)
		if files == 0 {
			git_perf_end()
			return true
		}
		git_open_commit_diff(gs.detail.files[0].path, gs.detail.id, focus = false)
		git_perf.since = time.tick_now()
		step = 2

	case 2: // the commit diff, laid out; its divider taken
		_, dv = perf_diff_view()
		ready := dv != nil && dv.commit != nil && dv.status == .Ready && dv.areas[.Left].w > 0
		settled := ready && !g.animating
		if git_waiting(settled) do return false

		check(p, "a file of it opens as the commit's diff", ready)
		if !ready {
			git_perf_end()
			return true
		}
		actions := hunk_actions(dv, 0)
		check(p, "nothing in a commit's diff stages or reverts", actions == {})

		left, right := dv.areas[.Left], dv.areas[.Right]
		left_before = left.w
		g.mouse_pos = {(left.x + left.w + right.x) / 2, left.y + left.h - 20}
		g.mouse_down, g.mouse_pressed, g.mouse_clicks = true, true, 1
		step = 3

	case 3: // dragged left
		g.mouse_pos.x -= 120
		step = 4

	case 4: // let go
		g.mouse_down = false
		p.mark_frame = frame
		step = 5

	case 5: // the divider moved; then a press on the older commit, under the open
		// one's file rows
		if frame < p.mark_frame + 2 do return false
		moved := dv != nil && dv.split > 0 && dv.areas[.Left].w < left_before - 80
		check(p, "the divider between a diff's sides drags", moved)

		header, found := element_rect(clay.ID("GitHistory", git_pane().id))
		rows := 1 + len(gs.detail.files) // the newest commit and its files, under the header
		older_y := header.y + f32(1 + rows) * GIT_ROW_HEIGHT + GIT_ROW_HEIGHT / 2
		check(p, "the history is laid out", found)
		g.mouse_pos = {header.x + 60, older_y}
		g.mouse_pressed, g.mouse_clicks = true, 1
		git_perf.since = time.tick_now()
		step = 6

	case 6: // the older commit open (and nothing freed under the frame)
		older := gs.log.commits[1].id
		open, has_open := gs.detail_id.?
		switched := has_open && open == older && git_commit_loaded()
		if git_waiting(switched) do return false
		check(p, "clicking another commit opens it instead", switched)

		// The newest open again, then amended away
		git_commit_toggle(gs.log.commits[0].id)
		perf_git(git_perf.repo, "commit", "-q", "--amend", "-m", "second, amended")
		git_perf.since = time.tick_now()
		step = 7

	case 7: // the log read again without it: it closes, and no rows are left over
		amended := len(gs.log.commits) == 2 && gs.log.commits[0].summary == "second, amended"
		closed := gs.detail_id == nil && gs.detail_at == -1
		gone := amended && closed
		if git_waiting(gone) do return false
		check(p, "a commit HEAD moved off closes", amended && closed)
		git_perf_end()
		return true
	}
	return false
}


// Whether the Git pane is the first of a split side by side with the diff pane
@(private = "file")
git_left_of :: proc(git_p, diff_p: ^Pane) -> bool {
	t := tile_find(g.panes.root, git_p)
	if t == nil || t.parent == nil || t.parent.axis != .Row {
		return false
	}
	return t.parent.children[0] == t && t.parent.children[1].pane == diff_p
}


// The Git pane's list of files and commits
@(private = "file")
git_list :: proc(git_p: ^Pane) -> clay.ElementId {
	return clay.ID("GitFiles", git_p.id)
}


// Scrolls the Git pane's list to its top or bottom
@(private = "file")
git_list_scroll :: proc(git_p: ^Pane, top: bool) {
	list := clay.GetScrollContainerData(git_list(git_p))
	if !list.found do return

	most := list.contentDimensions.height - list.scrollContainerDimensions.height
	list.scrollPosition.y = top ? 0 : -most
}


// Narrows the window until the Git pane is at most NARROW wide, too narrow for
// the panes' least widths (found by laying the tree out at narrower widths),
// and shortens it so the Git pane's list scrolls
@(private = "file")
narrow_window :: proc(git_p: ^Pane) {
	for g.window_w > 200 {
		g.window_w -= 10
		layout_tile(g.panes.root, work_rect())
		if tile_find(g.panes.root, git_p).rect.w <= NARROW do break
	}
	set_window_size({g.window_w, max(g.window_h - 400, 300)})
}


// Resizes the window, in layout units
@(private = "file")
set_window_size :: proc(size: [2]i32) {
	w := i32(f32(size.x) * g.coord_scale)
	h := i32(f32(size.y) * g.coord_scale)
	_ = sdl.SetWindowSize(g.window, w, h)
}


// The gap right of a pane, clear of its edge and corners
@(private = "file")
gap_right_of :: proc(pane: ^Pane) -> gfx.Rect {
	r := pane.rect
	return {r.x + r.w + 1.5, r.y + PANE_RADIUS, PANE_GAP - 3, r.h - 2 * PANE_RADIUS}
}


// Whether every pixel read back (want_frame) is the window's color
@(private = "file")
read_back_clean :: proc(p: ^Perf) -> bool {
	if len(p.read_back) == 0 do return false

	bg := gfx.theme.panel
	for px in p.read_back {
		differs := abs(int(px[0]) - int(bg.r)) > 8 ||
		           abs(int(px[1]) - int(bg.g)) > 8 ||
		           abs(int(px[2]) - int(bg.b)) > 8
		if differs do return false
	}
	return true
}


// Closes the Git and diff panes, and opens the workspace and file of before
@(private = "file")
git_perf_end :: proc() {
	gp := &git_perf
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		q := g.panes.open[i]
		#partial switch _ in q.content {
		case ^Git_View, ^Diff_View: pane_close(q, ask = false)
		}
	}

	open_folder(g.perf.dir)
	if gp.before != "" do open_loaded(gp.before)
	if gp.repo != "" do _ = os.remove_all(gp.repo)
	if gp.remote != "" do _ = os.remove_all(gp.remote)

	delete(gp.before)
	delete(gp.repo)
	delete(gp.remote)
	gp^ = {}
}
