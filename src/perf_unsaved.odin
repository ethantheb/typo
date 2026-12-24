package editor

// Perf phase for copies of unsaved text (unsaved_copies.odin, unsaved_offer.odin):
// typing into a file of many pieces is copied as it goes on, with little of the UI
// thread's time, then copies as a typo that is gone would have left them are
// offered, and restored with Enter. With TYPO_PERF_SHOTS set, pictures of the
// question in a dark and a light theme

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import "buffer"
import "gfx"
import "recovery"
import "textedit"


@(private = "file")
TYPED_FRAMES :: 180

@(private = "file")
COPIED_LINES :: 20_000

@(private = "file")
COPIES_WAIT :: 10 * time.Second

@(private = "file")
Unsaved_Step_Kind :: enum {
	Typing,
	Copied, // the last one lands
	Gone,   // closed: the copies go
	Asked,
	Dimmed, // before its buttons take an answer
	Dark,
	Light,
	Restored,
	Undone,
}

@(private = "file")
up: struct {
	step:   Unsaved_Step_Kind,
	others: u64,       // documents numbered up to this are earlier phases'
	since:  int,       // the frame the step began
	began:  time.Tick,
	copied: Copied,
	copies: int,       // made while typing
	theme:  gfx.Theme,
}


@(private = "file")
next_step :: proc(step: Unsaved_Step_Kind, frame: int) {
	up.step, up.since, up.began = step, frame, time.tick_now()
}


// The copies' files, but for those earlier phases left as they closed files with edits
@(private = "file")
copies_there :: proc() -> []recovery.Name {
	infos, _ := os.read_all_directory_by_path(copies.folder.path, context.temp_allocator)
	names := make([dynamic]recovery.Name, context.temp_allocator)
	for info in infos {
		name := recovery.name_parse(info.name) or_continue
		if name.owner == copies.folder.owner && name.document <= up.others {
			continue
		}
		append(&names, name)
	}
	return names[:]
}


