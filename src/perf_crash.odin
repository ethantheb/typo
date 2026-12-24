package editor

// Perf phase for a typo that is really killed (unsaved_copies.odin,
// unsaved_offer.odin): this program is started again as a typo of its own, with
// settings and a project of its own, and a script in its terminal types into a
// file. It is killed; started again it asks about the text, which nothing but the
// user's own input may answer. Killed again, this window opens the file, and
// restores it

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import sdl "../vendor/sdl3"
import "buffer"
import "recovery"


@(private = "file")
CRASH_WAIT :: 40 * time.Second // for a typo to start, and its script to run

@(private = "file")
ON_DISK :: "on disk\n"

@(private = "file")
TYPED :: "typed and never saved"

@(private = "file")
Crash_Step :: enum {
	Types,
	Asks,
	Offered,
	Restored,
}

@(private = "file")
cp: struct {
	step:  Crash_Step,
	began: time.Tick,
	dir:   string,     // owned
	file:  string,     // owned; the project's, typed into
	typo:  os.Process, // the one started, {} for none
}


@(private)
phase_crash :: proc(p: ^Perf, frame: int) -> bool {
	// Its script types with typo ctl, which works on Windows only
	when ODIN_OS != .Windows do return true

	if frame == 0 {
		crash_begin(p)
		return false
	}

	late := time.tick_since(cp.began) > CRASH_WAIT
	switch cp.step {
	case .Types:
		_, copied := crash_copy()
		if !copied && !late {
			return false
		}
		check(p, "text typed into a typo is copied", copied)
		check(p, "its file isn't written", file_text(cp.file) == ON_DISK)
		check(p, "it runs until it is killed", crash_kill())
		_, copied = crash_copy()
		check(p, "the copy outlives it", copied)

		crash_script(
			":again",
			`@"%TYPO%" ctl log --lines 50 > log.tmp`,
			`@findstr /c:"Restore unsaved" log.tmp > nul`,
			`@if errorlevel 1 (ping -n 2 127.0.0.1 > nul & goto again)`,
			`@"%TYPO%" ctl keys Enter > keys.tmp 2>&1`,
			`@move log.tmp log.txt > nul`,
		)
		crash_start(p)
		cp.step = .Asks

	case .Asks:
		log := file_text(crash_path("log.txt"))
		if log == "" && !late {
			return false
		}
		asks := strings.contains(log, "Restore unsaved changes?")
		check(p, "started again, it asks about the text", asks)
		check(p, "and names the file", strings.contains(log, "notes.txt"))

		refused := strings.contains(file_text(crash_path("keys.tmp")), "answer")
		_, copied := crash_copy()
		check(p, "typo ctl can't answer for the user", refused && copied)
		check(p, "it still runs", crash_kill())

		// Its folder of copies isn't this window's: the copy is put there
		path, _ := crash_copy()
		check(p, "killed while it asks, the copy is still there", path != "")
		_ = os.make_directory_all(copies.folder.path)
		here, _ := os.join_path({copies.folder.path, os.base(path)}, context.temp_allocator)
		_ = os.rename(path, here)
		panes_open_file(cp.file)
		cp.step = .Offered

	case .Offered:
		_, asks := g.dialog.purpose.(Restoring_Unsaved)
		settled := asks && time.tick_since(g.dialog.shown) > ANSWER_SETTLE
		if !settled && !late {
			return false
		}
		check(p, "opening the file offers it too", asks)
		if asks do perf_press(sdl.K_RETURN)
		cp.step = .Restored

	case .Restored:
		e := editor_with_path(cp.file)
		back := e != nil && e.status == .Text && buffer.text(e.buf) == TYPED + ON_DISK
		if !back && !late {
			return false
		}
		check(p, "the text typed before the kill is back", back)
		if back {
			check(p, "unsaved", editor_is_modified(e))
			pane_focus(pane_of_editor(e))
			perf_press_chord(.Z, sdl.KMOD_LCTRL)
			undone := buffer.text(e.buf) == ON_DISK && !editor_is_modified(e)
			check(p, "one undo shows the file on disk", undone)
		}
		crash_end()
		return true
	}
	cp.began = time.tick_now()
	return false
}


