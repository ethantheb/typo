#+build !windows
package editor

import "core:os"


// The path the system has for an existing file or folder, links followed
// (temp). An open file doesn't keep another program from renaming or deleting
// it here
system_path :: proc(path: string) -> (real: string, exists: bool) {
	f, err := os.open(path)
	if err != nil do return "", false
	defer os.close(f)

	info, stat_err := os.fstat(f, context.temp_allocator)
	if stat_err != nil || info.fullpath == "" {
		return "", false
	}
	return info.fullpath, true
}