// Copies of three files, as a typo that is gone would have left them: one changed
// since, which another window had other text of, one never saved, one with a long path
@(private = "file")
leave_copies :: proc(p: ^Perf) {
	root := g.project.keeps ? g.project.root : ""
	texts := [][2]string {
		{"unsaved_changed.txt", "one\ntwo, not saved\nthree\n"},
		{"unsaved_new.txt", "never saved\n"},
		{
			"unsaved_folder_with_a_long_name/another_folder_in_it/and_one_more/unsaved_deep.txt",
			"deep, not saved\n",
		},
		{"unsaved_changed.txt", "one\ntwo, older\n"},
	}
	_ = os.write_entire_file(path_in_dir(p, texts[0][0]), "one\ntwo\nthree, by another\n")

	for text, i in texts {
		full := path_in_dir(p, text[0])
		when ODIN_OS == .Windows {
			full, _ = strings.replace_all(full, "/", `\`, context.temp_allocator)
		}
		facts := recovery.Facts {
			path = full,
			root = root,
			gone = i > 0,
			time = time.to_unix_nanoseconds(time.now()) - i64(i) * i64(time.Hour),
		}
		name := recovery.Name {
			owner      = {2147483646 - i, 1},
			document   = 1,
			generation = 1,
		}
		path := recovery.path_of(copies.folder.path, name)
		problem := recovery.write(path, facts, {transmute([]u8)text[1]})
		check(p, "a copy is left", problem == "")
	}

	// As at a start
	copies.offer.started, copies.offer.keeps = false, false
}


@(private)
phase_unsaved :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		start_typing(p)
		return false
	}

	since := frame - up.since
	late := time.tick_since(up.began) > COPIES_WAIT
	e := focused_editor()
	switch up.step {
	case .Typing:
		perf_type("x")
		if e.copy.copied != up.copied {
			up.copied = e.copy.copied
			up.copies += 1
		}

		// As if a copy were due every few frames
		if since % 15 == 0 && e.copy.since != {} {
			e.copy.since = time.tick_add(e.copy.since, -COPY_EVERY)
			e.copy.asked = time.tick_add(e.copy.asked, -COPY_EVERY)
		}
		if since == TYPED_FRAMES do next_step(.Copied, frame)

	case .Copied:
		// Typing rests: the text as it is
		is_last := e.copy.copied.version == e.buf.version && !e.copy.writing
		if !is_last && !late {
			return false
		}
		check(p, "typing is copied while it goes on", up.copies >= 5)
		names := copies_there()
		check(p, "a document has one copy", len(names) == 1)
		if len(names) == 1 {
			path := recovery.path_of(copies.folder.path, names[0])
			_, text, state := recovery.read(path, context.temp_allocator)
			same := state == .Whole && string(text) == buffer.text(e.buf)
			check(p, "with the text as typed", same)
		}
		close_files()
		next_step(.Gone, frame)

	case .Gone:
		if len(copies_there()) > 0 && !late {
			return false
		}
		check(p, "it goes with the changes", len(copies_there()) == 0)
		leave_copies(p)
		next_step(.Asked, frame)

	case .Asked:
		_, asks := g.dialog.purpose.(Restoring_Unsaved)
		if !asks && !late {
			return false
		}
		check(p, "copies a typo left are offered", asks)
		if !asks do return true

		up.theme = gfx.theme
		gfx.theme = gfx.theme_by_name("typo-dark")
		next_step(.Dimmed, frame)

	case .Dimmed:
		// Just shown, until it has faded in
		if since < 30 || g.animating && !late {
			g.dialog.shown = time.tick_now()
			want_question(p, since)
			return false
		}
		check(p, "its buttons are dimmed at first", !button_drawn(p))
		if shots_dir() != "" do save_shot(p, "unsaved_dimmed")
		next_step(.Dark, frame)

	case .Dark, .Light:
		// Asked for again until the question has faded in and takes an answer
		waits := g.animating || up.step == .Dark && !button_drawn(p)
		if since < 30 || waits && !late {
			want_question(p, since)
			return false
		}
		if up.step == .Dark {
			check_question(p)
			check(p, "and not once they take an answer", button_drawn(p))
			if shots_dir() != "" do save_shot(p, "unsaved_dark")
			gfx.theme = gfx.theme_by_name("typo-light")
			want_question(p, 0)
			next_step(.Light, frame)
			return false
		}
		if time.tick_since(g.dialog.shown) < ANSWER_SETTLE {
			want_question(p, since)
			return false
		}
		if shots_dir() != "" do save_shot(p, "unsaved_light")
		gfx.theme = up.theme
		perf_press(sdl.K_RETURN)
		next_step(.Restored, frame)

	case .Restored:
		changed := editor_with_path(path_in_dir(p, "unsaved_changed.txt"))
		if (len(copies.offer.restores) > 0 || changed == nil) && !late {
			return false
		}
		check_restored(p)
		if changed == nil do return true

		pane_focus(pane_of_editor(changed))
		perf_press_chord(.Z, sdl.KMOD_LCTRL)
		next_step(.Undone, frame)

	case .Undone:
		changed := editor_with_path(path_in_dir(p, "unsaved_changed.txt"))
		on_disk := buffer.text(changed.buf) == "one\ntwo\nthree, by another\n"
		check(p, "undo shows the file on disk", on_disk && !editor_is_modified(changed))
		close_files()
		forget_files(p)
		return true
	}
	return false
}


// Opens a file edited all over, so its text is in many pieces, as after hours of
// work
@(private = "file")
start_typing :: proc(p: ^Perf) {
	up = {}
	up.began = time.tick_now()
	close_files()
	up.others = copies.folder.number

	line := "a line of a file that is typed into for a while\n"
	text := strings.repeat(line, COPIED_LINES, context.temp_allocator)
	path := path_in_dir(p, "unsaved.txt")
	_ = os.write_entire_file(path, transmute([]u8)text)
	e := open_loaded(path).content.(^Editor)

	edits := make([]textedit.Text_Edit, COPIED_LINES / 20, context.temp_allocator)
	for &edit, i in edits {
		at := i * 20 * len(line) + 7
		edit = {lo = at, hi = at, text = "more "}
	}
	textedit.apply_edits(e, .Other, edits)
	up.copied = e.copy.copied
}


// The files used are gone, from RECENT too: later phases look at the sidebar
@(private = "file")
forget_files :: proc(p: ^Perf) {
	names := []string {
		"unsaved.txt", "unsaved_changed.txt", "unsaved_new.txt",
		"unsaved_folder_with_a_long_name",
	}
	for name in names {
		path := path_in_dir(p, name)
		_ = os.remove(path)
		recent_forget(&g.recent, path)
	}
	for name in copies_there() {
		if name.aside do _ = os.remove(recovery.path_of(copies.folder.path, name))
	}
}


@(private = "file")
want_question :: proc(p: ^Perf, since: int) {
	r, there := element_rect(clay.ID("Dialog"))
	if !there do return

	want_frame(p, r)
	want_texts(p, r)
}


// Whether the question's Restore button is drawn in its full color
@(private = "file")
button_drawn :: proc(p: ^Perf) -> bool {
	accent := gfx.theme.accent
	color := [4]u8{u8(accent.r), u8(accent.g), u8(accent.b), 255}
	r, _ := element_rect(clay.ID("DialogButton", 0))
	return slice.count(p.read_back, color) > int(r.w * r.h * gfx.scale * gfx.scale / 4)
}


// The question says what the user needs to decide, all of it in view
@(private = "file")
check_question :: proc(p: ^Perf) {
	shown := strings.join(p.texts[:], " ", context.temp_allocator)
	wanted := []string {
		"Restore unsaved changes?", "unsaved_changed.txt (", "changed on disk since",
		"newest of 2)", "unsaved_new.txt", "unsaved_deep.txt", "Undo", "kept for 14 days",
		"Restore", "Discard", "Not now",
	}
	for text in wanted {
		check(p, fmt.tprintf("the question shows \"%s\"", text), strings.contains(shown, text))
	}

	// The long path is on one line, cut before its file's name
	whole := false
	for text in p.texts {
		cut := strings.contains(text, "…")
		whole ||= cut && strings.contains(text, "unsaved_deep.txt (")
	}
	check(p, "a long path is cut in its middle, on one line", whole)

	r, _ := element_rect(clay.ID("Dialog"))
	window := gfx.Rect{0, 0, f32(g.window_w), f32(g.window_h)}
	inside := r.x >= 0 && r.y >= 0 && r.x + r.w <= window.w && r.y + r.h <= window.h
	check(p, "the question fits the window", inside)
	colors := slice.count_proc(p.read_back, proc(c: [4]u8) -> bool { return c != {} })
	check(p, "it is drawn", colors > 0)
}


@(private = "file")
check_restored :: proc(p: ^Perf) {
	names := []string{"unsaved_changed.txt", "unsaved_new.txt"}
	texts := []string{"one\ntwo, not saved\nthree\n", "never saved\n"}
	for name, i in names {
		e := editor_with_path(path_in_dir(p, name))
		back := e != nil && editor_is_modified(e) && buffer.text(e.buf) == texts[i]
		check(p, fmt.tprintf("%s has its unsaved text back", name), back)
	}
	asides := 0
	for name in copies_there() do asides += int(name.aside)
	check(p, "each still has a copy", len(copies_there()) - asides == 3)
	check(p, "and an older one is kept aside", asides == 1)

	on_disk, _ := os.read_entire_file(path_in_dir(p, names[0]), context.temp_allocator)
	unwritten := string(on_disk) == "one\ntwo\nthree, by another\n"
	check(p, "restoring writes no file", unwritten && !os.exists(path_in_dir(p, names[1])))
}
