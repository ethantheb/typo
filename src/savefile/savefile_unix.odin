#+build !windows
package savefile

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"


// Puts `tmp` in place of `target`, then flushes the folder, so the rename
// itself survives a crash. A rename that fails leaves the original as it was,
// so it is written in place (a folder the file can't be renamed in, a file
// mounted on its own as in a container, which is busy). A new file never
// replaces one that came meanwhile. A rename needs no backup name
@(private)
replace :: proc(
	tmp, target, backup: string,
	exists: bool,
	record: string,
) -> (
	Replace_Outcome,
	string,
) {
	if exists {
		if err := os.rename(tmp, target); err != nil {
			return .Held, fmt.tprintf("it can't be replaced (%s)", os.error_string(err))
		}
	} else {
		moved, problem := move(tmp, target)
		if moved == .Exists do return .Failed, "another program made it meanwhile"
		if moved != .None do return .Failed, fmt.tprintf("it can't be put in place (%s)", problem)
	}

	dir := strings.clone_to_cstring(os.dir(target), context.temp_allocator)
	fd := posix.open(dir, {})
	if fd >= 0 {
		_ = posix.fsync(fd)
		posix.close(fd)
	}
	return .Replaced, ""
}


// A rename leaves nothing half way, so there is nothing to finish
@(private)
finish_replace :: proc(r: Record, record: string) -> (done: bool) {
	return false
}


// Not told apart here: recovering has a thread of its own
@(private)
is_remote :: proc(path: string) -> bool {
	return false
}


// Deletes a file. True once it is gone
@(private)
delete_file :: proc(path: string) -> (gone: bool) {
	err := os.remove(path)
	return err == nil || err == .Not_Exist
}


// Whether the file can't be written
@(private)
read_only :: proc(path: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return posix.access(cpath, {.W_OK}) != .OK
}


// How many names the file has (hard links); 1 if it can't be told
@(private)
link_count :: proc(path: string) -> int {
	st: posix.stat_t
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.stat(cpath, &st) != .OK do return 1
	return max(int(st.st_nlink), 1)
}
