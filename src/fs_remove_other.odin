#+build !windows
package editor

import "core:os"


// Deletes `path` and, for a folder, everything in it. A link is removed as a
// link: only a real folder goes to remove_all. False if anything is left
remove_tree :: proc(path: string) -> bool {
	info, err := os.lstat(path, context.temp_allocator)
	if err == .Not_Exist do return true
	if err != nil do return false

	if info.type == .Directory {
		return os.remove_all(path) == nil
	}
	return os.remove(path) == nil
}
