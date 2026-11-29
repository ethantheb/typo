#+build !windows
package savefile

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"


// Puts `tmp` in place of `target`, then flushes the folder, so the rename
// itself survives a crash
@(private)
replace :: proc(tmp, target: string, exists: bool) -> string {
	if err := os.rename(tmp, target); err != nil {
		return fmt.tprintf("it can't be replaced (%s)", os.error_string(err))
	}

	dir := strings.clone_to_cstring(os.dir(target), context.temp_allocator)
	fd := posix.open(dir, {})
	if fd >= 0 {
		_ = posix.fsync(fd)
		posix.close(fd)
	}
	return ""
}


// How many names the file has (hard links); 1 if it can't be told
@(private)
link_count :: proc(path: string) -> int {
	st: posix.stat_t
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.stat(cpath, &st) != .OK do return 1
	return max(int(st.st_nlink), 1)
}
