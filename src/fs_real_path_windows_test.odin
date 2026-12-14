#+build windows
package editor

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import "core:testing"


// While a file's path is looked up, another program can still rename it
@(test)
test_resolved_path_holds_nothing :: proc(t: ^testing.T) {
	dir := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s%ctypo-unheld-%d.txt", dir, os.Path_Separator, os.get_pid())
	moved := fmt.tprintf("%s%ctypo-unheld-%d.moved", dir, os.Path_Separator, os.get_pid())
	_ = os.write_entire_file(path, "x")
	defer os.remove(path)
	defer os.remove(moved)

	h := open_unheld(path)
	testing.expect(t, h != win.INVALID_HANDLE_VALUE, "the file didn't open")
	renamed := os.rename(path, moved) == nil
	win.CloseHandle(h)
	testing.expect(t, renamed, "renaming the file failed while its path was looked up")
	free_all(context.temp_allocator)
}
