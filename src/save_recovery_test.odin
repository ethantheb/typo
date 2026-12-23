package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "savefile"

// Saves a crash cut short, as the next start tells of them: until the user has
// seen it, whatever they do meanwhile, and holding up no save


// A file changed since its save was cut short, the text saved beside it, and the
// journal that knows. Returns the text's file (temp)
@(private = "file")
cut_short :: proc(root: string) -> (tmp: string) {
	target := write_in(root, "a.txt", "changed since")
	tmp = fmt.tprintf("%s.1-2-3.typo.tmp", target)
	_ = os.write_entire_file(tmp, "the only copy")

	backup := fmt.tprintf("%s.1-2-4.typo.tmp", target)
	fields := []string{"typo save 1", target, tmp, backup, "0", "13", "1", "end"}
	record := strings.join(fields, "\x00", context.temp_allocator)
	write_in(in_dir(root, "saves"), "0-1-1.save", record)
	savefile.journal_set(in_dir(root, "saves"))
	return tmp
}


@(private = "file")
records_left :: proc(root: string) -> int {
	infos, _ := os.read_all_directory_by_path(in_dir(root, "saves"), context.temp_allocator)
	return len(infos)
}


// Runs frames until the notice shows
@(private = "file")
notice_shown :: proc() -> bool {
	for _ in 0 ..< 2000 {
		file_load_frame()
		dialog_frame()
		_, up := g.dialog.purpose.(Saves_Cut_Short)
		if up do return true
		time.sleep(time.Millisecond)
	}
	return false
}


// Typo quits before the notice is read: the next start tells it again. Once
// read its record goes, and the text saved stays
@(test)
test_cut_short_save_told_until_seen :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("told-until-seen")
	defer os.remove_all(root)
	tmp := cut_short(root)
	defer savefile.journal_set("")

	// Quit before a frame took the news, then with the notice up
	io_init()
	io_post_recover()
	io_destroy()
	testing.expect_value(t, records_left(root), 1)

	savefile.journal_set(in_dir(root, "saves"))
	record_left_by_another(root)
	io_init()
	io_post_recover()
	testing.expect(t, notice_shown(), "nothing is told")
	testing.expect(t, strings.contains(g.dialog.message, tmp), g.dialog.message)

	// Another project opened meanwhile: it stays
	dialogs_drop_questions()
	testing.expect(t, g.dialog.open, "leaving the project took the notice away")
	dialog_destroy()
	io_destroy()
	testing.expect_value(t, records_left(root), 1)

	// Read
	record_left_by_another(root)
	io_init()
	io_post_recover()
	testing.expect(t, notice_shown(), "it isn't told again")
	g.dialog.choice = 0
	dialog_frame()
	wait_for_saves()
	testing.expect_value(t, records_left(root), 0)
	testing.expect(t, os.exists(tmp), "the text went")
	dialog_destroy()
	io_destroy()
}


// The record as a program gone has it: recovering makes it this one's
@(private = "file")
record_left_by_another :: proc(root: string) {
	infos, _ := os.read_all_directory_by_path(in_dir(root, "saves"), context.temp_allocator)
	for info in infos {
		_ = os.rename(info.fullpath, in_dir(root, "saves", "0-1-1.save"))
	}
}


@(private = "file")
recovering: sync.Sema

@(private = "file")
recovered: sync.Sema


// A save asked for while recovering waits on a drive that doesn't answer is
// written meanwhile
@(test)
test_save_while_recovering :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	root := temp_project("save-recovering")
	defer os.remove_all(root)
	path := write_in(root, "b.txt", "before")

	test_recovering = proc() {
		sync.post(&recovering)
		sync.wait(&recovered)
	}
	defer test_recovering = nil
	io_init()
	io_post_recover()
	sync.wait(&recovering)

	e := open_loaded(path).content.(^Editor)
	editor_text_input(e, "x")
	editor_save(e)
	start := time.tick_now()
	for saves_pending() && time.tick_since(start) < 2 * time.Second {
		file_load_frame()
		time.sleep(time.Millisecond)
	}
	data, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(data), "xbefore")

	sync.post(&recovered)
	panes_destroy()
	io_destroy()
}
