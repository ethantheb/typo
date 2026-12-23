#+build windows
package editor

import "core:os"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import "core:testing"
import "core:time"

import "savefile"

// A save's original moved aside that another program holds is deleted by the
// watcher once it is let go of, and its folder listed without it


@(private = "file")
SEC_IMAGE :: 0x1000000


@(test)
test_watcher_deletes_what_a_save_left :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-watch-left", context.temp_allocator)
	defer os.remove_all(dir)

	// A program mapped to run: it can be moved aside, but not deleted
	path := strings.concatenate({dir, `\tool.exe`}, context.temp_allocator)
	program, _ := os.read_entire_file(`C:\Windows\System32\hostname.exe`, context.temp_allocator)
	_ = os.write_entire_file(path, program)
	section := map_program(path)
	testing.expect(t, section != nil, "it can't be mapped")

	watch_pace = QUICK
	watch_init()
	defer {
		watch_destroy()
		watch_pace = WATCH_PACE
	}
	watch_set_root(dir)
	watch_set_dirs({dir})

	text := transmute([]u8)string("the new text")
	testing.expect_value(t, savefile.save(path, {text}), "")
	testing.expect_value(t, len(names_in(dir)), 2)

	// Tried again while held, then let go of
	time.sleep(700 * time.Millisecond)
	for r in watch_take() do watch_result_destroy(r)
	testing.expect_value(t, len(names_in(dir)), 2)
	win32.CloseHandle(section)

	alone := false
	for _ in 0 ..< 1000 {
		for r in watch_take() {
			batch, is_batch := r.(Watch_Batch)
			if is_batch && batch.outside {
				for l in batch.listings do alone |= len(l.entries) == 1
			}
			watch_result_destroy(r)
		}
		if alone do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, alone, "the folder isn't listed without it")
	names := names_in(dir)
	testing.expect(t, len(names) == 1 && names[0] == "tool.exe", "the original is still there")
}


// A program's file mapped as one that runs, or nil
@(private = "file")
map_program :: proc(path: string) -> win32.HANDLE {
	share := win32.FILE_SHARE_READ | win32.FILE_SHARE_DELETE
	wide := win32.utf8_to_wstring(path, context.temp_allocator)
	h := win32.CreateFileW(wide, win32.GENERIC_READ, share, nil, win32.OPEN_EXISTING, 0, nil)
	if h == win32.INVALID_HANDLE_VALUE do return nil
	defer win32.CloseHandle(h)

	return win32.CreateFileMappingW(h, nil, win32.PAGE_READONLY | SEC_IMAGE, 0, 0, nil)
}


@(private = "file")
names_in :: proc(dir: string) -> []string {
	infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	names := make([]string, len(infos), context.temp_allocator)
	for info, i in infos do names[i] = info.name
	return names
}