@(private = "file")
crash_begin :: proc(p: ^Perf) {
	close_files()
	cp = {}
	temp, _ := os.temp_directory(context.temp_allocator)
	pattern := "typo-perf-crash-*"
	cp.dir, _ = os.make_directory_temp(temp, pattern, context.allocator)
	project := crash_path("project")
	_ = os.make_directory_all(project)
	cp.file, _ = os.join_path({project, "notes.txt"}, context.allocator)
	_ = os.write_entire_file(cp.file, ON_DISK)

	// Its terminal's shell is the script
	settings := fmt.tprintf(
		"[general]\nrestore_session = false\n\n[terminal]\nbackend = \"local\"\nshell = '%s'\n",
		crash_path("script.cmd"),
	)
	_ = os.write_entire_file(crash_path("settings.toml"), settings)

	crash_script(
		`@"%TYPO%" ctl wait idle --timeout 20`,
		`@"%TYPO%" ctl open "%FILE%" --focus`,
		`@"%TYPO%" ctl wait idle --timeout 20`,
		`@"%TYPO%" ctl type "` + TYPED + `"`,
	)
	crash_start(p)
	cp.began = time.tick_now()
}


// The script the terminal of the next typo started runs
@(private = "file")
crash_script :: proc(lines: ..string) {
	exe, _ := os.get_executable_path(context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "@set \"TYPO=%s\"\r\n@set \"FILE=%s\"\r\n", exe, cp.file)
	fmt.sbprintf(&b, "@cd /d \"%s\"\r\n", cp.dir)
	for line in lines do fmt.sbprintf(&b, "%s\r\n", line)

	// Its shell stays, as a user's would
	fmt.sbprint(&b, "@pause > nul\r\n")
	_ = os.write_entire_file(crash_path("script.cmd"), strings.to_string(b))
}


// Starts this program as a typo on the project, behind the other windows, with a
// terminal
@(private = "file")
crash_start :: proc(p: ^Perf) {
	exe, _ := os.get_executable_path(context.temp_allocator)
	env := make([dynamic]string, context.temp_allocator)
	inherited, _ := os.environ(context.temp_allocator)
	for entry in inherited {
		if !strings.has_prefix(entry, "TYPO_") do append(&env, entry)
	}
	append(&env, "TYPO_BACKGROUND=1")
	append(&env, fmt.tprintf("TYPO_SETTINGS=%s", crash_path("settings.toml")))

	log, _ := os.open(crash_path("typo.log"), {.Write, .Create, .Append})
	defer os.close(log)
	project := crash_path("project")
	err: os.Error
	cp.typo, err = os.process_start({
		command = {exe, "--new-window", "--terminal", "--", project},
		env     = env[:],
		stdout  = log,
		stderr  = log,
	})
	check(p, "a typo of its own starts", err == nil)
}


// Ends the typo started as a crash would, waiting for it to be gone. False if it
// had ended already
@(private = "file")
crash_kill :: proc() -> (ran: bool) {
	if cp.typo == {} do return false

	_, err := os.process_wait(cp.typo, 0)
	ran = err == os.General_Error.Timeout
	_ = os.process_kill(cp.typo)
	_, _ = os.process_wait(cp.typo, 10 * time.Second)
	cp.typo = {}
	return ran
}


// The copy the typo started keeps, once it is whole and has the text typed
@(private = "file")
crash_copy :: proc() -> (path: string, found: bool) {
	folder := crash_path(COPIES_FOLDER)
	infos, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	for info in infos {
		name := recovery.name_parse(info.name) or_continue
		path = recovery.path_of(folder, name)
		_, text, state := recovery.read(path, context.temp_allocator)
		if state == .Whole && string(text) == TYPED + ON_DISK {
			return path, true
		}
	}
	return "", false
}


@(private = "file")
crash_path :: proc(name: string) -> string {
	path, _ := os.join_path({cp.dir, name}, context.temp_allocator)
	return path
}


@(private = "file")
file_text :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}


@(private = "file")
crash_end :: proc() {
	crash_kill()
	close_files()
	recent_forget(&g.recent, cp.dir)
	_ = os.remove_all(cp.dir)
	delete(cp.dir)
	delete(cp.file)
	cp = {}
}
